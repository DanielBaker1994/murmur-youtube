import MurmurAudio
import MurmurDictionary
import AVFoundation
import AppKit
import Foundation
import Observation

/// Builds the engine named by the current setting.
///
/// Deliberately at file scope rather than a static on `DictationController`: the class is
/// `@MainActor`, which would make a static method main-actor-isolated and therefore
/// ineligible to be `@Sendable`. Reading the setting per-utterance is what lets the menu's
/// engine picker take effect on the very next hold instead of needing a restart.
@Sendable
func engineForCurrentSetting() -> any TranscriptionEngine {
    // Always invoked from `beginDictation`, which runs on the main actor.
    MainActor.assumeIsolated {
        // Parakeet is not offered in this build — selecting it would download a model.
        switch Settings.shared.engine {
        case .apple: AppleSpeechEngine()
        }
    }
}

@MainActor
@Observable
final class DictationController {
    enum State: Equatable {
        case idle
        case starting
        case listening
        case finishing
        case error(String)

        var isActive: Bool {
            switch self {
            case .starting, .listening, .finishing: true
            case .idle, .error: false
            }
        }
    }

    private(set) var state: State = .idle
    /// Live transcript, updated as the engine revises it. Drives the HUD.
    private(set) var transcript = ""
    /// Smoothed 0…1 mic level for the waveform.
    private(set) var level: Float = 0

    private let hotkey = HotkeyMonitor()
    private let capture = AudioCapture()
    private let makeEngine: @Sendable () -> any TranscriptionEngine

    /// Injected only by tests; production reads the setting per-utterance below.
    private let formatter: (any TextFormatter)?

    /// Chosen per-utterance so the menu toggle applies to the very next hold.
    private var activeFormatter: any TextFormatter {
        if let formatter { return formatter }
        return Settings.shared.smartCleanup
            ? FoundationModelFormatter()
            : RuleBasedFormatter()
    }

    /// Everything one hold of the key owns: its audio stream, its engine and its tasks.
    ///
    /// Each async step holds on to its own `Utterance` and checks `utterance === mine` after
    /// every `await`. Tapping the key repeatedly used to interleave two utterances through
    /// shared fields: an older start resumed and overwrote the newer one's engine and
    /// continuation, the orphaned stream never finished, and the finish pass waited on it
    /// forever. With one object per hold there is nothing shared to overwrite.
    ///
    /// Only a cancel, a failure or a newer press makes an utterance stale. **Releasing the
    /// key does not.** An earlier version bumped a session counter on release, and the
    /// consumer then discarded every transcript update that arrived after it — the words
    /// still being recognised — so the end of each sentence went missing.
    @MainActor
    private final class Utterance {
        let audio: AsyncStream<AudioChunk>
        let audioContinuation: AsyncStream<AudioChunk>.Continuation
        var captureStarted = false
        var engine: (any TranscriptionEngine)?
        /// Resolves `true` once the engine is attached and draining `audio`.
        var startTask: Task<Bool, Never>?
        var feedTask: Task<Void, Never>?
        /// Returns the last transcript the engine emitted.
        var consumeTask: Task<String, Never>?
        /// The cleanup pass chosen at key-down, already warming. `nil` when cleanup is off.
        var formatter: (any TextFormatter)?
        /// Checks, a moment after the mic opens, that it is delivering sound.
        var healthTask: Task<Void, Never>?
        /// The one automatic retry on a dead microphone has been spent.
        var recovered = false
        /// Started by the push-to-talk key (not the Record button), so it ends when the key is up.
        var heldByKey = false
        /// Ends the hold if the key is physically up, or the hold runs past `maxHold`.
        var holdWatch: Task<Void, Never>?

        init() {
            // Unbounded on purpose. The microphone starts on key-down, before the engine
            // is attached, so this stream is the pre-roll: everything said while the engine
            // comes up waits here. `.bufferingNewest` would quietly drop the *oldest* audio,
            // i.e. the first words.
            (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        }
    }

    private var utterance: Utterance?
    /// Backstop only: drops back to idle if a finish pass never returns.
    private var finishWatchdog: Task<Void, Never>?

    /// An engine prepared while idle, so key-down only has to attach to it.
    private var warmEngine: Task<(any TranscriptionEngine)?, Never>?
    /// Negotiated once, ahead of time, so the microphone can open on key-down without
    /// first waiting for the speech framework.
    ///
    /// Always Apple's format. SpeechAnalyzer enforces 16-bit integer samples as a hard
    /// precondition — feeding it float32 kills the process — while Parakeet's `feed`
    /// converts whatever it gets. So the strict engine picks and the tolerant one adapts.
    private var inputFormat: AVAudioFormat?

    /// How long capture keeps running after the key comes up.
    ///
    /// People let go a beat before the last word is out, and the tap delivers in ~43 ms
    /// blocks, so the final partial block is otherwise lost too.
    private static let releaseHangover: Duration = .milliseconds(300)

    /// Timestamps for the dashboard: when the key went down, and when it came up.
    private var holdStarted: Date?
    private var releasedAt: Date?
    private var engineName = ""

    init(
        formatter: (any TextFormatter)? = nil,
        makeEngine: @escaping @Sendable () -> any TranscriptionEngine = engineForCurrentSetting
    ) {
        self.formatter = formatter
        self.makeEngine = makeEngine
    }

    // MARK: - Lifecycle

    /// - Returns: `false` if the hotkey tap couldn't be installed (missing Accessibility).
    @discardableResult
    func activate() -> Bool {
        hotkey.key = Settings.shared.pushToTalkKey
        hotkey.onPress = { [weak self] in self?.beginDictation(byKey: true) }
        hotkey.onRelease = { [weak self] in self?.endDictation(.keyReleased) }
        MicrophoneMonitor.shared.onChange = { [weak self] in self?.capture.invalidate() }
        capture.onConfigurationChange = { [weak self] in
            Task { @MainActor in self?.configurationChangedMidCapture() }
        }
        warmUp()
        return hotkey.start()
    }

    func deactivate() {
        hotkey.stop()
        cancelDictation(reason: "deactivated")
    }

    /// Re-arms the tap after the user picks a different push-to-talk key.
    @discardableResult
    func reloadHotkey() -> Bool {
        hotkey.stop()
        return activate()
    }

    // MARK: - Button-driven recording

    /// Starts a recording from the Record button rather than the hotkey.
    func startButtonRecording() {
        beginDictation(byKey: false)
    }

    func stopButtonRecording() {
        endDictation(.recordButton)
    }

    // MARK: - Warm-up

    /// Prepares the next utterance's engine and audio format while nobody is waiting.
    ///
    /// Called at launch and whenever a dictation settles. All of this used to run between
    /// key-down and the microphone opening, and speech in that gap was not delayed but lost:
    /// the transcript simply started mid-sentence, and a short hold produced nothing.
    private func warmUp() {
        guard warmEngine == nil else { return }
        let engine = makeEngine()
        warmEngine = Task { @MainActor in
            if self.inputFormat == nil {
                self.inputFormat = await AppleSpeechEngine().preferredInputFormat()
            }
            do {
                try await engine.prepare()
                return engine
            } catch {
                Log.speech.error("engine warm-up failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    /// The warm engine, waiting for it if it's still preparing, or a fresh one if warm-up
    /// failed. A fresh engine prepares inside its own `start()`.
    private func takeEngine() async -> any TranscriptionEngine {
        let warming = warmEngine
        warmEngine = nil
        if let engine = await warming?.value { return engine }
        return makeEngine()
    }

    // MARK: - Dictation

    private func beginDictation(byKey: Bool) {
        // A press while an error is showing starts a new dictation. Ignoring it, as this
        // once did for the error's three seconds, reads as "the key needs pressing twice".
        switch state {
        case .idle, .error: break
        case .starting, .listening, .finishing: return
        }

        // A new utterance. Anything still running for an older one stands down at its next
        // check, because it no longer owns `utterance`.
        let mine = Utterance()
        mine.heldByKey = byKey
        utterance = mine
        watchHold(mine)
        capture.resetBufferCount()

        state = .starting
        transcript = ""
        holdStarted = Date()
        releasedAt = nil
        engineName = Settings.shared.engine.displayName

        // The cleanup mode is fixed for the whole hold, and its model starts loading now,
        // while the person talks. Smart cleanup used to build its language-model session
        // only after release, which put the model's load time into the wait for the text.
        if Settings.shared.cleanupEnabled {
            let formatter = activeFormatter
            formatter.prewarm()
            mine.formatter = formatter
        }

        // Microphone first, engine second. When the grant and the format are already known —
        // every press after the first — capture opens right here, synchronously, and the
        // engine catches up from the pre-roll in `mine.audio`.
        if Permissions.hasMicrophone, let inputFormat {
            do {
                try startCapture(for: mine, format: inputFormat)
            } catch {
                fail(error.localizedDescription)
                return
            }
        }

        mine.startTask = Task { @MainActor in await self.attachEngine(to: mine) }
    }

    private func startCapture(for mine: Utterance, format: AVAudioFormat) throws {
        let continuation = mine.audioContinuation
        let mics = MicrophoneMonitor.shared
        let binding = mics.binding(preferredUID: Settings.shared.preferredInputUID)
        try capture.start(
            on: binding,
            displayDevice: mics.effective(binding: binding),
            outputFormat: format,
            onBuffer: { chunk in continuation.yield(chunk) },
            onLevel: { [weak self] level in
                Task { @MainActor in self?.updateLevel(level) }
            }
        )
        mine.captureStarted = true
        mics.inUse = capture.device
        scheduleHealthCheck(for: mine)

        // The microphone is live, so as far as the person is concerned we're listening —
        // whether or not the engine has attached yet.
        if case .starting = state {
            state = .listening
            if Settings.shared.soundEnabled { NSSound(named: "Tink")?.play() }
        }
    }

    // MARK: - Stuck-hold backstop

    /// How long the key may be physically up while we still think it's held.
    private static let keyUpGrace: Duration = .seconds(1)
    /// The longest hold. Past this the utterance is transcribed and typed as if released,
    /// so a hold that never ends still delivers its text instead of hanging.
    private static let maxHold: Duration = .seconds(300)

    /// The controller's own check that a hold is still real, independent of the event tap.
    ///
    /// Reported from the field: the HUD stays up "listening", the key does nothing, and only
    /// killing the app recovers. Whatever loses the release (a tap disabled or re-armed at
    /// the wrong moment, secure input, a key-up delivered while the state was elsewhere),
    /// this reads the hardware key state directly and ends the hold itself.
    private func watchHold(_ mine: Utterance) {
        mine.holdWatch = Task { @MainActor [weak self] in
            let began = ContinuousClock.now
            var upSince: ContinuousClock.Instant?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.utterance === mine else { return }
                switch self.state {
                case .starting, .listening: break
                case .idle, .finishing, .error: return
                }
                let now = ContinuousClock.now
                if now - began >= Self.maxHold {
                    Log.app.error("hold exceeded \(Int(Self.maxHold.components.seconds), privacy: .public)s; finishing it")
                    self.endDictation(.maxHold)
                    return
                }
                guard mine.heldByKey else { continue }
                if self.hotkey.keyIsDown {
                    upSince = nil
                } else if let up = upSince {
                    if now - up >= Self.keyUpGrace {
                        Log.hotkey.error("key is up but still \(String(describing: self.state), privacy: .public); finishing the hold")
                        self.endDictation(.keyUpBackstop)
                        return
                    }
                } else {
                    upSince = now
                }
            }
        }
    }

    // MARK: - Microphone health

    /// Long enough for a working device to deliver a dozen buffers; short enough that the
    /// retry happens while the person is still talking.
    private static let healthWindow: Duration = .seconds(1)

    private func scheduleHealthCheck(for mine: Utterance) {
        mine.healthTask?.cancel()
        mine.healthTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.healthWindow)
            guard !Task.isCancelled, let self, self.utterance === mine,
                  case .listening = self.state
            else { return }
            self.checkHealth(of: mine)
        }
    }

    /// The device switched format mid-capture (a Bluetooth profile switch). Give it a full
    /// window on the new format before judging it.
    private func configurationChangedMidCapture() {
        guard let mine = utterance, mine.captureStarted else { return }
        MicrophoneMonitor.shared.inUse = capture.device
        scheduleHealthCheck(for: mine)
    }

    /// One retry while the person is still holding the key: on the built-in mic if the dead
    /// device is Bluetooth, otherwise on the same device with a fresh engine. A second
    /// failure is reported at release.
    private func checkHealth(of mine: Utterance) {
        let health = capture.health
        guard health != .healthy, !mine.recovered else { return }
        mine.recovered = true

        let mics = MicrophoneMonitor.shared
        let failing = capture.device
        let binding: InputDevice?
        switch InputRouting.recovery(for: failing, devices: mics.devices) {
        case .switchTo(let replacement):
            // Remembered until the default input changes, so the next hold opens the
            // working mic straight away instead of losing another second.
            mics.bluetoothFallback = replacement
            binding = replacement
            Log.audio.error("\(failing?.name ?? "input", privacy: .public) gave \(String(describing: health), privacy: .public) after 1s; switching to \(replacement.name, privacy: .public)")
        case .reopen:
            binding = mics.binding(preferredUID: Settings.shared.preferredInputUID)
            Log.audio.error("\(failing?.name ?? "input", privacy: .public) gave \(String(describing: health), privacy: .public) after 1s; reopening it")
        }

        do {
            try capture.restart(on: binding, displayDevice: mics.effective(binding: binding))
            mics.inUse = capture.device
        } catch {
            fail("\(capture.deviceName) could not be opened: \(error.localizedDescription)")
        }
    }

    /// Ends a hold whose microphone delivered nothing, saying which device and what to do.
    private func reportDeadInput(_ health: CaptureHealth) {
        let mics = MicrophoneMonitor.shared
        let name = capture.deviceName
        var message = switch health {
        case .noBuffers: "No audio from \(name)."
        case .digitalSilence, .healthy:
            "\(name) sent only silence: muted, input level at zero (System Settings ▸ Sound ▸ Input), or still connecting."
        }
        if case .switchTo(let replacement) = InputRouting.recovery(for: capture.device, devices: mics.devices) {
            mics.bluetoothFallback = replacement
            message += " The next dictation will use \(replacement.name)."
        } else {
            message += " Or pick another mic in Settings ▸ Microphone."
        }
        mics.problem = message
        fail(message)
    }

    /// Brings the engine up behind an already-open microphone and starts draining the
    /// pre-roll into it.
    ///
    /// - Returns: `true` once the engine owns the audio stream. `false` if this utterance
    ///   was cancelled or failed, in which case whoever made it stale has cleaned up.
    private func attachEngine(to mine: Utterance) async -> Bool {
        // First press after launch, or the microphone grant is undecided: open it here.
        if !mine.captureStarted {
            guard await Permissions.requestMicrophone() else {
                if utterance === mine {
                    fail("Microphone access is off. Enable it in System Settings ▸ Privacy & Security ▸ Microphone.")
                }
                return false
            }
            if inputFormat == nil {
                inputFormat = await AppleSpeechEngine().preferredInputFormat()
            }
            guard utterance === mine else { return false }
            guard let inputFormat else {
                fail(TranscriptionError.noAudioFormat.localizedDescription)
                return false
            }
            do {
                try startCapture(for: mine, format: inputFormat)
            } catch {
                fail(error.localizedDescription)
                return false
            }
        }

        // Checked before taking the warm engine, so a flick that was cancelled before this
        // task even ran doesn't spend it — the next press would then start cold.
        guard utterance === mine else { return false }

        let engine = await takeEngine()
        do {
            let chunks = try await engine.start()

            // Release does not make this stale — the audio is safe in the pre-roll and the
            // finish pass is waiting on this task. Only a cancel or a newer press does.
            guard utterance === mine else {
                await engine.finish()
                return false
            }
            mine.engine = engine

            // Audio must reach the engine in capture order. A stream plus a single draining
            // task guarantees that; spawning a Task per buffer would not.
            let audio = mine.audio
            mine.feedTask = Task.detached(priority: .userInitiated) {
                for await chunk in audio {
                    await engine.feed(chunk)
                }
            }

            // Returns the last snapshot as well as showing each one. The finish pass types
            // this task's result, not whatever `transcript` held at release, so the engine's
            // final pass over the last words — which lands after release — is kept.
            mine.consumeTask = Task { @MainActor in
                var latest = ""
                do {
                    for try await chunk in chunks {
                        latest = chunk.text
                        if self.utterance === mine { self.transcript = chunk.text }
                    }
                } catch {
                    if self.utterance === mine { self.fail(error.localizedDescription) }
                }
                return latest
            }
            return true
        } catch {
            if utterance === mine { fail(error.localizedDescription) }
            await engine.finish()
            return false
        }
    }

    /// Why a hold ended; logged once per hold so a log says who ended it.
    private enum EndReason: String {
        case keyReleased = "key released"
        case recordButton = "Record button"
        case keyUpBackstop = "key-up backstop"
        case maxHold = "max hold"
    }

    private func endDictation(_ reason: EndReason) {
        // `.finishing` is "active", so without this a second press during processing would
        // run the whole tail again and paste the same utterance twice. The window is wide:
        // the hang-over, the engine's final pass and smart cleanup's up-to-4s all sit in it.
        guard state.isActive, state != .finishing, let mine = utterance else { return }

        // A flick of the key. There is nothing to transcribe, and finalizing an analyzer
        // that has heard almost nothing is the exact case that wedges — drop it instead.
        // Two buffers is ~85ms at 48kHz: shorter than any word worth transcribing. The mic
        // opens on key-down, so this measures the hold, not how long the engine took to
        // come up — a release before the engine is ready no longer throws the audio away.
        let held = mine.captureStarted ? Date().timeIntervalSince(capture.startedAt) : 0
        Log.app.info("hold ended: \(reason.rawValue, privacy: .public), held \(String(format: "%.2f", held), privacy: .public)s, \(self.capture.bufferCount, privacy: .public) buffers")
        guard capture.bufferCount >= 2 else {
            // Held long enough to have said something, yet the device delivered nothing.
            if held > 0.7 { reportDeadInput(.noBuffers) } else { cancelDictation(reason: "flick, \(capture.bufferCount) buffers") }
            return
        }
        // Buffers arrived but every sample was digital zero: connected, producing no sound.
        // Exact zero, not "quiet": a quiet speaker must never be mistaken for a dead mic.
        if held > 1.0, capture.peakSample < CaptureHealth.silenceFloor {
            reportDeadInput(.digitalSilence)
            return
        }
        MicrophoneMonitor.shared.problem = nil
        mine.healthTask?.cancel()

        state = .finishing
        level = 0
        releasedAt = Date()

        // Backstop only. Everything below should return; if an engine wedges anyway, the
        // HUD must not stay up with the hotkey deaf to further presses.
        let deadline = 15.0
        finishWatchdog?.cancel()
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(deadline))
            guard !Task.isCancelled, let self,
                  self.utterance === mine,
                  case .finishing = self.state
            else { return }
            Log.app.error("dictation finish exceeded \(Int(deadline), privacy: .public)s; dropping back to idle")
            self.cancelDictation(reason: "finish watchdog")
        }
        finishWatchdog = watchdog

        Task { @MainActor in
            defer { watchdog.cancel() }

            // Keep listening a moment past the release: people let go a beat before the
            // last word is out. Then flush the resampler so its final samples arrive too.
            try? await Task.sleep(for: Self.releaseHangover)
            guard utterance === mine else { return }
            capture.stop(flush: true)
            mine.audioContinuation.finish()

            // If the key came up before the engine attached, wait for it. Everything said
            // so far is in the pre-roll and will be drained into it.
            guard await mine.startTask?.value == true, utterance === mine else { return }

            // Drain every captured buffer into the engine before asking it to finalize,
            // then wait for its last snapshot.
            await mine.feedTask?.value
            await mine.engine?.finish()
            let raw = await mine.consumeTask?.value ?? ""

            // The watchdog fired, or the controller was deactivated: this run is abandoned.
            guard utterance === mine else { return }

            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                settle(mine)
                return
            }
            transcript = raw

            let cleaned = if let formatter = mine.formatter {
                await formatter.format(raw)
            } else {
                raw
            }
            guard utterance === mine else { return }

            // The dictionary runs last, and runs regardless of the cleanup setting. Biasing
            // only raises the odds of the right word; this is the pass that guarantees it,
            // so it must not be something the user can accidentally switch off.
            let (output, corrections) = DictionaryStore.shared.corrector.apply(to: cleaned)
            if !corrections.isEmpty {
                Log.speech.info("dictionary · \(corrections.count, privacy: .public) correction(s) applied")
            }

            recordRun(text: output, corrections: corrections)
            TextInjector.insert(output)
            if Settings.shared.soundEnabled { NSSound(named: "Pop")?.play() }

            settle(mine)
        }
    }

    /// Returns to idle after a completed utterance and starts warming the next engine.
    private func settle(_ mine: Utterance) {
        guard utterance === mine else { return }
        utterance = nil
        finishWatchdog = nil
        state = .idle
        transcript = ""
        warmUp()
    }

    private func cancelDictation(reason: String) {
        Log.app.info("hold cancelled: \(reason, privacy: .public)")
        let mine = utterance
        utterance = nil
        finishWatchdog?.cancel()
        finishWatchdog = nil
        capture.stop()
        if let mine { tearDown(mine) }

        state = .idle
        transcript = ""
        level = 0
        warmUp()
    }

    /// Stops everything an abandoned utterance owns. Its engine is finished off the main
    /// actor so a wedged analyzer can't hold up the caller.
    private func tearDown(_ mine: Utterance) {
        mine.holdWatch?.cancel()
        mine.healthTask?.cancel()
        mine.startTask?.cancel()
        mine.audioContinuation.finish()
        mine.feedTask?.cancel()
        mine.consumeTask?.cancel()
        let engine = mine.engine
        mine.engine = nil
        Task { await engine?.finish() }
    }

    // MARK: - Helpers

    /// Files the finished utterance for the dashboard.
    ///
    /// `processSeconds` is measured from key release, not from capture start — that's the
    /// wait the user actually experiences, and it's the only number on which a streaming
    /// engine and a batch engine can be compared honestly.
    private func recordRun(text: String, corrections: [AppliedCorrection] = []) {
        guard let holdStarted, let releasedAt else { return }
        RunLog.record(
            DictationRun(
                date: releasedAt,
                engine: engineName,
                audioSeconds: releasedAt.timeIntervalSince(holdStarted),
                processSeconds: Date().timeIntervalSince(releasedAt),
                text: text,
                corrections: corrections.isEmpty ? nil : corrections
            )
        )
        self.holdStarted = nil
        self.releasedAt = nil
    }

    /// Light smoothing so the waveform glides instead of strobing at buffer rate.
    private func updateLevel(_ new: Float) {
        // Capture runs on through the release hang-over; the meter shouldn't.
        guard case .listening = state else { return }
        level += (new - level) * 0.35
    }

    private func fail(_ message: String) {
        Log.app.error("dictation failed: \(message, privacy: .public)")
        let mine = utterance
        utterance = nil
        finishWatchdog?.cancel()
        finishWatchdog = nil
        capture.stop()
        if let mine { tearDown(mine) }
        state = .error(message)
        level = 0
        warmUp()

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if case .error = state { state = .idle }
        }
    }
}

import MurmurDictionary
import AVFoundation
import Foundation
import Speech

/// Streaming on-device transcription via macOS 26's `SpeechAnalyzer` / `SpeechTranscriber`.
///
/// No model ships with the app — the OS downloads and manages the assets, so the first
/// run for a given locale may block briefly while `AssetInstallationRequest` completes.
actor AppleSpeechEngine: TranscriptionEngine {
    private let locale: Locale

    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var chunkContinuation: AsyncThrowingStream<TranscriptionChunk, Error>.Continuation?
    private var resultsTask: Task<Void, Never>?

    /// Text the engine has committed. Volatile results are appended on top for display
    /// but discarded as soon as a final result covering the same range arrives.
    private var finalizedText = ""
    /// The latest volatile text not yet covered by a final result.
    ///
    /// Kept rather than only displayed: if finalization times out and the analyzer is
    /// cancelled, this is the only record of the last words spoken, and dropping it is
    /// one of the ways the end of a sentence used to go missing.
    private var volatileTail = ""

    /// Set by `prepare()`. Preparation is idempotent, so `start()` can always call it.
    private var isPrepared = false
    /// Set by `start()`. `finish()` on an engine that was prepared but never started must
    /// not try to finalize an analyzer that has no input sequence.
    private var isStarted = false
    private var resolvedLocale: Locale?
    private var audioFormat: AVAudioFormat?
    /// The bias phrases the analyzer was last given, so `start()` can tell whether the
    /// dictionary changed while this engine sat warm.
    private var contextPhrases: [String] = []

    init(locale: Locale = Locale.current) {
        self.locale = locale
    }

    func preferredInputFormat() async -> AVAudioFormat? {
        if let audioFormat { return audioFormat }
        let module = transcriber ?? Self.makeTranscriber(locale: locale)
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
    }

    func prepare() async throws {
        guard !isPrepared else { return }

        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionError.localeUnsupported(locale)
        }

        let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            ?? Locale(identifier: "en-US")
        self.resolvedLocale = resolvedLocale

        let transcriber = Self.makeTranscriber(locale: resolvedLocale)
        self.transcriber = transcriber

        try await Self.ensureModelInstalled(for: transcriber)

        // Bias the recognizer toward the dictionary's words before it hears anything. This
        // is a nudge, not a guarantee — `DictionaryCorrector` is the pass that actually
        // enforces spelling — but it's free and it catches things a post-hoc rewrite can't,
        // like a name the engine would otherwise split into two ordinary words.
        //
        // The list is capped at `DictionaryCorrector.biasLimit`. A long context list makes
        // these models drift: on quiet or ambiguous audio they start emitting the terms they
        // were primed with, which is a far worse failure than the misspelling it prevents.
        // Only the input-sequence initializers take a context up front, and this analyzer is
        // fed by `analyzer.start(inputSequence:)` later — so the context is applied here
        // instead. It must be set before any audio arrives to affect recognition.
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        await applyContext(to: analyzer)

        // Negotiate the format and load the model now, while nobody is waiting on it.
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        audioFormat = format
        try await analyzer.prepareToAnalyze(in: format)

        isPrepared = true
        Log.speech.info("SpeechAnalyzer prepared for \(resolvedLocale.identifier, privacy: .public)")
    }

    func start() async throws -> AsyncThrowingStream<TranscriptionChunk, Error> {
        try await prepare()
        guard let analyzer, let transcriber else { throw TranscriptionError.notRunning }

        // The dictionary may have changed while this engine sat warm.
        await applyContext(to: analyzer)

        let (inputStream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.inputContinuation = inputContinuation

        finalizedText = ""
        volatileTail = ""

        let (chunks, chunkContinuation) = AsyncThrowingStream<TranscriptionChunk, Error>.makeStream()
        self.chunkContinuation = chunkContinuation

        // Drain the transcriber's results into our simpler chunk stream.
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { break }
                    let snapshot = await self.absorb(result)
                    chunkContinuation.yield(TranscriptionChunk(text: snapshot, isFinal: false))
                }
                let final = await self?.bestTranscript ?? ""
                chunkContinuation.yield(TranscriptionChunk(text: final, isFinal: true))
                chunkContinuation.finish()
            } catch {
                Log.speech.error("results stream failed: \(error.localizedDescription, privacy: .public)")
                chunkContinuation.finish(throwing: error)
            }
        }

        try await analyzer.start(inputSequence: inputStream)
        isStarted = true
        Log.speech.info("SpeechAnalyzer started for \(self.resolvedLocale?.identifier ?? "?", privacy: .public)")

        return chunks
    }

    func feed(_ chunk: AudioChunk) async {
        inputContinuation?.yield(AnalyzerInput(buffer: chunk.buffer))
    }

    func finish() async {
        inputContinuation?.finish()
        inputContinuation = nil

        // Warm but never started: there is no input sequence to finalize, and asking the
        // analyzer to finish through one is the kind of call that wedges.
        guard isStarted else {
            if let analyzer {
                Task.detached { await analyzer.cancelAndFinishNow() }
            }
            chunkContinuation?.finish()
            chunkContinuation = nil
            analyzer = nil
            transcriber = nil
            isPrepared = false
            return
        }

        if let analyzer {
            // `finalizeAndFinishThroughEndOfInput` does not return when the analyzer has
            // heard almost nothing: a 40 ms utterance wedges it indefinitely, which hangs
            // the controller's finish pass and leaves the HUD up with the hotkey deaf.
            // Give it a deadline rather than trusting it.
            let settled = await Self.race(within: .seconds(5)) {
                do {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                } catch {
                    Log.speech.error("finalize failed: \(error.localizedDescription, privacy: .public)")
                    await analyzer.cancelAndFinishNow()
                }
            }
            if settled, let resultsTask {
                // Finalizing returns before the transcriber's results stream has necessarily
                // delivered its last result. Closing the chunk stream below without waiting
                // would cut off exactly the words that were spoken last.
                let drained = await Self.race(within: .seconds(1)) { await resultsTask.value }
                if !drained {
                    Log.speech.error("results did not drain within 1s of finalizing")
                    chunkContinuation?.yield(TranscriptionChunk(text: bestTranscript, isFinal: true))
                }
            } else if !settled {
                Log.speech.error("finalize did not return within 5s; cancelling the analyzer")
                // Deliberately not awaited: if finalization is wedged, the cancel can wedge
                // on the same analyzer, and this must not cost the caller a second wait.
                Task.detached { await analyzer.cancelAndFinishNow() }

                // No final result is coming. Hand over the volatile tail rather than let
                // the last words of the utterance vanish with the cancelled analyzer.
                chunkContinuation?.yield(TranscriptionChunk(text: bestTranscript, isFinal: true))
            }
        }

        // The controller waits on this stream to know the transcript is complete. If no
        // final result ever arrived, end it here so that wait cannot outlive the utterance.
        chunkContinuation?.finish()
        chunkContinuation = nil
        analyzer = nil
        transcriber = nil
        resultsTask = nil
        isStarted = false
        isPrepared = false
    }

    // MARK: - Result accumulation

    /// Folds one result into the running transcript and returns the full text to display.
    ///
    /// Final results are committed; a volatile result is shown appended to the committed
    /// text and remembered only as the tail, so the next revision replaces it cleanly.
    private func absorb(_ result: SpeechTranscriber.Result) -> String {
        let text = String(result.text.characters)
        if result.isFinal {
            finalizedText += text
            volatileTail = ""
        } else {
            volatileTail = text
        }
        return bestTranscript
    }

    /// Everything committed, plus whatever volatile text no final result has covered yet.
    private var bestTranscript: String {
        (finalizedText + volatileTail).trimmingCharacters(in: .whitespaces)
    }

    /// Sets the dictionary bias on the analyzer, skipping the call when nothing changed.
    private func applyContext(to analyzer: SpeechAnalyzer) async {
        let phrases = await MainActor.run { DictionaryStore.shared.biasPhrases }
        guard phrases != contextPhrases else { return }
        contextPhrases = phrases
        try? await analyzer.setContext(Self.context(for: phrases))
        if !phrases.isEmpty {
            Log.speech.info("biasing with \(phrases.count, privacy: .public) dictionary phrase(s)")
        }
    }

    // MARK: - Setup helpers

    /// Races `work` against a deadline. Returns `false` if the deadline won.
    ///
    /// Two unstructured tasks rather than a task group on purpose: a group waits for every
    /// child on scope exit, and the whole problem is that the work may never return.
    private static func race(
        within deadline: Duration,
        _ work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let gate = Gate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task {
                await work()
                if gate.fire() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: deadline)
                if gate.fire() { continuation.resume(returning: false) }
            }
        }
    }

    /// The dictionary's words, handed to the analyzer as contextual strings.
    ///
    /// The caller reads the store with `await MainActor.run`, not `MainActor.assumeIsolated`:
    /// the store is main-actor isolated and this runs on the engine's own executor, and
    /// `assumeIsolated` doesn't check that claim, it asserts it — taking the process down.
    /// An empty list yields an empty context, which is what clears a bias that was set
    /// before the dictionary was emptied.
    private static func context(for phrases: [String]) -> AnalysisContext {
        let context = AnalysisContext()
        context.contextualStrings[.general] = phrases
        return context
    }

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            // `.volatileResults` is what makes live text appear while you're still talking.
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )
    }

    private static func ensureModelInstalled(for transcriber: SpeechTranscriber) async throws {
        let installed = await SpeechTranscriber.installedLocales
        let selected = transcriber.selectedLocales
        let alreadyThere = selected.allSatisfy { locale in
            installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
        }
        guard !alreadyThere else { return }

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                Log.speech.info("downloading speech model…")
                try await request.downloadAndInstall()
                Log.speech.info("speech model installed")
            }
        } catch {
            throw TranscriptionError.modelInstallFailed(error.localizedDescription)
        }
    }
}

/// Fires at most once, so racing finalization against a deadline can never resume the same
/// continuation twice.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

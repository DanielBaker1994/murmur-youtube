import AudioToolbox
import AVFoundation
import Foundation
import MurmurAudio

/// Microphone capture with on-the-fly conversion to whatever format the speech engine wants.
///
/// The tap runs on a real-time audio thread. The converter, format and callbacks it uses are
/// also touched by `start()` and `stop()` on the main actor, so both sides take `lock`.
/// Contention is limited to the instant of starting or stopping; the tap otherwise takes an
/// uncontended lock once per ~43 ms buffer.
final class AudioCapture: @unchecked Sendable {
    /// Kept between captures so key-down only has to start it. Rebuilt when it goes stale:
    /// an engine keeps the format of the device it first saw, so a change of device, of
    /// default input, or of format (a Bluetooth headset switching to its 16 kHz call
    /// profile) means a new one.
    private var engine: AVAudioEngine?
    /// What `engine` was built for: an explicit device, or `nil` for the system default.
    private var engineBinding: InputDevice?
    private var engineIsStale = true
    private var configObserver: NSObjectProtocol?
    /// Bumped per engine, so a late configuration-change retry for an old one does nothing.
    private var generation = 0

    private let lock = NSLock()
    private nonisolated(unsafe) var converter: AVAudioConverter?
    private nonisolated(unsafe) var outputFormat: AVAudioFormat?
    private var isRunning = false

    /// Called on the audio thread with each converted buffer.
    private nonisolated(unsafe) var onBuffer: (@Sendable (AudioChunk) -> Void)?
    /// Called on the audio thread with a 0…1 RMS level, for the HUD waveform.
    private nonisolated(unsafe) var onLevel: (@Sendable (Float) -> Void)?

    /// Buffers the tap has delivered since `start()`.
    ///
    /// Read from the main actor only as a "did anything arrive at all" signal, so that a
    /// flick of the key can be dropped before paying for a transcription pass. Only the
    /// audio thread writes it, and an Int survives that read on every platform we build for.
    private nonisolated(unsafe) var deliveredBuffers = 0
    var bufferCount: Int { deliveredBuffers }

    /// Largest absolute sample since `start()`, across restarts.
    private nonisolated(unsafe) var peak: Float = 0
    var peakSample: Float { peak }

    /// The same two measures since the engine last (re)started: what the health check reads.
    private nonisolated(unsafe) var segmentBuffers = 0
    private nonisolated(unsafe) var segmentPeak: Float = 0
    var health: CaptureHealth { CaptureHealth.assess(buffers: segmentBuffers, peak: segmentPeak) }

    private(set) var startedAt = Date()
    /// The device capture actually opened, resolved for display. `nil` if none was found.
    private(set) var device: InputDevice?
    var deviceName: String { device?.name ?? "the microphone" }

    /// Called on the main queue when the device's configuration changes mid-capture, just
    /// before the engine is rebuilt for it. The health check restarts its window from here,
    /// so a headset that is switching profiles is given time to come back.
    var onConfigurationChange: (() -> Void)?

    func resetBufferCount() { deliveredBuffers = 0 }

    /// Drops the current engine at the next start. For device-list and default changes.
    func invalidate() {
        if !isRunning { engineIsStale = true }
    }

    /// - Parameter binding: the device to open, or `nil` to follow the system default.
    func start(
        on binding: InputDevice?,
        displayDevice: InputDevice?,
        outputFormat: AVAudioFormat,
        onBuffer: @escaping @Sendable (AudioChunk) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        guard !isRunning else { return }

        lock.withLock {
            self.onBuffer = onBuffer
            self.onLevel = onLevel
            self.outputFormat = outputFormat
            deliveredBuffers = 0
            peak = 0
        }
        device = displayDevice
        try run(on: binding)
        startedAt = Date()
    }

    /// Reopens capture on a fresh engine without ending it: the same callbacks, the same
    /// stream, so the transcript carries straight on.
    func restart(on binding: InputDevice?, displayDevice: InputDevice?) throws {
        guard isRunning else { return }
        teardownEngine()
        isRunning = false
        engineIsStale = true
        device = displayDevice
        do {
            try run(on: binding)
        } catch {
            // Still "running" from the caller's side, so its `stop()` releases the callbacks.
            isRunning = true
            throw error
        }
    }

    /// Builds the engine if needed, installs the tap at the device's current format, starts.
    private func run(on binding: InputDevice?) throws {
        // Timed, because opening a device is the slow, variable part: milliseconds for a
        // built-in mic, seconds for a Bluetooth headset that has to change profile.
        let began = Date()
        let rebuilt = engine == nil || engineIsStale || engineBinding != binding
        if rebuilt {
            buildEngine(on: binding)
        }
        guard let engine else { throw CaptureError.noEngine }

        let input = engine.inputNode
        let nativeFormat = input.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            // Seen while a device is mid-switch: it reports no format at all.
            engineIsStale = true
            throw CaptureError.noInputFormat(deviceName)
        }

        lock.withLock {
            segmentBuffers = 0
            segmentPeak = 0
            converter = outputFormat.flatMap { nativeFormat == $0 ? nil : AVAudioConverter(from: nativeFormat, to: $0) }
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: nativeFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            // `isRunning` is still false, so `stop()` would not clean this up.
            input.removeTap(onBus: 0)
            engineIsStale = true
            throw error
        }
        isRunning = true
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        Log.audio.info("capture started on \(self.deviceName, privacy: .public)\(binding == nil ? " (system default)" : "", privacy: .public) — native \(nativeFormat.sampleRate)Hz \(nativeFormat.channelCount)ch, opened in \(ms)ms\(rebuilt ? " (new engine)" : "", privacy: .public)")
    }

    private func buildEngine(on binding: InputDevice?) {
        teardownEngine()
        let engine = AVAudioEngine()
        generation &+= 1
        let built = generation

        if let binding, let unit = engine.inputNode.audioUnit {
            var id = AudioDeviceID(binding.id)
            let status = AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                Log.audio.error("could not select input \(binding.name, privacy: .public): \(status)")
            }
        }

        // A Bluetooth headset switching profile, a sample-rate change, the default input
        // changing under a default-following engine: AVAudioEngine stops itself and posts
        // this. Ignored, the tap simply stops delivering, which is the AirPods symptom.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.configurationChanged(generation: built, attempt: 1)
        }

        self.engine = engine
        engineBinding = binding
        engineIsStale = false
    }

    private func teardownEngine() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine = nil
    }

    /// Main queue. Rebuilds a running capture on the device's new format.
    private func configurationChanged(generation built: Int, attempt: Int) {
        guard built == generation else { return }
        engineIsStale = true
        guard isRunning else { return }

        Log.audio.info("audio configuration changed mid-capture on \(self.deviceName, privacy: .public); restarting (attempt \(attempt))")
        lock.withLock {
            segmentBuffers = 0
            segmentPeak = 0
        }
        let binding = engineBinding
        if binding == nil {
            // Following the default, which may be what just changed.
            let defaultID = AudioDevices.defaultInputID()
            device = AudioDevices.inputs().first { $0.id == defaultID } ?? device
        }
        onConfigurationChange?()
        teardownEngine()
        isRunning = false
        do {
            try run(on: binding)
        } catch {
            // A device mid-switch can refuse to start for a moment. Keep the capture
            // "running" from the caller's side and try again shortly.
            isRunning = true
            Log.audio.error("restart after configuration change failed: \(error.localizedDescription, privacy: .public)")
            guard attempt < 5 else { return }
            let next = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.configurationChanged(generation: next, attempt: attempt + 1)
            }
        }
    }

    /// Stops capture.
    ///
    /// - Parameter flush: drain the sample-rate converter and deliver what it was holding
    ///   through `onBuffer` before returning. A resampler keeps a few milliseconds of audio
    ///   in its filter history; without the flush, those are the last sounds of the
    ///   utterance and they never reach the engine. Pass `false` when the audio is being
    ///   discarded anyway.
    func stop(flush: Bool = false) {
        guard isRunning else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        isRunning = false

        let (converter, outputFormat, onBuffer) = lock.withLock {
            defer {
                self.converter = nil
                self.outputFormat = nil
                self.onBuffer = nil
                self.onLevel = nil
            }
            return (self.converter, self.outputFormat, self.onBuffer)
        }

        if flush, let converter, let outputFormat, let onBuffer,
           let tail = Self.drain(converter, into: outputFormat) {
            onBuffer(AudioChunk(buffer: tail))
        }
        Log.audio.info("capture stopped")
    }

    /// Signals end of stream to `converter` and returns whatever it still held, if any.
    private static func drain(_ converter: AVAudioConverter, into format: AVAudioFormat) -> AVAudioPCMBuffer? {
        // Generous: a resampler's history is tens of frames, not thousands.
        guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return nil }
        var error: NSError?
        let status = converter.convert(to: tail, error: &error) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        if let error {
            Log.audio.error("converter flush failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard status != .error, tail.frameLength > 0 else { return nil }
        return tail
    }

    // MARK: - Audio thread

    private func handle(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }

        deliveredBuffers &+= 1
        segmentBuffers &+= 1
        let (level, bufferPeak) = Self.levels(of: buffer)
        peak = max(peak, bufferPeak)
        segmentPeak = max(segmentPeak, bufferPeak)
        onLevel?(level)

        guard let outputFormat else { return }

        // AVAudioEngine reuses the tap's buffer as soon as this returns, so the engine
        // must never see it directly — copy when no conversion would otherwise allocate.
        guard let converter else {
            if let copy = Self.copy(buffer) {
                onBuffer?(AudioChunk(buffer: copy))
            }
            return
        }

        // Output frame count scales with the sample-rate ratio; round up so we never clip.
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

        // The input block runs synchronously inside `convert`, on this thread.
        nonisolated(unsafe) let input = buffer
        let consumed = Latch()
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            guard !consumed.take() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return input
        }

        if let error {
            Log.audio.error("conversion failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard status != .error, converted.frameLength > 0 else { return }
        onBuffer?(AudioChunk(buffer: converted))
    }

    /// Deep-copies a tap buffer into storage we own.
    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength)
        else { return nil }

        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)

        if let source = buffer.floatChannelData, let destination = copy.floatChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        } else if let source = buffer.int16ChannelData, let destination = copy.int16ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        } else if let source = buffer.int32ChannelData, let destination = copy.int32ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        } else {
            return nil
        }

        return copy
    }

    /// One-shot flag. Only touched from the audio thread inside a synchronous call.
    private final class Latch: @unchecked Sendable {
        private var fired = false
        /// - Returns: the value *before* this call, then latches to `true`.
        func take() -> Bool {
            defer { fired = true }
            return fired
        }
    }

    /// - Returns: the RMS mapped to 0…1 for the meter, and the largest absolute sample.
    private static func levels(of buffer: AVAudioPCMBuffer) -> (level: Float, peak: Float) {
        guard let channel = buffer.floatChannelData?[0] else { return (0, 0) }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return (0, 0) }

        var sum: Float = 0
        var peak: Float = 0
        for i in 0..<count {
            let sample = channel[i]
            sum += sample * sample
            peak = max(peak, abs(sample))
        }
        let rms = (sum / Float(count)).squareRoot()

        // Map roughly -50…0 dBFS onto 0…1 so quiet speech still moves the meter.
        let db = 20 * log10(max(rms, 1e-7))
        return (max(0, min(1, (db + 50) / 50)), peak)
    }
}

enum CaptureError: LocalizedError {
    case noEngine
    case noInputFormat(String)

    var errorDescription: String? {
        switch self {
        case .noEngine: "Could not set up audio capture."
        case .noInputFormat(let name): "\(name) is not offering any audio right now. It may still be connecting."
        }
    }
}

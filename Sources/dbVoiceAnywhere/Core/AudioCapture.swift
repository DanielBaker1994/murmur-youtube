import AudioToolbox
import AVFoundation
import Foundation

/// Microphone capture with on-the-fly conversion to whatever format the speech engine wants.
///
/// The tap runs on a real-time audio thread. The converter, format and callbacks it uses are
/// also touched by `start()` and `stop()` on the main actor, so both sides take `lock`.
/// Contention is limited to the instant of starting or stopping; the tap otherwise takes an
/// uncontended lock once per ~43 ms buffer.
final class AudioCapture: @unchecked Sendable {
    /// Rebuilt on every `start()`: an engine keeps the format of the device it first saw,
    /// and a Bluetooth headset switching to its 16 kHz call profile makes that stale.
    private var engine = AVAudioEngine()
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

    /// Loudest mapped level (0…1, -50 dBFS floor) seen since `start()`. Zero means the
    /// device delivered nothing but digital silence, which is how a Bluetooth headset that
    /// has not finished switching profiles looks.
    private nonisolated(unsafe) var peak: Float = 0
    var peakLevel: Float { peak }

    private(set) var startedAt = Date()
    private(set) var deviceName = "default"

    func resetBufferCount() { deliveredBuffers = 0 }

    func start(
        outputFormat: AVAudioFormat,
        onBuffer: @escaping @Sendable (AudioChunk) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        guard !isRunning else { return }

        engine = AVAudioEngine()
        let input = engine.inputNode
        let device = AudioDevices.resolve(preferredUID: Settings.preferredInputUID)
        if let device, var id = Optional(device.id), let unit = input.audioUnit {
            let status = AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { Log.audio.error("could not select input \(device.name): \(status)") }
        }
        let nativeFormat = input.outputFormat(forBus: 0)

        lock.withLock {
            self.onBuffer = onBuffer
            self.onLevel = onLevel
            self.outputFormat = outputFormat
            deliveredBuffers = 0
            peak = 0
            converter = nativeFormat == outputFormat
                ? nil
                : AVAudioConverter(from: nativeFormat, to: outputFormat)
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
            throw error
        }
        isRunning = true
        startedAt = Date()
        deviceName = device?.name ?? "default"
        Log.audio.info("capture started on \(device?.name ?? "default") — native \(nativeFormat.sampleRate)Hz → engine \(outputFormat.sampleRate)Hz")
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
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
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
            Log.audio.error("converter flush failed: \(error.localizedDescription)")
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
        let level = Self.rms(of: buffer)
        peak = max(peak, level)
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
            Log.audio.error("conversion failed: \(error.localizedDescription)")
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

    private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }

        var sum: Float = 0
        for i in 0..<count {
            let sample = channel[i]
            sum += sample * sample
        }
        let rms = (sum / Float(count)).squareRoot()

        // Map roughly -50…0 dBFS onto 0…1 so quiet speech still moves the meter.
        let db = 20 * log10(max(rms, 1e-7))
        return max(0, min(1, (db + 50) / 50))
    }
}

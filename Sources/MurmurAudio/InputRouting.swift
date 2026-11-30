/// Which microphone to open, and whether the one that is open is working.
///
/// Pure decisions, kept apart from CoreAudio and AVAudioEngine so they can be tested: the
/// cases that matter (AirPods mid-profile-switch, a muted input, a forced device that was
/// unplugged) are exactly the ones that cannot be produced on demand on a test machine.

/// A microphone CoreAudio can see right now.
public struct InputDevice: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let uid: String
    public let name: String
    public let isBluetooth: Bool
    public let isBuiltIn: Bool

    public init(id: UInt32, uid: String, name: String, isBluetooth: Bool, isBuiltIn: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.isBluetooth = isBluetooth
        self.isBuiltIn = isBuiltIn
    }
}

/// What the audio delivered since capture (re)started.
public enum CaptureHealth: Equatable, Sendable {
    /// Buffers arrived and carried some signal.
    case healthy
    /// The device produced no buffers at all.
    case noBuffers
    /// Buffers arrived, every sample exactly zero.
    case digitalSilence

    /// Below this, a sample is digital zero rather than a quiet room.
    ///
    /// About -120 dBFS. Any real microphone's self-noise sits tens of dB above it even in a
    /// silent room, so this only catches a device that is connected but not producing
    /// sound: a Bluetooth headset that has not finished switching to its call profile, or a
    /// muted input. An earlier check used the meter's -50 dBFS floor instead, which a quiet
    /// speaker on a good mic can stay under, and it threw real dictations away.
    public static let silenceFloor: Float = 1e-6

    /// - Parameters:
    ///   - buffers: tap buffers delivered.
    ///   - peak: largest absolute sample value seen, 0…1.
    public static func assess(buffers: Int, peak: Float) -> CaptureHealth {
        if buffers == 0 { return .noBuffers }
        return peak < silenceFloor ? .digitalSilence : .healthy
    }
}

public enum InputRouting {
    /// The device capture should bind to explicitly, or `nil` to follow the system default.
    ///
    /// Following the default (rather than binding to whatever the default is right now) is
    /// what lets AVAudioEngine track a change of default the way System Settings does.
    ///
    /// - Parameters:
    ///   - preferredUID: the user's forced device; empty means the system default.
    ///   - bluetoothFallback: the built-in mic standing in for a Bluetooth default that was
    ///     found to deliver nothing, if that has happened since the default last changed.
    public static func binding(
        preferredUID: String,
        devices: [InputDevice],
        defaultID: UInt32?,
        bluetoothFallback: InputDevice?
    ) -> InputDevice? {
        if !preferredUID.isEmpty, let forced = devices.first(where: { $0.uid == preferredUID }) {
            return forced
        }
        if let bluetoothFallback,
           devices.contains(bluetoothFallback),
           let current = devices.first(where: { $0.id == defaultID }),
           current.isBluetooth {
            return bluetoothFallback
        }
        return nil
    }

    /// The device a binding actually opens.
    public static func effective(
        binding: InputDevice?, devices: [InputDevice], defaultID: UInt32?
    ) -> InputDevice? {
        binding ?? devices.first { $0.id == defaultID }
    }

    public enum Recovery: Equatable, Sendable {
        /// Reopen the same device on a fresh engine.
        case reopen
        /// Bluetooth delivered nothing: take input from this device and leave the headset
        /// as output only, which also spares it the drop to call-quality audio.
        case switchTo(InputDevice)
    }

    /// What to do once when the open device turns out to deliver nothing.
    public static func recovery(for failing: InputDevice?, devices: [InputDevice]) -> Recovery {
        if let failing, failing.isBluetooth,
           let builtIn = devices.first(where: { $0.isBuiltIn && $0 != failing }) {
            return .switchTo(builtIn)
        }
        return .reopen
    }
}

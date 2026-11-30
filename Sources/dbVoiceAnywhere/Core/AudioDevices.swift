import CoreAudio
import Foundation
import MurmurAudio
import Observation

/// CoreAudio input enumeration.
enum AudioDevices {
    static func inputs() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }

        return ids.compactMap { id in
            guard hasInput(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  // AVAudioEngine's own hidden aggregate, created while an engine runs. Not a
                  // microphone anyone can pick, and listing it made the device list churn.
                  !uid.hasPrefix("CADefaultDeviceAggregate")
            else { return nil }
            let transport = uint32(id, kAudioDevicePropertyTransportType)
            return InputDevice(
                id: id, uid: uid,
                name: string(id, kAudioObjectPropertyName) ?? uid,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    /// The system's current default input device.
    static func defaultInputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint32(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }
}

/// The live microphone picture, the way System Settings ▸ Sound ▸ Input shows it: the device
/// list and the default input, updated as soon as CoreAudio reports a change. Also carries
/// what the last capture used and what went wrong, so Settings can say so in words.
@MainActor
@Observable
final class MicrophoneMonitor {
    static let shared = MicrophoneMonitor()

    private(set) var devices: [InputDevice] = []
    private(set) var defaultID: AudioDeviceID?

    /// The device the most recent capture opened.
    var inUse: InputDevice?
    /// Why the most recent dictation got no audio, in words; cleared by one that worked.
    var problem: String?
    /// The built-in mic standing in for a Bluetooth default that delivered nothing. Cleared
    /// when the default input or the device list changes, so the headset gets another try.
    var bluetoothFallback: InputDevice?

    /// Called after any device change. The capture uses it to drop an engine built for a
    /// device or format that no longer applies.
    var onChange: (() -> Void)?

    var defaultDevice: InputDevice? { devices.first { $0.id == defaultID } }

    /// The device to bind to, or `nil` to follow the system default.
    func binding(preferredUID: String) -> InputDevice? {
        InputRouting.binding(
            preferredUID: preferredUID, devices: devices, defaultID: defaultID,
            bluetoothFallback: bluetoothFallback)
    }

    func effective(binding: InputDevice?) -> InputDevice? {
        InputRouting.effective(binding: binding, devices: devices, defaultID: defaultID)
    }

    private init() {
        refresh()
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main
            ) { [weak self] _, _ in
                Task { @MainActor in self?.devicesChanged() }
            }
            if status != noErr { Log.audio.error("could not watch audio devices: \(status)") }
        }
    }

    private func devicesChanged() {
        let oldDefault = defaultID
        let oldUIDs = devices.map(\.uid)
        refresh()
        guard defaultID != oldDefault || devices.map(\.uid) != oldUIDs else { return }
        Log.audio.info("input devices changed; default is now \(self.defaultDevice?.name ?? "none", privacy: .public), \(self.devices.count) input(s)")
        // Only a new default input earns the headset another try. Starting an engine can
        // itself ripple the device list, and that must not undo the fallback it just made.
        if defaultID != oldDefault || bluetoothFallback.map({ !devices.contains($0) }) == true {
            bluetoothFallback = nil
        }
        onChange?()
    }

    private func refresh() {
        devices = AudioDevices.inputs()
        defaultID = AudioDevices.defaultInputID()
    }
}

extension MicrophoneMonitor {
    /// Which microphone the next dictation will open, and why, in one line.
    func summary(preferredUID: String) -> String {
        let binding = binding(preferredUID: preferredUID)
        guard let device = effective(binding: binding) else { return "No microphone found" }
        if !preferredUID.isEmpty {
            return binding?.uid == preferredUID
                ? "\(device.name), chosen in Settings"
                : "\(device.name), the system default (the chosen mic is not connected)"
        }
        if binding != nil {
            return "\(device.name), standing in for \(defaultDevice?.name ?? "the default"), which sent no audio"
        }
        return "\(device.name), the system default"
    }
}

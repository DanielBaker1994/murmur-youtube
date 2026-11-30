import Testing

@testable import MurmurAudio

struct InputRoutingTests {
    let builtIn = InputDevice(id: 1, uid: "BuiltIn", name: "MacBook Air Microphone", isBluetooth: false, isBuiltIn: true)
    let airPods = InputDevice(id: 2, uid: "AirPods", name: "AirPods Pro", isBluetooth: true, isBuiltIn: false)
    let usb = InputDevice(id: 3, uid: "USB", name: "USB Mic", isBluetooth: false, isBuiltIn: false)
    var all: [InputDevice] { [builtIn, airPods, usb] }

    // MARK: Health

    @Test func noBuffersIsDead() {
        #expect(CaptureHealth.assess(buffers: 0, peak: 0) == .noBuffers)
    }

    @Test func exactZerosAreSilence() {
        #expect(CaptureHealth.assess(buffers: 30, peak: 0) == .digitalSilence)
    }

    /// A built-in mic in a quiet room sits around -70 to -90 dBFS. The old -50 dBFS
    /// check called that "silent" and threw the dictation away.
    @Test func quietRoomIsHealthy() {
        let minus90dBFS: Float = 3.2e-5
        #expect(CaptureHealth.assess(buffers: 30, peak: minus90dBFS) == .healthy)
    }

    // MARK: Binding

    @Test func followsSystemDefaultWhenNothingForced() {
        let binding = InputRouting.binding(preferredUID: "", devices: all, defaultID: airPods.id, bluetoothFallback: nil)
        #expect(binding == nil)
        #expect(InputRouting.effective(binding: binding, devices: all, defaultID: airPods.id) == airPods)
    }

    @Test func forcedDeviceWins() {
        let binding = InputRouting.binding(preferredUID: "USB", devices: all, defaultID: airPods.id, bluetoothFallback: builtIn)
        #expect(binding == usb)
    }

    @Test func unpluggedForcedDeviceFallsBackToDefault() {
        let binding = InputRouting.binding(preferredUID: "Gone", devices: all, defaultID: builtIn.id, bluetoothFallback: nil)
        #expect(binding == nil)
    }

    @Test func bluetoothFallbackAppliesWhileDefaultIsBluetooth() {
        let binding = InputRouting.binding(preferredUID: "", devices: all, defaultID: airPods.id, bluetoothFallback: builtIn)
        #expect(binding == builtIn)
    }

    @Test func bluetoothFallbackIgnoredOnceDefaultIsNotBluetooth() {
        let binding = InputRouting.binding(preferredUID: "", devices: all, defaultID: usb.id, bluetoothFallback: builtIn)
        #expect(binding == nil)
    }

    // MARK: Recovery

    @Test func silentBluetoothSwitchesToBuiltIn() {
        #expect(InputRouting.recovery(for: airPods, devices: all) == .switchTo(builtIn))
    }

    @Test func silentWiredDeviceIsReopened() {
        #expect(InputRouting.recovery(for: usb, devices: all) == .reopen)
    }

    @Test func bluetoothWithNoBuiltInIsReopened() {
        #expect(InputRouting.recovery(for: airPods, devices: [airPods, usb]) == .reopen)
    }
}

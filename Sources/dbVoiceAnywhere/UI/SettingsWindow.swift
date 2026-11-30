import SwiftUI

/// Settings — hotkey and model, per the brief. Opens on ⌘, via the standard `Settings` scene,
/// so the system wires up the menu item and the shortcut.
struct SettingsWindow: View {
    @Bindable var controller: DictationController
    @State private var settings = Settings.shared
    @State private var devices: [InputDevice] = AudioDevices.inputs()
    @State private var active: InputDevice? = AudioDevices.resolve(preferredUID: Settings.preferredInputUID)

    var body: some View {
        ZStack {
            DS.Color.chassis.ignoresSafeArea()

            VStack(alignment: .leading, spacing: DS.Space.base) {
                panel(label: "Push to talk") {
                    HStack(spacing: DS.Space.snug) {
                        ForEach(PushToTalkKey.allCases, id: \.self) { key in
                            TransportKey(
                                title: key.displayName,
                                isEngaged: settings.pushToTalkKey == key,
                                engagedColor: DS.Color.ink
                            ) {
                                settings.pushToTalkKey = key
                                controller.reloadHotkey()
                            }
                            .background {
                                if settings.pushToTalkKey == key {
                                    RoundedRectangle(cornerRadius: DS.Radius.control)
                                        .fill(DS.Color.selection)
                                }
                            }
                        }
                    }
                    note("Hold this key anywhere to dictate. The window's Record button works "
                        + "regardless of what's focused.")
                }

                panel(label: "Microphone") {
                    microphoneRow(title: "System default", uid: "")
                    ForEach(devices) { device in
                        microphoneRow(
                            title: device.name + (device.isBluetooth ? " (Bluetooth)" : ""),
                            uid: device.uid)
                    }
                    HStack(spacing: DS.Space.snug) {
                        TransportKey(title: "Refresh", isEngaged: false, engagedColor: DS.Color.ink) {
                            refreshDevices()
                        }
                    }
                    note("Using: \(active?.name ?? "no input found"). A forced device that is "
                        + "unplugged falls back to the system default. If AirPods stay silent, "
                        + "force the Mac's built-in mic here.")
                }

                panel(label: "Model") {
                    HStack(spacing: DS.Space.snug) {
                        ForEach(SpeechEngineChoice.allCases, id: \.self) { choice in
                            TransportKey(
                                title: "Apple",
                                isEngaged: settings.engine == choice,
                                engagedColor: DS.Color.ink
                            ) {
                                settings.engine = choice
                            }
                            .background {
                                if settings.engine == choice {
                                    RoundedRectangle(cornerRadius: DS.Radius.control)
                                        .fill(DS.Color.selection)
                                }
                            }
                        }
                    }
                    note("Apple's on-device transcriber. Streams text while you speak; no download.")
                }

                panel(label: "Cleanup") {
                    Toggle(isOn: $settings.cleanupEnabled) {
                        Silkscreen(text: "Clean up transcripts")
                    }
                    .toggleStyle(.switch)
                    note("Strips fillers, fixes spacing and punctuation. The dictionary's "
                        + "corrections run either way.")
                }
            }
            // The same outer margin as the main window, and no fixed height: the window
            // is exactly as tall as its panels, so there is no empty band under the last.
            .padding(DS.Space.roomy)
        }
        .dailyPhoto()
        .hiddenTitleBar()
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func microphoneRow(title: String, uid: String) -> some View {
        TransportKey(
            title: title,
            isEngaged: settings.preferredInputUID == uid,
            engagedColor: DS.Color.ink
        ) {
            settings.preferredInputUID = uid
            refreshDevices()
        }
        .background {
            if settings.preferredInputUID == uid {
                RoundedRectangle(cornerRadius: DS.Radius.control).fill(DS.Color.selection)
            }
        }
    }

    private func refreshDevices() {
        devices = AudioDevices.inputs()
        active = AudioDevices.resolve(preferredUID: settings.preferredInputUID)
    }

    private func panel<Content: View>(
        label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.base) {
            Silkscreen(text: label, large: true)
            content()
        }
        .padding(DS.Space.roomy)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BrushedPanel())
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.label)
            .foregroundStyle(DS.Color.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

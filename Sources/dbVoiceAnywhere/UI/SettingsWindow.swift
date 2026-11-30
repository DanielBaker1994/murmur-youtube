import MurmurAudio
import SwiftUI

/// Settings — hotkey and model, per the brief. Opens on ⌘, via the standard `Settings` scene,
/// so the system wires up the menu item and the shortcut.
struct SettingsWindow: View {
    @Bindable var controller: DictationController
    @State private var settings = Settings.shared
    @State private var mics = MicrophoneMonitor.shared

    var body: some View {
        ZStack {
            DS.Color.chassis.ignoresSafeArea()

            VStack(alignment: .leading, spacing: DS.Space.base) {
                panel(label: "Push to talk") {
                    HStack(spacing: DS.Space.snug) {
                        ForEach(PushToTalkKey.allCases, id: \.self) { key in
                            TransportKey(
                                title: key.displayName,
                                isLatched: settings.pushToTalkKey == key
                            ) {
                                settings.pushToTalkKey = key
                                controller.reloadHotkey()
                            }
                        }
                    }
                    note("Hold this key anywhere to dictate. The window's Record button works "
                        + "regardless of what's focused.")
                }

                panel(label: "Microphone") {
                    microphoneRow(
                        title: "System default" + (mics.defaultDevice.map { " · \($0.name)" } ?? ""),
                        uid: "")
                    ForEach(mics.devices) { device in
                        microphoneRow(
                            title: device.name + (device.isBluetooth ? " · Bluetooth" : ""),
                            uid: device.uid)
                    }
                    MicrophoneStatus(mics: mics, preferredUID: settings.preferredInputUID)
                    note("The list follows System Settings ▸ Sound ▸ Input as devices come and "
                        + "go. A Bluetooth mic that sends no audio is swapped for the built-in "
                        + "one automatically. A change applies from the next hold.")
                }

                panel(label: "Model") {
                    HStack(spacing: DS.Space.snug) {
                        ForEach(SpeechEngineChoice.allCases, id: \.self) { choice in
                            TransportKey(
                                title: "Apple",
                                isLatched: settings.engine == choice
                            ) {
                                settings.engine = choice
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
            isLatched: settings.preferredInputUID == uid
        ) {
            settings.preferredInputUID = uid
            // A new choice deserves a fresh start, not the last device's complaint.
            mics.problem = nil
            mics.bluetoothFallback = nil
        }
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

/// Which mic the next dictation uses and why, plus the last problem in words, if any.
/// Shared by Settings and the menu bar so the two always say the same thing.
struct MicrophoneStatus: View {
    let mics: MicrophoneMonitor
    let preferredUID: String

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.tight) {
            Text("Next dictation: \(mics.summary(preferredUID: preferredUID))")
                .font(DS.Font.label)
                .foregroundStyle(DS.Color.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = mics.problem {
                Label {
                    Text(problem)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(DS.Font.label)
                .foregroundStyle(DS.Color.ink)
            }
        }
    }
}

import AppKit
import SwiftUI

@main
struct dbVoiceAnywhereApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The main window. A `Window` rather than a `WindowGroup`: this app has one front
        // panel, and letting ⌘N spawn a second copy of a tape deck makes no sense.
        Window("dbVoiceAnywhere", id: "main") {
            MainWindow(controller: delegate.controller)
        }
        .defaultSize(width: 860, height: 620)
        // No title bar, Ghostty-style; `hiddenTitleBar()` on the view does the rest.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        // Launch straight to the menu bar. SwiftUI opens the first `Window` scene by
        // default; without this the front panel appears every time the app starts or
        // `make install` relaunches it.
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Reveal Dictionary File") {
                    NSWorkspace.shared.activateFileViewerSelecting([DictionaryStore.fileURL])
                }
            }
        }

        // Fully qualified: this app has its own `Settings` type, which otherwise shadows
        // SwiftUI's settings scene.
        SwiftUI.Settings {
            SettingsWindow(controller: delegate.controller)
        }
        .windowStyle(.hiddenTitleBar)

        // Secondary now: status and the hotkey while you're working in another app.
        MenuBarExtra {
            MenuContent(controller: delegate.controller)
        } label: {
            Image(systemName: delegate.controller.state.isActive ? "waveform.circle.fill" : "waveform")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = DictationController()
    private var hud: HUDPanel?
    private var stateObservation: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only. No Dock icon, no front panel on launch — the HUD is a
        // non-activating panel, so dictating into another app never steals its focus.
        // The Info.plist sets `LSUIElement` for the same reason, which also stops the Dock
        // from flashing an icon before this line runs; this keeps a bare `swift run` (no
        // bundle, so no plist) behaving the same way.
        NSApp.setActivationPolicy(.accessory)
        LogExport.start()
        HangWatchdog.shared.start()

        hud = HUDPanel(controller: controller)

        if !controller.activate() {
            Permissions.promptForAccessibility()
            // The tap can only be created once the user grants Accessibility, and there's
            // no notification for that — poll until it takes.
            retryActivation()
        }

        // Write the dashboard up front so the menu item always opens something, even
        // before the first dictation.
        RunLog.regenerate()

        observeState()
        Log.app.info("dbVoiceAnywhere ready — hold \(Settings.shared.pushToTalkKey.displayName, privacy: .public) to dictate")
    }

    /// `dbvoiceanywhere://clear` and `dbvoiceanywhere://show`, used by the legacy HTML dashboard and
    /// as a scriptable way to raise the window.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "dbvoiceanywhere" {
            switch url.host {
            case "clear":
                RunLog.clear()
                RunStore.shared.reload()
            case "show":
                Self.showMainWindow()
            default:
                break
            }
        }
    }

    /// Raises the main window without needing SwiftUI's `openWindow` environment value —
    /// usable from the app delegate and from a URL handler.
    static func showMainWindow() {
        RunStore.shared.reload()
        if let existing = NSApp.windows.first(where: { $0.title == "dbVoiceAnywhere" }) {
            existing.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.deactivate()
    }

    /// Shows and hides the HUD in step with the controller's state.
    private func observeState() {
        withObservationTracking {
            _ = controller.state
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.controller.state.isActive {
                    self.hud?.present()
                } else {
                    self.hud?.dismiss()
                }
                self.observeState()
            }
        }
    }

    private func retryActivation() {
        Task { @MainActor in
            while !Permissions.hasAccessibility {
                try? await Task.sleep(for: .seconds(1))
            }
            controller.activate()
            Log.app.info("Accessibility granted — hotkey armed")
        }
    }
}

/// The menu bar panel.
///
/// A window-style `MenuBarExtra` rather than a native menu, so it can carry the daily photo
/// and the same panels as the rest of the unit — an `NSMenu` can't draw an image behind its
/// items. Every item the menu had is here, and the shortcuts still work while it's open.
private struct MenuContent: View {
    @Bindable var controller: DictationController
    @State private var settings = Settings.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.snug) {
            VStack(alignment: .leading, spacing: DS.Space.hair) {
                // The only way into the windows now that the app has no Dock icon and
                // starts with none open.
                MenuRow(title: "Open dbVoiceAnywhere", shortcut: "O") {
                    dismiss()
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut("o")

                MenuRow(title: "Settings…", shortcut: ",") {
                    dismiss()
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",")
            }

            VStack(alignment: .leading, spacing: DS.Space.snug) {
                Silkscreen(text: "Hold \(settings.pushToTalkKey.displayName) to dictate")

                // The same keys as the Settings window, reading the same stored value, so
                // the two can never show different choices.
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

                switchRow("Clean up text", isOn: $settings.cleanupEnabled)

                if settings.cleanupEnabled {
                    switchRow("Smart cleanup (on-device AI)", isOn: $settings.smartCleanup)
                        .disabled(!FoundationModelFormatter.isAvailable)
                    if let reason = FoundationModelFormatter.unavailableReason {
                        Text(reason)
                            .font(DS.Font.caption)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                switchRow("Sound", isOn: $settings.soundEnabled)
            }
            .padding(DS.Space.base)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BrushedPanel())

            VStack(alignment: .leading, spacing: DS.Space.snug) {
                Silkscreen(text: "Microphone")
                MicrophoneStatus(mics: MicrophoneMonitor.shared, preferredUID: settings.preferredInputUID)
            }
            .padding(DS.Space.base)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BrushedPanel())

            VStack(alignment: .leading, spacing: DS.Space.hair) {
                if !Permissions.hasAccessibility {
                    MenuRow(title: "Grant Accessibility…") { Permissions.openAccessibilitySettings() }
                }
                if !Permissions.hasMicrophone {
                    MenuRow(title: "Grant Microphone…") { Permissions.openMicrophoneSettings() }
                }
                // Writes this run's log to a file and opens it in Console, so "what went wrong"
                // is one click away instead of a `log show` predicate.
                MenuRow(title: "Show Log…", shortcut: "L") {
                    dismiss()
                    LogExport.show()
                }
                .keyboardShortcut("l")
                Text(LogExport.displayPath)
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, DS.Space.snug)
                MenuRow(title: "Quit dbVoiceAnywhere", shortcut: "Q") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(DS.Space.snug)
        .frame(width: DS.Menu.width)
        .background(DS.Color.chassis)
        .dailyPhoto()
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(DS.Font.label).foregroundStyle(DS.Color.ink)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
    }
}

/// One clickable line in the menu bar panel, with the hover highlight a menu item has.
private struct MenuRow: View {
    let title: String
    var shortcut: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(DS.Font.body)
                Spacer()
                if let shortcut {
                    Text("⌘\(shortcut)").font(DS.Font.label).foregroundStyle(DS.Color.inkSecondary)
                }
            }
            .foregroundStyle(DS.Color.inkOnDeck)
            .padding(.horizontal, DS.Space.snug)
            .padding(.vertical, DS.Space.tight)
            .contentShape(.rect)
            .background {
                if isHovered {
                    // `well`, not `selection`: rows sit on the chassis, which is dark in both
                    // appearances, and `selection` is pale on the silver face.
                    RoundedRectangle(cornerRadius: DS.Radius.control).fill(DS.Color.well)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

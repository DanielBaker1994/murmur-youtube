import AppKit
import Foundation
import OSLog

/// Writes what this run of the app has logged to a plain file and opens it in Console.
///
/// The unified log is where everything goes, but finding it means knowing the subsystem
/// and the `/usr/bin/log` incantation. This puts it one click from the menu bar, in a file
/// that can be read, searched or sent as-is, headed by the microphone picture at the moment
/// it was written.
enum LogExport {
    static let displayPath = "~/Library/Logs/dbVoiceAnywhere/"

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/dbVoiceAnywhere/dbVoiceAnywhere.log")
    }

    @MainActor
    static func show() {
        let header = Self.header()
        Task.detached(priority: .userInitiated) {
            do {
                let url = try write(header: header)
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
            } catch {
                Log.app.error("could not export the log: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    @MainActor
    private static func header() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))"
        let mics = MicrophoneMonitor.shared
        var lines = [
            "dbVoiceAnywhere \(version) — log for this run, written \(Date().formatted(.iso8601))",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Push-to-talk: \(Settings.shared.pushToTalkKey.displayName)",
            "Microphone setting: \(Settings.shared.preferredInputUID.isEmpty ? "System default" : Settings.shared.preferredInputUID)",
            "Next dictation uses: \(mics.summary(preferredUID: Settings.shared.preferredInputUID))",
            "Last used: \(mics.inUse?.name ?? "nothing yet")",
            "Last problem: \(mics.problem ?? "none")",
            "Inputs:",
        ]
        for device in mics.devices {
            let kind = device.isBluetooth ? "Bluetooth" : device.isBuiltIn ? "built-in" : "other"
            let mark = device.id == mics.defaultID ? "  (system default)" : ""
            lines.append("  - \(device.name) [\(kind)] uid=\(device.uid)\(mark)")
        }
        return lines.joined(separator: "\n")
    }

    private static func write(header: String) throws -> URL {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(
            at: store.position(timeIntervalSinceLatestBoot: 0),
            matching: NSPredicate(format: "subsystem == %@", Log.subsystem))

        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var text = header + "\n\n"
        for case let entry as OSLogEntryLog in entries {
            let level = switch entry.level {
            case .error, .fault: "ERROR"
            case .notice: "note "
            default: "info "
            }
            text += "\(stamp.string(from: entry.date)) \(level) [\(entry.category)] \(entry.composedMessage)\n"
        }

        let url = fileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

import AppKit
import Foundation

/// Keeps `~/Library/Logs/dbVoiceAnywhere/dbVoiceAnywhere.log` written at all times.
///
/// The unified log alone is useless after the fact: macOS discards info-level lines, and once a
/// frozen app is killed its run can't be pulled back out. So every `Log` line is also appended
/// here, on a background queue that keeps going while the main thread is frozen, and
/// `HangWatchdog` flushes it before relaunching. Each launch adds a header with the version and
/// microphone setup; past 5 MB the file rolls over to `.1.log` at the next launch.
enum LogExport {
    static let displayPath = "~/Library/Logs/dbVoiceAnywhere/"

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/dbVoiceAnywhere/dbVoiceAnywhere.log")
    }

    /// Call once at launch.
    @MainActor
    static func start() {
        LogFile.shared.append(header: header(title: "launched"))
    }

    /// Menu bar **Show Log…**: brings the file up to date and opens it.
    @MainActor
    static func show() {
        let header = header(title: "Show Log…")
        Task.detached(priority: .userInitiated) {
            LogFile.shared.append(header: header)
            LogFile.shared.flush()
            await MainActor.run { _ = NSWorkspace.shared.open(fileURL) }
        }
    }

    @MainActor
    private static func header(title: String) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))"
        let mics = MicrophoneMonitor.shared
        var lines = [
            "",
            "==== dbVoiceAnywhere \(version) — \(title) \(Date().formatted(.iso8601)) (pid \(ProcessInfo.processInfo.processIdentifier))",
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
        return lines.joined(separator: "\n") + "\n"
    }
}

/// The writer behind `LogExport`. Everything runs on `queue`; nothing runs when nothing is logged.
final class LogFile: @unchecked Sendable {
    static let shared = LogFile()

    private static let rollOverBytes: UInt64 = 5 * 1024 * 1024

    private let queue = DispatchQueue(label: "ai.pivotstudio.dbvoiceanywhere.logfile", qos: .utility)
    private var handle: FileHandle?
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// One log line, stamped with the time of the call. Returns at once.
    func line(_ level: String, _ category: String, _ message: String) {
        let date = Date()
        queue.async { [self] in
            write("\(stamp.string(from: date)) \(level) [\(category)] \(message)\n")
        }
    }

    func append(header: String) {
        queue.async { [self] in write(header) }
    }

    /// Blocks until everything logged so far is on disk. Safe off the main thread only.
    func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    // MARK: - On `queue`

    private func open() {
        let url = LogExport.fileURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
           size > Self.rollOverBytes {
            let old = url.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    private func write(_ text: String) {
        if handle == nil { open() }
        guard let handle, let data = text.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }
}

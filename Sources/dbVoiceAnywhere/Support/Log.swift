import OSLog

/// Each line goes to the unified log and, at the same moment, to the log file (`LogFile`).
///
/// The file is written directly, never read back out of the unified log: polling `OSLogStore`
/// every two seconds kept macOS's `OSLogService` helper on a full core all day.
///
/// Messages are public in the unified log, so never pass transcript text.
struct LogChannel: Sendable {
    private let category: String
    private let logger: Logger

    init(_ category: String) {
        self.category = category
        logger = Logger(subsystem: Log.subsystem, category: category)
    }

    func info(_ message: String) { emit(.info, "info ", message) }
    func notice(_ message: String) { emit(.default, "note ", message) }
    func error(_ message: String) { emit(.error, "ERROR", message) }
    func fault(_ message: String) { emit(.fault, "ERROR", message) }

    private func emit(_ type: OSLogType, _ label: String, _ message: String) {
        logger.log(level: type, "\(message, privacy: .public)")
        LogFile.shared.line(label, category, message)
    }
}

enum Log {
    static let subsystem = "ai.pivotstudio.dbvoiceanywhere"

    static let audio = LogChannel("audio")
    static let speech = LogChannel("speech")
    static let hotkey = LogChannel("hotkey")
    static let inject = LogChannel("inject")
    static let app = LogChannel("app")
}

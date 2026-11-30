import OSLog

enum Log {
    static let subsystem = "ai.pivotstudio.dbvoiceanywhere"

    static let audio = Logger(subsystem: subsystem, category: "audio")
    static let speech = Logger(subsystem: subsystem, category: "speech")
    static let hotkey = Logger(subsystem: subsystem, category: "hotkey")
    static let inject = Logger(subsystem: subsystem, category: "inject")
    static let app = Logger(subsystem: subsystem, category: "app")
}

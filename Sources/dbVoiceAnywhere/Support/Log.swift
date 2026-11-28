import OSLog

enum Log {
    static let audio = Logger(subsystem: "ai.pivotstudio.dbvoiceanywhere", category: "audio")
    static let speech = Logger(subsystem: "ai.pivotstudio.dbvoiceanywhere", category: "speech")
    static let hotkey = Logger(subsystem: "ai.pivotstudio.dbvoiceanywhere", category: "hotkey")
    static let inject = Logger(subsystem: "ai.pivotstudio.dbvoiceanywhere", category: "inject")
    static let app = Logger(subsystem: "ai.pivotstudio.dbvoiceanywhere", category: "app")
}

import Foundation
import Observation

/// Which speech engine transcribes an utterance.
///
/// Parakeet is deliberately not a case here: offering it in the UI would invite a ~470 MB
/// model download, which this build must never do. The engine code remains in
/// `ParakeetEngine.swift`, gated behind `if false`, for machines where that download is
/// permitted.
enum SpeechEngineChoice: String, CaseIterable, Sendable {
    case apple

    var displayName: String {
        switch self {
        case .apple: "Apple (streaming)"
        }
    }
}

/// `~/external/dbVoiceAnywhere.toml`: this Mac's settings as flat `key = value` lines (~/.dotfiles/CONVENTIONS.md).
/// The Settings window rewrites it; hand edits are read at the next launch.
enum SettingsFile {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("external/dbVoiceAnywhere.toml")
    }

    /// The pre-rename file name.
    private static var legacyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("external/murmur.toml")
    }

    /// Moves murmur.toml to the new name when only the old exists; returns the file to read.
    private static func migrate() -> URL {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacyURL.path) else { return url }
        do {
            try fm.moveItem(at: legacyURL, to: url)
            return url
        } catch {
            Log.app.error("could not move murmur.toml to dbVoiceAnywhere.toml, reading the old file: \(error.localizedDescription, privacy: .public)")
            return legacyURL
        }
    }

    /// The file's keys and values (quotes removed), or nil when there is no file yet.
    static func read() -> [String: String]? {
        guard let text = try? String(contentsOf: migrate(), encoding: .utf8) else { return nil }
        var out: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), let end = value.dropFirst().firstIndex(of: "\"") {
                value = String(value[value.index(after: value.startIndex)..<end])
            } else if let hash = value.firstIndex(of: "#") {
                value = value[..<hash].trimmingCharacters(in: .whitespaces)
            }
            out[key] = value
        }
        return out
    }

    /// Rewrites the whole file: a short header, then one `key = value` line per setting.
    static func write(_ lines: [(key: String, value: String, note: String)]) {
        var text = "# ~/external/dbVoiceAnywhere.toml: dbVoiceAnywhere settings for this Mac (written by its Settings window;\n"
        text += "# hand edits are read at launch). Never in a repo.\n"
        for l in lines { text += "\n# \(l.note)\n\(l.key) = \(l.value)\n" }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "") + "\""
    }
}

@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    var pushToTalkKey: PushToTalkKey {
        didSet { save() }
    }

    var engine: SpeechEngineChoice {
        didSet { save() }
    }

    /// Run the cleanup pass before injecting. Off = raw engine output.
    var cleanupEnabled: Bool {
        didSet { save() }
    }

    /// Use the on-device LLM for cleanup instead of the deterministic rule pass.
    var smartCleanup: Bool {
        didSet { save() }
    }

    /// Play a short tick when capture starts and stops.
    var soundEnabled: Bool {
        didSet { save() }
    }

    /// UID of the microphone to force; empty means follow the system default.
    var preferredInputUID: String {
        didSet { save() }
    }

    /// The old UserDefaults keys: read once, when ~/external/dbVoiceAnywhere.toml does not exist yet.
    private enum Keys {
        static let preferredInputUID = "preferredInputUID"
        static let pushToTalkKey = "pushToTalkKey"
        static let cleanupEnabled = "cleanupEnabled"
        static let soundEnabled = "soundEnabled"
        static let engine = "engine"
        static let smartCleanup = "smartCleanup"
    }

    private init() {
        let file = SettingsFile.read()
        let defaults = UserDefaults.standard
        func text(_ key: String, _ old: String) -> String? { file?[key] ?? defaults.string(forKey: old) }
        func flag(_ key: String, _ old: String, _ fallback: Bool) -> Bool {
            if let v = file?[key] { return v == "true" }
            return defaults.object(forKey: old) as? Bool ?? fallback
        }
        pushToTalkKey = PushToTalkKey(rawValue: text("push_to_talk_key", Keys.pushToTalkKey) ?? "") ?? .rightOption
        // Apple by default: no download, no dependency, live text while speaking.
        preferredInputUID = text("preferred_input_uid", Keys.preferredInputUID) ?? ""
        engine = SpeechEngineChoice(rawValue: text("engine", Keys.engine) ?? "") ?? .apple
        cleanupEnabled = flag("cleanup_enabled", Keys.cleanupEnabled, true)
        smartCleanup = flag("smart_cleanup", Keys.smartCleanup, false)
        soundEnabled = flag("sound_enabled", Keys.soundEnabled, true)
        if file == nil { save() }   // first launch with this build: carry the UserDefaults values over
    }

    private func save() {
        SettingsFile.write([
            ("push_to_talk_key", SettingsFile.quoted(pushToTalkKey.rawValue), "hold to dictate: " + PushToTalkKey.allCases.map(\.rawValue).joined(separator: ", ")),
            ("engine", SettingsFile.quoted(engine.rawValue), "speech engine: " + SpeechEngineChoice.allCases.map(\.rawValue).joined(separator: ", ")),
            ("cleanup_enabled", cleanupEnabled ? "true" : "false", "clean up the text before typing it (false = raw engine output)"),
            ("smart_cleanup", smartCleanup ? "true" : "false", "use the on-device model for the cleanup instead of the rules"),
            ("sound_enabled", soundEnabled ? "true" : "false", "tick when capture starts and stops"),
            ("preferred_input_uid", SettingsFile.quoted(preferredInputUID), "microphone UID to force; empty = the system default"),
        ])
    }
}

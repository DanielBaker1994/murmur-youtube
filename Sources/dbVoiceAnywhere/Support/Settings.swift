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

@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    var pushToTalkKey: PushToTalkKey {
        didSet { defaults.set(pushToTalkKey.rawValue, forKey: Keys.pushToTalkKey) }
    }

    var engine: SpeechEngineChoice {
        didSet { defaults.set(engine.rawValue, forKey: Keys.engine) }
    }

    /// Run the cleanup pass before injecting. Off = raw engine output.
    var cleanupEnabled: Bool {
        didSet { defaults.set(cleanupEnabled, forKey: Keys.cleanupEnabled) }
    }

    /// Use the on-device LLM for cleanup instead of the deterministic rule pass.
    var smartCleanup: Bool {
        didSet { defaults.set(smartCleanup, forKey: Keys.smartCleanup) }
    }

    /// Play a short tick when capture starts and stops.
    var soundEnabled: Bool {
        didSet { defaults.set(soundEnabled, forKey: Keys.soundEnabled) }
    }

    /// UID of the microphone to force; empty means follow the system default.
    var preferredInputUID: String {
        didSet { defaults.set(preferredInputUID, forKey: Keys.preferredInputUID) }
    }

    /// Thread-safe read for the audio start path.
    nonisolated static var preferredInputUID: String {
        UserDefaults.standard.string(forKey: Keys.preferredInputUID) ?? ""
    }

    private let defaults = UserDefaults.standard

    fileprivate enum Keys {
        static let preferredInputUID = "preferredInputUID"
        static let pushToTalkKey = "pushToTalkKey"
        static let cleanupEnabled = "cleanupEnabled"
        static let soundEnabled = "soundEnabled"
        static let engine = "engine"
        static let smartCleanup = "smartCleanup"
    }

    private init() {
        let raw = defaults.string(forKey: Keys.pushToTalkKey) ?? PushToTalkKey.rightOption.rawValue
        pushToTalkKey = PushToTalkKey(rawValue: raw) ?? .rightOption
        // Apple by default: no download, no dependency, live text while speaking.
        preferredInputUID = defaults.string(forKey: Keys.preferredInputUID) ?? ""
        engine = SpeechEngineChoice(rawValue: defaults.string(forKey: Keys.engine) ?? "") ?? .apple
        cleanupEnabled = defaults.object(forKey: Keys.cleanupEnabled) as? Bool ?? true
        smartCleanup = defaults.object(forKey: Keys.smartCleanup) as? Bool ?? false
        soundEnabled = defaults.object(forKey: Keys.soundEnabled) as? Bool ?? true
    }
}

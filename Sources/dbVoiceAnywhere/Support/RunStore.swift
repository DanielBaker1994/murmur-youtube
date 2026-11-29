import SwiftUI

/// Live-updating store behind the main window's recording list.
///
/// The window replaced a generated HTML file opened in the browser. That approach needed a
/// `file://` URL, spawned a fresh tab on every open, and left stale tabs showing old data
/// with no way to tell which was current. A window owned by the app has none of those
/// problems: one instance, always live, nothing to refresh.
@MainActor
@Observable
final class RunStore {
    static let shared = RunStore()

    private(set) var runs: [DictationRun] = []

    private init() { reload() }

    func reload() {
        runs = RunLog.load()
    }
}

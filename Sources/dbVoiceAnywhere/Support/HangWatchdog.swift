import Foundation
import MurmurWatchdog

/// Relaunches the app when the main thread stops answering.
///
/// Reported from the field: the HUD frozen on "listening", the key dead, and only killing
/// the process recovers. Everything the app does runs on the main thread, so when it blocks
/// (an `AVAudioEngine` stop racing a device change is the usual suspect) no in-app timeout
/// can run. This checks from a background queue and does what the owner would do by hand:
/// quit and start again.
///
/// It counts missed pings (see `HangDetector`) and never subtracts clocks: a later answer
/// stored between two reads once wrapped the difference and killed a healthy app.
final class HangWatchdog: @unchecked Sendable {
    static let shared = HangWatchdog()

    private static let interval: Double = 2

    private let queue = DispatchQueue(label: "ai.pivotstudio.dbvoiceanywhere.hang-watchdog", qos: .utility)
    /// 10 missed checks at 2s: no legitimate main-thread job comes near it, the slow work is async.
    private let detector = HangDetector(limit: 10)
    private var timer: DispatchSourceTimer?
    private var relaunching = false

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// On `queue`.
    private func tick() {
        switch detector.tick() {
        case .ping:
            DispatchQueue.main.async { [detector] in detector.answered() }
            return
        case .waiting:
            return
        case .hung(let misses):
            guard !relaunching else { return }
            relaunching = true
            let seconds = Int(Self.interval) * misses
            Log.app.fault("main thread unresponsive for about \(seconds, privacy: .public)s (\(misses, privacy: .public) missed checks); relaunching")
        }
        // The frozen run's last lines are the whole point of the log file.
        LogFile.shared.flush()
        relaunch()
    }

    private func relaunch() {
        // A detached shell outlives this process and reopens the bundle once it's gone.
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        do {
            try reopen.run()
        } catch {
            Log.app.fault("relaunch failed: \(error.localizedDescription, privacy: .public)")
        }
        // `_exit`, not `exit`: atexit handlers may want the blocked main thread.
        _exit(1)
    }
}

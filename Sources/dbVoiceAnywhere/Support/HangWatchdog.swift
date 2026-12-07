import Foundation

/// Relaunches the app when the main thread stops answering.
///
/// Reported from the field: the HUD frozen on "listening", the key dead, and only killing
/// the process recovers. Everything the app does runs on the main thread, so when it blocks
/// (an `AVAudioEngine` stop racing a device change is the usual suspect) no in-app timeout
/// can run. This checks from a background queue and does what the owner would do by hand:
/// quit and start again.
///
/// The clock is uptime, which stands still while the Mac sleeps, so waking up is not a hang.
final class HangWatchdog: @unchecked Sendable {
    static let shared = HangWatchdog()

    /// No legitimate main-thread job comes near this: the slow work is all async.
    private static let limit: UInt64 = 20 * NSEC_PER_SEC
    private static let interval: Double = 2

    private let queue = DispatchQueue(label: "ai.pivotstudio.dbvoiceanywhere.hang-watchdog", qos: .utility)
    private let lock = NSLock()
    private var lastAnswer = DispatchTime.now().uptimeNanoseconds
    private var timer: DispatchSourceTimer?
    private var relaunching = false

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            lock.withLock { lastAnswer = DispatchTime.now().uptimeNanoseconds }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// On `queue`.
    private func tick() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.lastAnswer = DispatchTime.now().uptimeNanoseconds }
        }
        let silent = DispatchTime.now().uptimeNanoseconds &- lock.withLock { lastAnswer }
        guard silent > Self.limit, !relaunching else { return }
        relaunching = true
        Log.app.fault("main thread unresponsive for \(silent / NSEC_PER_SEC, privacy: .public)s; relaunching")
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

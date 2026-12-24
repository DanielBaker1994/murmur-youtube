import Foundation

/// Decides whether the main thread is hung by counting missed pings, never by comparing
/// clocks: a clock difference taken across threads can go negative and wrap.
///
/// At most one ping is outstanding. Each `tick` (from the watchdog queue) either finds the
/// last ping answered and sends a new one, or counts a miss. `answered` is called from the
/// main thread. Exactly one tick ever returns `.hung`.
public final class HangDetector: @unchecked Sendable {
    public enum Verdict: Equatable, Sendable {
        /// Send a ping to the main thread now.
        case ping
        /// A ping is still outstanding; `misses` consecutive so far.
        case waiting(misses: Int)
        /// Reported once, after `limit` consecutive misses.
        case hung(misses: Int)
    }

    public let limit: Int
    private let lock = NSLock()
    private var outstanding = false
    private var misses = 0
    private var reported = false

    public init(limit: Int = 10) {
        self.limit = limit
    }

    public func tick() -> Verdict {
        lock.withLock {
            if !outstanding {
                misses = 0
                outstanding = true
                return .ping
            }
            misses += 1
            if misses >= limit {
                if !reported {
                    reported = true
                    return .hung(misses: misses)
                }
                return .waiting(misses: misses)
            }
            return .waiting(misses: misses)
        }
    }

    /// The main thread answered the outstanding ping.
    public func answered() {
        lock.withLock { outstanding = false }
    }
}

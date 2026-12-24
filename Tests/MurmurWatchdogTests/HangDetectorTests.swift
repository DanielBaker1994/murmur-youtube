import Foundation
import Testing
@testable import MurmurWatchdog

@Suite struct HangDetectorTests {
    @Test func answeredPingsNeverHang() {
        let d = HangDetector()
        for _ in 0..<100 {
            #expect(d.tick() == .ping)
            d.answered()
        }
    }

    @Test func nineMissesThenAnswerResets() {
        let d = HangDetector()
        #expect(d.tick() == .ping)
        for n in 1...9 { #expect(d.tick() == .waiting(misses: n)) }
        d.answered()
        #expect(d.tick() == .ping)
        for n in 1...9 { #expect(d.tick() == .waiting(misses: n)) }
    }

    @Test func tenMissesHangExactlyOnce() {
        let d = HangDetector()
        #expect(d.tick() == .ping)
        for n in 1...9 { #expect(d.tick() == .waiting(misses: n)) }
        #expect(d.tick() == .hung(misses: 10))
        for _ in 0..<20 {
            if case .hung = d.tick() { Issue.record("second hang verdict") }
        }
    }

    /// The answer lands on another thread while the next tick runs: never a hang.
    @Test func answersRacingWithTicksNeverHang() {
        let d = HangDetector()
        let hung = Mutex()
        for _ in 0..<20_000 {
            let group = DispatchGroup()
            if case .hung = d.tick() { hung.set() }
            group.enter()
            DispatchQueue.global().async { d.answered(); group.leave() }
            if case .hung = d.tick() { hung.set() }
            group.wait()
        }
        #expect(!hung.value)
    }
}

private final class Mutex: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

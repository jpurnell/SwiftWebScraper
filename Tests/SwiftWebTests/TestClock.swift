import Foundation
@testable import SwiftWeb

/// A clock that never sleeps: `sleep` records the wait and moves time forward instantly.
///
/// Waits and elapsed time are reported in whole milliseconds, so tests compare integers.
actor FakeClock: SchedulerClock {
    private let origin = ContinuousClock.now
    private var elapsed: Duration = .zero
    private(set) var sleepsMs: [Int] = []

    func now() -> ContinuousClock.Instant { origin.advanced(by: elapsed) }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let wait = deadline - now()
        guard wait > .zero else { return }
        sleepsMs.append(wait.milliseconds)
        elapsed += wait
    }

    /// Time since the clock was created, in milliseconds.
    func elapsedMs() -> Int { elapsed.milliseconds }

    /// Moves time forward without recording a sleep, as when a request itself takes a while.
    func advance(byMilliseconds amount: Int) { elapsed += .milliseconds(amount) }
}

extension Duration {
    /// Whole milliseconds, rounded.
    var milliseconds: Int { Int((self / .milliseconds(1)).rounded()) }
}

/// Always returns the same value in `0...1`, so a test can predict the jitter.
///
/// 0.5 means no jitter, 0 the lowest allowed wait, 1 the highest.
struct FixedJitter: JitterSource {
    let value: Double
    mutating func next() -> Double { value }
}

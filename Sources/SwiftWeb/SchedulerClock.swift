import Foundation

/// A source of time and sleeping that tests can replace, so rate-limiting logic never waits in real time.
public protocol SchedulerClock: Sendable {
    /// The current instant on a monotonic clock.
    func now() async -> ContinuousClock.Instant

    /// Suspends until `deadline`. Returns at once if the deadline has passed.
    ///
    /// - Throws: `CancellationError` if the task is cancelled while waiting.
    func sleep(until deadline: ContinuousClock.Instant) async throws
}

/// The real clock, backed by `ContinuousClock`.
public struct SystemSchedulerClock: SchedulerClock {
    /// Creates the real clock.
    public init() {}

    /// The current instant.
    public func now() async -> ContinuousClock.Instant { ContinuousClock.now }

    /// Sleeps until `deadline`.
    public func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await ContinuousClock().sleep(until: deadline)
    }
}

/// A source of randomness for the rate limiter's jitter, so tests can make it predictable.
public protocol JitterSource: Sendable {
    /// A value in `0...1`. 0.5 means no jitter, 0 the shortest allowed wait, 1 the longest.
    mutating func next() -> Double
}

/// Jitter from a small, seeded pseudo-random generator (SplitMix64).
///
/// The library never reads system entropy, so a crawl is reproducible: the same seed gives the same
/// pacing. The default seed is fixed. Pass a different one, drawn from entropy at your program's
/// entry point, to keep several crawlers from pacing in step. Jitter exists to avoid a perfectly
/// regular request rhythm, not to be unpredictable, so a pseudo-random sequence is enough.
public struct SeededJitter: JitterSource {
    private var state: UInt64

    /// Creates a jitter source.
    ///
    /// - Parameter seed: The generator's starting state. Default is a fixed constant.
    public init(seed: UInt64 = 0x5EED_5EED_5EED_5EED) {
        state = seed
    }

    /// The next value in `0...1`.
    public mutating func next() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        mixed ^= mixed >> 31
        // The top 53 bits fill a Double's mantissa exactly.
        return Double(mixed >> 11) / 9_007_199_254_740_992
    }
}

import Testing
import Foundation
@testable import SwiftWeb

/// Tracks how many operations run at once.
actor ConcurrencyProbe {
    private var running = 0
    private(set) var peak = 0
    func enter() { running += 1; peak = max(peak, running) }
    func leave() { running -= 1 }
}

@Suite("RateLimiter")
struct RateLimiterTests {
    private func limiter(
        clock: FakeClock,
        interval: Double = 2,
        jitter: Double = 0,
        jitterValue: Double = 0.5,
        threshold: Int = 5,
        maxBackoff: Double = 120
    ) throws -> RateLimiter {
        var configuration = RateLimiter.Configuration()
        configuration.minimumInterval = .seconds(interval)
        configuration.jitter = jitter
        configuration.failureThreshold = threshold
        configuration.maximumBackoff = .seconds(maxBackoff)
        return try RateLimiter(configuration, clock: clock, jitterSource: FixedJitter(value: jitterValue))
    }

    /// One request: acquire, then record the status the server answered with.
    private func request(_ limiter: RateLimiter, host: String = "a.example", status: Int = 200, retryAfter: Double? = nil) async throws {
        try await limiter.acquire(host: host)
        await limiter.record(host: host, status: status, retryAfter: retryAfter.map { .seconds($0) })
    }

    // MARK: pacing

    @Test("Three requests to one host are released at 0, 2 and 4 seconds")
    func spacing() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        var releasedAt: [Int] = []
        for _ in 0..<3 {
            try await limiter.acquire(host: "a.example")
            releasedAt.append(await clock.elapsedMs())
            await limiter.record(host: "a.example", status: 200, retryAfter: nil)
        }
        #expect(releasedAt == [0, 2_000, 4_000])
    }

    @Test("A 500-request crawl is released no earlier than 998 seconds")
    func crawlDuration() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        for _ in 0..<500 { try await request(limiter) }
        #expect(await clock.elapsedMs() == 998_000)
    }

    @Test("Time a request took counts toward the interval")
    func elapsedCounts() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await limiter.acquire(host: "a.example")
        await clock.advance(byMilliseconds: 1_500)
        await limiter.record(host: "a.example", status: 200, retryAfter: nil)
        try await limiter.acquire(host: "a.example")
        #expect(await clock.elapsedMs() == 2_000)
    }

    @Test("Hosts are paced independently")
    func hostsIndependent() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await request(limiter, host: "a.example")
        try await request(limiter, host: "b.example")
        #expect(await clock.sleepsMs.isEmpty)
    }

    @Test("Host names are matched case-insensitively")
    func hostCase() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await request(limiter, host: "A.Example")
        try await request(limiter, host: "a.example")
        #expect(await clock.sleepsMs == [2_000])
    }

    @Test("Jitter stays within plus or minus the configured fraction", arguments: [
        (0.0, 1_500), (0.5, 2_000), (1.0, 2_500)
    ])
    func jitterBounds(_ draw: Double, _ expectedMs: Int) async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, jitter: 0.25, jitterValue: draw)
        try await request(limiter)
        try await request(limiter)
        #expect(await clock.sleepsMs == [expectedMs])
    }

    @Test("Only one request per host is in flight at a time")
    func oneInFlight() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        let probe = ConcurrencyProbe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await limiter.acquire(host: "a.example")
                    await probe.enter()
                    await Task.yield()
                    await probe.leave()
                    await limiter.record(host: "a.example", status: 200, retryAfter: nil)
                }
            }
            try await group.waitForAll()
        }
        #expect(await probe.peak == 1)
    }

    // MARK: backoff

    @Test("Three 429s with no Retry-After wait 2, 4 and 8 seconds")
    func exponentialBackoff() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        for _ in 0..<4 { try await request(limiter, status: 429) }
        #expect(await clock.sleepsMs == [2_000, 4_000, 8_000])
    }

    @Test("503 backs off the same way")
    func backoff503() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        for _ in 0..<3 { try await request(limiter, status: 503) }
        #expect(await clock.sleepsMs == [2_000, 4_000])
    }

    @Test("Retry-After sets the next release at least that long after the response")
    func retryAfter() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await request(limiter, status: 429, retryAfter: 30)
        try await limiter.acquire(host: "a.example")
        #expect(await clock.elapsedMs() == 30_000)
    }

    @Test("A very long Retry-After is capped at the maximum backoff")
    func retryAfterCapped() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await request(limiter, status: 429, retryAfter: 86_400)
        try await limiter.acquire(host: "a.example")
        #expect(await clock.elapsedMs() == 120_000)
    }

    @Test("Backoff stops growing at the maximum")
    func backoffCapped() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 100, maxBackoff: 30)
        for _ in 0..<12 { try await request(limiter, status: 429) }
        #expect(await clock.sleepsMs.max() == 30_000)
    }

    @Test("A success resets the backoff")
    func successResets() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        try await request(limiter, status: 429)
        try await request(limiter, status: 429)
        try await request(limiter, status: 200)
        try await request(limiter, status: 429)
        try await request(limiter, status: 200)
        #expect(await clock.sleepsMs == [2_000, 4_000, 2_000, 2_000])
    }

    // MARK: circuit breaker

    @Test("The fifth consecutive failure opens the circuit and the sixth acquire throws")
    func circuitOpens() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock)
        for _ in 0..<5 { try await request(limiter, status: 500) }
        await #expect(throws: WebError.circuitOpen(host: "a.example", consecutiveFailures: 5)) {
            try await limiter.acquire(host: "a.example")
        }
        #expect(await limiter.isOpen(host: "a.example"))
    }

    @Test("A 404 is not a failure")
    func notFoundNotFailure() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 2)
        for _ in 0..<6 { try await request(limiter, status: 404) }
        #expect(await limiter.isOpen(host: "a.example") == false)
    }

    @Test("Status zero, meaning the request threw, counts as a failure")
    func statusZeroFails() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 2)
        try await request(limiter, status: 0)
        try await request(limiter, status: 0)
        #expect(await limiter.isOpen(host: "a.example"))
    }

    @Test("An open circuit on one host does not stop another")
    func circuitPerHost() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 1)
        try await request(limiter, host: "a.example", status: 500)
        try await request(limiter, host: "b.example")
        #expect(await limiter.isOpen(host: "a.example"))
        #expect(await limiter.isOpen(host: "b.example") == false)
    }

    @Test("reset closes the circuit, and one success afterwards leaves the count at zero")
    func resetCloses() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 2)
        try await request(limiter, status: 500)
        try await request(limiter, status: 500)
        await limiter.reset(host: "a.example")
        try await request(limiter, status: 200)
        try await request(limiter, status: 500)
        #expect(await limiter.isOpen(host: "a.example") == false)
    }

    @Test("A success in between keeps failures from adding up")
    func nonConsecutive() async throws {
        let clock = FakeClock()
        let limiter = try limiter(clock: clock, threshold: 3)
        for status in [500, 500, 200, 500, 500] { try await request(limiter, status: status) }
        #expect(await limiter.isOpen(host: "a.example") == false)
    }

    // MARK: configuration

    @Test("The defaults are polite")
    func defaults() {
        let configuration = RateLimiter.Configuration()
        #expect(configuration.minimumInterval == .seconds(2))
        #expect(configuration.jitter.isEqual(to: 0.25))
        #expect(configuration.failureThreshold == 5)
        #expect(configuration.maximumBackoff == .seconds(120))
        #expect(configuration.maxInFlight == 1)
    }

    @Test("An interval under one second is rejected")
    func floorEnforced() {
        var configuration = RateLimiter.Configuration()
        configuration.minimumInterval = .milliseconds(999)
        #expect(throws: WebError.self) { _ = try RateLimiter(configuration) }
    }

    @Test("Zero or negative intervals are rejected", arguments: [0.0, -1.0])
    func nonPositiveInterval(_ seconds: Double) {
        var configuration = RateLimiter.Configuration()
        configuration.minimumInterval = .seconds(seconds)
        #expect(throws: WebError.self) { _ = try RateLimiter(configuration) }
    }

    @Test("Jitter outside 0 to 1 is rejected", arguments: [-0.1, 1.1, Double.nan])
    func jitterRange(_ jitter: Double) {
        var configuration = RateLimiter.Configuration()
        configuration.jitter = jitter
        #expect(throws: WebError.self) { _ = try RateLimiter(configuration) }
    }

    @Test("A failure threshold below one is rejected")
    func thresholdRange() {
        var configuration = RateLimiter.Configuration()
        configuration.failureThreshold = 0
        #expect(throws: WebError.self) { _ = try RateLimiter(configuration) }
    }

    @Test("Only the named testing configuration may switch pacing off")
    func unthrottled() async throws {
        let clock = FakeClock()
        let limiter = try RateLimiter(.unthrottledForTesting, clock: clock)
        for _ in 0..<5 { try await request(limiter) }
        #expect(await clock.sleepsMs.isEmpty)
    }

    @Test("An empty host is rejected")
    func emptyHost() async throws {
        let limiter = try limiter(clock: FakeClock())
        await #expect(throws: WebError.self) { try await limiter.acquire(host: "") }
    }
}

@Suite("SeededJitter")
struct SeededJitterTests {
    @Test("Values stay within 0 to 1")
    func inRange() {
        var jitter = SeededJitter(seed: 42)
        for _ in 0..<10_000 {
            let value = jitter.next()
            #expect(value >= 0 && value < 1)
        }
    }

    @Test("The same seed gives the same sequence, a different seed a different one")
    func reproducible() {
        var first = SeededJitter(seed: 7), second = SeededJitter(seed: 7), other = SeededJitter(seed: 8)
        let a = (0..<5).map { _ in first.next() }
        let b = (0..<5).map { _ in second.next() }
        let c = (0..<5).map { _ in other.next() }
        #expect(a.count == b.count && zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern })
        #expect(zip(a, c).contains { $0.bitPattern != $1.bitPattern })
    }

    @Test("The sequence is spread out, not stuck near one value")
    func spread() {
        var jitter = SeededJitter()
        let values = (0..<2_000).map { _ in jitter.next() }
        let mean = values.reduce(0, +) / Double(values.count)
        #expect(abs(mean - 0.5) < 0.05)
        #expect(values.min().map { $0 < 0.05 } == true)
        #expect(values.max().map { $0 > 0.95 } == true)
    }

    @Test("The default limiter, with its seeded jitter, paces within the configured bounds")
    func defaultPacing() async throws {
        let clock = FakeClock()
        let limiter = try RateLimiter(clock: clock)
        for _ in 0..<20 {
            try await limiter.acquire(host: "a.example")
            await limiter.record(host: "a.example", status: 200, retryAfter: nil)
        }
        let sleeps = await clock.sleepsMs
        #expect(sleeps.count == 19)
        #expect(sleeps.allSatisfy { $0 >= 1_500 && $0 <= 2_500 })
        #expect(Set(sleeps).count > 1)
    }
}

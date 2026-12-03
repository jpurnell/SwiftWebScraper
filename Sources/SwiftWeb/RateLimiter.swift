import Foundation

/// Spaces out requests to each host, keeps a limited number in flight, and stops a crawl that is failing.
///
/// Each request is bracketed by two calls:
///
/// ```swift
/// let limiter = try RateLimiter()
/// try await limiter.acquire(host: "a.example")      // waits its turn
/// // ... send the request ...
/// await limiter.record(host: "a.example", status: 200, retryAfter: nil)
/// ```
///
/// ``acquire(host:)`` suspends until the host's slot is free and enough time has passed since the
/// last release; ``record(host:status:retryAfter:)`` frees the slot and tells the limiter how the
/// server answered. `SessionClient` does both for you, including when the request throws.
///
/// - **Pacing.** Releases to one host are at least ``Configuration/minimumInterval`` apart, varied by
///   ``Configuration/jitter``. A request holds the host's slot from `acquire` to `record`, so
///   ``Configuration/maxInFlight`` requests at most are outstanding.
/// - **Backoff.** After a `429` or `503` the next release waits for the server's `Retry-After`, or
///   for 2, 4, 8 … seconds if it gave none, never longer than ``Configuration/maximumBackoff``.
/// - **Circuit breaker.** After ``Configuration/failureThreshold`` consecutive failures the host's
///   circuit opens and ``acquire(host:)`` throws ``WebError/circuitOpen(host:consecutiveFailures:)``
///   instead of sending more. A failure is a `429`, any `5xx`, or status `0` (the request threw).
///   Any other status, `404` included, means the server is answering and resets the count.
///
/// Politeness is not optional: the interval has a floor of one second, and only
/// ``Configuration/unthrottledForTesting`` goes below it. Time and randomness are injected, so tests
/// never sleep.
public actor RateLimiter {

    /// How the limiter paces and gives up.
    public struct Configuration: Sendable, Equatable {
        /// The least time between releases to one host. Default 2 seconds; must be at least 1.
        public var minimumInterval: Duration = .seconds(2)
        /// Each interval is varied by up to this fraction either way, `0...1`. Default 0.25.
        public var jitter: Double = 0.25
        /// Consecutive failures that open a host's circuit. Default 5; must be at least 1.
        public var failureThreshold: Int = 5
        /// The longest any backoff may be, including a server-supplied `Retry-After`. Default 120 seconds.
        public var maximumBackoff: Duration = .seconds(120)
        /// The first backoff after a `429` or `503` with no `Retry-After`; it doubles each time. Default 2 seconds.
        public var backoffBase: Duration = .seconds(2)
        /// Requests per host that may be outstanding at once. Default 1.
        public var maxInFlight: Int = 1

        /// Whether pacing is deliberately off. Set only by ``unthrottledForTesting``.
        public private(set) var isUnthrottledForTesting = false

        /// Creates the polite default configuration.
        public init() {}

        /// No pacing at all, for tests that should not wait. The name is the point: nothing else turns
        /// the interval floor off, so a crawler cannot lose its politeness by accident.
        public static var unthrottledForTesting: Configuration {
            var configuration = Configuration()
            configuration.minimumInterval = .zero
            configuration.jitter = 0
            configuration.backoffBase = .zero
            configuration.isUnthrottledForTesting = true
            return configuration
        }
    }

    private struct HostState {
        var nextRelease: ContinuousClock.Instant?
        var backoffUntil: ContinuousClock.Instant?
        var inFlight = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
        var consecutiveFailures = 0
    }

    private let configuration: Configuration
    private let clock: any SchedulerClock
    private var jitterSource: any JitterSource
    private var hosts: [String: HostState] = [:]

    /// Creates a limiter.
    ///
    /// - Parameters:
    ///   - configuration: Pacing and failure limits.
    ///   - clock: The time source. Default is the real clock.
    ///   - jitterSource: The jitter source. Default is ``SeededJitter`` with its fixed seed.
    /// - Throws: ``WebError/invalidConfiguration(reason:)`` if a value is out of range.
    public init(
        _ configuration: Configuration = Configuration(),
        clock: some SchedulerClock = SystemSchedulerClock(),
        jitterSource: some JitterSource = SeededJitter()
    ) throws(WebError) {
        try Self.validate(configuration)
        self.configuration = configuration
        self.clock = clock
        self.jitterSource = jitterSource
    }

    /// Waits until a request to `host` may be sent.
    ///
    /// Pair every successful call with ``record(host:status:retryAfter:)``, or the host's slot stays taken.
    ///
    /// - Parameter host: The host the request goes to. Compared case-insensitively.
    /// - Throws: ``WebError/circuitOpen(host:consecutiveFailures:)`` when the host's circuit is open;
    ///   ``WebError/invalidConfiguration(reason:)`` for an empty host;
    ///   ``WebError/networkError(url:underlying:)`` if the task is cancelled while waiting.
    public func acquire(host: String) async throws(WebError) {
        let key = host.lowercased()
        guard !key.isEmpty else {
            throw WebError.invalidConfiguration(reason: "a rate-limited request needs a host")
        }
        try ensureClosed(key)
        await waitForSlot(key)

        do {
            try ensureClosed(key)
            let now = await clock.now()
            let state = hosts[key] ?? HostState()
            let release = [now, state.nextRelease, state.backoffUntil].compactMap { $0 }.max() ?? now
            if release > now { try await clock.sleep(until: release) }
            var updated = hosts[key] ?? HostState()
            updated.nextRelease = release + jitteredInterval()
            hosts[key] = updated
        } catch let error as WebError {
            freeSlot(key)
            throw error
        } catch {
            freeSlot(key)
            throw WebError.networkError(url: key, underlying: "cancelled while waiting for the rate limit")
        }
    }

    /// Frees the host's slot and records how the server answered.
    ///
    /// - Parameters:
    ///   - host: The host that was requested.
    ///   - status: The HTTP status, or `0` if the request threw before any response.
    ///   - retryAfter: The server's `Retry-After`, if it sent one. Used after a `429` or `503`.
    public func record(host: String, status: Int, retryAfter: Duration?) async {
        let key = host.lowercased()
        var state = hosts[key] ?? HostState()
        let now = await clock.now()

        if status == 429 || status == 503 {
            state.consecutiveFailures += 1
            let delay = backoffDelay(failures: state.consecutiveFailures, retryAfter: retryAfter)
            state.backoffUntil = now + delay
        } else if status >= 500 || status == 0 {
            state.consecutiveFailures += 1
        } else {
            state.consecutiveFailures = 0
            state.backoffUntil = nil
        }
        hosts[key] = state
        freeSlot(key)
    }

    /// Whether the host's circuit is open, meaning ``acquire(host:)`` will refuse it.
    public func isOpen(host: String) -> Bool {
        (hosts[host.lowercased()]?.consecutiveFailures ?? 0) >= configuration.failureThreshold
    }

    /// Closes the host's circuit and clears its failure count and backoff.
    public func reset(host: String) {
        let key = host.lowercased()
        guard var state = hosts[key] else { return }
        state.consecutiveFailures = 0
        state.backoffUntil = nil
        hosts[key] = state
    }

    // MARK: internals

    private static func validate(_ configuration: Configuration) throws(WebError) {
        if !configuration.isUnthrottledForTesting {
            guard configuration.minimumInterval >= .seconds(1) else {
                throw WebError.invalidConfiguration(reason: "minimumInterval must be at least one second")
            }
            guard configuration.backoffBase > .zero else {
                throw WebError.invalidConfiguration(reason: "backoffBase must be positive")
            }
        }
        guard configuration.jitter >= 0, configuration.jitter <= 1 else {
            throw WebError.invalidConfiguration(reason: "jitter must be between 0 and 1")
        }
        guard configuration.failureThreshold >= 1 else {
            throw WebError.invalidConfiguration(reason: "failureThreshold must be at least 1")
        }
        guard configuration.maxInFlight >= 1 else {
            throw WebError.invalidConfiguration(reason: "maxInFlight must be at least 1")
        }
        guard configuration.maximumBackoff > .zero else {
            throw WebError.invalidConfiguration(reason: "maximumBackoff must be positive")
        }
    }

    private func ensureClosed(_ key: String) throws(WebError) {
        let failures = hosts[key]?.consecutiveFailures ?? 0
        guard failures < configuration.failureThreshold else {
            throw WebError.circuitOpen(host: key, consecutiveFailures: failures)
        }
    }

    /// Takes one of the host's in-flight slots, queueing in arrival order if none is free.
    private func waitForSlot(_ key: String) async {
        var state = hosts[key] ?? HostState()
        guard state.inFlight >= configuration.maxInFlight else {
            state.inFlight += 1
            hosts[key] = state
            return
        }
        // The slot is handed over by `freeSlot`, which leaves `inFlight` as it was.
        await withCheckedContinuation { continuation in
            state.waiters.append(continuation)
            hosts[key] = state
        }
    }

    private func freeSlot(_ key: String) {
        guard var state = hosts[key] else { return }
        if state.waiters.isEmpty {
            state.inFlight = max(0, state.inFlight - 1)
            hosts[key] = state
        } else {
            let next = state.waiters.removeFirst()
            hosts[key] = state
            next.resume()
        }
    }

    private func jitteredInterval() -> Duration {
        let draw = min(max(jitterSource.next(), 0), 1)
        let factor = 1 + configuration.jitter * (2 * draw - 1)
        return configuration.minimumInterval * factor
    }

    private func backoffDelay(failures: Int, retryAfter: Duration?) -> Duration {
        if let retryAfter, retryAfter >= .zero {
            return min(retryAfter, configuration.maximumBackoff)
        }
        let doublings = Double(min(max(failures - 1, 0), 30))
        return min(configuration.backoffBase * pow(2, doublings), configuration.maximumBackoff)
    }
}

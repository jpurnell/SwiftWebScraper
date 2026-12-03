import Foundation

/// Errors that can occur during web scraping operations.
public enum WebError: Error, Sendable, Equatable {
    /// HTTP fetch returned a non-success status code.
    case fetchFailed(url: String, statusCode: Int)

    /// The request failed before any HTTP response arrived (DNS, connection, TLS).
    ///
    /// `underlying` is the transport error's description, kept so callers can log the real cause.
    case networkError(url: String, underlying: String)

    /// HTML parsing or extraction failed.
    case parseError(reason: String)

    /// The URL targets a private, reserved, or otherwise unsafe address.
    case unsafeURL(String, reason: String)

    /// A host failed too many times in a row, so no further requests are sent to it.
    ///
    /// Thrown by `RateLimiter.acquire(host:)` once `consecutiveFailures` reaches the configured
    /// threshold. It is a signal to stop and look, not to retry: `RateLimiter.reset(host:)` reopens the host.
    case circuitOpen(host: String, consecutiveFailures: Int)

    /// Credentials were missing, rejected, or could not be loaded.
    ///
    /// `reason` never contains a credential value.
    case authenticationFailed(reason: String)

    /// The site answered an authenticated request by redirecting to a logout page.
    ///
    /// The redirect is **not followed**: reaching a logout with a live session cookie can end the session on
    /// the server. It usually means the cookie was rejected or replaced. The case carries only the host; the
    /// URL and its query string are left out because they can carry page names and tokens. It counts as a
    /// failure for the circuit breaker.
    case sessionEnded(host: String)

    /// A configuration value is outside its allowed range.
    case invalidConfiguration(reason: String)

    /// A cache, credential store or crawl-state file could not be read or written.
    ///
    /// `reason` names the operation and never contains a credential value.
    case storageFailed(reason: String)
}

extension WebError: LocalizedError {
    /// A human-readable message naming the URL and cause, used by `localizedDescription`.
    public var errorDescription: String? {
        switch self {
        case .fetchFailed(let url, let statusCode):
            return "Fetching \(url) failed with status \(statusCode)"
        case .networkError(let url, let underlying):
            return "Could not reach \(url): \(underlying)"
        case .parseError(let reason):
            return "Could not parse the page: \(reason)"
        case .unsafeURL(let url, let reason):
            return "Refused to fetch \(url): \(reason)"
        case .circuitOpen(let host, let failures):
            return "Stopped requesting \(host) after \(failures) consecutive failures"
        case .authenticationFailed(let reason):
            return "Authentication failed: \(reason)"
        case .sessionEnded(let host):
            return "The site at \(host) asked to end the session, so the cookie was probably rejected or replaced. "
                + "The redirect was not followed. Sign in again and retry."
        case .invalidConfiguration(let reason):
            return "Invalid configuration: \(reason)"
        case .storageFailed(let reason):
            return "Storage failed: \(reason)"
        }
    }
}

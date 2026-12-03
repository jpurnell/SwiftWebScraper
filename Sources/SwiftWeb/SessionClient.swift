import Foundation
import Logging
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What ``SessionClient`` does when an authenticated request is redirected to a different host.
public enum CrossHostRedirectPolicy: Sendable, Equatable {
    /// Stop with ``WebError/unsafeURL(_:reason:)`` without sending the next request. The default.
    case refuse
    /// Follow the redirect, sending the next hop without credentials.
    case followUnauthenticated
}

/// How a ``SessionClient/crawl(_:stateFile:handle:)`` run went.
public struct CrawlReport: Sendable, Equatable {
    /// Pages fetched (or served from the cache) and handed to the handler this run.
    public var fetched = 0
    /// Pages skipped because an earlier run completed them.
    public var skipped = 0
    /// Pages that came back with a non-success status or an error. They are recorded in the state file.
    public var failed = 0
    /// Whether the crawl stopped early because a host's circuit opened.
    public var halted = false

    /// Creates an empty report.
    public init() {}
}

/// An HTTP client for crawling a site you are logged in to, politely.
///
/// It adds to the plain fetch path and removes none of its protection:
///
/// - **One shared SSRF path.** The start URL and every redirect hop go through ``RedirectFollower``
///   and ``URLValidator/validateResolvingHost(of:using:)`` before anything is sent, exactly as
///   ``URLSessionHTTPClient`` does.
/// - **Credentials stay on their host.** The ``Authenticator`` is asked, inside the per-hop closure, only
///   for a hop whose host is ``Authenticator/host``. A redirect to another host is refused, or followed
///   without credentials, as ``CrossHostRedirectPolicy`` says.
/// - **https only.** With an authenticator set, any http URL, start or redirect, is refused.
/// - **Never follows a redirect to a logout.** With an authenticator set, a redirect whose path names a logout
///   is not followed: ``WebError/sessionEnded(host:)`` is thrown, a failure is recorded for the circuit breaker,
///   and ``crawl(_:stateFile:handle:)`` stops with the page still pending. See "Why a redirect to a logout is never followed" in the
///   guide; reaching a logout with a live cookie can end the session on the server.
/// - **Rate limited.** Every hop is paced by the ``RateLimiter``; a `429` or `503` is retried up to
///   `maxRetries` times after its wait, and a failing host eventually opens the circuit.
/// - **Cached and resumable.** With a ``ResponseCaching``, a URL fetched once is not requested again,
///   and ``crawl(_:stateFile:handle:)`` resumes an interrupted crawl.
/// - **Secrets stay out of errors.** A transport error is wrapped as ``WebError/networkError(url:underlying:)``
///   with the request's cookie values removed. Values shorter than 4 characters are not scrubbed.
/// - **Identifies the tool, not you.** Every request carries `User-Agent: SwiftWeb/<version>`, plus a
///   `(+<contact>)` only if the caller passes one. No other header identifies the machine or the user.
///
/// Responses are returned whatever their status, as ``URLSessionHTTPClient`` does. Only 2xx are cached.
public struct SessionClient: HTTPClientProtocol {
    private let logger = Logger(label: "SwiftWeb.SessionClient")

    /// The tool's name and version, sent in the `User-Agent`.
    public static let identifier = "SwiftWeb/0.3.0"

    /// The `User-Agent` this client sends: the tool and its version, plus the caller's contact only if one was given.
    public let userAgent: String

    private let authenticator: (any Authenticator)?
    private let limiter: RateLimiter
    private let cache: (any ResponseCaching)?
    private let maxRedirects: Int
    private let maxRetries: Int
    private let crossHostRedirects: CrossHostRedirectPolicy
    private let transport: any HTTPTransport
    private let resolver: any HostResolver
    private let jar: CookieJar

    /// Creates a client.
    ///
    /// - Parameters:
    ///   - authenticator: Supplies credentials for one host. `nil` for anonymous crawling.
    ///   - limiter: Paces requests. Required, so politeness is a decision and not a default you can forget.
    ///   - cache: Stores 2xx responses. `nil` for none.
    ///   - contact: Optional text you choose to add to the `User-Agent` as `(+<contact>)`, such as the
    ///     address of a page describing your crawler. Pass `nil` to send only the tool and its version.
    ///     The library never fills it in, from the environment or anywhere else. Control characters are removed.
    ///   - maxRedirects: Redirects to follow. Default 5.
    ///   - maxRetries: Retries per hop after a `429` or `503`. Default 3.
    ///   - crossHostRedirects: What to do when a credentialed request is redirected to another host. Default refuse.
    ///   - transport: Sends single requests. Default is ``URLSessionTransport``.
    ///   - resolver: Resolves hostnames for the SSRF check. Default is the system resolver.
    ///   - cookieJar: Starting cookies. Default empty.
    public init(
        authenticator: (any Authenticator)?,
        limiter: RateLimiter,
        cache: (any ResponseCaching)?,
        contact: String?,
        maxRedirects: Int = 5,
        maxRetries: Int = 3,
        crossHostRedirects: CrossHostRedirectPolicy = .refuse,
        transport: any HTTPTransport = URLSessionTransport(),
        resolver: any HostResolver = SystemHostResolver(),
        cookieJar: CookieJar = CookieJar()
    ) {
        self.authenticator = authenticator
        self.limiter = limiter
        self.cache = cache
        self.maxRedirects = maxRedirects
        self.maxRetries = max(0, maxRetries)
        self.crossHostRedirects = crossHostRedirects
        self.transport = transport
        self.resolver = resolver
        self.jar = cookieJar
        // The contact is only ever what the caller passed. Nothing here reads the environment, the
        // machine, the Keychain or any file to fill it in.
        let cleaned = contact.map {
            String($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                .trimmingCharacters(in: .whitespaces)
        } ?? ""
        self.userAgent = cleaned.isEmpty ? Self.identifier : "\(Self.identifier) (+\(cleaned))"
    }

    /// Fetches `url`, from the cache if present, otherwise over the network under every rule above.
    public func fetch(url: URL) async throws -> HTTPResponse {
        if let cache, let cached = try cache.cached(for: url) {
            return cached
        }
        let trail = HopTrail()
        let response = try await RedirectFollower.fetch(url, maxRedirects: maxRedirects, resolver: resolver) { hop in
            try await self.send(to: hop, trail: trail)
        }
        if let cache, (200...299).contains(response.statusCode) {
            try cache.store(response, for: url)
        }
        return response
    }

    /// Fetches each URL not already completed, hands the response to `handle`, and records progress.
    ///
    /// Progress is saved to `stateFile` after every page, so an interrupted run resumes with the pages it
    /// had not reached. A page is marked completed only after `handle` returns, so `handle` must have
    /// saved what it needs by then; if it throws, the error propagates and that page stays pending.
    /// A non-2xx response or an error marks that page failed and the crawl continues. If a host's circuit
    /// opens the crawl stops and reports ``CrawlReport/halted``; if the credentials are rejected, or the site redirects to a logout (``WebError/sessionEnded(host:)``), it throws with the page still pending.
    ///
    /// - Parameters:
    ///   - urls: Pages to fetch, in order.
    ///   - stateFile: Where progress is kept.
    ///   - handle: Called with each successfully fetched page.
    /// - Returns: Counts of what happened.
    public func crawl(
        _ urls: [URL],
        stateFile: URL,
        handle: @Sendable (URL, HTTPResponse) async throws -> Void
    ) async throws -> CrawlReport {
        var state = try CrawlState.loadOrCreate(at: stateFile, pending: urls)
        var report = CrawlReport()
        let requested = Set(urls)
        report.skipped = state.completed.filter { requested.contains($0) }.count

        while let url = state.next {
            do {
                let response = try await fetch(url: url)
                if (200...299).contains(response.statusCode) {
                    try await handle(url, response)
                    state.markCompleted(url)
                    report.fetched += 1
                } else {
                    state.markFailed(url, reason: "status \(response.statusCode)")
                    report.failed += 1
                }
                try state.save(to: stateFile)
            } catch WebError.circuitOpen {
                logger.warning("A host's circuit opened; halting the crawl", metadata: ["pending": "\(state.pending.count)"])
                try state.save(to: stateFile)
                report.halted = true
                return report
            } catch let error as WebError {
                switch error {
                case .authenticationFailed, .sessionEnded:
                    // The credentials are dead: stop at once, with the page still pending.
                    try state.save(to: stateFile)
                    throw error
                default:
                    break
                }
                logger.warning("A page failed", metadata: ["host": "\(url.host ?? "")", "path": "\(url.path)"])
                state.markFailed(url, reason: error.localizedDescription)
                report.failed += 1
                try state.save(to: stateFile)
            }
        }
        return report
    }

    // MARK: one hop

    /// Remembers whether an earlier hop carried credentials, so a redirect away from that host can be judged.
    private actor HopTrail {
        private(set) var credentialedHost: String?
        func record(_ host: String) { credentialedHost = host }
    }

    private func send(to url: URL, trail: HopTrail) async throws -> HTTPResponse {
        guard let host = url.host?.lowercased() else {
            throw WebError.unsafeURL(url.absoluteString, reason: "URL has no host")
        }
        if authenticator != nil, url.scheme?.lowercased() != "https" {
            throw WebError.unsafeURL(Self.display(url), reason: "authenticated requests require https")
        }
        let credentialed = authenticator.map { $0.host == host } ?? false
        if !credentialed, crossHostRedirects == .refuse, let origin = await trail.credentialedHost, origin != host {
            throw WebError.unsafeURL(Self.display(url), reason: "the redirect leaves the authenticated host \(origin)")
        }

        var attempt = 0
        var refreshed = false
        while attempt <= maxRetries {
            let request = try await prepare(url, host: host, credentialed: credentialed)
            if credentialed { await trail.record(host) }
            let response = try await perform(request, host: host)
            await store(cookiesFrom: response, url: url)

            if credentialed, response.statusCode == 401, let authenticator {
                guard !refreshed, try await authenticator.refresh() else {
                    throw WebError.authenticationFailed(
                        reason: "the server rejected the credentials (HTTP 401) and they cannot be refreshed"
                    )
                }
                refreshed = true
                continue
            }
            let throttled = response.statusCode == 429 || response.statusCode == 503
            if !throttled || attempt == maxRetries { return response }
            attempt += 1
        }
        throw WebError.fetchFailed(url: Self.display(url), statusCode: 0)
    }

    private func prepare(_ url: URL, host: String, credentialed: Bool) async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if credentialed, let authenticator {
            try await authenticator.authenticate(&request)
        }
        if let merged = Self.merge(pasted: request.value(forHTTPHeaderField: "Cookie"), jar: await jar.cookieHeader(for: url)) {
            request.setValue(merged, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private func perform(_ request: URLRequest, host: String) async throws -> HTTPResponse {
        try await limiter.acquire(host: host)
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            // Host and path only: the query string and headers can carry credentials.
            logger.warning("Request failed before a response", metadata: ["host": "\(host)", "path": "\(request.url?.path ?? "")"])
            await limiter.record(host: host, status: 0, retryAfter: nil)
            throw WebError.networkError(
                url: Self.display(request.url),
                underlying: Self.redact(String(describing: error), request: request)
            )
        }
        if authenticator != nil, Self.redirectsToLogout(response, from: request.url) {
            // Not followed, and not counted as a success: a run of these must open the circuit.
            logger.warning("The site redirected to a logout; not following", metadata: ["host": "\(host)"])
            await limiter.record(host: host, status: 0, retryAfter: nil)
            throw WebError.sessionEnded(host: host)
        }
        await limiter.record(host: host, status: response.statusCode, retryAfter: Self.retryAfter(in: response))
        return response
    }

    private func store(cookiesFrom response: HTTPResponse, url: URL) async {
        for (name, value) in response.headers where name.lowercased() == "set-cookie" {
            await jar.store(setCookie: value, from: url)
        }
    }

    // MARK: helpers

    /// The URL without its query string, which can carry tokens.
    private static func display(_ url: URL?) -> String {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        components.query = nil
        components.fragment = nil
        return components.string ?? ""
    }

    /// Whether `response` is a redirect whose target is a logout page. The target is resolved against
    /// `url` the way ``RedirectFollower`` resolves it.
    private static func redirectsToLogout(_ response: HTTPResponse, from url: URL?) -> Bool {
        guard (300...399).contains(response.statusCode),
              let location = response.headers.first(where: { $0.key.lowercased() == "location" })?.value,
              let target = URL(string: location, relativeTo: url)?.absoluteURL else { return false }
        return LogoutPath.isLogout(target)
    }

    private static func retryAfter(in response: HTTPResponse) -> Duration? {
        guard let raw = response.headers.first(where: { $0.key.lowercased() == "retry-after" })?.value,
              let seconds = Int(raw.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
        return .seconds(seconds)
    }

    /// Pasted cookies first, with any the server has since set replacing those of the same name.
    private static func merge(pasted: String?, jar: String?) -> String? {
        func pairs(_ header: String?) -> [(name: String, text: String)] {
            (header ?? "").split(separator: ";").compactMap { part in
                let text = part.trimmingCharacters(in: .whitespaces)
                guard let equals = text.firstIndex(of: "=") else { return nil }
                return (String(text[..<equals]), text)
            }
        }
        let fresh = pairs(jar)
        let freshNames = Set(fresh.map(\.name))
        let merged = pairs(pasted).filter { !freshNames.contains($0.name) } + fresh
        return merged.isEmpty ? nil : merged.map(\.text).joined(separator: "; ")
    }

    /// Replaces the request's cookie header and each cookie value in it. Values under 4 characters are kept.
    private static func redact(_ text: String, request: URLRequest) -> String {
        guard let header = request.value(forHTTPHeaderField: "Cookie") else { return text }
        var secrets = [header]
        secrets.append(contentsOf: header.split(separator: ";").compactMap { pair in
            pair.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
        })
        var result = text
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 4 {
            result = result.replacingOccurrences(of: secret, with: "[redacted]")
        }
        return result
    }
}

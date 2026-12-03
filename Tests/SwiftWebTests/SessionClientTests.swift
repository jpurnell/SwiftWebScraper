import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftWeb

@Suite("SessionClient", .timeLimit(.minutes(1)))
struct SessionClientTests {
    private let canary = "sid=SUPERSECRET"

    private func limiter(clock: FakeClock = FakeClock(), threshold: Int = 5) throws -> RateLimiter {
        var configuration = RateLimiter.Configuration()
        configuration.failureThreshold = threshold
        return try RateLimiter(configuration, clock: clock, jitterSource: FixedJitter(value: 0.5))
    }

    private func makeClient(
        transport: StubTransport,
        authenticator: (any Authenticator)? = nil,
        cache: (any ResponseCaching)? = nil,
        clock: FakeClock = FakeClock(),
        maxRetries: Int = 3,
        threshold: Int = 5,
        policy: CrossHostRedirectPolicy = .refuse,
        contact: String? = nil
    ) throws -> SessionClient {
        SessionClient(
            authenticator: authenticator,
            limiter: try limiter(clock: clock, threshold: threshold),
            cache: cache,
            contact: contact,
            maxRetries: maxRetries,
            crossHostRedirects: policy,
            transport: transport,
            resolver: publicResolver
        )
    }

    private func cookieAuth(_ host: String = "a.example") -> CookieHeaderAuthenticator {
        CookieHeaderAuthenticator(host: host, cookieHeader: Secret(canary))
    }

    // MARK: golden path

    @Test("An authenticated GET carries the cookie, is cached, and the second fetch makes no request")
    func goldenPath() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let transport = StubTransport()
        let client = try makeClient(transport: transport, authenticator: cookieAuth(), cache: FileResponseCache(directory: dir.url))
        let target = secureURL("a.example", "/page")
        let first = try await client.fetch(url: target)
        let second = try await client.fetch(url: target)
        #expect(first.body == Data("ok".utf8))
        #expect(second.body == Data("ok".utf8))
        #expect(await transport.requests.count == 1)
        #expect(await transport.header("Cookie", onRequest: 0) == canary)
    }

    @Test("Without an authenticator no Cookie header is sent, and http is allowed")
    func anonymous() async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport)
        _ = try await client.fetch(url: plainURL("a.example", "/page"))
        #expect(await transport.header("Cookie", onRequest: 0) == nil)
    }

    // MARK: SSRF guard stays on, with credentials set

    @Test("Private, loopback, mapped and badly-schemed URLs are refused and nothing is sent", arguments: [
        "https://127.0.0.1/", "https://10.0.0.5/", "https://169.254.169.254/latest/meta-data",
        "https://[::1]/", "https://[::ffff:10.0.0.5]/", "https://localhost/", "https://rebind.example/",
        "ftp://a.example/", "file:///etc/passwd"
    ])
    func refusesUnsafe(_ text: String) async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        let target = try #require(URL(string: text))
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: target) }
        #expect(await transport.requests.isEmpty)
    }

    @Test("A redirect into the private network is refused before it is requested")
    func refusesPrivateRedirect() async throws {
        let location = plainURL("169.254.169.254", "/latest/meta-data").absoluteString
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 302, headers: ["Location": location]) }])
        let client = try makeClient(transport: transport, authenticator: cookieAuth(), policy: .followUnauthenticated)
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example", "/go")) }
        #expect(await transport.requests.count == 1)
    }

    // MARK: https only with an authenticator

    @Test("With an authenticator an http URL is refused and nothing is sent")
    func httpRefused() async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: plainURL("a.example", "/page")) }
        #expect(await transport.requests.isEmpty)
    }

    @Test("With an authenticator, a redirect that downgrades to http is refused too")
    func downgradeRefused() async throws {
        let location = plainURL("a.example", "/insecure").absoluteString
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 302, headers: ["Location": location]) }])
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example", "/go")) }
        #expect(await transport.requests.count == 1)
    }

    // MARK: credential scoping

    @Test("Credentials are not sent to a different host", arguments: ["b.example", "sub.a.example"])
    func noCredentialsElsewhere(_ host: String) async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        _ = try await client.fetch(url: secureURL(host, "/page"))
        #expect(await transport.header("Cookie", onRequest: 0) == nil)
    }

    @Test("The client does not even ask the authenticator about another host")
    func authenticatorNotAskedElsewhere() async throws {
        let spy = SpyAuthenticator(host: "a.example", cookie: canary)
        let client = try makeClient(transport: StubTransport(), authenticator: spy)
        _ = try await client.fetch(url: secureURL("b.example", "/page"))
        #expect(await spy.authenticateCalls == 0)
        _ = try await client.fetch(url: secureURL("a.example", "/page"))
        #expect(await spy.authenticateCalls == 1)
    }

    @Test("By default a redirect from the credentialed host to another host is refused, and the second request is never made")
    func refusesCrossHostRedirect() async throws {
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 302, headers: ["Location": secureURL("b.example", "/landing").absoluteString]) }])
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example", "/go")) }
        #expect(await transport.hosts() == ["a.example"])
    }

    @Test("When configured to follow, the next hop is sent without the credentials")
    func followsUnauthenticated() async throws {
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 302, headers: ["Location": secureURL("b.example", "/landing").absoluteString]) },
            { _ in HTTPResponse(statusCode: 200, body: Data("landed".utf8)) }
        ])
        let client = try makeClient(transport: transport, authenticator: cookieAuth(), policy: .followUnauthenticated)
        let response = try await client.fetch(url: secureURL("a.example", "/go"))
        #expect(response.body == Data("landed".utf8))
        #expect(await transport.header("Cookie", onRequest: 0) == canary)
        #expect(await transport.header("Cookie", onRequest: 1) == nil)
    }

    @Test("A redirect back to the credentialed host sends them again")
    func credentialsReturn() async throws {
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 302, headers: ["Location": secureURL("b.example", "/hop").absoluteString]) },
            { _ in HTTPResponse(statusCode: 302, headers: ["Location": secureURL("a.example", "/back").absoluteString]) },
            { _ in HTTPResponse(statusCode: 200) }
        ])
        let client = try makeClient(transport: transport, authenticator: cookieAuth(), policy: .followUnauthenticated)
        _ = try await client.fetch(url: secureURL("a.example", "/go"))
        #expect(await transport.header("Cookie", onRequest: 1) == nil)
        #expect(await transport.header("Cookie", onRequest: 2) == canary)
    }

    @Test("A redirect within the credentialed host keeps the credentials")
    func sameHostRedirect() async throws {
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 302, headers: ["Location": "/next"]) },
            { _ in HTTPResponse(statusCode: 200) }
        ])
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        _ = try await client.fetch(url: secureURL("a.example", "/go"))
        #expect(await transport.header("Cookie", onRequest: 1) == canary)
    }

    // MARK: cookie jar

    @Test("A Set-Cookie from a response is replayed to the same host and not to another")
    func jarReplays() async throws {
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 200, headers: ["Set-Cookie": "tracker=t1; Path=/"]) }])
        let client = try makeClient(transport: transport)
        _ = try await client.fetch(url: secureURL("a.example", "/one"))
        _ = try await client.fetch(url: secureURL("a.example", "/two"))
        _ = try await client.fetch(url: secureURL("b.example", "/three"))
        #expect(await transport.header("Cookie", onRequest: 0) == nil)
        #expect(await transport.header("Cookie", onRequest: 1) == "tracker=t1")
        #expect(await transport.header("Cookie", onRequest: 2) == nil)
    }

    @Test("A cookie the server sets replaces a pasted cookie of the same name, and the rest are kept")
    func jarOverridesPasted() async throws {
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 200, headers: ["Set-Cookie": "sid=rotated"]) }])
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret("sid=old; theme=dark"))
        let client = try makeClient(transport: transport, authenticator: auth)
        _ = try await client.fetch(url: secureURL("a.example", "/one"))
        _ = try await client.fetch(url: secureURL("a.example", "/two"))
        #expect(await transport.header("Cookie", onRequest: 1) == "theme=dark; sid=rotated")
    }

    // MARK: pacing, retries, circuit

    @Test("Consecutive requests to one host are spaced by the limiter")
    func spaced() async throws {
        let clock = FakeClock()
        let client = try makeClient(transport: StubTransport(), clock: clock)
        _ = try await client.fetch(url: secureURL("a.example", "/1"))
        _ = try await client.fetch(url: secureURL("a.example", "/2"))
        #expect(await clock.sleepsMs == [2_000])
    }

    @Test("A 429 is retried after the server's Retry-After, then succeeds")
    func retriesAfter429() async throws {
        let clock = FakeClock()
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 429, headers: ["Retry-After": "20"]) },
            { _ in HTTPResponse(statusCode: 200, body: Data("ok".utf8)) }
        ])
        let client = try makeClient(transport: transport, clock: clock)
        let response = try await client.fetch(url: secureURL("a.example", "/p"))
        #expect(response.statusCode == 200)
        #expect(await transport.requests.count == 2)
        #expect(await clock.elapsedMs() == 20_000)
    }

    @Test("Retries are bounded, and the last response is returned and not cached")
    func retriesBounded() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 503))
        let client = try makeClient(transport: transport, cache: FileResponseCache(directory: dir.url), maxRetries: 2)
        let response = try await client.fetch(url: secureURL("a.example", "/p"))
        #expect(response.statusCode == 503)
        #expect(await transport.requests.count == 3)
        #expect(try FileResponseCache(directory: dir.url).cached(for: secureURL("a.example", "/p")) == nil)
    }

    @Test("The circuit breaker stops a failing host from being hammered")
    func circuitStops() async throws {
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 503))
        let client = try makeClient(transport: transport, maxRetries: 10, threshold: 3)
        await #expect(throws: WebError.circuitOpen(host: "a.example", consecutiveFailures: 3)) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
        #expect(await transport.requests.count == 3)
    }

    @Test("A request that throws counts as a failure and frees its slot")
    func throwingRequestRecorded() async throws {
        struct Boom: Error {}
        let transport = StubTransport(script: [{ _ in throw Boom() }, { _ in throw Boom() }])
        let client = try makeClient(transport: transport, threshold: 2)
        for _ in 0..<2 {
            await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example", "/p")) }
        }
        await #expect(throws: WebError.circuitOpen(host: "a.example", consecutiveFailures: 2)) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
    }

    // MARK: expired sessions

    @Test("A 401 makes the client ask the authenticator to refresh; if it cannot, the fetch fails with an authentication error")
    func unauthorizedNoRefresh() async throws {
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 401))
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        await #expect(throws: WebError.authenticationFailed(reason: "the server rejected the credentials (HTTP 401) and they cannot be refreshed")) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("When the authenticator refreshes, the request is retried once")
    func unauthorizedRefreshes() async throws {
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 401) },
            { _ in HTTPResponse(statusCode: 200, body: Data("in".utf8)) }
        ])
        let spy = SpyAuthenticator(host: "a.example", cookie: canary, refreshes: true)
        let client = try makeClient(transport: transport, authenticator: spy)
        let response = try await client.fetch(url: secureURL("a.example", "/p"))
        #expect(response.body == Data("in".utf8))
        #expect(await spy.refreshCalls == 1)
        #expect(await spy.authenticateCalls == 2)
    }

    @Test("A refresh does not use up a retry: it works even when retries are off")
    func refreshWithoutRetries() async throws {
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 401) }, { _ in HTTPResponse(statusCode: 200) }])
        let spy = SpyAuthenticator(host: "a.example", cookie: canary, refreshes: true)
        let client = try makeClient(transport: transport, authenticator: spy, maxRetries: 0)
        #expect(try await client.fetch(url: secureURL("a.example", "/p")).statusCode == 200)
    }

    @Test("Only one refresh is attempted per hop")
    func singleRefresh() async throws {
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 401))
        let spy = SpyAuthenticator(host: "a.example", cookie: canary, refreshes: true)
        let client = try makeClient(transport: transport, authenticator: spy)
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example", "/p")) }
        #expect(await spy.refreshCalls == 1)
        #expect(await transport.requests.count == 2)
    }

    @Test("A 401 from a host with no credentials is just a response")
    func unauthorizedElsewhere() async throws {
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 401))
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        let response = try await client.fetch(url: secureURL("b.example", "/p"))
        #expect(response.statusCode == 401)
    }

    // MARK: user agent

    @Test("With no contact the User-Agent is only the tool and its version")
    func userAgentWithoutContact() async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport)
        _ = try await client.fetch(url: secureURL("a.example"))
        let agent = try #require(await transport.header("User-Agent", onRequest: 0))
        #expect(agent == SessionClient.identifier)
        #expect(client.userAgent == agent)
        #expect(agent.hasPrefix("SwiftWeb/"))
    }

    @Test("The default User-Agent carries nothing that could identify a person")
    func userAgentAnonymous() async throws {
        let client = try makeClient(transport: StubTransport())
        let agent = client.userAgent
        for marker in ["(", ")", "@", "+", "http", "://", " "] {
            #expect(!agent.contains(marker), "default User-Agent contains \(marker)")
        }
        let version = String(agent.dropFirst("SwiftWeb/".count))
        #expect(version.allSatisfy { $0.isNumber || $0 == "." })
        #expect(version.split(separator: ".").count == 3)
    }

    @Test("A caller-chosen contact is added as (+contact), and only then")
    func userAgentWithContact() async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport, contact: "crawler-info-page")
        _ = try await client.fetch(url: secureURL("a.example"))
        #expect(await transport.header("User-Agent", onRequest: 0) == "\(SessionClient.identifier) (+crawler-info-page)")
    }

    @Test("An empty or whitespace-only contact is treated as no contact")
    func emptyContact() throws {
        #expect(try makeClient(transport: StubTransport(), contact: "").userAgent == SessionClient.identifier)
        #expect(try makeClient(transport: StubTransport(), contact: "  \t ").userAgent == SessionClient.identifier)
    }

    @Test("Control characters in the contact cannot inject a header")
    func contactSanitised() async throws {
        let transport = StubTransport()
        let client = try makeClient(transport: transport, contact: "info-page\r\nX-Evil: 1")
        _ = try await client.fetch(url: secureURL("a.example"))
        let agent = try #require(await transport.header("User-Agent", onRequest: 0))
        #expect(!agent.contains("\r") && !agent.contains("\n"))
        #expect(await transport.header("X-Evil", onRequest: 0) == nil)
    }

    @Test("The only headers the client adds are User-Agent, and Cookie when there is something to send")
    func noIdentifyingHeaders() async throws {
        let plain = StubTransport()
        _ = try await makeClient(transport: plain).fetch(url: secureURL("a.example"))
        let plainHeaders = await plain.requests.first?.allHTTPHeaderFields ?? [:]
        #expect(Set(plainHeaders.keys) == ["User-Agent"])

        let signedIn = StubTransport()
        _ = try await makeClient(transport: signedIn, authenticator: cookieAuth()).fetch(url: secureURL("a.example"))
        let signedHeaders = await signedIn.requests.first?.allHTTPHeaderFields ?? [:]
        #expect(Set(signedHeaders.keys) == ["User-Agent", "Cookie"])
        #expect(signedHeaders["Cookie"] == canary)
        #expect(signedHeaders["User-Agent"] == SessionClient.identifier)
    }

    // MARK: no secret leaks

    @Test("No error from any failure path contains the credential")
    func errorsCarryNoSecret() async throws {
        struct Leaky: Error, CustomStringConvertible {
            let description: String
        }
        let location = secureURL("b.example").absoluteString
        let cases: [(String, [StubTransport.Reply], URL, CrossHostRedirectPolicy)] = [
            ("transport error", [{ request in throw Leaky(description: "reset while sending \(request.value(forHTTPHeaderField: "Cookie") ?? "")") }], secureURL("a.example"), .refuse),
            ("401", [{ _ in HTTPResponse(statusCode: 401) }], secureURL("a.example"), .refuse),
            ("cross-host redirect", [{ _ in HTTPResponse(statusCode: 302, headers: ["Location": location]) }], secureURL("a.example"), .refuse),
            ("http", [], plainURL("a.example"), .refuse),
            ("private", [], secureURL("127.0.0.1"), .refuse)
        ]
        for (label, script, url, policy) in cases {
            let client = try makeClient(transport: StubTransport(script: script), authenticator: cookieAuth(), policy: policy)
            do {
                _ = try await client.fetch(url: url)
                Issue.record("\(label): expected a throw")
            } catch {
                for text in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                    #expect(!text.contains("SUPERSECRET"), "\(label) leaked the credential")
                }
            }
        }
    }

    @Test("A transport error is wrapped as a network error with the credential removed")
    func transportErrorRedacted() async throws {
        struct Leaky: Error, CustomStringConvertible {
            let description: String
        }
        let transport = StubTransport(script: [{ request in throw Leaky(description: "reset: \(request.value(forHTTPHeaderField: "Cookie") ?? "")") }])
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        do {
            _ = try await client.fetch(url: secureURL("a.example"))
            Issue.record("expected a throw")
        } catch let error as WebError {
            guard case .networkError(_, let underlying) = error else {
                Issue.record("expected networkError, got \(error)")
                return
            }
            #expect(underlying.contains("reset"))
            #expect(!underlying.contains("SUPERSECRET"))
        }
    }

    @Test("A cookie value is removed from an error even when the error quotes only the value, not the whole header")
    func valueAloneRedacted() async throws {
        struct Leaky: Error, CustomStringConvertible {
            let description: String
        }
        let transport = StubTransport(script: [{ _ in throw Leaky(description: "rejected token SUPERSECRET at gateway") }])
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret("sid=SUPERSECRET; theme=dark"))
        let client = try makeClient(transport: transport, authenticator: auth)
        do {
            _ = try await client.fetch(url: secureURL("a.example"))
            Issue.record("expected a throw")
        } catch let error as WebError {
            guard case .networkError(_, let underlying) = error else {
                Issue.record("expected networkError, got \(error)")
                return
            }
            #expect(underlying == "rejected token [redacted] at gateway")
        }
    }

    @Test("The client's own description and dump do not contain the credential")
    func clientRedacted() throws {
        let client = try makeClient(transport: StubTransport(), authenticator: cookieAuth())
        #expect(!String(describing: client).contains("SUPERSECRET"))
        #expect(!String(reflecting: client).contains("SUPERSECRET"))
        var dumped = ""
        dump(client, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
    }

    @Test("A failing authenticator surfaces its error and nothing is sent")
    func authenticatorFailure() async throws {
        struct Failing: Authenticator {
            let host = "a.example"
            func authenticate(_ request: inout URLRequest) async throws {
                throw WebError.authenticationFailed(reason: "session expired")
            }
            func refresh() async throws -> Bool { false }
        }
        let transport = StubTransport()
        let client = try makeClient(transport: transport, authenticator: Failing())
        await #expect(throws: WebError.authenticationFailed(reason: "session expired")) {
            _ = try await client.fetch(url: secureURL("a.example"))
        }
        #expect(await transport.requests.isEmpty)
    }

    // MARK: cache

    @Test("Only successful responses are cached")
    func onlySuccessCached() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 404) }, { _ in HTTPResponse(statusCode: 200) }])
        let client = try makeClient(transport: transport, cache: FileResponseCache(directory: dir.url))
        let target = secureURL("a.example", "/page")
        #expect(try await client.fetch(url: target).statusCode == 404)
        #expect(try await client.fetch(url: target).statusCode == 200)
        #expect(await transport.requests.count == 2)
    }

    @Test("Cached responses on disk hold no session cookie")
    func cacheHoldsNoSession() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 200, headers: ["Set-Cookie": "sid=SUPERSECRET"], body: Data("page".utf8)))
        let client = try makeClient(transport: transport, authenticator: cookieAuth(), cache: FileResponseCache(directory: dir.url))
        _ = try await client.fetch(url: secureURL("a.example", "/page"))
        let files = try FileManager.default.contentsOfDirectory(at: dir.url, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        for file in files { #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("SUPERSECRET")) }
    }

    @Test("A cache that cannot be written fails the fetch loudly instead of crawling uncached")
    func cacheWriteFailure() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let blocker = dir.url.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let client = try makeClient(transport: StubTransport(), cache: FileResponseCache(directory: blocker))
        await #expect(throws: WebError.self) { _ = try await client.fetch(url: secureURL("a.example")) }
    }

    // MARK: crawl

    @Test("A crawl re-run makes no requests for pages already fetched")
    func crawlResumes() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...3).map { secureURL("a.example", "/p\($0)") }
        let stateFile = dir.url.appendingPathComponent("state.json")
        let cache = FileResponseCache(directory: dir.url.appendingPathComponent("cache"))

        let first = StubTransport()
        let firstReport = try await makeClient(transport: first, cache: cache).crawl(urls, stateFile: stateFile) { _, _ in }
        #expect(firstReport.fetched == 3)
        #expect(await first.requests.count == 3)

        let second = StubTransport()
        let secondReport = try await makeClient(transport: second, cache: cache).crawl(urls, stateFile: stateFile) { _, _ in }
        #expect(secondReport.fetched == 0)
        #expect(secondReport.skipped == 3)
        #expect(await second.requests.isEmpty)
    }

    @Test("An interrupted crawl resumes with the pages it had not reached")
    func crawlInterrupted() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...4).map { secureURL("a.example", "/p\($0)") }
        let stateFile = dir.url.appendingPathComponent("state.json")

        struct Stop: Error {}
        let first = StubTransport()
        await #expect(throws: Stop.self) {
            _ = try await makeClient(transport: first).crawl(urls, stateFile: stateFile) { url, _ in
                if url == urls[2] { throw Stop() }
            }
        }
        let second = StubTransport()
        let report = try await makeClient(transport: second).crawl(urls, stateFile: stateFile) { _, _ in }
        #expect(report.skipped == 2)
        #expect(report.fetched == 2)
        #expect(await second.hosts().count == 2)
    }

    @Test("A failed page is recorded and the crawl continues")
    func crawlRecordsFailures() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...3).map { secureURL("a.example", "/p\($0)") }
        let stateFile = dir.url.appendingPathComponent("state.json")
        let transport = StubTransport(script: [
            { _ in HTTPResponse(statusCode: 200) }, { _ in HTTPResponse(statusCode: 404) }, { _ in HTTPResponse(statusCode: 200) }
        ])
        let report = try await makeClient(transport: transport).crawl(urls, stateFile: stateFile) { _, _ in }
        #expect(report.fetched == 2)
        #expect(report.failed == 1)
        let state = try CrawlState.load(from: stateFile)
        #expect(state.failed[urls[1]] == "status 404")
        #expect(state.pending.isEmpty)
    }

    @Test("A crawl halts when the circuit opens, and reports it")
    func crawlHalts() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...6).map { secureURL("a.example", "/p\($0)") }
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 500))
        let report = try await makeClient(transport: transport, maxRetries: 0, threshold: 2)
            .crawl(urls, stateFile: dir.url.appendingPathComponent("state.json")) { _, _ in }
        #expect(report.halted)
        #expect(await transport.requests.count == 2)
        #expect(report.fetched == 0)
    }

    @Test("A crawl stops with the authentication error when the session is rejected")
    func crawlAuthFailure() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...3).map { secureURL("a.example", "/p\($0)") }
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 401))
        let client = try makeClient(transport: transport, authenticator: cookieAuth())
        await #expect(throws: WebError.self) {
            _ = try await client.crawl(urls, stateFile: dir.url.appendingPathComponent("state.json")) { _, _ in }
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("A crawl of no URLs does nothing")
    func crawlEmpty() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let transport = StubTransport()
        let report = try await makeClient(transport: transport)
            .crawl([], stateFile: dir.url.appendingPathComponent("state.json")) { _, _ in }
        #expect(report == CrawlReport())
        #expect(await transport.requests.isEmpty)
    }
}

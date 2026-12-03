import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftWeb

/// An authenticated client must never follow a redirect to a logout page: reaching one by GET with the
/// session cookie can end the session on the server. A site that rejects a
/// cookie may answer with `302 Location: /logout?...`.
@Suite("Logout redirects", .timeLimit(.minutes(1)))
struct LogoutRedirectTests {
    private let canary = "sid=SUPERSECRETVALUE"

    private func makeClient(
        transport: StubTransport,
        authenticator: (any Authenticator)? = nil,
        threshold: Int = 5
    ) throws -> SessionClient {
        var configuration = RateLimiter.Configuration()
        configuration.failureThreshold = threshold
        return SessionClient(
            authenticator: authenticator,
            limiter: try RateLimiter(configuration, clock: FakeClock(), jitterSource: FixedJitter(value: 0.5)),
            cache: nil,
            contact: nil,
            transport: transport,
            resolver: publicResolver
        )
    }

    private func auth() -> CookieHeaderAuthenticator {
        CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret(canary))
    }

    private func redirect(to location: String, status: Int = 302) -> StubTransport.Reply {
        { _ in HTTPResponse(statusCode: status, headers: ["Location": location]) }
    }

    private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }

    // MARK: the matcher

    @Test("A path segment that names a logout is recognised, in any spelling the owner listed",
          arguments: [
            "/logout", "/signout", "/sign-out", "/log-out", "/logoff", "/sign_out",
            "/LogOut", "/LOGOUT", "/Sign-Out", "/account/logout", "/a/b/signout/",
            "/logout.php", "/logout?redirect=/somewhere", "/logout/"
          ])
    func recognises(_ path: String) throws {
        #expect(LogoutPath.isLogout(try url("https://a.example\(path)")))
    }

    @Test("A percent-encoded spelling is decoded before it is judged",
          arguments: ["/%6Cogout", "/log%6Fut", "/sign%2Dout", "/%4Cogout", "/%256Cogout", "/account/log%6Fff"])
    func recognisesEncoded(_ path: String) throws {
        #expect(LogoutPath.isLogout(try url("https://a.example\(path)")))
    }

    @Test("Look-alike paths are not logouts",
          arguments: [
            "/", "/login", "/logging", "/blogout-stories", "/catalogout", "/logoutline", "/signature",
            "/signing-out-of-office", "/about/logs", "/news/biologoff", "/shop/signoutlet", "/logo",
            "/abcdef-logout", "/no.logout", "/user.signout"
          ])
    func ignoresLookAlikes(_ path: String) throws {
        #expect(!LogoutPath.isLogout(try url("https://a.example\(path)")))
    }

    @Test("Only the path is judged: a logout in the query or fragment does not make a page a logout")
    func queryIsNotThePath() throws {
        #expect(!LogoutPath.isLogout(try url("https://a.example/page?redirect=/logout")))
        #expect(!LogoutPath.isLogout(try url("https://a.example/page#logout")))
    }

    // MARK: the client

    @Test("An authenticated client does not follow a redirect to a logout, and the logout URL is never requested",
          arguments: ["/logout?redirect=/some-page", "/signout", "/sign-out", "/log-out",
                      "/logoff", "/sign_out", "/LOGOUT", "/%6Cogout"])
    func notFollowed(_ target: String) async throws {
        let transport = StubTransport(script: [redirect(to: target)])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.fetch(url: secureURL("a.example", "/some-page"))
        }
        #expect(await transport.requests.count == 1)
        let requested = await transport.requests.compactMap { $0.url?.path.lowercased() }
        #expect(!requested.contains { $0.contains("logout") || $0.contains("signout") })
    }

    @Test("An absolute Location to a logout on the credentialed host is not followed either")
    func absoluteLocation() async throws {
        let transport = StubTransport(script: [redirect(to: "https://a.example/logout?x=1")])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("Every redirect status is covered, matching what RedirectFollower treats as one", arguments: [300, 301, 302, 303, 307, 308, 399])
    func everyRedirectStatus(_ status: Int) async throws {
        let transport = StubTransport(script: [redirect(to: "/logout", status: status)])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("The Location header is found whatever the case of its name", arguments: ["location", "LOCATION", "Location"])
    func headerCase(_ name: String) async throws {
        let transport = StubTransport(script: [{ _ in HTTPResponse(statusCode: 302, headers: [name: "/logout"]) }])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.fetch(url: secureURL("a.example", "/p"))
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("A redirect from a logout path to the same logout path is not a normal hop: it throws, never loops")
    func sameLogoutPath() async throws {
        let transport = StubTransport(script: [redirect(to: "/logout")])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.fetch(url: secureURL("a.example", "/logout"))
        }
        #expect(await transport.requests.count == 1)
    }

    @Test("A look-alike redirect target is still followed",
          arguments: ["/blogout-stories", "/catalogout", "/login", "/logoutline"])
    func lookAlikeFollowed(_ target: String) async throws {
        let transport = StubTransport(script: [
            redirect(to: target),
            { _ in HTTPResponse(statusCode: 200, body: Data("landed".utf8)) }
        ])
        let client = try makeClient(transport: transport, authenticator: auth())
        let response = try await client.fetch(url: secureURL("a.example", "/p"))
        #expect(response.body == Data("landed".utf8))
        #expect(await transport.requests.count == 2)
    }

    @Test("An anonymous client keeps its existing behaviour and follows the redirect")
    func anonymousFollows() async throws {
        let transport = StubTransport(script: [
            redirect(to: "/logout?x=1"),
            { _ in HTTPResponse(statusCode: 200, body: Data("bye".utf8)) }
        ])
        let client = try makeClient(transport: transport)
        let response = try await client.fetch(url: secureURL("a.example", "/p"))
        #expect(response.body == Data("bye".utf8))
        #expect(await transport.requests.count == 2)
    }

    @Test("The error names the host and carries no URL, query string, page name or cookie")
    func errorTextIsClean() async throws {
        let transport = StubTransport(script: [redirect(to: "/logout?redirect=/private-page")])
        let client = try makeClient(transport: transport, authenticator: auth())
        do {
            _ = try await client.fetch(url: secureURL("a.example", "/private-page"))
            Issue.record("expected sessionEnded")
        } catch let error as WebError {
            let texts = [error.localizedDescription, String(describing: error), String(reflecting: error)]
            for text in texts {
                #expect(text.contains("a.example"))
                #expect(!text.contains("private-page"))
                #expect(!text.contains("2000-25th"))
                #expect(!text.contains("redirect="))
                #expect(!text.contains("/logout"))
                #expect(!text.contains("SUPERSECRETVALUE"))
            }
            #expect(error.localizedDescription.contains("end the session"))
        }
    }

    @Test("It counts as a failure for the circuit breaker, so a run of them stops the host")
    func breakerCounts() async throws {
        let transport = StubTransport(fallback: HTTPResponse(statusCode: 302, headers: ["Location": "/logout"]))
        let client = try makeClient(transport: transport, authenticator: auth(), threshold: 3)
        for index in 1...3 {
            await #expect(throws: WebError.sessionEnded(host: "a.example")) {
                _ = try await client.fetch(url: secureURL("a.example", "/p\(index)"))
            }
        }
        await #expect(throws: WebError.circuitOpen(host: "a.example", consecutiveFailures: 3)) {
            _ = try await client.fetch(url: secureURL("a.example", "/p4"))
        }
        #expect(await transport.requests.count == 3)
    }

    @Test("A crawl stops at once when the site ends the session, and the page stays pending")
    func crawlStops() async throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let urls = (1...3).map { secureURL("a.example", "/p\($0)") }
        let stateFile = dir.url.appendingPathComponent("state.json")
        let transport = StubTransport(script: [redirect(to: "/logout")])
        let client = try makeClient(transport: transport, authenticator: auth())
        await #expect(throws: WebError.sessionEnded(host: "a.example")) {
            _ = try await client.crawl(urls, stateFile: stateFile) { _, _ in }
        }
        #expect(await transport.requests.count == 1)
        let state = try CrawlState.load(from: stateFile)
        #expect(state.pending == urls)
        #expect(state.failed.isEmpty)
        #expect(state.completed.isEmpty)
    }

    @Test("The error cases are equatable and describe themselves")
    func errorShape() {
        #expect(WebError.sessionEnded(host: "a.example") == WebError.sessionEnded(host: "a.example"))
        #expect(WebError.sessionEnded(host: "a.example") != WebError.sessionEnded(host: "b.example"))
        #expect(WebError.sessionEnded(host: "b.example").localizedDescription.contains("b.example"))
    }
}

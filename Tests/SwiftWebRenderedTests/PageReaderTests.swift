#if canImport(WebKit)
import Foundation
import Testing
import WebKit
@testable import SwiftWebRendered

/// No test here touches the network: page content is supplied as a string with a base URL.
@MainActor
@Suite("PageReader", .serialized)
struct PageReaderTests {
    private func request(
        _ script: String,
        arguments: [String: String] = [:],
        cookies: [PageCookie] = [],
        timeout: Duration = .seconds(10),
        poll: Duration = .milliseconds(100),
        appLinks: AppLinkPolicy = .refuse
    ) throws -> PageRequest {
        PageRequest(
            url: try #require(URL(string: "https://example.com/private-path?token=abc123")),
            script: script, arguments: arguments, policy: HostPolicy(allowing: ["example.com"]),
            cookies: cookies, timeout: timeout, pollInterval: poll, appLinks: appLinks
        )
    }

    private func failure(_ request: PageRequest, html: String) async -> RenderError? {
        do {
            _ = try await PageReader().read(request, html: html)
            return nil
        } catch {
            return error as? RenderError
        }
    }

    @Test("returns what appears after the page has run for a while")
    func validationTrace() async throws {
        let html = """
        <body><script>setTimeout(() => { document.body.innerHTML = '<p id="v">42</p>'; }, 1500);</script></body>
        """
        let script = "return document.getElementById('v')?.textContent ?? null;"
        let result = try await PageReader().read(try request(script, poll: .seconds(1)), html: html)
        #expect(result == "42")
    }

    @Test("passes arguments to the script")
    func arguments() async throws {
        let result = try await PageReader().read(try request("return code;", arguments: ["code": "Ab_1"]), html: "<p></p>")
        #expect(result == "Ab_1")
    }

    @Test("times out when the script never has a result")
    func timesOut() async throws {
        let error = await failure(try request("return null;", timeout: .milliseconds(600)), html: "<p></p>")
        #expect(error == .timedOut)
    }

    @Test("times out when the script never returns")
    func hungScript() async throws {
        let script = "return await new Promise(() => {});"
        let error = await failure(try request(script, timeout: .milliseconds(600)), html: "<p></p>")
        #expect(error == .timedOut)
    }

    /// Before the requested page commits, the view holds its initial blank document, where `document.title` is "" — a
    /// string, so a script run then would end the read with the blank page's answer. Under load the first poll can land in
    /// that window; a poll interval of a millisecond lands in it every time.
    @Test("a script never runs against the blank document the view holds before the page commits")
    func neverReadsTheBlankDocument() async throws {
        for _ in 0..<5 {
            let value = try await PageReader().read(
                try request("return document.title;", poll: .milliseconds(1)), html: "<title>kept</title>")
            #expect(value == "kept")
        }
    }

    @Test("reports a script that throws")
    func scriptThrows() async throws {
        let error = await failure(try request("throw new Error('x');"), html: "<p></p>")
        #expect(error == .scriptFailed)
    }

    @Test("reports a result that is not a string")
    func notAString() async throws {
        let error = await failure(try request("return 7;"), html: "<p></p>")
        #expect(error == .scriptFailed)
    }

    @Test("refuses a navigation to another host")
    func navigationRefused() async throws {
        let html = "<script>location.href = 'https://evil.invalid/x';</script>"
        let error = await failure(try request("return null;"), html: html)
        #expect(error == .navigationRefused(host: "evil.invalid"))
    }

    @Test("by default a page that tries to open an app is refused, like any navigation the policy does not permit", arguments: [
        ("barcelona://media?shortcode=X", "media"), ("mailto:someone@example.com", ""),
    ])
    func appLinkRefusedByDefault(_ link: String, _ host: String) async throws {
        let html = "<title>kept</title><script>location.href = '\(link)';</script>"
        let error = await failure(try request("return document.title;"), html: html)
        #expect(error == .navigationRefused(host: host))
        #expect(AppLinkPolicy.refuse == PageRequest(url: try plainAddress("example.com"), script: "", policy: HostPolicy(allowing: [])).appLinks)
    }

    @Test("when asked, a page that tries to open an app is still read: the app link is cancelled, not a failure", arguments: [
        "barcelona://media?shortcode=X", "instagram://media?id=1", "mailto:someone@example.com",
    ])
    func appLinkCancelled(_ link: String) async throws {
        let html = "<title>kept</title><script>location.href = '\(link)';</script>"
        let value = try await PageReader().read(try request("return document.title;", appLinks: .cancel), html: html)
        #expect(value == "kept")
    }

    @Test("report cancels the app link like cancel, and tells the caller its scheme and nothing else", arguments: [
        ("barcelona://media?shortcode=SECRETCODE", "barcelona"), ("MAILTO:someone@example.com", "mailto"),
    ])
    func appLinkReported(_ link: String, _ scheme: String) async throws {
        var heard: [String] = []
        let reader = PageReader(onAppLink: { heard.append($0) })
        let html = "<title>kept</title><script>location.href = '\(link)';</script>"
        let value = try await reader.read(try request("return document.title;", appLinks: .report), html: html)
        #expect(value == "kept")
        #expect(heard == [scheme])
    }

    @Test("report without a listener is cancel, and refuse and cancel never call the listener")
    func appLinkListener() async throws {
        let html = "<title>kept</title><script>location.href = 'barcelona://media';</script>"
        let quiet = try await PageReader().read(try request("return document.title;", appLinks: .report), html: html)
        #expect(quiet == "kept")
        var heard: [String] = []
        let reader = PageReader(onAppLink: { heard.append($0) })
        _ = try await reader.read(try request("return document.title;", appLinks: .cancel), html: html)
        _ = await { () async -> RenderError? in
            do { _ = try await reader.read(try request("return document.title;", appLinks: .refuse), html: html); return nil } catch { return error as? RenderError }
        }()
        #expect(heard.isEmpty)
    }

    @Test("cancelling app links does not make another web host acceptable")
    func appLinkThenWebHost() async throws {
        let html = "<script>location.href = 'barcelona://media'; setTimeout(() => { location.href = 'https://evil.invalid/x'; }, 50);</script>"
        let error = await failure(try request("return null;", appLinks: .cancel), html: html)
        #expect(error == .navigationRefused(host: "evil.invalid"))
    }

    @Test("refuses a first address outside the policy before loading")
    func firstAddressRefused() async throws {
        var outside = try request("return 'x';")
        outside.url = try plainAddress("example.com")
        let error = await failure(outside, html: "<p></p>")
        #expect(error == .navigationRefused(host: "example.com"))
    }

    @Test("stops when the task is cancelled")
    func cancellation() async throws {
        let pending = try request("return null;", timeout: .seconds(30))
        let task = Task { try await PageReader().read(pending, html: "<p></p>") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("hands the web view to the host")
    func hostSeesTheView() async throws {
        var hosted: [WKWebView] = []
        let reader = PageReader { hosted.append($0) }
        _ = try await reader.read(try request("return 'ok';"), html: "<p></p>")
        #expect(hosted.count == 1)
        #expect(hosted.first?.configuration.websiteDataStore.isPersistent == false)
    }

    @Test("gives the page only the cookies the policy permits")
    func cookies() async throws {
        var views: [WKWebView] = []
        let reader = PageReader { views.append($0) }
        let inside = PageCookie(name: "in", value: "1", domain: ".example.com")
        let outside = PageCookie(name: "out", value: "2", domain: ".evil.invalid")
        _ = try await reader.read(try request("return 'ok';", cookies: [inside, outside]), html: "<p></p>")
        let view = try #require(views.first)
        let stored = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        #expect(stored.map(\.name) == ["in"])
    }

    @Test("a failed load keeps the code and nothing from the address")
    func loadFailure() {
        let error = RenderError.loadFailure(NSError(
            domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSURLErrorFailingURLStringErrorKey: "https://example.com/private-path"]
        ))
        #expect(error == .loadFailed(code: NSURLErrorNotConnectedToInternet))
    }

    @Test("a cancelled navigation is not a failed load", arguments: [
        (NSURLErrorDomain, NSURLErrorCancelled), ("WebKitErrorDomain", 102),
    ])
    func cancelledNavigation(domain: String, code: Int) {
        #expect(RenderError.loadFailure(NSError(domain: domain, code: code)) == nil)
    }

    @Test("no error message carries the path or query")
    func messagesAreClean() {
        let errors: [RenderError] = [.navigationRefused(host: "example.com"), .loadFailed(code: -1009), .scriptFailed, .timedOut]
        for error in errors {
            let text = "\(error) \(error.localizedDescription)"
            #expect(!text.contains("private-path"))
            #expect(!text.contains("abc123"))
        }
    }

    @Test("a read can also return the cookies the page set, on permitted hosts only")
    func returnsCookies() async throws {
        let script = "document.cookie = 'seen=1; path=/'; return document.cookie.includes('seen=1') ? 'ready' : null;"
        let result = try await PageReader().readCapturingCookies(try request(script), html: "<p></p>")
        #expect(result.text == "ready")
        let cookie = try #require(result.cookies.first { $0.name == "seen" })
        #expect(cookie.value == "1")
        #expect(HostPolicy(allowing: ["example.com"]).keeping(result.cookies) == result.cookies)
    }

    @Test("the plain read is unchanged, and still returns only the script's text")
    func plainReadUnchanged() async throws {
        let text = try await PageReader().read(try request("return 'x';"), html: "<p></p>")
        #expect(text == "x")
    }
}


#endif

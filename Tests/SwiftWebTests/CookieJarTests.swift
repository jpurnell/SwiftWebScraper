import Testing
import Foundation
@testable import SwiftWeb

@Suite("CookieJar")
struct CookieJarTests {
    @Test("A cookie set by a host is returned to that host")
    func returnedToSameHost() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123; Path=/", from: secureURL("a.example", "/login"))
        #expect(await jar.cookieHeader(for: secureURL("a.example", "/page")) == "sid=abc123")
    }

    @Test("A cookie is never sent to another host, nor to a subdomain of the one that set it")
    func hostOnly() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123; Domain=a.example", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("b.example")) == nil)
        #expect(await jar.cookieHeader(for: secureURL("sub.a.example")) == nil)
        #expect(await jar.cookieHeader(for: secureURL("evil-a.example")) == nil)
    }

    @Test("Host matching ignores case")
    func hostCase() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123", from: secureURL("A.Example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == "sid=abc123")
    }

    @Test("Max-Age of zero deletes the cookie")
    func maxAgeZeroDeletes() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123", from: secureURL("a.example"))
        await jar.store(setCookie: "sid=; Max-Age=0", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == nil)
    }

    @Test("An expired cookie is not sent")
    func expiredNotSent() async {
        let jar = CookieJar()
        let start = Date(timeIntervalSince1970: 1_000_000)
        await jar.store(setCookie: "sid=abc123; Max-Age=60", from: secureURL("a.example"), now: start)
        #expect(await jar.cookieHeader(for: secureURL("a.example"), now: start.addingTimeInterval(30)) == "sid=abc123")
        #expect(await jar.cookieHeader(for: secureURL("a.example"), now: start.addingTimeInterval(61)) == nil)
    }

    @Test("An Expires date in the past deletes the cookie")
    func pastExpiresDeletes() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123", from: secureURL("a.example"))
        await jar.store(setCookie: "sid=x; Expires=Thu, 01 Jan 1970 00:00:01 GMT", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == nil)
    }

    @Test("A Secure cookie is not sent over http")
    func secureOnlyOverHTTPS() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=abc123; Secure", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: plainURL("a.example")) == nil)
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == "sid=abc123")
    }

    @Test("Path scoping: a cookie is sent only to its path and below")
    func pathScoping() async {
        let jar = CookieJar()
        await jar.store(setCookie: "p=1; Path=/app", from: secureURL("a.example", "/app/x"))
        #expect(await jar.cookieHeader(for: secureURL("a.example", "/app/page")) == "p=1")
        #expect(await jar.cookieHeader(for: secureURL("a.example", "/other")) == nil)
        #expect(await jar.cookieHeader(for: secureURL("a.example", "/application")) == nil)
    }

    @Test("A comma-joined Set-Cookie header is split without breaking Expires dates")
    func splitsCombinedHeader() async {
        let jar = CookieJar()
        await jar.store(setCookie: "a=1; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Path=/, b=2; Path=/, c=3", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == "a=1; b=2; c=3")
    }

    @Test("A later Set-Cookie replaces an earlier cookie of the same name")
    func replacesSameName() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=old", from: secureURL("a.example"))
        await jar.store(setCookie: "sid=new", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == "sid=new")
    }

    @Test("A malformed Set-Cookie is ignored")
    func malformedIgnored() async {
        let jar = CookieJar()
        await jar.store(setCookie: "no-equals-sign", from: secureURL("a.example"))
        await jar.store(setCookie: "=novalue", from: secureURL("a.example"))
        #expect(await jar.cookieHeader(for: secureURL("a.example")) == nil)
    }

    @Test("The jar can be seeded with cookies and reports whether it holds any for a host")
    func seeding() async {
        let jar = CookieJar()
        await jar.store(setCookie: "x=1", from: secureURL("a.example"))
        #expect(await jar.cookieNames(for: secureURL("a.example")) == ["x"])
        #expect(await jar.cookieNames(for: secureURL("b.example")).isEmpty)
    }

    @Test("Cookie values never appear in the jar's description or dump")
    func descriptionRedacted() async {
        let jar = CookieJar()
        await jar.store(setCookie: "sid=SUPERSECRET", from: secureURL("a.example"))
        #expect(!String(describing: jar).contains("SUPERSECRET"))
        #expect(!String(reflecting: jar).contains("SUPERSECRET"))
        var dumped = ""
        dump(jar, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
    }
}

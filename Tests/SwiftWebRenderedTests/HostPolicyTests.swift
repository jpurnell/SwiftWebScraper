import Foundation
import Testing
@testable import SwiftWebRendered

@Suite("HostPolicy")
struct HostPolicyTests {
    private let policy = HostPolicy(allowing: ["example.com"])

    @Test("permits the host and its subdomains over https", arguments: [
        "https://example.com/a", "https://www.example.com/a", "https://a.b.example.com", "https://EXAMPLE.com/",
    ])
    func permits(_ address: String) throws {
        #expect(policy.permits(try #require(URL(string: address))))
    }

    @Test("refuses everything else", arguments: [
        "https://evilexample.com/", "https://example.com.evil.net/",
        "https://user@example.com/", "https://user:pw@example.com/", "https://example.com./",
        "file:///etc/passwd", "data:text/html,hi", "about:blank", "https://evil.net/?u=example.com",
    ])
    func refuses(_ address: String) throws {
        #expect(!policy.permits(try #require(URL(string: address))))
    }

    @Test("refuses plain HTTP on an allowed host")
    func refusesPlainHTTP() throws {
        #expect(!policy.permits(try plainAddress("example.com")))
    }

    @Test("an allowed host is matched without regard to case")
    func caseOfAllowedHost() throws {
        let upper = HostPolicy(allowing: ["Example.COM"])
        #expect(upper.permits(try #require(URL(string: "https://example.com/"))))
    }

    @Test("a cookie domain is permitted when it is an allowed host or below one")
    func cookieDomains() {
        #expect(policy.permitsCookieDomain(".example.com"))
        #expect(policy.permitsCookieDomain("www.example.com"))
        #expect(!policy.permitsCookieDomain("evil.net"))
        #expect(!policy.permitsCookieDomain(".com"))
    }

    @Test("keeps only the cookies whose domain is on an allowed host or under it, with or without a leading dot")
    func keepsCookies() {
        let cookies = [
            PageCookie(name: "a", value: "1", domain: "example.com"), PageCookie(name: "b", value: "1", domain: ".example.com"),
            PageCookie(name: "c", value: "1", domain: "www.example.com"), PageCookie(name: "d", value: "1", domain: "evilexample.com"),
            PageCookie(name: "e", value: "1", domain: ".example.com.evil.net"), PageCookie(name: "f", value: "1", domain: "other.net"),
        ]
        #expect(policy.keeping(cookies).map(\.name) == ["a", "b", "c"])
        #expect(policy.keeping([]).isEmpty)
    }
}

/// An unencrypted address, built from parts: these tests only assert that it is refused.
func plainAddress(_ host: String) throws -> URL {
    var components = URLComponents()
    components.scheme = "http"
    components.host = host
    components.path = "/"
    return try #require(components.url)

}

import Foundation
import Testing
@testable import SwiftWebRendered

@Suite("PageCookie")
struct PageCookieTests {
    private let cookie = PageCookie(
        name: "sid", value: "s3cr3t-value", domain: ".example.com", path: "/",
        // Within the system's cap of about 400 days, and in whole seconds, as cookies keep it.
        expires: Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 2_592_000).rounded()), isSecure: true, isHTTPOnly: true
    )

    @Test("survives a round trip through HTTPCookie")
    func roundTrip() throws {
        let http = try #require(cookie.httpCookie)
        #expect(http.isHTTPOnly)
        #expect(http.isSecure)
        #expect(PageCookie(http) == cookie)
    }

    @Test("survives a round trip through JSON")
    func codable() throws {
        let data = try JSONEncoder().encode(cookie)
        #expect(try JSONDecoder().decode(PageCookie.self, from: data) == cookie)
    }

    @Test("never prints its value")
    func redacted() {
        var dumped = ""
        dump([cookie], to: &dumped)
        for text in [String(describing: cookie), String(reflecting: cookie), "\([cookie])", dumped] {
            #expect(!text.contains("s3cr3t"))
        }
        #expect(String(describing: cookie).contains("sid"))
    }
}

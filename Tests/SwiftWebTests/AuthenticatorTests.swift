import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftWeb

@Suite("Authenticator and credential stores")
struct AuthenticatorTests {
    private let canary = "sid=SUPERSECRET"

    @Test("The cookie authenticator sets a Cookie header on a request to its host")
    func setsCookie() async throws {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret(canary))
        var request = URLRequest(url: secureURL("a.example", "/page"))
        try await auth.authenticate(&request)
        #expect(request.value(forHTTPHeaderField: "Cookie") == canary)
    }

    @Test("It refuses to touch a request for any other host", arguments: ["b.example", "sub.a.example", "evil-a.example"])
    func refusesOtherHosts(_ other: String) async {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret(canary))
        var request = URLRequest(url: secureURL(other))
        await #expect(throws: WebError.self) { try await auth.authenticate(&request) }
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test("Host matching ignores case")
    func hostCase() async throws {
        let auth = CookieHeaderAuthenticator(host: "A.Example", cookieHeader: Secret(canary))
        var request = URLRequest(url: secureURL("a.example"))
        try await auth.authenticate(&request)
        #expect(request.value(forHTTPHeaderField: "Cookie") == canary)
        #expect(auth.host == "a.example")
    }

    @Test("A pasted header with a leading Cookie label is accepted")
    func stripsLabel() async throws {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret("Cookie: sid=abc"))
        var request = URLRequest(url: secureURL("a.example"))
        try await auth.authenticate(&request)
        #expect(request.value(forHTTPHeaderField: "Cookie") == "sid=abc")
    }

    @Test("A cookie containing a line break is refused rather than sent")
    func refusesHeaderInjection() async {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret("sid=abc\r\nX-Evil: 1"))
        var request = URLRequest(url: secureURL("a.example"))
        await #expect(throws: WebError.self) { try await auth.authenticate(&request) }
        #expect(request.value(forHTTPHeaderField: "X-Evil") == nil)
    }

    @Test("An empty cookie is an authentication error")
    func emptyCookie() async {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret("  "))
        var request = URLRequest(url: secureURL("a.example"))
        await #expect(throws: WebError.authenticationFailed(reason: "the cookie header is empty")) {
            try await auth.authenticate(&request)
        }
    }

    @Test("A pasted cookie cannot be refreshed")
    func cannotRefresh() async throws {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret(canary))
        #expect(try await auth.refresh() == false)
    }

    @Test("The authenticator's descriptions and dump do not contain the cookie")
    func authenticatorRedacted() {
        let auth = CookieHeaderAuthenticator(host: "a.example", cookieHeader: Secret(canary))
        #expect(!String(describing: auth).contains("SUPERSECRET"))
        #expect(!String(reflecting: auth).contains("SUPERSECRET"))
        var dumped = ""
        dump(auth, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
    }

    // MARK: credential store

    @Test("The in-memory store round-trips, scopes by host, and deletes")
    func inMemoryStore() async throws {
        let store: any CredentialStoring = InMemoryCredentialStore()
        #expect(try await store.load(account: "reader", host: "a.example") == nil)
        try await store.save(Secret("one"), account: "reader", host: "a.example")
        try await store.save(Secret("two"), account: "reader", host: "b.example")
        #expect(try await store.load(account: "reader", host: "a.example")?.reveal() == "one")
        #expect(try await store.load(account: "reader", host: "b.example")?.reveal() == "two")
        try await store.delete(account: "reader", host: "a.example")
        #expect(try await store.load(account: "reader", host: "a.example") == nil)
        #expect(try await store.load(account: "reader", host: "b.example")?.reveal() == "two")
    }

    @Test("Saving again replaces the earlier secret")
    func replaces() async throws {
        let store: any CredentialStoring = InMemoryCredentialStore()
        try await store.save(Secret("old"), account: "reader", host: "a.example")
        try await store.save(Secret("new"), account: "reader", host: "a.example")
        #expect(try await store.load(account: "reader", host: "a.example")?.reveal() == "new")
    }

    @Test("Deleting something that is not there is not an error")
    func deleteMissing() async throws {
        let store: any CredentialStoring = InMemoryCredentialStore()
        try await store.delete(account: "nothing", host: "a.example")
        #expect(try await store.load(account: "nothing", host: "a.example") == nil)
    }

    @Test("The store's description and dump do not list secrets")
    func storeRedacted() async throws {
        let store = InMemoryCredentialStore()
        await store.save(Secret("SUPERSECRET"), account: "reader", host: "a.example")
        #expect(!String(describing: store).contains("SUPERSECRET"))
        #expect(!String(reflecting: store).contains("SUPERSECRET"))
        var dumped = ""
        dump(store, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
    }

    @Test("A cookie authenticator can be built from a stored secret")
    func fromStore() async throws {
        let store = InMemoryCredentialStore()
        await store.save(Secret(canary), account: "reader", host: "a.example")
        let auth = try await CookieHeaderAuthenticator.loading(account: "reader", host: "a.example", from: store)
        var request = URLRequest(url: secureURL("a.example"))
        try await auth.authenticate(&request)
        #expect(request.value(forHTTPHeaderField: "Cookie") == canary)
    }

    @Test("A missing stored secret names the account and host, never a value")
    func missingStored() async {
        let store = InMemoryCredentialStore()
        await #expect(throws: WebError.authenticationFailed(reason: "no stored credential for account 'reader' on a.example")) {
            _ = try await CookieHeaderAuthenticator.loading(account: "reader", host: "a.example", from: store)
        }
    }
}

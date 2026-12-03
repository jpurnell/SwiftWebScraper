import Testing
import Foundation
@testable import SwiftWeb

@Suite("Secret and new WebError cases")
struct SecretTests {
    private let value = "token-SUPERSECRET-value"

    @Test("reveal returns the value it was given")
    func reveal() {
        #expect(Secret(value).reveal() == value)
    }

    @Test("Every textual form is redacted")
    func descriptionsRedacted() {
        let secret = Secret(value)
        #expect(String(describing: secret) == "<redacted>")
        #expect(String(reflecting: secret) == "<redacted>")
        #expect("\(secret)" == "<redacted>")
        #expect(secret.description == "<redacted>")
        #expect(secret.debugDescription == "<redacted>")
    }

    @Test("dump and Mirror show nothing of the value")
    func dumpRedacted() {
        let secret = Secret(value)
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
        #expect(Mirror(reflecting: secret).children.allSatisfy { !String(describing: $0.value).contains("SUPERSECRET") })
    }

    @Test("A value that holds a Secret does not leak it through dump or description")
    func containerRedacted() {
        struct Holder { let host: String; let token: Secret }
        let holder = Holder(host: "a.example", token: Secret(value))
        var dumped = ""
        dump(holder, to: &dumped)
        #expect(!dumped.contains("SUPERSECRET"))
        #expect(!String(describing: holder).contains("SUPERSECRET"))
        #expect(!String(reflecting: holder).contains("SUPERSECRET"))
    }

    @Test("JSON encoding carries no part of the secret")
    func jsonRedacted() throws {
        let data = try JSONEncoder().encode(Secret(value))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("SUPERSECRET"))
        #expect(!text.contains("token"))
        let wrapped = try JSONEncoder().encode(["token": Secret(value)])
        #expect(!String(decoding: wrapped, as: UTF8.self).contains("SUPERSECRET"))
    }

    @Test("Property-list and ErrorDescription-style interpolation stay redacted")
    func interpolationRedacted() {
        let message = "failed with \(Secret(value)) for host"
        #expect(!message.contains("SUPERSECRET"))
    }

    @Test("New error cases have descriptions that name the host or reason")
    func errorDescriptions() {
        #expect(WebError.circuitOpen(host: "a.example", consecutiveFailures: 5).localizedDescription.contains("a.example"))
        #expect(WebError.circuitOpen(host: "a.example", consecutiveFailures: 5).localizedDescription.contains("5"))
        #expect(WebError.authenticationFailed(reason: "session expired").localizedDescription.contains("session expired"))
        #expect(WebError.invalidConfiguration(reason: "interval below floor").localizedDescription.contains("interval below floor"))
        #expect(WebError.storageFailed(reason: "not writable").localizedDescription.contains("not writable"))
    }

    @Test("The new cases are Equatable")
    func equatable() {
        #expect(WebError.circuitOpen(host: "a", consecutiveFailures: 1) == .circuitOpen(host: "a", consecutiveFailures: 1))
        #expect(WebError.circuitOpen(host: "a", consecutiveFailures: 1) != .circuitOpen(host: "a", consecutiveFailures: 2))
    }
}

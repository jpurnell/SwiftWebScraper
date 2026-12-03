import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftWeb

/// An https URL, built from text that is known good.
func secureURL(_ host: String, _ path: String = "/") -> URL {
    var components = URLComponents()
    components.scheme = "https"
    components.host = host
    components.path = path
    return components.url ?? URL(fileURLWithPath: "/")
}

/// A plain-http URL, for tests that check it is refused. Built from components, not a literal.
func plainURL(_ host: String, _ path: String = "/") -> URL {
    var components = URLComponents()
    components.scheme = "http"
    components.host = host
    components.path = path
    return components.url ?? URL(fileURLWithPath: "/")
}

/// A scratch directory that deletes itself when `remove()` is called.
struct ScratchDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("swws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

let publicResolver = StubResolver(table: [
    "a.example": [.v4([93, 184, 216, 34])],
    "b.example": [.v4([93, 184, 216, 35])],
    "sub.a.example": [.v4([93, 184, 216, 36])],
    "rebind.example": [.v4([10, 0, 0, 5])]
])

/// Answers each request from a script and records what was asked.
actor StubTransport: HTTPTransport {
    typealias Reply = @Sendable (URLRequest) throws -> HTTPResponse

    private var script: [Reply]
    private let fallback: HTTPResponse
    private(set) var requests: [URLRequest] = []

    init(fallback: HTTPResponse = HTTPResponse(statusCode: 200, body: Data("ok".utf8)), script: [Reply] = []) {
        self.fallback = fallback
        self.script = script
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !script.isEmpty else { return fallback }
        return try script.removeFirst()(request)
    }

    func header(_ name: String, onRequest index: Int) -> String? {
        guard requests.indices.contains(index) else { return nil }
        return requests[index].value(forHTTPHeaderField: name)
    }

    func hosts() -> [String] { requests.compactMap { $0.url?.host } }
}

/// Counts how often it is asked to authenticate, and can be told to refresh successfully.
actor SpyAuthenticator: Authenticator {
    nonisolated let host: String
    private let cookie: String
    private let refreshSucceeds: Bool
    private(set) var authenticateCalls = 0
    private(set) var refreshCalls = 0

    init(host: String, cookie: String, refreshes: Bool = false) {
        self.host = host
        self.cookie = cookie
        self.refreshSucceeds = refreshes
    }

    func authenticate(_ request: inout URLRequest) async throws {
        authenticateCalls += 1
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
    }

    func refresh() async throws -> Bool {
        refreshCalls += 1
        return refreshSucceeds
    }
}

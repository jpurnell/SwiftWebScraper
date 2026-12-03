import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An HTTP response containing status code, headers, and body data.
public struct HTTPResponse: Sendable, Equatable {
    /// HTTP status code from the server response.
    public let statusCode: Int
    /// HTTP response headers keyed by header name.
    public let headers: [String: String]
    /// Raw response body data.
    public let body: Data

    /// Creates a new instance with the given status code, headers, and body.
    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// Protocol for HTTP client operations, enabling testability with mock implementations.
public protocol HTTPClientProtocol: Sendable {
    func fetch(url: URL) async throws -> HTTPResponse
}

/// Performs exactly one HTTP request and does **not** follow redirects.
///
/// This is the seam under ``SessionClient``. Redirect following, SSRF validation, rate limiting and
/// credentials all happen above it, so a transport only has to send the request it is given. A
/// transport must not follow redirects itself: doing so would carry the request, and its credentials,
/// to a host nobody checked.
public protocol HTTPTransport: Sendable {
    /// Sends one request and returns the response, including a 3xx if that is what came back.
    func send(_ request: URLRequest) async throws -> HTTPResponse
}

/// The default transport, backed by an ephemeral `URLSession` with redirects and cookies switched off.
///
/// Cookies are off because ``SessionClient`` owns them: a cookie store shared with the system could
/// send a cookie to a host ``CookieJar`` had not approved.
public struct URLSessionTransport: HTTPTransport {
    private let timeout: TimeInterval

    /// Creates a transport.
    ///
    /// - Parameter timeout: Per-request timeout in seconds. Default 30.
    public init(timeout: TimeInterval = 30) {
        self.timeout = timeout
    }

    /// Sends one request without following redirects.
    public func send(_ request: URLRequest) async throws -> HTTPResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration, delegate: RedirectRefuser(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var timed = request
        timed.timeoutInterval = timeout
        timed.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: timed)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WebError.fetchFailed(url: request.url?.absoluteString ?? "", statusCode: 0)
        }
        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let keyString = key as? String, let valueString = value as? String {
                headers[keyString] = valueString
            }
        }
        return HTTPResponse(statusCode: httpResponse.statusCode, headers: headers, body: data)
    }
}

/// Default HTTP client using URLSession.
///
/// Every request, and every redirect it is sent through, is validated with
/// ``URLValidator/validateResolvingHost(of:using:)`` before it is made. URLSession's own redirect
/// handling is switched off so ``RedirectFollower`` can do that checking.
public struct URLSessionHTTPClient: HTTPClientProtocol, Sendable {
    private let maxRedirects: Int
    private let timeout: TimeInterval

    /// Creates a new URLSession-based HTTP client.
    ///
    /// - Parameters:
    ///   - maxRedirects: The most redirects to follow. Default 5.
    ///   - timeout: Per-request timeout in seconds. Default 30.
    public init(maxRedirects: Int = 5, timeout: TimeInterval = 30) {
        self.maxRedirects = maxRedirects
        self.timeout = timeout
    }

    /// Fetch the contents of the given URL via URLSession, following only safe redirects.
    public func fetch(url: URL) async throws -> HTTPResponse {
        let timeout = self.timeout
        return try await RedirectFollower.fetch(url, maxRedirects: maxRedirects) { hop in
            try await Self.singleRequest(to: hop, timeout: timeout)
        }
    }

    private static func singleRequest(to url: URL, timeout: TimeInterval) async throws -> HTTPResponse {
        let session = URLSession(configuration: .ephemeral, delegate: RedirectRefuser(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WebError.fetchFailed(url: url.absoluteString, statusCode: 0)
        }

        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let keyStr = key as? String, let valStr = value as? String {
                headers[keyStr] = valStr
            }
        }

        return HTTPResponse(
            statusCode: httpResponse.statusCode,
            headers: headers,
            body: data
        )
    }
}

/// Answers every redirect with "do not follow", so the 3xx response comes back to the caller.
private final class RedirectRefuser: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

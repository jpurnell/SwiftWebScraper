import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Adds credentials to a request, for exactly one host.
///
/// `SessionClient` calls ``authenticate(_:)`` once per hop, and only for a hop whose host equals
/// ``host``. A redirect to any other host never reaches the authenticator, so conformers do not need
/// to defend against it, though ``CookieHeaderAuthenticator`` does anyway.
///
/// Conformers must not put credential values in errors, descriptions or logs; hold them in a ``Secret``.
public protocol Authenticator: Sendable {
    /// The one host these credentials may be sent to, in lowercase.
    var host: String { get }

    /// Adds credentials to `request`.
    ///
    /// - Throws: ``WebError/authenticationFailed(reason:)`` if the credentials cannot be applied.
    func authenticate(_ request: inout URLRequest) async throws

    /// Tries to obtain fresh credentials after the server rejected the current ones.
    ///
    /// - Returns: `true` if new credentials are now in effect and the request is worth retrying;
    ///   `false` if they cannot be recovered, such as a pasted cookie that has expired.
    func refresh() async throws -> Bool
}

/// Authenticates with a cookie header pasted from a logged-in browser session.
///
/// The cookie lasts as long as the site says, so this suits a one-off crawl. It is scoped to a single
/// host and matches it exactly: `a.example` does not cover `sub.a.example`. It cannot refresh itself.
public struct CookieHeaderAuthenticator: Authenticator {
    /// The one host the cookie may be sent to, in lowercase.
    public let host: String
    private let cookieHeader: Secret

    /// Creates an authenticator.
    ///
    /// - Parameters:
    ///   - host: The only host the cookie may be sent to.
    ///   - cookieHeader: The cookie string, such as `sid=abc; theme=dark`. A leading `Cookie:` label is removed.
    public init(host: String, cookieHeader: Secret) {
        self.host = host.lowercased()
        self.cookieHeader = cookieHeader
    }

    /// Loads the cookie from a ``CredentialStoring``.
    ///
    /// - Throws: ``WebError/authenticationFailed(reason:)`` if the store has nothing for `account` on `host`.
    public static func loading(
        account: String, host: String, from store: any CredentialStoring
    ) async throws -> CookieHeaderAuthenticator {
        guard let secret = try await store.load(account: account, host: host) else {
            throw WebError.authenticationFailed(reason: "no stored credential for account '\(account)' on \(host)")
        }
        return CookieHeaderAuthenticator(host: host, cookieHeader: secret)
    }

    /// Sets the `Cookie` header, but only on a request to the configured host.
    ///
    /// - Throws: ``WebError/authenticationFailed(reason:)`` if the request is for another host, the
    ///   cookie is empty, or it contains a line break.
    public func authenticate(_ request: inout URLRequest) async throws {
        guard request.url?.host?.lowercased() == host else {
            throw WebError.authenticationFailed(reason: "credentials are for \(host) only")
        }
        let value = Self.stripLabel(cookieHeader.reveal())
        guard !value.isEmpty else {
            throw WebError.authenticationFailed(reason: "the cookie header is empty")
        }
        guard !value.contains(where: \.isNewline) else {
            throw WebError.authenticationFailed(reason: "the cookie header contains a line break")
        }
        request.setValue(value, forHTTPHeaderField: "Cookie")
    }

    /// Always `false`: a pasted cookie cannot be renewed.
    public func refresh() async throws -> Bool { false }

    private static func stripLabel(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("cookie:") else { return trimmed }
        return String(trimmed.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces)
    }
}

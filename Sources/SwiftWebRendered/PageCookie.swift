import Foundation

/// A cookie as plain data, so a caller can store it and hand it back. Its value never prints.
public struct PageCookie: Sendable, Codable, Equatable {
    /// The cookie's name.
    public let name: String
    /// The cookie's value. Treat it as a credential.
    public let value: String
    /// The domain it belongs to; a leading dot covers subdomains.
    public let domain: String
    /// The path it applies to.
    public let path: String
    /// When it expires, or `nil` for a session cookie. The system shortens dates more than about
    /// 400 days ahead.
    public let expires: Date?
    /// Whether it is sent over secure connections only.
    public let isSecure: Bool
    /// Whether page scripts are kept from reading it.
    public let isHTTPOnly: Bool

    private static let httpOnlyKey = HTTPCookiePropertyKey("HttpOnly")

    /// Creates a cookie from its parts.
    public init(
        name: String, value: String, domain: String, path: String = "/",
        expires: Date? = nil, isSecure: Bool = true, isHTTPOnly: Bool = false
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
    }

    /// Creates the plain form of a system cookie.
    ///
    /// - Parameter cookie: A cookie, for example from `WKHTTPCookieStore`.
    public init(_ cookie: HTTPCookie) {
        self.init(
            name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
            expires: cookie.expiresDate, isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly
        )
    }

    /// The system cookie, or `nil` if the parts do not make a valid one.
    public var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { properties[.expires] = expires }
        if isSecure { properties[.secure] = "TRUE" }
        if isHTTPOnly { properties[Self.httpOnlyKey] = "TRUE" }
        return HTTPCookie(properties: properties)
    }
}

extension PageCookie: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The name and domain, never the value.
    public var description: String { "PageCookie(\(name), \(domain), value redacted)" }

    /// The same as ``description``.
    public var debugDescription: String { description }

    /// Hides the value from `dump` and other reflection.
    public var customMirror: Mirror { Mirror(self, children: ["name": name, "domain": domain]) }
}

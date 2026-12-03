import Foundation

/// Cookies a server has set, kept per host and replayed only to the host that set them.
///
/// Deliberately stricter than a browser. Every cookie is **host-only**: a `Domain` attribute is
/// ignored, so a cookie set by `a.example` is never sent to `sub.a.example` or `b.example`. For a
/// crawler carrying a login, sending a session cookie one host too far is the failure that matters,
/// and over-restricting only costs a re-login.
///
/// The jar's description and `dump` never include cookie values.
public actor CookieJar {

    private struct Cookie {
        var name: String
        var value: String
        var host: String
        var path: String
        var secure: Bool
        var expires: Date?
    }

    private var cookies: [Cookie] = []

    /// Creates an empty jar.
    public init() {}

    /// Records the cookies in a `Set-Cookie` header received from `url`.
    ///
    /// Accepts several cookies joined with commas, as `URLSession` reports them. A cookie with
    /// `Max-Age=0`, or an `Expires` in the past, deletes an existing cookie of that name. Malformed
    /// cookies are ignored.
    ///
    /// - Parameters:
    ///   - header: The `Set-Cookie` header value.
    ///   - url: The URL the response came from; it fixes the cookie's host and default path.
    ///   - now: The current time, for expiry. Default is the real time.
    public func store(setCookie header: String, from url: URL, now: Date = Date()) {
        guard let host = url.host?.lowercased() else { return }
        for piece in Self.split(header) {
            guard let parsed = Self.parse(piece, host: host, url: url, now: now) else { continue }
            cookies.removeAll { $0.name == parsed.cookie.name && $0.host == host && $0.path == parsed.cookie.path }
            if !parsed.deleted { cookies.append(parsed.cookie) }
        }
    }

    /// The `Cookie` header value to send to `url`, or `nil` if no cookie applies.
    ///
    /// - Parameters:
    ///   - url: The URL about to be requested.
    ///   - now: The current time, for expiry. Default is the real time.
    public func cookieHeader(for url: URL, now: Date = Date()) -> String? {
        let matching = applicable(to: url, now: now)
        guard !matching.isEmpty else { return nil }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// The names, never the values, of the cookies that would be sent to `url`.
    public func cookieNames(for url: URL, now: Date = Date()) -> [String] {
        applicable(to: url, now: now).map(\.name)
    }

    // MARK: matching

    private func applicable(to url: URL, now: Date) -> [Cookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let isSecure = url.scheme?.lowercased() == "https"
        let requestPath = url.path.isEmpty ? "/" : url.path
        return cookies.filter { cookie in
            cookie.host == host
                && (!cookie.secure || isSecure)
                && (cookie.expires.map { $0 > now } ?? true)
                && Self.path(requestPath, isWithin: cookie.path)
        }
    }

    /// Whole-component containment, so `/app` covers `/app/x` but not `/application`.
    private static func path(_ requestPath: String, isWithin cookiePath: String) -> Bool {
        let request = requestPath.split(separator: "/", omittingEmptySubsequences: true)
        let scope = cookiePath.split(separator: "/", omittingEmptySubsequences: true)
        return request.starts(with: scope)
    }

    // MARK: parsing

    private static func parse(
        _ text: String, host: String, url: URL, now: Date
    ) -> (cookie: Cookie, deleted: Bool)? {
        let parts = text.split(separator: ";", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first, let equals = first.firstIndex(of: "=") else { return nil }
        let name = String(first[..<equals]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let value = String(first[first.index(after: equals)...]).trimmingCharacters(in: .whitespaces)

        var path = defaultPath(for: url)
        var secure = false
        var maxAge: Int?
        var expires: Date?
        for attribute in parts.dropFirst() {
            let pair = attribute.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let key = pair.first?.lowercased() else { continue }
            let attributeValue = pair.count > 1 ? pair[1] : ""
            switch key {
            case "path" where attributeValue.hasPrefix("/"): path = attributeValue
            case "secure": secure = true
            case "max-age": maxAge = Int(attributeValue)
            case "expires": expires = parseDate(attributeValue)
            default: break
            }
        }

        let expiry = maxAge.map { now.addingTimeInterval(TimeInterval($0)) } ?? expires
        let deleted = expiry.map { $0 <= now } ?? false
        let cookie = Cookie(name: name, value: value, host: host, path: path, secure: secure, expires: expiry)
        return (cookie, deleted)
    }

    private static func defaultPath(for url: URL) -> String {
        let path = url.path
        guard path.hasPrefix("/"), let last = path.lastIndex(of: "/"), last != path.startIndex else { return "/" }
        return String(path[..<last])
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEE, dd-MMM-yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    /// Splits a comma-joined `Set-Cookie` value, leaving the comma inside `Expires=Wed, 21 Oct ...` alone.
    ///
    /// A comma starts a new cookie only when what follows looks like `name=`.
    static func split(_ header: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        let characters = Array(header)
        for (index, character) in characters.enumerated() {
            if character == ",", startsCookie(after: index, in: characters) {
                pieces.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        pieces.append(current)
        return pieces.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func startsCookie(after comma: Int, in characters: [Character]) -> Bool {
        var index = comma + 1
        while index < characters.count, characters[index] == " " { index += 1 }
        let tokenStart = index
        while index < characters.count, !"=;, ".contains(characters[index]) { index += 1 }
        return index > tokenStart && index < characters.count && characters[index] == "="
    }
}

extension CookieJar: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A fixed string; cookie values are never shown.
    public nonisolated var description: String { "CookieJar(values redacted)" }
    /// Same as ``description``.
    public nonisolated var debugDescription: String { description }
    /// No children, so `dump` cannot print values.
    public nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}

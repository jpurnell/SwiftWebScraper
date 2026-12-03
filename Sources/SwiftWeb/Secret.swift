import Foundation

/// A string that refuses to be printed.
///
/// Use it for anything that grants access: a session cookie, a bearer token. Its `description`,
/// `debugDescription`, `dump` output and JSON encoding are all fixed text, so a stray log line, an
/// error message or a serialised settings file cannot leak the value. The only way to read it is
/// ``reveal()``, which makes every use of the real value easy to find.
public struct Secret: Sendable {
    private let value: String

    /// Wraps `value`.
    public init(_ value: String) {
        self.value = value
    }

    /// The wrapped value. Call this only where the secret is actually sent, never to log or display it.
    public func reveal() -> String { value }
}

extension Secret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Always `<redacted>`.
    public var description: String { "<redacted>" }
    /// Always `<redacted>`.
    public var debugDescription: String { "<redacted>" }
    /// No children, so `dump` and `Mirror` cannot read the value.
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension Secret: Codable {
    /// Decodes a string. A value that was *encoded* by this type is the literal `<redacted>`, so a
    /// round trip does not recover the original: persist secrets in a `CredentialStoring`, not as JSON.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try container.decode(String.self))
    }

    /// Encodes the literal `<redacted>`, never the value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode("<redacted>")
    }
}

import Foundation

/// What a page read found: the script's string, and the cookies the page's session held when it returned.
public struct PageResult: Sendable {
    /// The string the script returned.
    public let text: String
    /// The cookies in the read's store whose domain the request's ``HostPolicy`` covers. Treat them as credentials.
    public let cookies: [PageCookie]

    /// Creates a result.
    public init(text: String, cookies: [PageCookie]) {
        self.text = text
        self.cookies = cookies
    }
}

import Foundation

/// Recognises a URL whose path leads to a logout page.
///
/// An authenticated client uses this to refuse a redirect it should never follow: reaching a logout by
/// `GET` with a live session cookie can end that session on the server. A site that rejects a cookie
/// often answers with `302 Location: /logout?...`, so following it turns a rejected cookie into a
/// destroyed session.
///
/// Only the **path** is judged, after percent-decoding, and a path matches when one of its segments is,
/// or starts with, a known logout name followed by something that is not a letter. So `/logout`,
/// `/account/Sign-Out/` and `/logout.php` match, while `/blogout-stories`, `/catalogout` and `/logoutline`
/// do not. A logout named in the query string or the fragment does not make a page a logout.
enum LogoutPath {

    /// The segment names that mean "end the session", lowercase.
    static let names = ["logout", "signout", "sign-out", "log-out", "logoff", "sign_out"]

    /// Whether `url`'s path has a segment that names a logout.
    static func isLogout(_ url: URL) -> Bool {
        // `URL.path` is already percent-decoded once. Decoding a second time catches a doubly-encoded
        // spelling such as `/%256Cogout`; a string that is not valid percent-encoding is kept as it is.
        let once = url.path
        let decoded = once.removingPercentEncoding ?? once
        return decoded.lowercased().split(separator: "/").contains { segment in
            names.contains { matches(segment, name: $0) }
        }
    }

    /// Whether `segment` is `name`, or starts with it and is followed by a character that is not a letter.
    private static func matches(_ segment: Substring, name: String) -> Bool {
        guard segment.hasPrefix(name) else { return false }
        guard let next = segment.dropFirst(name.count).first else { return true }
        return !next.isLetter
    }
}

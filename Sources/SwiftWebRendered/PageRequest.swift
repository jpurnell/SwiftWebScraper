import Foundation

/// One page to load and the script that reads it.
public struct PageRequest: Sendable {
    /// The page's address. The policy must permit it.
    public var url: URL
    /// The body of a JavaScript function. It returns a string when it has a result and `null` until then.
    public var script: String
    /// Named values the script can use as variables.
    public var arguments: [String: String]
    /// Which sites the page may be at.
    public var policy: HostPolicy
    /// Cookies to give the page. Those the policy does not permit are dropped.
    public var cookies: [PageCookie]
    /// The user agent to present, or `nil` for the system's.
    public var userAgent: String?
    /// How long to wait for a result.
    public var timeout: Duration
    /// How often to run the script.
    public var pollInterval: Duration
    /// What to do when the page tries to open another app (`someapp://…`, `mailto:`). Refused, which fails the read, unless
    /// the caller says otherwise (``AppLinkPolicy/cancel``, or ``AppLinkPolicy/report`` to be told the scheme).
    public var appLinks: AppLinkPolicy

    /// Creates a request.
    public init(
        url: URL, script: String, arguments: [String: String] = [:], policy: HostPolicy,
        cookies: [PageCookie] = [], userAgent: String? = nil,
        timeout: Duration = .seconds(20), pollInterval: Duration = .seconds(1), appLinks: AppLinkPolicy = .refuse
    ) {
        self.url = url
        self.script = script
        self.arguments = arguments
        self.policy = policy
        self.cookies = cookies
        self.userAgent = userAgent
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.appLinks = appLinks
    }
}

/// What a read does when the page tries to open another app by an address that is not on the web.
///
/// Some sites try this on a phone to offer their own app. It loads nothing from any host. It is a choice because most callers
/// want a page that does so to be treated as any other navigation the policy does not permit.
public enum AppLinkPolicy: Sendable, Equatable {
    /// The attempt is a navigation the policy does not permit: the read fails with ``RenderError/navigationRefused(host:)``.
    case refuse
    /// The attempt is cancelled and the read goes on. Web addresses the policy does not permit are still refused.
    case cancel
    /// As ``cancel``, and the reader's `onAppLink` is told the scheme (such as `barcelona`) and nothing else: never the host,
    /// path or query, which can carry identifiers. Without an `onAppLink` this is ``cancel``.
    case report
}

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

    /// Creates a request.
    public init(
        url: URL, script: String, arguments: [String: String] = [:], policy: HostPolicy,
        cookies: [PageCookie] = [], userAgent: String? = nil,
        timeout: Duration = .seconds(20), pollInterval: Duration = .seconds(1)
    ) {
        self.url = url
        self.script = script
        self.arguments = arguments
        self.policy = policy
        self.cookies = cookies
        self.userAgent = userAgent
        self.timeout = timeout
        self.pollInterval = pollInterval
    }
}

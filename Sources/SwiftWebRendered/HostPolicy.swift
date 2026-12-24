import Foundation

/// Which sites a page read may visit: `https` only, on the allowed hosts and their subdomains.
public struct HostPolicy: Sendable, Equatable {
    private let hosts: Set<String>

    /// Creates a policy for the given hosts.
    ///
    /// - Parameter hosts: Host names such as `example.com`. Each also allows its subdomains.
    public init(allowing hosts: Set<String>) {
        self.hosts = Set(hosts.map { $0.lowercased() })
    }

    /// Whether the page itself may be at this address.
    ///
    /// - Parameter url: The address to judge.
    /// - Returns: `true` for an `https` address without user information on an allowed host.
    public func permits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return covers(host)
    }

    func permitsCookieDomain(_ domain: String) -> Bool {
        let lowered = domain.lowercased()
        return covers(lowered.hasPrefix(".") ? String(lowered.dropFirst()) : lowered)
    }

    /// The cookies whose domain is an allowed host or below one, in their order.
    ///
    /// - Parameter cookies: Cookies from any source.
    /// - Returns: Only those ``permits(_:)`` would let a page at that domain set or receive.
    public func keeping(_ cookies: [PageCookie]) -> [PageCookie] {
        cookies.filter { permitsCookieDomain($0.domain) }
    }

    private func covers(_ host: String) -> Bool {
        hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

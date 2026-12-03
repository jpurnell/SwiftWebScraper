import Foundation

/// Why a page could not be read. No case carries a path, query, cookie or page text.
public enum RenderError: Error, Sendable, Equatable {
    /// The page was, or tried to go, somewhere the policy does not permit.
    case navigationRefused(host: String)
    /// The page did not load. `code` is the system's error code.
    case loadFailed(code: Int)
    /// The script threw, or returned something other than a string or `null`.
    case scriptFailed
    /// No result arrived in time.
    case timedOut

    /// The error for a failed navigation, or `nil` when the navigation was only cancelled or replaced.
    static func loadFailure(_ error: any Error) -> RenderError? {
        let system = error as NSError
        let cancelled = system.domain == NSURLErrorDomain && system.code == NSURLErrorCancelled
        // WebKit's "frame load interrupted", which follows a refused or replaced navigation.
        let interrupted = system.domain == "WebKitErrorDomain" && system.code == 102
        return cancelled || interrupted ? nil : .loadFailed(code: system.code)
    }
}

extension RenderError: LocalizedError {
    /// A message safe to show and to log.
    public var errorDescription: String? {
        switch self {
        case .navigationRefused(let host): return "The page tried to go to \(host), which is not allowed"
        case .loadFailed(let code): return "The page did not load (error \(code))"
        case .scriptFailed: return "The page could not be read"
        case .timedOut: return "The page did not show what was expected in time"
        }
    }
}

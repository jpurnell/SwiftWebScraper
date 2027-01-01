#if canImport(WebKit)
import Foundation
import WebKit
#if canImport(os)
import os
#endif

/// Loads one page in a web view and returns what a script finds there.
///
/// Each read uses a new web view with a non-persistent data store, so nothing it receives is kept.
/// The page may only be at addresses the request's ``HostPolicy`` permits. The page's own
/// subresource and script requests are **not** checked: this is for reading known sites on a
/// person's device, not for fetching arbitrary addresses on a server.
@MainActor
public final class PageReader {
    private let host: (@MainActor (WKWebView) -> Void)?
    private let onAppLink: (@MainActor (String) -> Void)?

    /// Creates a reader.
    ///
    /// - Parameters:
    ///   - host: Called with each new web view, for a caller that must put it on screen.
    ///   - onAppLink: Called with the scheme, lowercased and nothing more, each time a page tries to open another app and the
    ///     request's ``PageRequest/appLinks`` is ``AppLinkPolicy/report``.
    public init(host: (@MainActor (WKWebView) -> Void)? = nil, onAppLink: (@MainActor (String) -> Void)? = nil) {
        self.host = host
        self.onAppLink = onAppLink
    }

    /// Loads the page and runs the script until it returns a string.
    ///
    /// - Parameter request: The page, script and limits.
    /// - Returns: The string the script returned.
    /// - Throws: ``RenderError``, or `CancellationError` if the task is cancelled.
    public func read(_ request: PageRequest) async throws -> String {
        try await read(request, html: nil)
    }

    /// Loads the page and runs the script until it returns a string, then also returns the cookies the page holds.
    ///
    /// The cookies are those in the read's own non-persistent store when the script returned: the ones the request sent in and the
    /// ones the page and its responses set. Only cookies whose domain the request's ``HostPolicy`` covers are returned. They are
    /// credentials of the page's session; a caller that keeps them is responsible for them.
    ///
    /// - Parameter request: The page, script and limits.
    /// - Returns: The script's string and those cookies.
    /// - Throws: ``RenderError``, or `CancellationError` if the task is cancelled.
    public func readCapturingCookies(_ request: PageRequest) async throws -> PageResult {
        try await readCapturingCookies(request, html: nil)
    }

    /// `html` stands in for the server's response in tests.
    func read(_ request: PageRequest, html: String?) async throws -> String {
        try await readCapturingCookies(request, html: html).text
    }

    /// `html` stands in for the server's response in tests.
    func readCapturingCookies(_ request: PageRequest, html: String?) async throws -> PageResult {
        guard request.policy.permits(request.url) else {
            throw RenderError.navigationRefused(host: request.url.host ?? "")
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let store = configuration.websiteDataStore.httpCookieStore
        for cookie in request.cookies where request.policy.permitsCookieDomain(cookie.domain) {
            if let system = cookie.httpCookie {
                await store.setCookie(system)
            }
        }
        try Task.checkCancellation()

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        view.customUserAgent = request.userAgent
        let reading = PageReading(request: request, view: view, onAppLink: onAppLink)
        view.navigationDelegate = reading
        host?(view)
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            view.removeFromSuperview()
        }

        let text = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reading.start(continuation, html: html)
            }
        } onCancel: {
            Task { @MainActor in reading.finish(.failure(CancellationError())) }
        }
        let held = await store.allCookies()
        return PageResult(text: text, cookies: request.policy.keeping(held.map(PageCookie.init)))
    }
}

/// The state of one read: whichever of result, failure, time limit or cancellation comes first ends it.
@MainActor
private final class PageReading: NSObject, WKNavigationDelegate {
    private static let logger = Logger(subsystem: "com.swiftweb", category: "PageReader")

    private let request: PageRequest
    private let view: WKWebView
    private var continuation: CheckedContinuation<String, any Error>?
    private var outcome: Result<String, any Error>?
    // A read that ends cancels these, which is how their sleeps stop.
    private var tasks: [Task<Void, any Error>] = []
    // Until the requested page commits, the view holds its initial blank document, whose `document.title` is "" — a string,
    // which a script would return as the page's answer. Nothing runs before then.
    private var committed = false

    private let onAppLink: (@MainActor (String) -> Void)?

    init(request: PageRequest, view: WKWebView, onAppLink: (@MainActor (String) -> Void)?) {
        self.request = request
        self.view = view
        self.onAppLink = onAppLink
    }

    func start(_ continuation: CheckedContinuation<String, any Error>, html: String?) {
        // Cancellation can arrive before there is anything to resume.
        if let outcome {
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        if let html {
            view.loadHTMLString(html, baseURL: request.url)
        } else {
            view.load(URLRequest(url: request.url))
        }
        tasks = [
            Task { try await self.poll() },
            Task { try await self.expire() },
        ]
    }

    func finish(_ result: Result<String, any Error>) {
        guard outcome == nil else { return }
        outcome = result
        tasks.forEach { $0.cancel() }
        tasks = []
        continuation?.resume(with: result)
        continuation = nil
    }

    private func expire() async throws {
        try await Task.sleep(for: request.timeout)
        finish(.failure(RenderError.timedOut))
    }

    private func poll() async throws {
        while outcome == nil {
            try await Task.sleep(for: request.pollInterval)
            guard committed else { continue }
            await runScript()
        }
    }

    private func runScript() async {
        do {
            let value = try await view.callAsyncJavaScript(
                request.script, arguments: request.arguments, in: nil, contentWorld: .defaultClient
            )
            switch value {
            case let text as String: finish(.success(text))
            case .none, is NSNull: return
            default: finish(.failure(RenderError.scriptFailed))
            }
        } catch {
            // A page that is still loading can lose the script's context; try again next time.
            guard view.isLoading else {
                finish(.failure(RenderError.scriptFailed))
                return
            }
            // A fixed message: the error can quote the page.
            Self.logger.debug("Script did not run while the page was loading; trying again")
        }
    }

    /// Whether `url` is an address of another app rather than of a page: any scheme but the web's and the in-page ones.
    static func isAppLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return !["http", "https", "about", "blob", "data", "file"].contains(scheme)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        // Frames inside the page are the page's own business; the page itself is not.
        guard action.targetFrame?.isMainFrame ?? true else { return .allow }
        // Only when the caller asked: a page's attempt to open an app (`barcelona://…`, `mailto:`) loads nothing from any host,
        // so it is cancelled and the read goes on. An address on the web that the policy does not permit still fails the read.
        if request.appLinks != .refuse, let url = action.request.url, Self.isAppLink(url) {
            // The scheme only: the rest of the address can carry identifiers.
            if request.appLinks == .report, let scheme = url.scheme { onAppLink?(scheme.lowercased()) }
            return .cancel
        }
        guard let url = action.request.url, request.policy.permits(url) else {
            finish(.failure(RenderError.navigationRefused(host: action.request.url?.host ?? "")))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        committed = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        fail(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        fail(error)
    }

    private func fail(_ error: any Error) {
        if let failure = RenderError.loadFailure(error) {
            finish(.failure(failure))
        }
    }
}
#endif

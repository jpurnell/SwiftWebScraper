# Changelog

All notable changes to SwiftWeb (named SwiftWebScraper up to 0.2.0) are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed
- `PageReader` could answer from the blank document a web view holds before the requested page commits. The script was polled from the moment the load began, and on that blank document `document.title` is `""` — a string, so the read ended with it. Under load the first poll landed in that window often enough to fail the suite one run in two. The script now runs only after the main frame's navigation commits. A test polling every millisecond failed every time before the fix.

## [0.4.0] - 2026-12-24

### Added
- `PageReader.readCapturingCookies(_:)`, which returns a `PageResult` (`text`, `cookies`): the script's string, and the cookies the read's own non-persistent store held when the script returned, that is the ones the request sent in and the ones the page and its responses set. Only cookies whose domain the request's `HostPolicy` covers are returned (new `HostPolicy.keeping(_:)`, the same domain rule the read already applied to the cookies it sends). `read(_:)` is unchanged and still returns only the string. **Why:** a site can tie its media files to cookies it sets when its page loads (TikTok's video addresses answer 403 without them), so a caller that must download what the page points to needs them. The cookies are credentials of that page's session, and `PageCookie` still never prints its value; a caller that keeps them owns them, and should send each only to the hosts it belongs to.

## [0.3.1] - 2026-12-23

### Added
- `PageRequest.appLinks` (`AppLinkPolicy`: `.refuse`, the default, `.cancel` or `.report`) and `PageReader(onAppLink:)`. A page that tries to open another app (`someapp://…`, `mailto:`) is still refused by default, exactly as before: the read fails with `navigationRefused`. A caller that reads a site known to attempt this (for example to offer its own app on a phone) can pass `.cancel`: the attempt is cancelled and the read goes on. `.report` does the same and also calls the reader's new `onAppLink` closure with the scheme (such as `barcelona`) and nothing else: never the host, path or query. Web addresses the policy does not permit are refused in every mode.

## [0.3.0] - 2026-12-07

First release since the rename to SwiftWeb. It adds authenticated, rate-limited crawling and the `SwiftWebRendered`
product, so a package such as SwiftBrowserSession can require SwiftWeb by version instead of by revision.

### Added
- **`SwiftWebRendered`, a new product (2026-12-03)**: `PageReader`
  loads one page in a `WKWebView` with a non-persistent data store and caller-supplied `PageCookie`s, and returns what
  a script finds. `HostPolicy` keeps the page to `https` on named hosts; `RenderError` carries no path, query or
  cookie. The page's own subresource requests are not checked, so the SSRF protection above does not apply to it.
- **`WebError.sessionEnded(host:)` and a guard against logout redirects (2026-11-17).** With an authenticator set,
  `SessionClient` no longer follows a redirect whose path names a logout (`logout`, `signout`, `sign-out`, `log-out`,
  `logoff`, `sign_out`, as a segment or a segment prefix such as `/logout.php`; percent-decoded, case-insensitive;
  look-alikes like `/blogout-stories` are still followed). It throws the new case, records a failure for the circuit
  breaker, and `crawl` stops at once with the page left pending. The error carries the host only, never the URL, query
  or cookie. Anonymous requests are unchanged. **Why:** a site that rejects a cookie may redirect to a
  logout, and following it with the cookie attached can end a real session.
  **For consumers:** `WebError` gains a case, so an exhaustive `switch` over it must handle `.sessionEnded`.
- **Authenticated, rate-limited crawling**:
  - `SessionClient`: fetches pages behind a login. Every request and redirect hop still goes through
    `RedirectFollower` and `URLValidator`; credentials are applied per hop and only to the host they were
    issued for; with an authenticator set, only https is allowed; a redirect away from the credentialed host
    is refused by default (`CrossHostRedirectPolicy`). Sends `User-Agent: SwiftWeb/<version>`, with an optional caller-chosen `(+<contact>)`.
  - `RateLimiter` (actor) with `SchedulerClock` and `JitterSource`: per-host spacing (default 2 s, floor 1 s),
    jitter, one request in flight, `Retry-After`, exponential backoff on 429/503, and a circuit breaker after
    5 consecutive failures. Only `Configuration.unthrottledForTesting` removes the pacing.
  - `Authenticator` protocol and `CookieHeaderAuthenticator` (a pasted cookie, scoped to one host).
  - `Secret`: redacts in `description`, `debugDescription`, `dump` and JSON.
  - `CredentialStoring` with `InMemoryCredentialStore` and, on Apple platforms, `KeychainCredentialStore`.
  - `CookieJar` (host-only, `Domain` ignored), `ResponseCaching` with `FileResponseCache` (directory 0700,
    files 0600, `Set-Cookie` stripped, superseded versions kept, `purge()`), and `CrawlState` for resumable crawls.
  - `HTTPTransport` and `URLSessionTransport`: the one-request, no-redirect seam under `SessionClient`.
  - `AuthenticatedCrawlingGuide` article.
- Concurrent-fetch live test; Linux CI shows the default client passing it on Swift 6.2.4.

### Changed
- **Minimum platforms are now macOS 13, iOS 16, tvOS 16, watchOS 9** (`ContinuousClock`). Linux is unaffected.

### Renamed from SwiftWebScraper (2026-11-17)
The package is now **SwiftWeb**; the old name worried non-technical staff and said more than the library does.
Behaviour is unchanged by the rename. Anything that imports the library needs these changes, and nothing else:

| Was | Now |
|---|---|
| package, product and module `SwiftWebScraper` | `SwiftWeb` (`import SwiftWeb`) |
| `ScraperError` | `WebError` (cases unchanged) |
| test target `SwiftWebScraperTests` | `SwiftWebTests` |
| DocC catalogue `SwiftWebScraper.docc` | `SwiftWeb.docc` |
| `User-Agent: SwiftWebScraper/<version>` | `User-Agent: SwiftWeb/<version>` |
| Keychain service default `SwiftWebScraper` | `SwiftWeb` |
| environment variable `SWIFTWEBSCRAPER_LIVE` | `SWIFTWEB_LIVE` |

The `0.2.0` and `0.1.0` entries below are left as written, so they still use the old names. The remote repository
and the `v0.2.0` tag are not renamed or moved by this change.

### Source compatibility
- `WebError` gains four cases: `circuitOpen(host:consecutiveFailures:)`, `authenticationFailed(reason:)`,
  `invalidConfiguration(reason:)` and `storageFailed(reason:)`. An exhaustive `switch` over `WebError`
  in a client needs a `default` or the new cases. geo-audit does not switch exhaustively; it uses `guard case`
  and `catch let error as WebError`.
- `URLSessionHTTPClient`, `HTTPClientProtocol` and their tests are unchanged.

## [0.2.0] - 2026-11-08

### Security
- Hostnames are now resolved and refused if any address they resolve to is private or reserved
  (`URLValidator.validateResolvingHost(of:using:)`, `HostResolver`, `SystemHostResolver`).
- Redirects are validated hop by hop (`RedirectFollower`); `URLSessionHTTPClient` no longer lets
  URLSession follow them unchecked.
- IP literals are classified by parsed address (`IPAddress`), covering decimal/hex/octal IPv4,
  IPv4-mapped, NAT64 and 6to4 IPv6, carrier-grade NAT, multicast and reserved ranges.
- Fixed `fc`/`fd` hostname false positives: `fcc.gov` and `fdic.gov` were being rejected.
- `*.localhost`, `*.local` and `*.internal` names are refused.

### Added
- `URLSessionHTTPClient(maxRedirects:timeout:)`; requests now time out after 30 seconds by default.
- Live-network tests (off unless `SWIFTWEBSCRAPER_LIVE` is set) and a Linux CI workflow.

### Known limits
- DNS rebinding between validation and connection is not closed; see the README.

## [0.1.0] - 2026-11-07

### Added
- Extracted from geo-audit's `WebScraper` target: `HTTPClientProtocol`, `URLSessionHTTPClient`,
  `URLValidator`, `HTMLExtractor`, `SpecialFilesFetcher`, `SitemapParser`, `ExtractedHTML`,
  `HeadingStructure`, `LinkSummary`, `SpecialFiles`, `ScraperError`.
- `JSONValue`, replacing the `AnyCodableValue` dependency on an MCP client.
- `ScraperError.networkError(url:underlying:)`, and `LocalizedError` conformance.
- Project scaffold from the development guidelines.

[Unreleased]: https://github.com/jpurnell/SwiftWebScraper/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/jpurnell/SwiftWebScraper/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/jpurnell/SwiftWebScraper/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/jpurnell/SwiftWebScraper/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/jpurnell/SwiftWebScraper/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/jpurnell/SwiftWebScraper/releases/tag/v0.1.0

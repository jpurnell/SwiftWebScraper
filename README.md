# SwiftWeb

Fetches a web page, extracts structured data from it, and retrieves the site-level
files beside it (`robots.txt`, sitemaps, `llms.txt`), with SSRF protection on every request.
It can also crawl pages behind a login, politely: see "Authenticated crawling" below.

**Status:** pre-release (`0.x`). Extracted from geo-audit's web-fetching target.

## What it does

- `URLSessionHTTPClient` fetches a URL once `URLValidator` and `RedirectFollower` have vetted it and each redirect.
- `HTMLExtractor` returns title, meta tags, headings, links, word count and JSON-LD (`JSONValue`).
- `SpecialFilesFetcher` retrieves `robots.txt`, `sitemap.xml`, `llms.txt` and `ai.txt`, plus sitemaps that `robots.txt` references.
- `WebError.networkError` keeps the transport error, so a failed fetch says why.

## Reading a rendered page (`SwiftWebRendered`)

A separate product for pages whose data appears only in a browser.

```swift
let request = PageRequest(
    url: address,
    script: "return document.querySelector('h1')?.textContent ?? null;",   // null means "not yet"
    policy: HostPolicy(allowing: ["example.com"]),
    cookies: savedCookies
)
let heading = try await PageReader().read(request)
```

Each read uses a new web view and a non-persistent data store. The page may only be at `https` addresses on the
policy's hosts. **The SSRF protection below does not apply:** the page's own subresource and script requests are made
by WebKit and are not checked. Use it for known sites on a person's device, not for arbitrary addresses on a server.
It needs WebKit, so it is empty on Linux and watchOS and tvOS.

## SSRF protection

`URLSessionHTTPClient` checks every request, and every redirect it is sent through, before connecting:

- The scheme must be `http` or `https`.
- IP literals are judged by address, in every spelling a resolver accepts (`2130706433`,
  `0x7f.0.0.1`, `127.1`, bracketed IPv6, IPv4-mapped and NAT64 forms). Loopback, private,
  link-local, carrier-grade NAT, documentation, multicast and reserved ranges are refused.
- Hostnames are **resolved**, and refused if any address they resolve to is non-public.
- Redirects are followed one hop at a time by `RedirectFollower`, each destination validated
  before it is requested, with a limit of 5.

`URLValidator.validatedURL(_:)` and `validatePublicURL(_:)` remain string-only checks with no DNS
lookup. They suit filtering a list of links; use `validateResolvingHost(of:using:)` before an
actual request.

**Not covered: DNS rebinding.** The check resolves the name, then the HTTP client resolves it again
when it connects. A resolver that answers differently the second time can still get a request
through. Closing that needs the client to connect to the address that was validated, which
`URLSession` does not allow. If your threat model includes a hostile DNS server, run this library
where private addresses are unreachable (network policy), as well as relying on this check.

A custom `HTTPClientProtocol` is not validated unless it calls `RedirectFollower.fetch` or
`URLValidator.validateResolvingHost` itself.

## Authenticated crawling

`SessionClient` fetches pages that need a login, without weakening anything above.

```swift
let limiter = try RateLimiter()                                  // 2 s per host, backoff, circuit breaker
let session = CookieHeaderAuthenticator(host: "app.example", cookieHeader: Secret(pastedCookie))
let client = SessionClient(
    authenticator: session, limiter: limiter,
    cache: FileResponseCache(directory: cacheURL), contact: nil
)
let report = try await client.crawl(urls, stateFile: stateURL) { url, response in /* save it */ }
```

- **Same SSRF path.** The start URL and each redirect hop go through `RedirectFollower` and
  `URLValidator.validateResolvingHost`. Credentials are added inside the per-hop step.
- **Credentials stay on their host.** They are sent only when the hop's host equals the authenticator's
  host, exactly: `a.example` does not cover `sub.a.example`. A redirect to another host is **refused** by
  default; `CrossHostRedirectPolicy.followUnauthenticated` follows it without them.
- **https only** whenever an authenticator is set, for the start URL and every redirect.
- **Never follows a redirect to a logout.** With an authenticator set, a redirect whose path has a segment named
  `logout`, `signout`, `sign-out`, `log-out`, `logoff` or `sign_out` (or starting with one, as in `/logout.php`) is
  not followed; the client throws `WebError.sessionEnded(host:)`, records a failure for the circuit breaker, and a
  `crawl` stops with the page still pending. Reaching a logout by `GET` with a live cookie can end the session on the
  server, and a site that rejects a cookie often answers with exactly that redirect. Look-alikes such as
  `/blogout-stories` are still followed; anonymous requests are unchanged.
- **Polite by construction.** `RateLimiter` spaces requests per host (default 2 s, floor 1 s, with jitter),
  keeps one in flight, honours `Retry-After`, backs off exponentially on 429/503 and stops after 5
  consecutive failures. There is no per-call opt-out; `Configuration.unthrottledForTesting` is for tests.
- **Secrets do not print.** `Secret` is redacted in `description`, `debugDescription`, `dump` and JSON, and
  cookie values are scrubbed from wrapped transport errors (values under 4 characters excepted).
- **The cache is private.** `FileResponseCache` makes its directory `0700` and files `0600`, never writes
  `Set-Cookie`, and keeps superseded versions until `purge()`. Cached pages from a login are personal data.
- **Resumable.** `crawl` saves a `CrawlState` file after every page, so an interrupted run resumes.
- **Identifies the tool, not you.** Every request sends `User-Agent: SwiftWeb/<version>` and nothing
  else that names a person or machine. `contact` is an optional string you choose to append as
  `(+<contact>)`, for example the address of a page describing your crawler; pass `nil` to send none. The
  library never fills it in: it does not read the environment, the machine, the Keychain or any file.

`CookieHeaderAuthenticator` takes a cookie copied from a signed-in browser. A login-form authenticator is
not provided. `KeychainCredentialStore` exists on Apple platforms only; on Linux use `InMemoryCredentialStore`
or the cache and state files, which are plain files.

See the `AuthenticatedCrawlingGuide` article for the reasoning.

## Requirements

Swift 6.x. macOS 13+, iOS 16+, tvOS 16+, watchOS 9+, or Linux. (The macOS 13 floor arrived with
authenticated crawling, which uses `ContinuousClock`.)

## `URLSessionHTTPClient` on Linux

geo-audit's production client (`NIOHTTPClient`, AsyncHTTPClient-based) says it replaced
`URLSessionHTTPClient` "to avoid FoundationNetworking/libcurl crashes on Linux". The original crash
was never recorded, so it could not be reproduced from the description. CI runs this package's
tests on Linux (`swift:6.2-jammy`, Swift 6.2.4) with the live-network suite enabled: single fetches,
refusal of loopback, unresolvable names, and 40 concurrent fetches through one client all pass.
That is evidence the current client works there, not proof the old crash cannot recur on another
toolchain or under a heavier load. If you hit it, inject an `HTTPClientProtocol` built on
AsyncHTTPClient and route it through `RedirectFollower.fetch`, as geo-audit does.

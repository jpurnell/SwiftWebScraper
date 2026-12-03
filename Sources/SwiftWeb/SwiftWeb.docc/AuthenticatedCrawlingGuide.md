# Authenticated crawling

Fetch many pages from a site you are signed in to, without overloading it and without letting your
session leak.

## Overview

A plain fetch has no memory and no manners: it sends one request and forgets. Crawling a site behind a
login needs three more things, and each has a way to go wrong that a one-off fetch never meets.

1. **Proof of who you are**, which must go to the right server and no other.
2. **Restraint**, so a few hundred requests do not look like an attack on a small site.
3. **Memory**, so an interrupted crawl continues and a page is never fetched twice.

``SessionClient`` supplies all three on top of the same request path ``URLSessionHTTPClient`` uses. The
rest of this article is why each piece is built the way it is.

### Why credentials are tied to one host

A session cookie is a bearer token: whoever holds it is you. The dangerous moment is a redirect. A page
on `app.example` can answer `302` to `https://elsewhere.example/`, and an HTTP client that simply follows
it carries the cookie along. Real session leaks happen this way, usually through a redirect nobody
expected.

So ``SessionClient`` decides per hop. Each request, the first and every redirect, is checked first by
``RedirectFollower`` and ``URLValidator``, the same checks an anonymous fetch gets. Only then does it
ask the ``Authenticator`` for credentials, and only if the hop's host is exactly ``Authenticator/host``.
A subdomain is a different host. By default a redirect away from the credentialed host is refused
outright; ``CrossHostRedirectPolicy/followUnauthenticated`` follows it without credentials instead.
With an authenticator set, http is refused too, because a cookie sent over http is readable on the wire.

``CookieJar`` follows the same rule for cookies the server sets: every cookie is host-only, and a `Domain`
attribute is ignored. That is stricter than a browser, and deliberately so.

### Why the client is polite by default

``RateLimiter`` is not optional on ``SessionClient``. Its defaults are: at least two seconds between
requests to a host, with jitter so the rhythm is not mechanical; one request in flight; the server's
`Retry-After` honoured; exponential backoff after `429` and `503`; and a circuit breaker that stops sending
after five consecutive failures instead of retrying forever. A 500-page crawl at the default pace takes
about seventeen minutes, which is the cost of being a good guest.

The interval has a floor of one second. Only ``RateLimiter/Configuration/unthrottledForTesting`` goes
lower, and its name is meant to be awkward to write in production code.

The client also sends a `User-Agent` that names this tool and its version, so a site owner can tell a
crawler from a browser. It carries nothing about you: ``SessionClient`` accepts an optional `contact` string
that is appended as `(+<contact>)` only if you pass one, and the library never fills it in from the
environment, the machine, the Keychain or any file. A signed-in session already tells the site who you are.

### Keeping secrets out of the places they leak

Credentials are held in a ``Secret``, whose description, debug description, `dump` output and JSON
encoding are all the text `<redacted>`. Error text is scrubbed too: when the transport fails, the wrapped
error has the request's cookie values removed before it reaches you.

``FileResponseCache`` stores pages you were allowed to see because you were signed in, so it treats them
as personal data: directory `0700`, files `0600` from the first byte, no `Set-Cookie` ever written. It
does not overwrite: fetching a URL again writes a new version beside the old one, which keeps a record of
how a page changed. ``FileResponseCache/purge()`` removes everything.

### Why a redirect to a logout is never followed

A site that rejects a session cookie often does not answer `401`. It answers `302` with a `Location` that points
at its logout page, for example `/logout?redirect=/the-page-you-asked-for`. A client that follows redirects will
then request the logout **with the session cookie attached**, and a logout reached by an ordinary `GET` can end
the session on the server. A stale cookie is enough to cause this, once for every page requested.

So when an authenticator is set, ``SessionClient`` does not follow a redirect whose path names a logout. It
throws ``WebError/sessionEnded(host:)``, tells the rate limiter the request failed (a run of them opens the
circuit), and a ``SessionClient/crawl(_:stateFile:handle:)`` stops immediately with the page still pending.
The error names only the host: the URL and query can carry page names and tokens.

The match is on the path only, after percent-decoding. A segment counts when it is `logout`, `signout`,
`sign-out`, `log-out`, `logoff` or `sign_out`, or starts with one followed by something that is not a letter
(`/logout.php`, `/Sign-Out/`). A page called `/blogout-stories` or `/catalogout` is not a logout and is still
followed. A client with no authenticator is unchanged, because it has no session to lose.

The remedy is to sign in again and retry. The stopped crawl resumes where it was.

### Resuming a crawl

``SessionClient/crawl(_:stateFile:handle:)`` keeps a ``CrawlState`` file up to date after every page.
Stop it at any point and run it again with the same list: completed pages are skipped, and a page whose
handler threw is still pending. A page that failed is recorded with its reason and left alone until you
call ``CrawlState/retryFailed()``. A damaged state file is an error, because treating it as an empty crawl
would silently fetch everything again.

## Topics

### Fetching

- ``SessionClient``
- ``CrossHostRedirectPolicy``
- ``CrawlReport``
- ``HTTPTransport``
- ``URLSessionTransport``

### Pacing

- ``RateLimiter``
- ``SchedulerClock``
- ``SystemSchedulerClock``
- ``JitterSource``
- ``SeededJitter``

### Credentials

- ``Authenticator``
- ``CookieHeaderAuthenticator``
- ``Secret``
- ``CredentialStoring``
- ``InMemoryCredentialStore``
- ``KeychainCredentialStore``

### Cookies, cache and progress

- ``CookieJar``
- ``ResponseCaching``
- ``FileResponseCache``
- ``CrawlState``

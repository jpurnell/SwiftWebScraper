import Testing
import Foundation
@testable import SwiftWeb

@Suite("FileResponseCache")
struct FileResponseCacheTests {
    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func entryFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @Test("A stored response is returned, including body, status and headers")
    func roundTrip() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example", "/page")
        try cache.store(HTTPResponse(statusCode: 200, headers: ["Content-Type": "text/html"], body: Data([0, 1, 2, 255])), for: target)
        let found = try #require(try cache.cached(for: target))
        #expect(found.statusCode == 200)
        #expect(found.headers["Content-Type"] == "text/html")
        #expect(found.body == Data([0, 1, 2, 255]))
    }

    @Test("An unknown URL is a miss")
    func miss() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        #expect(try FileResponseCache(directory: dir.url).cached(for: secureURL("a.example", "/none")) == nil)
    }

    @Test("A directory that does not exist yet is simply a miss")
    func missingDirectory() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url.appendingPathComponent("not-created"))
        #expect(try cache.cached(for: secureURL("a.example")) == nil)
    }

    @Test("URLs that differ only in the query string do not share an entry")
    func distinctKeys() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let one = try #require(URL(string: "https://a.example/p?x=1")), two = try #require(URL(string: "https://a.example/p?x=2"))
        try cache.store(HTTPResponse(statusCode: 200, body: Data("one".utf8)), for: one)
        try cache.store(HTTPResponse(statusCode: 200, body: Data("two".utf8)), for: two)
        #expect(try cache.cached(for: one)?.body == Data("one".utf8))
        #expect(try cache.cached(for: two)?.body == Data("two".utf8))
    }

    @Test("The cache survives a new instance on the same directory")
    func persists() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let target = secureURL("a.example", "/page")
        try FileResponseCache(directory: dir.url).store(HTTPResponse(statusCode: 200, body: Data("kept".utf8)), for: target)
        #expect(try FileResponseCache(directory: dir.url).cached(for: target)?.body == Data("kept".utf8))
    }

    // MARK: permissions

    @Test("The directory is created 0700 and entries are 0600")
    func permissionsOnCreate() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cacheDir = dir.url.appendingPathComponent("cache")
        try FileResponseCache(directory: cacheDir).store(HTTPResponse(statusCode: 200), for: secureURL("a.example"))
        #expect(try permissions(of: cacheDir) == 0o700)
        let files = try entryFiles(in: cacheDir)
        #expect(files.count == 1)
        for file in files { #expect(try permissions(of: file) == 0o600) }
    }

    @Test("A directory that already exists with looser permissions is tightened")
    func tightensExisting() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.url.path)
        try FileResponseCache(directory: dir.url).store(HTTPResponse(statusCode: 200), for: secureURL("a.example"))
        #expect(try permissions(of: dir.url) == 0o700)
    }

    @Test("No temporary file is left behind and none is ever world-readable")
    func noStrayFiles() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        for index in 0..<3 { try cache.store(HTTPResponse(statusCode: 200, body: Data([UInt8(index)])), for: secureURL("a.example")) }
        let all = try FileManager.default.contentsOfDirectory(at: dir.url, includingPropertiesForKeys: nil)
        #expect(all.allSatisfy { $0.pathExtension == "json" })
        for file in all { #expect(try permissions(of: file) == 0o600) }
    }

    // MARK: versions

    @Test("Storing again keeps the earlier version and serves the newest")
    func keepsSuperseded() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example", "/page")
        try cache.store(HTTPResponse(statusCode: 200, body: Data("first".utf8)), for: target)
        try cache.store(HTTPResponse(statusCode: 200, body: Data("second".utf8)), for: target)
        #expect(try cache.cached(for: target)?.body == Data("second".utf8))
        let files = try entryFiles(in: dir.url)
        #expect(files.count == 2)
        let bodies = try files.map { try String(decoding: Data(contentsOf: $0), as: UTF8.self) }
        #expect(bodies.contains { $0.contains(Data("first".utf8).base64EncodedString()) })
    }

    @Test("Versions of different URLs are counted separately")
    func versionsPerURL() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        try cache.store(HTTPResponse(statusCode: 200, body: Data("a".utf8)), for: secureURL("a.example", "/1"))
        try cache.store(HTTPResponse(statusCode: 200, body: Data("b".utf8)), for: secureURL("a.example", "/2"))
        try cache.store(HTTPResponse(statusCode: 200, body: Data("c".utf8)), for: secureURL("a.example", "/1"))
        #expect(try entryFiles(in: dir.url).count == 3)
        #expect(try cache.cached(for: secureURL("a.example", "/2"))?.body == Data("b".utf8))
    }

    // MARK: secrets and damage

    @Test("Set-Cookie headers are stripped before anything is written to disk")
    func stripsSetCookie() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example", "/page")
        try cache.store(HTTPResponse(statusCode: 200, headers: ["Set-Cookie": "sid=SUPERSECRET", "set-cookie2": "x=SUPERSECRET", "X-Ok": "1"], body: Data("body".utf8)), for: target)
        let found = try #require(try cache.cached(for: target))
        #expect(found.headers.keys.allSatisfy { !$0.lowercased().hasPrefix("set-cookie") })
        #expect(found.headers["X-Ok"] == "1")
        for file in try entryFiles(in: dir.url) {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("SUPERSECRET"))
        }
    }

    @Test("A corrupt newest entry falls back to the previous intact version")
    func corruptFallsBack() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example", "/page")
        try cache.store(HTTPResponse(statusCode: 200, body: Data("good".utf8)), for: target)
        try cache.store(HTTPResponse(statusCode: 200, body: Data("later".utf8)), for: target)
        let newest = try #require(try entryFiles(in: dir.url).last)
        try Data("not json".utf8).write(to: newest)
        #expect(try cache.cached(for: target)?.body == Data("good".utf8))
    }

    @Test("When every entry is corrupt it is a miss, not a crash")
    func corruptIsMiss() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example", "/page")
        try cache.store(HTTPResponse(statusCode: 200), for: target)
        for file in try entryFiles(in: dir.url) { try Data("not json".utf8).write(to: file) }
        #expect(try cache.cached(for: target) == nil)
    }

    @Test("An entry whose recorded URL differs from the one asked for is a miss")
    func urlVerified() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let one = secureURL("a.example", "/one")
        try cache.store(HTTPResponse(statusCode: 200, body: Data("one".utf8)), for: one)
        let file = try #require(try entryFiles(in: dir.url).first)
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(object["url"] as? String == one.absoluteString)
        object["url"] = secureURL("a.example", "/other").absoluteString
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        #expect(try cache.cached(for: one) == nil)
    }

    @Test("A cache location that is a file, not a directory, fails with a storage error")
    func notWritable() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let blocker = dir.url.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let cache = FileResponseCache(directory: blocker)
        #expect(throws: WebError.self) { try cache.store(HTTPResponse(statusCode: 200), for: secureURL("a.example")) }
    }

    @Test("purge removes every entry, superseded versions included")
    func purge() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url)
        let target = secureURL("a.example")
        try cache.store(HTTPResponse(statusCode: 200), for: target)
        try cache.store(HTTPResponse(statusCode: 200), for: target)
        try cache.purge()
        #expect(try cache.cached(for: target) == nil)
        #expect(try entryFiles(in: dir.url).isEmpty)
    }

    @Test("purge on a directory that does not exist is not an error")
    func purgeMissing() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let cache = FileResponseCache(directory: dir.url.appendingPathComponent("never-made"))
        try cache.purge()
        #expect(try cache.cached(for: secureURL("a.example")) == nil)
    }
}

@Suite("CrawlState")
struct CrawlStateTests {
    private func urls(_ count: Int) -> [URL] { (1...max(count, 1)).prefix(count).map { secureURL("a.example", "/p\($0)") } }

    @Test("A new state starts with every URL pending, in order, without duplicates")
    func startsPending() {
        let list = urls(3)
        let state = CrawlState(pending: list + [list[0]])
        #expect(state.pending == list)
        #expect(state.completed.isEmpty)
        #expect(state.failed.isEmpty)
    }

    @Test("Zero URLs is an empty, finished crawl")
    func empty() {
        let state = CrawlState(pending: [])
        #expect(state.pending.isEmpty)
        #expect(state.next == nil)
    }

    @Test("next is the first pending URL")
    func next() {
        let list = urls(2)
        #expect(CrawlState(pending: list).next == list[0])
    }

    @Test("Completing a URL moves it out of pending and never lists it twice")
    func complete() {
        let list = urls(3)
        var state = CrawlState(pending: list)
        state.markCompleted(list[0])
        state.markCompleted(list[0])
        #expect(state.pending == [list[1], list[2]])
        #expect(state.completed == [list[0]])
    }

    @Test("A failure is recorded with its reason and leaves pending")
    func fail() {
        let list = urls(2)
        var state = CrawlState(pending: list)
        state.markFailed(list[0], reason: "status 500")
        #expect(state.pending == [list[1]])
        #expect(state.failed[list[0]] == "status 500")
    }

    @Test("retryFailed puts failures back at the end of pending and clears the record")
    func retry() {
        let list = urls(3)
        var state = CrawlState(pending: list)
        state.markFailed(list[0], reason: "status 500")
        state.retryFailed()
        #expect(state.pending == [list[1], list[2], list[0]])
        #expect(state.failed.isEmpty)
    }

    @Test("Completing a URL that had failed clears its failure")
    func completeClearsFailure() {
        let list = urls(1)
        var state = CrawlState(pending: list)
        state.markFailed(list[0], reason: "status 500")
        state.markCompleted(list[0])
        #expect(state.failed.isEmpty)
        #expect(state.completed == list)
    }

    @Test("Saved and reloaded, the state is the same")
    func persistence() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let file = dir.url.appendingPathComponent("crawl.json")
        let list = urls(4)
        var state = CrawlState(pending: list)
        state.markCompleted(list[0])
        state.markFailed(list[1], reason: "status 404")
        try state.save(to: file)
        let loaded = try CrawlState.load(from: file)
        #expect(loaded.pending == [list[2], list[3]])
        #expect(loaded.completed == [list[0]])
        #expect(loaded.failed[list[1]] == "status 404")
    }

    @Test("The state file is 0600")
    func filePermissions() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let file = dir.url.appendingPathComponent("crawl.json")
        try CrawlState(pending: urls(1)).save(to: file)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("A corrupt state file is an error, never silently an empty crawl")
    func corrupt() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let file = dir.url.appendingPathComponent("crawl.json")
        try Data("not json".utf8).write(to: file)
        #expect(throws: WebError.self) { _ = try CrawlState.load(from: file) }
    }

    @Test("loadOrCreate resumes: completed URLs are skipped, new URLs are added")
    func resumes() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let file = dir.url.appendingPathComponent("crawl.json")
        let list = urls(3)
        var first = try CrawlState.loadOrCreate(at: file, pending: Array(list.prefix(2)))
        first.markCompleted(list[0])
        try first.save(to: file)

        let resumed = try CrawlState.loadOrCreate(at: file, pending: list)
        #expect(resumed.completed == [list[0]])
        #expect(resumed.pending == [list[1], list[2]])
    }

    @Test("loadOrCreate with no file creates a fresh state")
    func createsFresh() throws {
        let dir = try ScratchDirectory(); defer { dir.remove() }
        let list = urls(2)
        let state = try CrawlState.loadOrCreate(at: dir.url.appendingPathComponent("none.json"), pending: list)
        #expect(state.pending == list)
    }
}

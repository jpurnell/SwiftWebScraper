import Foundation

/// What a crawl has done and has left to do, so an interrupted one resumes where it stopped.
///
/// A value type: change it with the `mark…` methods, then ``save(to:)`` it. A URL is in exactly one of
/// three places: ``pending``, ``completed`` or ``failed``.
public struct CrawlState: Codable, Sendable, Equatable {
    /// URLs still to fetch, in order.
    public private(set) var pending: [URL]
    /// URLs fetched successfully, in the order they finished.
    public private(set) var completed: [URL]
    /// URLs that failed, with the reason. They stay here until ``retryFailed()``.
    public private(set) var failed: [URL: String]

    /// Starts a crawl of `pending`. Duplicates are dropped, keeping the first.
    public init(pending: [URL]) {
        var seen = Set<URL>()
        self.pending = pending.filter { seen.insert($0).inserted }
        self.completed = []
        self.failed = [:]
    }

    /// The next URL to fetch, or `nil` when none is left.
    public var next: URL? { pending.first }

    /// Records `url` as done, and clears any earlier failure for it.
    public mutating func markCompleted(_ url: URL) {
        pending.removeAll { $0 == url }
        failed[url] = nil
        if !completed.contains(url) { completed.append(url) }
    }

    /// Records why `url` failed and takes it out of ``pending``.
    public mutating func markFailed(_ url: URL, reason: String) {
        pending.removeAll { $0 == url }
        failed[url] = reason
    }

    /// Puts every failed URL back at the end of ``pending`` and clears the failure record.
    public mutating func retryFailed() {
        let retry = failed.keys.sorted { $0.absoluteString < $1.absoluteString }
        failed = [:]
        pending.append(contentsOf: retry.filter { !pending.contains($0) && !completed.contains($0) })
    }

    // MARK: persistence

    /// Writes the state atomically to `file`, readable only by the owner.
    ///
    /// - Throws: ``WebError/storageFailed(reason:)`` if it cannot be written.
    public func save(to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(self)
        } catch {
            throw WebError.storageFailed(reason: "could not encode the crawl state")
        }
        let manager = FileManager.default
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw WebError.storageFailed(reason: "could not write the crawl state")
            }
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            try manager.moveItem(at: temporary, to: file)
        } catch let error as WebError {
            throw error
        } catch {
            try? manager.removeItem(at: temporary)
            throw WebError.storageFailed(reason: "could not write the crawl state")
        }
    }

    /// Reads a saved state.
    ///
    /// - Throws: ``WebError/storageFailed(reason:)`` if the file cannot be read or decoded. An
    ///   unreadable file is never treated as an empty crawl, which would silently refetch everything.
    public static func load(from file: URL) throws -> CrawlState {
        do {
            return try JSONDecoder().decode(CrawlState.self, from: Data(contentsOf: file))
        } catch {
            throw WebError.storageFailed(reason: "the crawl state file is missing or unreadable")
        }
    }

    /// Resumes the state saved at `file`, or starts a new one if there is none.
    ///
    /// When resuming, URLs in `pending` that the state has never seen are appended; ones it has
    /// completed or failed are not re-added.
    ///
    /// - Throws: ``WebError/storageFailed(reason:)`` if a file exists but cannot be read.
    public static func loadOrCreate(at file: URL, pending: [URL]) throws -> CrawlState {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return CrawlState(pending: pending)
        }
        var state = try load(from: file)
        let known = Set(state.pending).union(state.completed).union(state.failed.keys)
        var seen = known
        state.pending.append(contentsOf: pending.filter { seen.insert($0).inserted })
        return state
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey { case pending, completed, failed }

    /// Decodes the state. `failed` is stored with string keys, because a dictionary keyed by `URL`
    /// would otherwise encode as a flat array.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pending = try container.decode([URL].self, forKey: .pending)
        completed = try container.decode([URL].self, forKey: .completed)
        let reasons = try container.decode([String: String].self, forKey: .failed)
        failed = Dictionary(uniqueKeysWithValues: reasons.compactMap { key, reason in
            URL(string: key).map { ($0, reason) }
        })
    }

    /// Encodes the state with `failed` keyed by URL string.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pending, forKey: .pending)
        try container.encode(completed, forKey: .completed)
        try container.encode(Dictionary(uniqueKeysWithValues: failed.map { ($0.key.absoluteString, $0.value) }), forKey: .failed)
    }
}

import Foundation
import Logging

/// Keeps fetched responses so a page is requested once and parsed as often as needed.
public protocol ResponseCaching: Sendable {
    /// The stored response for `url`, or `nil` if there is none.
    func cached(for url: URL) throws -> HTTPResponse?
    /// Stores `response` for `url`.
    ///
    /// - Throws: ``WebError/storageFailed(reason:)`` if it cannot be written.
    func store(_ response: HTTPResponse, for url: URL) throws
}

/// A cache that keeps each response as a JSON file in a private directory.
///
/// Authenticated pages are personal data, so the cache is strict about what it writes and where:
/// - the directory is `0700` and every file `0600`, set when they are created and re-applied to a
///   directory that already existed more loosely;
/// - `Set-Cookie` headers are removed before anything is written, so the cache never holds a session;
/// - the request, and its credentials, are never stored at all.
///
/// **Nothing is overwritten.** Storing a URL again writes a new version beside the old one, and
/// ``cached(for:)`` serves the newest that can be read. Superseded versions stay until ``purge()``.
///
/// Files are named from a hash of the URL and verified against the full URL stored inside, so a hash
/// collision is a miss and never the wrong page. A file that cannot be decoded is skipped in favour
/// of an older version, and is a miss if none remains.
public struct FileResponseCache: ResponseCaching {
    private struct Entry: Codable {
        let url: String
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    private let directory: URL

    /// Creates a cache in `directory`, which is created on the first write.
    public init(directory: URL) {
        self.directory = directory
    }

    /// The newest readable stored response for `url`.
    public func cached(for url: URL) throws -> HTTPResponse? {
        for file in try versions(of: url).reversed() {
            guard let entry = Self.readEntry(at: file), entry.url == url.absoluteString else { continue }
            return HTTPResponse(statusCode: entry.statusCode, headers: entry.headers, body: entry.body)
        }
        return nil
    }

    /// Writes `response` as a new version, without its `Set-Cookie` headers.
    public func store(_ response: HTTPResponse, for url: URL) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw WebError.storageFailed(reason: "could not prepare the cache directory")
        }

        let headers = response.headers.filter { !$0.key.lowercased().hasPrefix("set-cookie") }
        let entry = Entry(url: url.absoluteString, statusCode: response.statusCode, headers: headers, body: response.body)
        let data: Data
        do {
            data = try JSONEncoder().encode(entry)
        } catch {
            throw WebError.storageFailed(reason: "could not encode a cache entry")
        }

        let next = try versions(of: url).count + 1
        let name = "\(Self.fingerprint(url.absoluteString)).\(Self.zeroPadded(String(next), to: 6)).json"
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let final = directory.appendingPathComponent(name)
        // Created 0600 from the first byte, then renamed into place, so no reader sees a partial file.
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw WebError.storageFailed(reason: "could not write a cache entry")
        }
        do {
            try manager.moveItem(at: temporary, to: final)
        } catch {
            try? manager.removeItem(at: temporary)
            throw WebError.storageFailed(reason: "could not finish writing a cache entry")
        }
    }

    /// Deletes every cached entry, superseded versions included. Does nothing if the directory is absent.
    public func purge() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        do {
            for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try manager.removeItem(at: file)
            }
        } catch {
            throw WebError.storageFailed(reason: "could not purge the cache")
        }
    }

    /// An entry file's contents, or `nil` if it cannot be read or decoded. A damaged entry is skipped,
    /// not fatal: an older version, or a refetch, covers for it.
    private static func readEntry(at file: URL) -> Entry? {
        do {
            return try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
        } catch {
            logger.warning("Skipping an unreadable cache entry", metadata: ["entry": "\(file.lastPathComponent)"])
            return nil
        }
    }

    private static let logger = Logger(label: "SwiftWeb.FileResponseCache")

    /// Entry files for `url`, oldest first. Empty if the directory does not exist yet.
    private func versions(of url: URL) throws -> [URL] {
        let fingerprint = Self.fingerprint(url.absoluteString)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            throw WebError.storageFailed(reason: "could not list the cache directory")
        }
        return files
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.split(separator: ".").first.map(String.init) == fingerprint }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// FNV-1a, 64-bit, as 16 hex digits. Not cryptographic: it only names files, and the URL stored
    /// inside each entry settles identity.
    private static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return zeroPadded(String(hash, radix: 16), to: 16)
    }

    private static func zeroPadded(_ text: String, to length: Int) -> String {
        String(repeating: "0", count: max(0, length - text.count)) + text
    }
}

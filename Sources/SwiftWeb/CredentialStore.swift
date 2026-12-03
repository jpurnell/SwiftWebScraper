import Foundation
#if canImport(Security)
import Security
#endif

/// Somewhere to keep a ``Secret`` between runs, such as a pasted session cookie.
///
/// Secrets are keyed by an account name and the host they are for. Implementations must keep them
/// out of plain-text files and out of their own descriptions.
public protocol CredentialStoring: Sendable {
    /// The secret for `account` on `host`, or `nil` if none is stored.
    func load(account: String, host: String) async throws -> Secret?
    /// Stores `secret`, replacing any existing value for the same account and host.
    func save(_ secret: Secret, account: String, host: String) async throws
    /// Removes the secret. Does nothing if there is none.
    func delete(account: String, host: String) async throws
}

/// A store that lives only in memory. For tests, and for secrets that should not outlive the process.
public actor InMemoryCredentialStore: CredentialStoring {
    private var secrets: [String: Secret] = [:]

    /// Creates an empty store.
    public init() {}

    /// The secret for `account` on `host`, if any.
    public func load(account: String, host: String) -> Secret? { secrets[Self.key(account, host)] }
    /// Stores a secret.
    public func save(_ secret: Secret, account: String, host: String) { secrets[Self.key(account, host)] = secret }
    /// Removes a secret.
    public func delete(account: String, host: String) { secrets[Self.key(account, host)] = nil }

    private static func key(_ account: String, _ host: String) -> String { "\(host.lowercased())\n\(account)" }
}

extension InMemoryCredentialStore: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A fixed string; the stored secrets are never listed.
    public nonisolated var description: String { "InMemoryCredentialStore(secrets redacted)" }
    /// Same as ``description``.
    public nonisolated var debugDescription: String { description }
    /// No children, so `dump` cannot print secrets.
    public nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}

#if canImport(Security)
/// A store backed by the macOS/iOS Keychain, as generic passwords.
///
/// Each item is filed under the service `"<service>:<host>"` and the account name. Items are
/// readable only while the device is unlocked and do not sync to other devices. Not available on
/// Linux, where ``InMemoryCredentialStore`` is the only store.
public struct KeychainCredentialStore: CredentialStoring {
    private let service: String

    /// Creates a store.
    ///
    /// - Parameter service: Groups this store's items in the Keychain. Default `SwiftWeb`.
    public init(service: String = "SwiftWeb") {
        self.service = service
    }

    /// Reads the secret, or `nil` if there is none.
    public func load(account: String, host: String) async throws -> Secret? {
        var query = baseQuery(account, host)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw failure(status)
        }
        return Secret(text)
    }

    /// Stores the secret, replacing any existing one.
    public func save(_ secret: Secret, account: String, host: String) async throws {
        let data = Data(secret.reveal().utf8)
        let update = SecItemUpdate(baseQuery(account, host) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw failure(update) }
        var item = baseQuery(account, host)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw failure(status) }
    }

    /// Deletes the secret.
    public func delete(account: String, host: String) async throws {
        let status = SecItemDelete(baseQuery(account, host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private func baseQuery(_ account: String, _ host: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(service):\(host.lowercased())",
            kSecAttrAccount as String: account
        ]
    }

    private func failure(_ status: OSStatus) -> WebError {
        WebError.storageFailed(reason: "keychain returned status \(status)")
    }
}
#endif

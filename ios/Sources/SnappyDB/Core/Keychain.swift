import Foundation
import Security

// MARK: - Protocol

// Where an encryption key lives; the Keychain, or memory in tests
package protocol KeyStore: AnyObject, Sendable {
    func read() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
}

// MARK: - Keychain

package final class Keychain: KeyStore {

    // MARK: Private Properties
    private let service: String
    private let accessGroup: String?

    // A shared group needs the data protection keychain on macOS; package so tests can check it
    package var query: [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: Keychain.account]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    // MARK: Public Properties
    package static let account = account(sharedAppID: Location.sharedAppID)

    // One account for every key, with the bundle id on a shared Mac so other apps' keys never match
    package static func account(sharedAppID: String?) -> String {
        sharedAppID.map { "SnappyDB.\($0)" } ?? "SnappyDB"
    }

    // MARK: init
    // Saved as SnappyDB.<name>; with an access group the key is shared with the app's extensions that list the same group
    package init(name: String, accessGroup: String? = nil) {
        self.service = Wipe.prefix + name
        self.accessGroup = accessGroup
    }

    // MARK: Keychain Operations

    // Nil when no key has been saved yet. Without a group, a miss looks again in the data protection keychain,
    // where a search with no group covers every group the app belongs to, so a key saved for an extension is found too
    package func read() throws -> Data? {
        if let data = try copy(query) { return data }
        guard let fallback = fallbackQuery else { return nil }
        return try copy(fallback)
    }

    // Package so tests can check it
    package var fallbackQuery: [String: Any]? {
        guard accessGroup == nil else { return nil }
        var any = query
        any[kSecUseDataProtectionKeychain as String] = true
        return any
    }

    private func copy(_ query: [String: Any]) throws -> Data? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Keychain.error(for: status) }
        guard let data = result as? Data else { throw SnappyError.keychain(status) }
        return data
    }

    // Readable after first unlock so background work can still load
    package func save(_ data: Data) throws {
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Keychain.error(for: status) }
    }

    // A missing key counts as deleted
    package func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Keychain.error(for: status) }
    }

    // MARK: Wipe

    // Every key SnappyDB saved, whatever its name; each shared group is deleted on its own
    package static func deleteAll(accessGroups: [String]) throws {
        for query in deleteAllQueries(accessGroups: accessGroups) {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw error(for: status) }
        }
    }

    // Package so tests can check them without deleting real keys
    package static func deleteAllQueries(accessGroups: [String]) -> [[String: Any]] {
        let all: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
        return [all] + accessGroups.map { group in
            all.merging([kSecAttrAccessGroup as String: group, kSecUseDataProtectionKeychain as String: true]) { _, new in new }
        }
    }

    // Before first unlock the Keychain refuses with errSecInteractionNotAllowed
    package static func error(for status: OSStatus) -> SnappyError {
        status == errSecInteractionNotAllowed ? .deviceLocked : .keychain(status)
    }
}

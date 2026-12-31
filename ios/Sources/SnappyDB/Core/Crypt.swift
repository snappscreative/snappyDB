import CryptoKit
import Foundation
import Security

// MARK: - Crypt

// Encrypts when enabled, and always opens encrypted bytes, so turning encryption off, or moving back from Advanced, converts files back.
// The key is locked, since blob reads run side by side
package final class Crypt: @unchecked Sendable {

    // MARK: Public Properties
    package let isEnabled: Bool
    // For blobs: with encryption off, bytes that only look encrypted are the caller's own data
    package let passesUndecryptable: Bool

    // MARK: Private Properties
    private let lock = NSLock()
    private let keyStore: KeyStore
    private var cachedKey: SymmetricKey?
    private var watch: WipeWatch
    private static let marker = Data("SNAPPYDB1".utf8)

    // MARK: init
    package init(isEnabled: Bool, keyStore: KeyStore, wipes: WipeCounter, passesUndecryptable: Bool = false) {
        self.isEnabled = isEnabled
        self.passesUndecryptable = passesUndecryptable
        self.keyStore = keyStore
        self.watch = WipeWatch(wipes)
    }

    // MARK: Crypt Operations

    // Plain data passes through when encryption is off
    package func encrypt(_ data: Data) throws -> Data {
        guard isEnabled else { return data }
        return try Crypt.marker + SnappyAES.encrypt(data, key: lock.withLock { try key() })
    }

    // Encrypted bytes start with the marker, anything else is plain
    package static func isEncrypted(_ data: Data) -> Bool {
        data.starts(with: marker)
    }

    // needsConversion when the bytes are in the other format, so the owner rewrites them
    package func open(_ raw: Data) throws -> (data: Data, needsConversion: Bool) {
        guard Crypt.isEncrypted(raw) else { return (raw, isEnabled) }
        do {
            return (try decrypt(raw), !isEnabled)
        } catch is SnappyError where passesUndecryptable && !isEnabled {
            return (raw, false)
        }
    }

    // After everything was rewritten as plain and no encrypted copy is left, the key has nothing to open
    package func deleteKey() throws {
        try lock.withLock {
            try keyStore.delete()
            cachedKey = nil
        }
    }

    // MARK: Private

    private func decrypt(_ data: Data) throws -> Data {
        guard let key = try lock.withLock({ try existingKey() }) else { throw SnappyError.keyNotFound }
        return try SnappyAES.decrypt(data.dropFirst(Crypt.marker.count), key: key)
    }

    // Creates and saves the key on first use
    private func key() throws -> SymmetricKey {
        if let key = try existingKey() { return key }
        let key = SymmetricKey(size: .bits256)
        do {
            try keyStore.save(key.withUnsafeBytes { Data($0) })
        } catch SnappyError.keychain(errSecDuplicateItem) {
            // Another process saved a key first, use that one
            guard let saved = try existingKey() else { throw SnappyError.keyNotFound }
            return saved
        }
        cachedKey = key
        return key
    }

    // A key cached before a wipe was deleted with it
    private func existingKey() throws -> SymmetricKey? {
        if watch.wiped() { cachedKey = nil }
        if let cachedKey { return cachedKey }
        guard let data = try keyStore.read() else { return nil }
        cachedKey = SymmetricKey(data: data)
        return cachedKey
    }
}

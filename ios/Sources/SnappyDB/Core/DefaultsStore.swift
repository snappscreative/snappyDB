import Foundation
import Synchronization

// MARK: - DefaultsStore

// Small values in UserDefaults as SnappyDB.<name>, with the copy from before a migration as SnappyDB.<name>.premigration; no backups.
// A suite shares them with extensions
package final class DefaultsStore: ByteStore {

    // MARK: Private Properties
    private let defaults: UserDefaults
    private let crypt: Crypt
    private let isProtectedDataAvailable: () -> Bool
    private static let unlockedOnce = Atomic<Bool>(false)

    // MARK: init
    package init(defaults: UserDefaults, crypt: Crypt, isProtectedDataAvailable: @escaping () -> Bool = DefaultsStore.probeProtectedData) {
        self.defaults = defaults
        self.crypt = crypt
        self.isProtectedDataAvailable = isProtectedDataAvailable
    }

    // A suite can be shared with extensions
    package var isShared: Bool { defaults !== UserDefaults.standard }

    // MARK: Store Operations

    // Nil when the key is missing, anything that isn't bytes was written elsewhere; needsConversion when encryption was switched on or off.
    // Before first unlock every key reads as missing, so a miss is checked, otherwise the next save would replace the real value
    package func read(_ name: String) throws -> (data: Data, raw: Data, needsConversion: Bool)? {
        guard let value = defaults.object(forKey: key(name)) else {
            guard isProtectedDataAvailable() else { throw SnappyError.deviceLocked }
            return nil
        }
        guard let raw = value as? Data else { throw SnappyError.corrupted }
        let opened = try crypt.open(raw)
        return (opened.data, raw, opened.needsConversion)
    }

    package func write(_ data: Data, to name: String) throws {
        defaults.set(try crypt.encrypt(data), forKey: key(name))
    }

    // No backups in UserDefaults, so deleting and resetting are the same
    package func delete(_ name: String) throws {
        defaults.removeObject(forKey: key(name))
    }

    package func reset(_ name: String) throws {
        try delete(name)
    }

    package func storedFiles(_ name: String) throws -> [URL] { [] }

    package func writeSnapshot(_ raw: Data, of name: String) throws {
        defaults.set(raw, forKey: key(name) + ".premigration")
    }

    package func restoreSnapshot(_ name: String, validate: (Data) throws -> Void) throws {
        guard let raw = defaults.data(forKey: key(name) + ".premigration") else { throw SnappyError.backupNotFound }
        try validate(crypt.open(raw).data)
        defaults.set(raw, forKey: key(name))
    }

    package func restoreBackup(_ name: String, validate: (Data) throws -> Void) throws {
        throw SnappyError.backupNotFound
    }

    package func hasEncryptedCopies(_ name: String) -> Bool {
        defaults.data(forKey: key(name) + ".premigration").map(Crypt.isEncrypted) ?? false
    }

    package func deleteKey() throws {
        try crypt.deleteKey()
    }

    // MARK: Protected Data

    // A file in the until-first-unlock class can't be written before first unlock; once it could, it stays so until the device restarts. A Mac has no such state
    package static func probeProtectedData() -> Bool {
        guard SnappyError.hasDataProtection, !unlockedOnce.load(ordering: .acquiring) else { return true }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SnappyDB.probe")
        do {
            try Data().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            unlockedOnce.store(true, ordering: .releasing)
            return true
        } catch {
            return !(SnappyError.lockedIfProtected(error) is SnappyError)
        }
    }

    // MARK: Private

    private func key(_ name: String) -> String {
        Wipe.prefix + name
    }
}

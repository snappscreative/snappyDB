@_exported import SnappyDB
import Foundation

// MARK: - Service

public extension Service {

    /// Encrypted with AES-256-GCM, its key created on first use and kept in the Keychain as `SnappyDB.<storageName>`, readable after first unlock.
    /// Turning encryption on or off converts the file on the next read; once a file is plain again with no encrypted copy left, the key is deleted.
    /// With a keychain access group, the app's extensions in that group can open it too.
    init(encryptionEnabled: Bool, backupEnabled: Bool = false, keychainAccessGroup: String? = nil, location: Location = .local) {
        self.init(.file(encrypted: encryptionEnabled, backups: backupEnabled, accessGroup: keychainAccessGroup), location: location)
    }

    /// Keeps the file as it was before the last write as `<storageName>.json.backup`; `restoreBackup()` puts it back. Turning backups off deletes it on the next write.
    init(backupEnabled: Bool, location: Location = .local) {
        self.init(.file(encrypted: false, backups: backupEnabled, accessGroup: nil), location: location)
    }

    /// Replaces the file with the copy kept before the last write, only if that copy can be read. A database keeps no backup and throws `backupNotFound`.
    func restoreBackup() async throws {
        try await collection().restoreBackup()
    }
}

// MARK: - SingleValueService

public extension SingleValueService {

    /// The value file encrypted, its key in the Keychain as `SnappyDB.values.<name>`; optionally with a backup of the previous value.
    convenience init(name: String, encryptionEnabled: Bool, backupEnabled: Bool = false, location: Location = .local) {
        self.init(name: name, kind: .file(location: location, encrypted: encryptionEnabled, backups: backupEnabled), environment: .live)
    }

    /// The value file with a backup of the previous value; `restoreBackup()` puts it back.
    convenience init(name: String, backupEnabled: Bool, location: Location = .local) {
        self.init(name: name, kind: .file(location: location, encrypted: false, backups: backupEnabled), environment: .live)
    }

    /// The value in UserDefaults, encrypted; with a keychain access group and a shared suite, the app's extensions can read it too.
    convenience init(name: String, userDefaults: UserDefaults, encryptionEnabled: Bool, keychainAccessGroup: String? = nil) {
        self.init(name: name, kind: .defaults(suite: SingleValueService.suiteID(userDefaults), encrypted: encryptionEnabled, accessGroup: keychainAccessGroup), userDefaults: userDefaults, environment: .live)
    }

    /// Kept in the app group's UserDefaults suite, so the app's extensions read and write the same value; every Service for the group shares one state.
    /// The last write wins between processes, and a write never replaces a value the other process left unreadable.
    convenience init(name: String, appGroup: String) {
        let suite = UserDefaults(suiteName: appGroup) ?? .standard
        self.init(name: name, kind: .defaults(suite: appGroup, encrypted: false, accessGroup: nil), userDefaults: suite, environment: .live)
    }

    /// Replaces the value with the copy kept before its last write, only if that copy can be read.
    func restoreBackup() async throws {
        try restoreFromBackup()
    }
}

// MARK: - BlobService

public extension BlobService {

    /// Each file encrypted, the key in the Keychain as `SnappyDB.blobs.<folder>`; optionally with a backup of each file's previous bytes.
    convenience init(folder: String, encryptionEnabled: Bool, backupEnabled: Bool = false, location: Location = .local) {
        self.init(folder: folder, files: BlobService.local(folder: folder, location: location, encrypted: encryptionEnabled, backups: backupEnabled, environment: .live), wipes: .shared)
    }

    /// Each file with a backup of its previous bytes; `restoreBackup(named:)` puts it back.
    convenience init(folder: String, backupEnabled: Bool, location: Location = .local) {
        self.init(folder: folder, files: BlobService.local(folder: folder, location: location, encrypted: false, backups: backupEnabled, environment: .live), wipes: .shared)
    }

    /// Replaces the file with the copy kept before its last write, only if that copy can be read.
    func restoreBackup(named name: String) async throws {
        try restoreFromBackup(named: name)
    }
}

// MARK: - Location

public extension Location {

    /// The app group's container, shared with the app's extensions, such as a widget. Writes are coordinated across processes,
    /// and a change another process made is read again. Wipe it with `SnappyOperation.wipe(appGroups:)`.
    static func appGroup(_ identifier: String) -> Location {
        Location(.appGroup(identifier))
    }
}

import Foundation

// MARK: - Struct

/// An operation across everything SnappyDB keeps. A struct like `SnappyError`, so operations added in later versions don't break your code.
/// Unchecked because UserDefaults is thread safe but not marked Sendable
public struct SnappyOperation: @unchecked Sendable {

    // MARK: Private Properties
    private let kind: Kind

    private enum Kind {
        case wipe(directories: [URL], appGroups: [String], userDefaults: [UserDefaults], keychainAccessGroups: [String])
    }

    // MARK: Public Properties

    /// For logout: the local folder with every collection, database, value, blob and copy in it, the passed app groups' SnappyDB folders,
    /// the `SnappyDB.*` keys in each UserDefaults, and the Keychain keys, which would otherwise survive a reinstall.
    /// Folders passed with `.directory`, keys shared through a keychain group, iCloud blobs and Supabase's own rows go only when passed or reset by the app.
    public static func wipe(directories: [URL] = [], appGroups: [String] = [], userDefaults: [UserDefaults] = [.standard], keychainAccessGroups: [String] = []) -> SnappyOperation {
        SnappyOperation(kind: .wipe(directories: directories, appGroups: appGroups, userDefaults: userDefaults, keychainAccessGroups: keychainAccessGroups))
    }

    // MARK: init
    private init(kind: Kind) {
        self.kind = kind
    }

    // MARK: Operations

    /// Waits for operations already running, then deletes; anything that was waiting for it throws `CancellationError`, and open services forget what they loaded.
    /// Files go before the Keychain keys, so a failed delete never leaves encrypted files without their key; run it again after an error.
    public func run() async throws {
        switch kind {
        case .wipe(let directories, let appGroups, let userDefaults, let groups):
            let folders = try [Location.localURL()] + appGroups.map(Location.appGroupURL) + directories
            try Wipe.run(folders: folders, userDefaults: userDefaults, wipes: .shared) {
                try Keychain.deleteAll(accessGroups: groups)
            }
        }
    }
}

import Foundation

// MARK: - Location

/// Where SnappyDB keeps its files.
public struct Location: Sendable, Hashable {

    // MARK: Package
    package enum Kind: Sendable, Hashable {
        case local
        case subfolder(String)
        case appGroup(String)
        case directory(URL)
    }

    package let kind: Kind

    package init(_ kind: Kind) {
        self.kind = kind
    }

    // MARK: Public Properties

    /// Application Support/SnappyDB. `SnappyOperation.wipe()` deletes it.
    public static let local = Location(.local)

    /// A folder of its own inside the local folder, for a package built on SnappyDB; wiped with it.
    public static func subfolder(_ name: String) -> Location {
        Location(.subfolder(name))
    }

    /// Any folder you choose; wipe it by passing it to `SnappyOperation.wipe(directories:)`.
    public static func directory(_ url: URL) -> Location {
        Location(.directory(url))
    }

    // MARK: Package

    // Stable without touching the disk, so open services can be matched to their file
    package var id: String {
        switch kind {
        case .local: return "local"
        case .subfolder(let name): return "local/" + name
        case .appGroup(let group): return "group:" + group
        case .directory(let url): return "dir:" + url.standardizedFileURL.path
        }
    }

    // Another process may write the same files
    package var isShared: Bool {
        if case .appGroup = kind { return true }
        return false
    }

    // Creates the folder when missing; a protected folder before first unlock throws deviceLocked
    package func url() throws -> URL {
        do {
            let base = try baseURL()
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            return base
        } catch let error as CocoaError where kind.isAppGroup && error.code == .fileWriteNoPermission {
            // A Mac app without the App Groups capability gets a container path it can't write to
            throw SnappyError.appGroupUnavailable
        } catch {
            throw SnappyError.lockedIfProtected(error)
        }
    }

    // MARK: Shared Mac

    // A Mac app outside the sandbox shares Application Support and the login Keychain with every other such app; its bundle id keeps its files and keys apart
    package static let sharedAppID: String? = {
        #if os(macOS)
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else { return nil }
        return Bundle.main.bundleIdentifier
        #else
        return nil
        #endif
    }()

    package static func localFolder(in support: URL, sharedAppID: String?) -> URL {
        let parent = sharedAppID.map { support.appendingPathComponent($0, isDirectory: true) } ?? support
        return parent.appendingPathComponent("SnappyDB", isDirectory: true)
    }

    // The local folder, which wipe deletes
    package static func localURL() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return localFolder(in: support, sharedAppID: sharedAppID)
    }

    // The SnappyDB folder in an app group's container
    package static func appGroupURL(_ group: String) throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { throw SnappyError.appGroupUnavailable }
        return container.appendingPathComponent("SnappyDB", isDirectory: true)
    }

    // MARK: Private

    private func baseURL() throws -> URL {
        switch kind {
        case .local: return try Location.localURL()
        case .subfolder(let name):
            guard FileName.isPlain(name) else { throw SnappyError.invalidName }
            return try Location.localURL().appendingPathComponent(name, isDirectory: true)
        case .appGroup(let group): return try Location.appGroupURL(group)
        case .directory(let url): return url
        }
    }
}

// MARK: - Folder

// A location's folder, looked up and created once, and again after a wipe deleted it
package final class Folder: @unchecked Sendable {

    // MARK: Private Properties
    private let lock = NSLock()
    private let location: Location
    private let path: String?
    private var cached: URL?
    private var watch: WipeWatch

    // MARK: init
    // path is a subfolder inside the location, such as values or blobs/<folder>
    package init(_ location: Location, path: String? = nil, wipes: WipeCounter) {
        self.location = location
        self.path = path
        self.watch = WipeWatch(wipes)
    }

    // A folder that isn't a location, such as an iCloud container, resolved by the caller each time
    package static func resolved(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Folder Operations

    // Locked, since blob reads run side by side
    package func url() throws -> URL {
        try lock.withLock { try resolve() }
    }

    // MARK: Private

    private func resolve() throws -> URL {
        if watch.wiped() { cached = nil }
        if let cached { return cached }
        var url = try location.url()
        if let path {
            url = url.appendingPathComponent(path, isDirectory: true)
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch { throw SnappyError.lockedIfProtected(error) }
        }
        cached = url
        return url
    }
}

// MARK: - FileName

package enum FileName {

    // No slashes, colons or control characters, no leading dot and no backup or migration-copy suffix, so nothing lands outside its folder or over a copy
    package static func isPlain(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 200, !name.hasPrefix("."), !name.hasSuffix(".backup"), !name.hasSuffix(".premigration") else { return false }
        return !name.contains("/") && !name.contains("\\") && !name.contains(":") && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

// MARK: - Kind

extension Location.Kind {

    var isAppGroup: Bool {
        if case .appGroup = self { return true }
        return false
    }
}

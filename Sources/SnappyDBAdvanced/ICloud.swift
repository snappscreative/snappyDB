import Foundation
import SnappyDB

// MARK: - Enum

/// Where iCloud blobs go in the app's iCloud container.
public enum ICloudVisibility: Sendable {
    /// In the container's Documents folder, shown in the Files app under the app's name.
    case visibleInFiles
    /// In the container outside Documents, synced but only the app sees it.
    case hidden
}

// MARK: - BlobService

public extension BlobService {

    /// Files in an iCloud container as they are, without encryption or backups, so they open on every device and in the Files app.
    /// Pass the container identifier when the app has more than one. To stop using iCloud, ship a version that calls `moveAll(to:)` with a local BlobService first.
    convenience init(folder: String, iCloud visibility: ICloudVisibility, container identifier: String? = nil) {
        let container = ICloudContainer(visibility: visibility, identifier: identifier,
                                        containerURL: { FileManager.default.url(forUbiquityContainerIdentifier: identifier) },
                                        identityToken: { FileManager.default.ubiquityIdentityToken as? NSObject },
                                        infoDictionary: Bundle.main.infoDictionary)
        self.init(folder: folder, container: container)
    }

    // A container the tests build
    package convenience init(folder: String, container: ICloudContainer) {
        let files: Result<FileStore, SnappyError> = FileName.isPlain(folder)
            ? .success(FileStore(directory: { try Folder.resolved(container.url().appendingPathComponent(folder, isDirectory: true)) }, crypt: nil, backupEnabled: false, coordinated: true))
            : .failure(.invalidName)
        self.init(folder: folder, files: files, wipes: .shared)
    }
}

// MARK: - ICloudContainer

// The container's folder, looked up again only when the iCloud account changes, since the lookup can be slow
package final class ICloudContainer: @unchecked Sendable {

    // MARK: Private Properties
    private let lock = NSLock()
    private let visibility: ICloudVisibility
    private let identifier: String?
    private let containerURL: () -> URL?
    private let identityToken: () -> NSObject?
    private let infoDictionary: [String: Any]?
    private var cachedURL: URL?
    private var cachedToken: NSObject?

    // MARK: init
    package init(visibility: ICloudVisibility, identifier: String?, containerURL: @escaping () -> URL?, identityToken: @escaping () -> NSObject?, infoDictionary: [String: Any]?) {
        self.visibility = visibility
        self.identifier = identifier
        self.containerURL = containerURL
        self.identityToken = identityToken
        self.infoDictionary = infoDictionary
    }

    // MARK: Container Operations

    // The lookup can be slow, so only the cache is locked; two first callers may both look it up and get the same URL
    package func url() throws -> URL {
        let token = identityToken()
        if let token, let cached = lock.withLock({ cachedToken?.isEqual(token) == true ? cachedURL : nil }) { return cached }
        guard visibility == .hidden || isDocumentScopePublic else { throw SnappyError.iCloudNotPublic }
        guard token != nil, let container = containerURL() else { throw SnappyError.iCloudUnavailable }
        let base = visibility == .visibleInFiles ? container.appendingPathComponent("Documents", isDirectory: true) : container
        lock.withLock {
            cachedURL = base
            cachedToken = token
        }
        return base
    }

    // MARK: Private

    // The app declares it in Info.plist under NSUbiquitousContainers, for the container it opens: the one passed, or the only one listed
    private var isDocumentScopePublic: Bool {
        let containers = infoDictionary?["NSUbiquitousContainers"] as? [String: Any] ?? [:]
        let entry: Any?
        if let identifier {
            entry = containers[identifier]
        } else {
            guard containers.count == 1 else { return false }
            entry = containers.values.first
        }
        return (entry as? [String: Any])?["NSUbiquitousContainerIsDocumentScopePublic"] as? Bool == true
    }
}

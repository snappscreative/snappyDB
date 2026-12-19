import Foundation

// MARK: - ByteStore

// Where a single value keeps its bytes: a file, or UserDefaults
package protocol ByteStore: AnyObject {
    func read(_ name: String) throws -> (data: Data, raw: Data, needsConversion: Bool)?
    func write(_ data: Data, to name: String) throws
    func delete(_ name: String) throws
    func reset(_ name: String) throws
    func writeSnapshot(_ raw: Data, of name: String) throws
    func restoreSnapshot(_ name: String, validate: (Data) throws -> Void) throws
    func restoreBackup(_ name: String, validate: (Data) throws -> Void) throws
    func hasEncryptedCopies(_ name: String) -> Bool
    func deleteKey() throws
    // The file that holds the value; none in UserDefaults
    func storedFiles(_ name: String) throws -> [URL]
    // Another process may write it too, so a write reads it again first
    var isShared: Bool { get }
}

// MARK: - FileStore

// Bytes on disk in one folder, with optional encryption and backups; not locked itself, its owner calls it one operation at a time
package final class FileStore: ByteStore {

    // MARK: Private Properties
    private let directory: () throws -> URL
    private let crypt: Crypt?
    private let backupEnabled: Bool
    private let coordinated: Bool
    private var insideExclusive = false
    private var exclusiveURLs: (name: String, file: URL, snapshot: URL)?
    private static let backupSuffix = ".backup"
    private static let snapshotSuffix = ".premigration"

    // MARK: init
    // No crypt keeps the bytes as they are; coordinated goes through NSFileCoordinator, for iCloud and app groups
    package init(directory: @escaping () throws -> URL, crypt: Crypt?, backupEnabled: Bool, coordinated: Bool = false) {
        self.directory = directory
        self.crypt = crypt
        self.backupEnabled = backupEnabled
        self.coordinated = coordinated
    }

    package var isShared: Bool { coordinated }

    // MARK: File Operations

    // Nil when the file is missing, raw is the bytes on disk, needsConversion when they are in the other format; a coordinated read downloads an iCloud file first
    package func read(_ name: String) throws -> (data: Data, raw: Data, needsConversion: Bool)? {
        try reading {
            try coordinate(reading: fileURL(name)) { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                let raw = try Data(contentsOf: url)
                let opened = try open(raw)
                return (opened.data, raw, opened.needsConversion)
            }
        }
    }

    // The file is written first, then the backup is updated from the previous bytes; with backups off, a backup left from before goes
    package func write(_ data: Data, to name: String) throws {
        try writing {
            let encrypted = try crypt?.encrypt(data) ?? data
            let previous = try coordinate(writing: fileURL(name), options: .forReplacing) { url in
                let previous = try previousBytes(at: url)
                try encrypted.write(to: url, options: .atomic)
                return previous
            }
            // An encrypted backup that fails to encrypt is left as it was rather than removed
            if let previous, backupBytes(previous) == nil { return }
            updateBackup(of: name, with: previous.flatMap(backupBytes))
        }
    }

    // Counts as a write; with backups the file is renamed to its backup in one step, so a crash can't lose it
    package func delete(_ name: String) throws {
        try writing {
            let backup = try backupURL(name)
            try coordinate(writing: fileURL(name), options: .forDeleting) { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                guard backupEnabled else { return try FileManager.default.removeItem(at: url) }
                try FileOps.replace(backup, with: url)
            }
        }
    }

    // Deletes the file without reading it; a missing file counts as deleted, the backup and migration copy are kept
    package func reset(_ name: String) throws {
        try writing {
            try coordinate(writing: fileURL(name), options: .forDeleting) { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    package func storedFiles(_ name: String) throws -> [URL] {
        [try fileURL(name)].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // Removes the folder with every file and copy in it
    package func deleteFolder() throws {
        try writing {
            try coordinate(writing: directory(), options: .forDeleting) { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    // The bytes from before a migration, as they were on disk; replaces the last copy and leaves the rolling backup alone
    package func writeSnapshot(_ raw: Data, of name: String) throws {
        try writing {
            try coordinate(writing: snapshotURL(name), options: .forReplacing) { try raw.write(to: $0, options: .atomic) }
        }
    }

    // The file, its backup and its migration copy, once the data moved to another backend
    package func removeAll(_ name: String) throws {
        try writing {
            for url in [try fileURL(name), try backupURL(name), try snapshotURL(name)] {
                try coordinate(writing: url, options: .forDeleting) { url in
                    guard FileManager.default.fileExists(atPath: url.path) else { return }
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // Stored file names in order, without copies or hidden files; iCloud files not downloaded yet are listed by their real name
    package func names() throws -> [String] {
        try reading {
            try coordinate(reading: directory()) { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return [] }
                return try FileManager.default.contentsOfDirectory(atPath: url.path)
                    .map { coordinated ? FileStore.iCloudName($0) : $0 }
                    .filter { !$0.hasPrefix(".") && !$0.hasSuffix(FileStore.backupSuffix) && !$0.hasSuffix(FileStore.snapshotSuffix) }
                    .sorted()
            }
        }
    }

    // When the file last changed, to notice a write from another process
    package func modificationDate(_ name: String) throws -> Date? {
        try reading {
            let url = try fileURL(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        }
    }

    // A read-modify-write that no other process can interleave with: one coordinated write around the whole body
    package func exclusively<R>(_ name: String, _ body: () throws -> R) throws -> R {
        guard coordinated, !insideExclusive else { return try body() }
        var error: NSError?
        var result: Result<R, Error>?
        // The file and its migration copy together, at the URLs the coordinator gives; nested coordination would deadlock
        NSFileCoordinator().coordinate(writingItemAt: try fileURL(name), options: .forMerging, writingItemAt: try snapshotURL(name), options: .forReplacing, error: &error) { file, snapshot in
            insideExclusive = true
            exclusiveURLs = (name, file, snapshot)
            defer { insideExclusive = false; exclusiveURLs = nil }
            result = Result { try body() }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    // MARK: Copies

    // Checks the backup can be read before it replaces the file
    package func restoreBackup(_ name: String, validate: (Data) throws -> Void) throws {
        try restore(name, from: backupURL(name), validate: validate)
    }

    // Same for the copy from before the last migration, which is kept
    package func restoreSnapshot(_ name: String, validate: (Data) throws -> Void) throws {
        try restore(name, from: snapshotURL(name), validate: validate)
    }

    // A backup or migration copy that only the key can open
    package func hasEncryptedCopies(_ name: String) -> Bool {
        [try? backupURL(name), try? snapshotURL(name)].compactMap { $0 }.contains { url in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: 16)).map(Crypt.isEncrypted) ?? false
        }
    }

    package func deleteKey() throws {
        try crypt?.deleteKey()
    }

    // MARK: Private

    private func restore(_ name: String, from url: URL, validate: (Data) throws -> Void) throws {
        try writing {
            guard FileManager.default.fileExists(atPath: url.path) else { throw SnappyError.backupNotFound }
            let raw = try Data(contentsOf: url)
            try validate(open(raw).data)
            try coordinate(writing: fileURL(name), options: .forReplacing) { try raw.write(to: $0, options: .atomic) }
        }
    }

    // A protected file before first unlock throws deviceLocked
    private func reading<R>(_ body: () throws -> R) throws -> R {
        do { return try body() } catch { throw SnappyError.lockedIfProtected(error) }
    }

    // Same, and asks for time to finish when the app goes to the background
    private func writing<R>(_ body: () throws -> R) throws -> R {
        try Background.finish { try reading(body) }
    }

    private func open(_ raw: Data) throws -> (data: Data, needsConversion: Bool) {
        try crypt?.open(raw) ?? (data: raw, needsConversion: false)
    }

    private func previousBytes(at url: URL) throws -> Data? {
        guard backupEnabled, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    // A backup beside an encrypted file is encrypted too; best effort, the write already succeeded
    private func backupBytes(_ previous: Data) -> Data? {
        guard let crypt, crypt.isEnabled, !Crypt.isEncrypted(previous) else { return previous }
        return try? crypt.encrypt(previous)
    }

    // Best effort, the write already succeeded; no previous file, or backups off, means no backup
    private func updateBackup(of name: String, with previous: Data?) {
        guard let backup = try? backupURL(name) else { return }
        if let previous {
            try? previous.write(to: backup, options: .atomic)
        } else if FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.removeItem(at: backup)
        }
    }

    // A file not downloaded yet can show as .<name>.icloud
    private static func iCloudName(_ name: String) -> String {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    private func coordinate<R>(reading url: URL, _ body: (URL) throws -> R) throws -> R {
        guard coordinated, !insideExclusive else { return try body(url) }
        var error: NSError?
        var result: Result<R, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { coordinatedURL in result = Result { try body(coordinatedURL) } }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func coordinate<R>(writing url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> R) throws -> R {
        guard coordinated, !insideExclusive else { return try body(url) }
        var error: NSError?
        var result: Result<R, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &error) { coordinatedURL in result = Result { try body(coordinatedURL) } }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    private func fileURL(_ name: String) throws -> URL {
        if let exclusiveURLs, exclusiveURLs.name == name { return exclusiveURLs.file }
        return try directory().appendingPathComponent(name)
    }

    private func backupURL(_ name: String) throws -> URL {
        try directory().appendingPathComponent(name + FileStore.backupSuffix)
    }

    private func snapshotURL(_ name: String) throws -> URL {
        if let exclusiveURLs, exclusiveURLs.name == name { return exclusiveURLs.snapshot }
        return try directory().appendingPathComponent(name + FileStore.snapshotSuffix)
    }
}

// MARK: - FileOps

package enum FileOps {

    // One rename, so the destination is always either the old file or the new one
    package static func replace(_ url: URL, with source: URL) throws {
        guard rename(source.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
    }

    // Each copy starts with the time, so an older one is never replaced
    package static func copy(_ urls: [URL], into folder: URL) throws -> [URL] {
        guard !urls.isEmpty else { return [] }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let prefix = "\(stamp)-\(UUID().uuidString.prefix(4))-"
        return try urls.map { url in
            let copy = folder.appendingPathComponent(prefix + url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        }
    }

    // Missing files count as removed
    package static func remove(_ urls: [URL]) throws {
        for url in urls where FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

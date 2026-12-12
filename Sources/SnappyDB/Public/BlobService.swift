import Foundation

// MARK: - Protocol

/// The calls every `BlobService` answers, so you can mock one in tests.
public protocol BlobServiceProtocol: Sendable {
    func names() async throws -> [String]
    func load(named name: String) async throws -> Data?
    func save(_ data: Data, named name: String) async throws
    func delete(named name: String) async throws
    func reset() async throws
}

// MARK: - BlobService

/// Raw files, such as photos, audio or exports, in a folder of their own.
open class BlobService: BlobServiceProtocol, @unchecked Sendable {

    // MARK: Private Properties
    private let lock = NSLock()
    private let files: Result<FileStore, SnappyError>
    private let folder: String
    private let wipes: WipeCounter

    // MARK: init

    /// Files go in `blobs/<folder>` in the location.
    public init(folder: String, location: Location = .local) {
        self.folder = folder
        self.wipes = .shared
        self.files = BlobService.local(folder: folder, location: location, encrypted: false, backups: false, environment: .live)
    }

    // A store the add-ons and tests build, such as an iCloud folder or an encrypted one
    package init(folder: String, files: Result<FileStore, SnappyError>, wipes: WipeCounter) {
        self.folder = folder
        self.files = files
        self.wipes = wipes
    }

    // MARK: Operations

    /// Stored names in order, copies left out.
    open func names() async throws -> [String] {
        try run { try $0.names() }
    }

    /// Nil when nothing is stored under the name. Reads run side by side and never wait for a download behind a write.
    open func load(named name: String) async throws -> Data? {
        try BlobService.validate(name)
        let files = try files.get()
        guard let file = try wipes.guarded(folder, { try files.read(name) }) else { return nil }
        guard file.needsConversion else { return file.data }
        // Converted under the write lock, then the wipe gate, the same order as save; read again there, so a newer save is never overwritten
        return try run(locked: true) { files in
            guard let current = try files.read(name) else { return nil }
            if current.needsConversion { try files.write(current.data, to: name) }
            return current.data
        }
    }

    /// Replaces whatever is stored under the name without reading it first.
    open func save(_ data: Data, named name: String) async throws {
        try BlobService.validate(name)
        try run(locked: true) { try $0.write(data, to: name) }
    }

    /// With backups on, `restoreBackup(named:)` brings it back.
    open func delete(named name: String) async throws {
        try BlobService.validate(name)
        try run(locked: true) { try $0.delete(name) }
    }

    /// Deletes the folder, every file and copy in it.
    open func reset() async throws {
        try run(locked: true) {
            try $0.deleteFolder()
            SnappyEvent.send("reset", collection: folder)
        }
    }

    /// Moves every file to another folder, such as from iCloud to the device before dropping iCloud; each file goes only after its copy is saved.
    open func moveAll(to destination: BlobService) async throws {
        for name in try await names() {
            guard let data = try await load(named: name) else { continue }
            try await destination.save(data, named: name)
            try run(locked: true) { try $0.reset(name) }
        }
        SnappyEvent.send("moved", collection: folder)
    }

    // MARK: Package

    // Replaces the file with the copy kept before its last write, only if that copy can be read
    package func restoreFromBackup(named name: String) throws {
        try BlobService.validate(name)
        try run(locked: true) {
            try $0.restoreBackup(name) { _ in }
            SnappyEvent.send("restored", collection: folder, details: ["copy": "backup"])
        }
    }

    // A folder in the location, encrypted or with backups when the add-on asks
    package static func local(folder: String, location: Location, encrypted: Bool, backups: Bool, environment: Environment) -> Result<FileStore, SnappyError> {
        guard FileName.isPlain(folder) else { return .failure(.invalidName) }
        let crypt = Crypt(isEnabled: encrypted, keyStore: environment.keyStore("blobs." + folder, nil), wipes: environment.wipes, passesUndecryptable: true)
        let directory = Folder(location, path: "blobs/" + folder, wipes: environment.wipes)
        return .success(FileStore(directory: directory.url, crypt: crypt, backupEnabled: backups, coordinated: location.isShared))
    }

    // MARK: Private

    // Writes one at a time, so backups keep their order; all wait while a wipe runs
    private func run<R>(locked: Bool = false, operation: String = #function, _ body: (FileStore) throws -> R) throws -> R {
        let files = try files.get()
        guard locked else { return try wipes.guarded(folder, operation: operation) { try body(files) } }
        return try lock.withLock { try wipes.guarded(folder, operation: operation) { try body(files) } }
    }

    private static func validate(_ name: String) throws {
        guard FileName.isPlain(name) else { throw SnappyError.invalidName }
    }
}

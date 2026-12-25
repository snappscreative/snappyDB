import Foundation

// MARK: - Protocol

/// The calls every `Service` answers, so you can mock one in tests.
public protocol ServiceProtocol<T>: Sendable {
    associatedtype T: Storable

    func load() async throws -> [T]
    func fetchAll() async throws -> [T]
    func fetch(with id: T.ID) async throws -> T?
    func fetch(where isIncluded: @Sendable (T) -> Bool) async throws -> [T]
    func fetch(matching predicate: Predicate<T>) async throws -> [T]
    func fetch(_ query: Query<T>) async throws -> [T]
    func count(_ query: Query<T>) async throws -> Int
    func save(_ object: T) async throws
    func save(_ objects: [T]) async throws
    func replace(with objects: [T]) async throws
    func delete(_ object: T) async throws
    func delete(_ objects: [T]) async throws
    func reset() async throws
    func restoreMigrationCopy() async throws
    func verify() async throws
    func changes() async throws -> AsyncStream<[T]>
    func changes(matching query: Query<T>) async throws -> AsyncStream<[T]>
}

// MARK: - Service

/// A collection of one `Storable` type: a JSON file, or a SQLite database for big ones, with the same calls and the same query results.
/// Services for the same type and location share one open collection, so they never overwrite each other's writes and every change stream sees every change.
public struct Service<T: Storable>: ServiceProtocol {

    // MARK: Package
    package enum Kind: Sendable {
        case file(encrypted: Bool, backups: Bool, accessGroup: String?)
        case database
        case remote(id: String)
        case shared(id: String, space: String)
    }

    package let storage: Result<Collection<T>, SnappyError>

    // MARK: init

    /// `<storageName>.json` in the location, read into memory on first use. Data from a database of the same type moves in once.
    public init(location: Location = .local) {
        self.init(.file(encrypted: false, backups: false, accessGroup: nil), location: location)
    }

    /// `<storageName>.sqlite` in the location, for collections too big to keep in memory; queries run in the database.
    /// Data from a JSON file of the same type moves in once, so switching is a one-line change.
    public init(database location: Location) {
        self.init(.database, location: location)
    }

    // Every init ends here; package so the add-ons and tests can pass their own options
    package init(_ kind: Kind, location: Location, remote: (any RemoteSource)? = nil, environment: Environment = .live) {
        guard FileName.isPlain(T.storageName) else {
            self.storage = .failure(.invalidName)
            return
        }
        let signature = "\(String(reflecting: T.self)) \(kind)"
        var file = T.storageName
        if case .shared(_, let space) = kind { file += "." + space }
        self.storage = Registry.shared(key: location.id + "/" + file, signature: signature) {
            Service.make(kind, location: location, remote: remote, environment: environment)
        }
    }

    // MARK: Reads

    /// Reads the stored data again; the first launch returns an empty list.
    @discardableResult
    public func load() async throws -> [T] {
        try await collection().load()
    }

    /// Everything, in `defaultSort` order or else id order; reads the stored data first when needed.
    public func fetchAll() async throws -> [T] {
        try await collection().fetchAll()
    }

    public func fetch(with id: T.ID) async throws -> T? {
        try await collection().fetch(id: id)
    }

    /// Filters in memory; on a database every object is read, so prefer a `Query` there.
    public func fetch(where isIncluded: @Sendable (T) -> Bool) async throws -> [T] {
        try await fetchAll().filter(isIncluded)
    }

    /// Filters in memory; on a database every object is read, so prefer a `Query` there.
    public func fetch(matching predicate: Predicate<T>) async throws -> [T] {
        try await fetchAll().filter(predicate)
    }

    /// Filters, sorts and pages by stored JSON keys, with the same results on a file and a database.
    public func fetch(_ query: Query<T>) async throws -> [T] {
        try await collection().fetch(query)
    }

    /// The objects matching the query's conditions, ignoring its limit and offset.
    public func count(_ query: Query<T> = Query()) async throws -> Int {
        try await collection().count(query)
    }

    // MARK: Writes

    /// Inserts or updates by id.
    public func save(_ object: T) async throws {
        try await save([object])
    }

    /// Inserts or updates by id, in one write.
    public func save(_ objects: [T]) async throws {
        try await collection().save(objects)
    }

    /// Makes the collection exactly these objects, in one write: for seeding, mock data or a full refresh.
    public func replace(with objects: [T]) async throws {
        try await collection().replace(with: objects)
    }

    public func delete(_ object: T) async throws {
        try await delete([object])
    }

    public func delete(_ objects: [T]) async throws {
        try await collection().delete(objects.map(\.id))
    }

    // MARK: Recovery

    /// Deletes the stored data and starts empty. Call it only when the app decides unreadable data can go: see `SnappyError.canReset`.
    public func reset() async throws {
        try await collection().reset()
    }

    /// Copies the stored file into a folder, then resets. Returns the copies: none when nothing was stored yet.
    /// Throws without resetting when the copy fails. An encrypted file is copied as it is, so it can only be read with its key.
    @discardableResult
    public func reset(keepingCopyIn folder: URL) async throws -> [URL] {
        try await collection().reset(keepingCopyIn: folder)
    }

    /// Puts back the data from before the last migration and migrates it again; saves made since then are lost.
    public func restoreMigrationCopy() async throws {
        try await collection().restoreMigrationCopy()
    }

    /// Throws `corrupted` when the stored data is damaged, before the next write finds out.
    public func verify() async throws {
        try await collection().verify()
    }

    // MARK: Changes

    /// A stream per caller: every object now, then after every change, from any Service for this type, and after a wipe.
    /// Throws when the data can't open, or when another Supabase user is signed in than the one the cache belongs to.
    public func changes() async throws -> AsyncStream<[T]> {
        try await collection().changes(matching: nil)
    }

    /// The same for one query's results; give a database query a limit, so each change reads one page.
    public func changes(matching query: Query<T>) async throws -> AsyncStream<[T]> {
        try await collection().changes(matching: query)
    }

    // MARK: Package

    // The open collection, or why it couldn't open; a synced one first checks the signed-in user owns its cache
    package func collection() async throws -> Collection<T> {
        let collection = try storage.get()
        try await collection.checkUser()
        return collection
    }

    // The backend for the kind, plus the other backends' files to move in from
    private static func make(_ kind: Kind, location: Location, remote: (any RemoteSource)?, environment: Environment) -> Collection<T> {
        let wipes = environment.wipes
        let folder = Folder(location, wipes: wipes)
        func file(encrypted: Bool, backups: Bool, accessGroup: String?) -> FileCollection<T> {
            let crypt = Crypt(isEnabled: encrypted, keyStore: environment.keyStore(T.storageName, accessGroup), wipes: wipes)
            let files = FileStore(directory: folder.url, crypt: crypt, backupEnabled: backups, coordinated: location.isShared)
            return FileCollection(files: files, shared: location.isShared, wipes: wipes)
        }
        let database = DatabaseCollection<T>(folder: folder, wipes: wipes)
        let cache = DatabaseCollection<T>(folder: folder, wipes: wipes, synced: true)
        switch kind {
        case .file(let encrypted, let backups, let group):
            return Collection(backend: file(encrypted: encrypted, backups: backups, accessGroup: group), movable: [database, cache], wipes: wipes)
        case .database:
            return Collection(backend: database, movable: [file(encrypted: false, backups: false, accessGroup: nil), cache], wipes: wipes)
        case .remote:
            return Collection(backend: cache, cache: cache, remote: remote, movable: [file(encrypted: false, backups: false, accessGroup: nil), database], wipes: wipes)
        case .shared(_, let space):
            // Nothing moves in: what the user kept on the device isn't for the whole space
            let cache = DatabaseCollection<T>(folder: folder, wipes: wipes, synced: true, space: space)
            return Collection(backend: cache, cache: cache, remote: remote, movable: [], wipes: wipes)
        }
    }
}

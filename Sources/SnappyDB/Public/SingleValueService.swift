import Foundation

// MARK: - Protocol

/// The calls every `SingleValueService` answers, so you can mock one in tests.
public protocol SingleValueServiceProtocol<T>: Sendable {
    associatedtype T: Codable & Sendable

    var storedValue: T? { get }

    func load() async throws -> T?
    func save(_ value: T) async throws
    func delete() async throws
    func reset() async throws
    func restoreMigrationCopy() async throws
}

// MARK: - File

// Versioned wrapper around the stored value
private struct ValueFile<Value: Codable>: Codable {
    let type: String
    let schema: Int
    let version: Int
    let value: Value
}

// MARK: - SingleValueService

/// One value, such as settings or a session: a JSON file, or UserDefaults for small values read at launch.
/// Make the value `Versioned` to migrate it; the copy from before a migration is kept, in UserDefaults too.
open class SingleValueService<T: Codable & Sendable>: SingleValueServiceProtocol, @unchecked Sendable {

    // MARK: Package
    package enum Kind: Sendable {
        case file(location: Location, encrypted: Bool, backups: Bool)
        case defaults(suite: String?, encrypted: Bool, accessGroup: String?)
    }

    // MARK: Private Properties
    private let state: Result<ValueState<T>, SnappyError>

    // MARK: Public Properties
    /// What was last loaded or saved, without reading; nil before the first load and after a wipe.
    open var storedValue: T? { (try? state.get())?.current }

    // MARK: init

    /// Stored as `values/<name>.json` in the location. Keep the name once shipped.
    public init(name: String, location: Location = .local) {
        self.state = SingleValueService.open(name: name, kind: .file(location: location, encrypted: false, backups: false), defaults: nil, environment: .live)
    }

    /// Kept in UserDefaults as `SnappyDB.<name>`, without backups. A suite passed here is told apart by the object, not its name;
    /// to share a value with the app's extensions, use `init(name:appGroup:)` from SnappyDBAdvanced.
    public init(name: String, userDefaults: UserDefaults) {
        self.state = SingleValueService.open(name: name, kind: .defaults(suite: SingleValueService.suiteID(userDefaults), encrypted: false, accessGroup: nil), defaults: userDefaults, environment: .live)
    }

    // Every option, for the add-ons and tests
    package init(name: String, kind: Kind, userDefaults: UserDefaults? = nil, environment: Environment) {
        self.state = SingleValueService.open(name: name, kind: kind, defaults: userDefaults, environment: environment)
    }

    // MARK: Operations

    /// Reads the value again; nil until a value has been saved.
    @discardableResult
    open func load() async throws -> T? {
        try state.get().load()
    }

    open func save(_ value: T) async throws {
        try state.get().save(value)
    }

    /// Removes the value; with backups on, `restoreBackup()` brings it back.
    open func delete() async throws {
        try state.get().delete()
    }

    /// Deletes the stored value without reading it, only when the app decides unreadable data can go.
    open func reset() async throws {
        try state.get().reset()
    }

    /// Copies the stored file into a folder, then resets. Returns the copies: none when nothing was stored yet, or the value is in UserDefaults.
    /// Throws without resetting when the copy fails. An encrypted file is copied as it is, so it can only be read with its key.
    @discardableResult
    open func reset(keepingCopyIn folder: URL) async throws -> [URL] {
        try state.get().reset(keepingCopyIn: folder)
    }

    /// Puts back the value from before the last migration and migrates it again; a save made since then is lost.
    open func restoreMigrationCopy() async throws {
        try state.get().restore(snapshot: true)
    }

    // MARK: Package

    package func restoreFromBackup() throws {
        try state.get().restore(snapshot: false)
    }

    // MARK: Private

    private static func open(name: String, kind: Kind, defaults: UserDefaults?, environment: Environment) -> Result<ValueState<T>, SnappyError> {
        guard FileName.isPlain(name) else { return .failure(.invalidName) }
        let key: String
        switch kind {
        case .file(let location, _, _): key = "value:" + location.id + "/" + name
        case .defaults(let suite, _, _): key = "defaults:" + (suite ?? "standard") + "/" + name
        }
        return Registry.shared(key: key, signature: "\(String(reflecting: T.self)) \(kind.options)") {
            ValueState<T>(name: name, store: store(name: name, kind: kind, defaults: defaults, environment: environment), fileName: kind.isFile ? name + ".json" : name, wipes: environment.wipes)
        }
    }

    private static func store(name: String, kind: Kind, defaults: UserDefaults?, environment: Environment) -> ByteStore {
        switch kind {
        case .file(let location, let encrypted, let backups):
            let crypt = Crypt(isEnabled: encrypted, keyStore: environment.keyStore("values." + name, nil), wipes: environment.wipes)
            let folder = Folder(location, path: "values", wipes: environment.wipes)
            return FileStore(directory: folder.url, crypt: crypt, backupEnabled: backups, coordinated: location.isShared)
        case .defaults(_, let encrypted, let group):
            let crypt = Crypt(isEnabled: encrypted, keyStore: environment.keyStore("values." + name, group), wipes: environment.wipes)
            return DefaultsStore(defaults: defaults ?? .standard, crypt: crypt, isProtectedDataAvailable: environment.isProtectedDataAvailable)
        }
    }

    // The standard defaults, or a suite told apart by its own identity
    package static func suiteID(_ defaults: UserDefaults) -> String? {
        defaults === UserDefaults.standard ? nil : "\(ObjectIdentifier(defaults))"
    }
}

// MARK: - Kind

extension SingleValueService.Kind {

    var isFile: Bool {
        if case .file = self { return true }
        return false
    }

    // What two services for one value have to agree on. The location isn't in it: it's in the key, where a folder written with and without a trailing slash is the same
    var options: String {
        switch self {
        case .file(_, let encrypted, let backups): return "file encrypted: \(encrypted) backups: \(backups)"
        case .defaults(_, let encrypted, let accessGroup): return "defaults encrypted: \(encrypted) accessGroup: \(accessGroup ?? "none")"
        }
    }
}

// MARK: - ValueState

// The value and its store, shared by every SingleValueService for one name
package final class ValueState<T: Codable & Sendable>: @unchecked Sendable {

    // MARK: Private Properties
    private let lock = NSLock()
    private let name: String
    private let fileName: String
    private let store: ByteStore
    private let wipes: WipeCounter
    private let schema = 1
    private var stored: T?
    private var isLoaded = false
    private var watch: WipeWatch
    // A value that isn't Versioned stays at version 1
    private let model = T.self as? any Versioned.Type

    // MARK: Public Properties
    var current: T? { lock.withLock { forgetIfWiped(); return stored } }

    // MARK: init
    init(name: String, store: ByteStore, fileName: String, wipes: WipeCounter) {
        self.name = name
        self.store = store
        self.fileName = fileName
        self.wipes = wipes
        self.watch = WipeWatch(wipes)
    }

    // MARK: Operations

    func load() throws -> T? {
        try locked {
            try reload()
            return stored
        }
    }

    // A write never replaces a value that could not be read
    func save(_ value: T) throws {
        try locked {
            if !isLoaded || store.isShared { try reload() }
            try store.write(encode(value), to: fileName)
            stored = value
        }
    }

    func delete() throws {
        try locked {
            if !isLoaded || store.isShared { try reload() }
            try store.delete(fileName)
            stored = nil
        }
    }

    func reset() throws {
        try locked {
            try store.reset(fileName)
            stored = nil
            isLoaded = true
            SnappyEvent.send("reset", collection: name)
        }
    }

    func reset(keepingCopyIn folder: URL) throws -> [URL] {
        let copies = try locked { try FileOps.copy(store.storedFiles(fileName), into: folder) }
        try reset()
        return copies
    }

    // Only a copy that can be read replaces the value
    func restore(snapshot: Bool) throws {
        try locked {
            if snapshot {
                try store.restoreSnapshot(fileName) { _ = try decode($0) }
            } else {
                try store.restoreBackup(fileName) { _ = try decode($0) }
            }
            try reload()
            SnappyEvent.send("restored", collection: name, details: ["copy": snapshot ? "premigration" : "backup"])
        }
    }

    // MARK: Private

    // One operation at a time, waiting while a wipe runs
    private func locked<R>(operation: String = #function, _ body: () throws -> R) throws -> R {
        try lock.withLock {
            try wipes.guarded(name, operation: operation) {
                forgetIfWiped()
                return try body()
            }
        }
    }

    // Rewrites the value after a migration, keeping a copy first, or when encryption was switched on or off; an encrypted value made plain with no encrypted copy left drops its key
    private func reload() throws {
        guard let file = try store.read(fileName) else {
            stored = nil
            isLoaded = true
            return
        }
        let (value, migrated) = try decode(file.data)
        if migrated {
            try store.writeSnapshot(file.raw, of: fileName)
            try store.write(encode(value), to: fileName)
            SnappyEvent.send("migrated", collection: name, details: ["to": String(model?.version ?? 1)])
        } else if file.needsConversion {
            try store.write(file.data, to: fileName)
        }
        if file.needsConversion, Crypt.isEncrypted(file.raw), !store.hasEncryptedCopies(fileName) { try? store.deleteKey() }
        stored = value
        isLoaded = true
    }

    // After a wipe the value is dropped and the next write loads the empty store first
    private func forgetIfWiped() {
        guard watch.wiped() else { return }
        stored = nil
        isLoaded = false
    }

    private func encode(_ value: T) throws -> Data {
        try JSONFile.encode(ValueFile(type: name, schema: schema, version: model?.version ?? 1, value: value))
    }

    private func decode(_ data: Data) throws -> (value: T, migrated: Bool) {
        let (file, migrated) = try JSONFile.decode(ValueFile<T>.self, from: data, type: name, schema: schema, model: model, body: .value)
        return (file.value, migrated)
    }
}

import Foundation

// MARK: - Protocol

// Where a collection lives; called by its one Collection actor, so it isn't locked itself.
// Synchronous on purpose: every backend reads locally, Supabase goes through the SQLite cache
package protocol StoreBackend<T>: AnyObject {
    associatedtype T: Storable

    func load() throws -> [T]
    func fetchAll() throws -> [T]
    func fetch(id: T.ID) throws -> T?
    func fetch(_ query: Query<T>) throws -> [T]
    func count(_ query: Query<T>) throws -> Int
    func save(_ objects: [T]) throws
    func delete(_ ids: [T.ID]) throws
    func replace(with objects: [T]) throws
    func reset() throws
    func restoreBackup() throws
    func restoreMigrationCopy() throws
    func verify() throws
    // The stored file is there, so data can move in from another backend only when it isn't
    func exists() throws -> Bool
    // Every object as stored, for moving to another backend
    func exportAll() throws -> [T]
    // When the stored file last changed, to pick the newest source when more than one is left
    func modified() throws -> Date
    // Fills a backend that has no file yet, all or nothing; queued for the remote when this is a cache
    func importAll(_ objects: [T], queued: Bool) throws
    // The files that hold the data now, for copying them aside before a reset
    func storedFiles() throws -> [URL]
    // The stored file and its copies, after the data moved to another backend
    func removeFiles() throws
}

// MARK: - File

// Versioned wrapper around the stored items, written in id order so the same objects always give the same bytes
private struct File<Item: Codable>: Codable {
    let type: String
    let schema: Int
    let version: Int
    let items: [Item]
}

// MARK: - FileCollection

// One JSON file per type, <storageName>.json, held in memory once read; in an app group another process's write is noticed and read again
package final class FileCollection<T: Storable>: StoreBackend {

    // MARK: Private Properties
    private struct Entry {
        let object: T
        let id: String
        var json: [String: Any]?
    }

    private let files: FileStore
    private let shared: Bool
    private let fileName = "\(T.storageName).json"
    private let schema = 1
    private var entries: [T.ID: Entry] = [:]
    private var presentedCache: [T]?
    private var isLoaded = false
    private var seenModification: Date?
    private var watch: WipeWatch

    // MARK: init
    package init(files: FileStore, shared: Bool, wipes: WipeCounter) {
        self.files = files
        self.shared = shared
        self.watch = WipeWatch(wipes)
    }

    // MARK: Reads

    // Reads the file again; first launch returns an empty list
    package func load() throws -> [T] {
        forgetIfWiped()
        try reload()
        return presented()
    }

    // Reads the file only when it hasn't been read yet, or another process changed it
    package func fetchAll() throws -> [T] {
        try prepare()
        return presented()
    }

    package func fetch(id: T.ID) throws -> T? {
        try prepare()
        return entries[id]?.object
    }

    // Runs in memory with the database's rules, so every backend gives the same results; each object is encoded once, until it changes
    package func fetch(_ query: Query<T>) throws -> [T] {
        let compiled = try CompiledQuery(query)
        try prepare()
        return try compiled.run(on: rows())
    }

    package func count(_ query: Query<T>) throws -> Int {
        let compiled = try CompiledQuery(query.limit(Int.max))
        try prepare()
        return try rows().count { compiled.matches($0.json) }
    }

    // Reads and decodes the file without keeping it, so a damaged file shows up before the next write
    package func verify() throws {
        guard let file = try files.read(fileName) else { return }
        _ = try decode(file.data)
    }

    package func exists() throws -> Bool {
        try files.modificationDate(fileName) != nil
    }

    package func exportAll() throws -> [T] {
        try prepare()
        return ordered(entries)
    }

    // MARK: Writes

    // Inserts or updates by id
    package func save(_ objects: [T]) throws {
        try update { entries in
            for object in objects { entries[object.id] = try Self.entry(object) }
        }
    }

    package func delete(_ ids: [T.ID]) throws {
        try update { entries in
            for id in ids { entries[id] = nil }
        }
    }

    // The whole collection in one write
    package func replace(with objects: [T]) throws {
        try update { entries in
            entries = try Dictionary(objects.map { ($0.id, try Self.entry($0)) }, uniquingKeysWith: { _, last in last })
        }
    }

    // Deletes the stored file without reading it and starts empty
    package func reset() throws {
        forgetIfWiped()
        try files.reset(fileName)
        replaceMemory([:])
        isLoaded = true
        SnappyEvent.send("reset", collection: T.storageName)
    }

    package func restoreBackup() throws {
        forgetIfWiped()
        try files.restoreBackup(fileName) { _ = try decode($0) }
        try reload()
        SnappyEvent.send("restored", collection: T.storageName, details: ["copy": "backup"])
    }

    package func restoreMigrationCopy() throws {
        forgetIfWiped()
        try files.restoreSnapshot(fileName) { _ = try decode($0) }
        try reload()
        SnappyEvent.send("restored", collection: T.storageName, details: ["copy": "premigration"])
    }

    package func modified() throws -> Date {
        try files.modificationDate(fileName) ?? .distantPast
    }

    package func storedFiles() throws -> [URL] {
        try files.storedFiles(fileName)
    }

    // The file is written atomically, so a crash leaves no file or all of it
    package func importAll(_ objects: [T], queued: Bool) throws {
        try replace(with: objects)
    }

    package func removeFiles() throws {
        try files.removeAll(fileName)
        replaceMemory([:])
        isLoaded = false
    }

    // MARK: Private

    // A read-modify-write on the current file, which no other process interleaves with; memory changes only after the file is written
    private func update(_ change: (inout [T.ID: Entry]) throws -> Void) throws {
        try files.exclusively(fileName) {
            try prepare()
            var updated = entries
            try change(&updated)
            try files.write(JSONFile.encode(File(type: T.storageName, schema: schema, version: T.version, items: ordered(updated))), to: fileName)
            replaceMemory(updated)
            if shared { seenModification = try files.modificationDate(fileName) }
        }
    }

    // Writes before a load would otherwise replace the file with only the new objects
    private func prepare() throws {
        forgetIfWiped()
        guard isLoaded else { return try reload() }
        guard shared, try files.modificationDate(fileName) != seenModification else { return }
        try reload()
    }

    // Rewrites the file after a migration, keeping a copy first, or when encryption was switched on or off.
    // Once an encrypted file is plain again and no encrypted copy is left, its key goes
    private func reload() throws {
        guard let file = try files.read(fileName) else {
            replaceMemory([:])
            isLoaded = true
            seenModification = nil
            return
        }
        let (items, migrated) = try decode(file.data)
        let loaded = try Dictionary(items.map { ($0.id, try Self.entry($0)) }, uniquingKeysWith: { _, last in last })
        if migrated {
            try files.writeSnapshot(file.raw, of: fileName)
            SnappyEvent.send("migrated", collection: T.storageName, details: ["to": String(T.version)])
        }
        if migrated || file.needsConversion {
            try files.write(JSONFile.encode(File(type: T.storageName, schema: schema, version: T.version, items: ordered(loaded))), to: fileName)
            if file.needsConversion, Crypt.isEncrypted(file.raw), !files.hasEncryptedCopies(fileName) { try? files.deleteKey() }
        }
        replaceMemory(loaded)
        isLoaded = true
        if shared { seenModification = try files.modificationDate(fileName) }
    }

    private func decode(_ data: Data) throws -> (items: [T], migrated: Bool) {
        let (file, migrated) = try JSONFile.decode(File<T>.self, from: data, type: T.storageName, schema: schema, model: T.self, body: .items)
        // SnappyDB never writes duplicate ids, so one means the file was changed elsewhere
        guard Set(file.items.map(\.id)).count == file.items.count else { throw SnappyError.corrupted }
        return (file.items, migrated)
    }

    // After a wipe the objects are dropped and the next write loads the empty store first
    private func forgetIfWiped() {
        guard watch.wiped() else { return }
        replaceMemory([:])
        isLoaded = false
        seenModification = nil
    }

    private func replaceMemory(_ updated: [T.ID: Entry]) {
        entries = updated
        presentedCache = nil
    }

    // The default sort applied to id order, kept until the next change
    private func presented() -> [T] {
        if let presentedCache { return presentedCache }
        let byID = ordered(entries)
        let result = T.defaultSort.isEmpty ? byID : byID.sorted(using: T.defaultSort)
        presentedCache = result
        return result
    }

    private func ordered(_ entries: [T.ID: Entry]) -> [T] {
        entries.values.sorted { CompiledQuery.idPrecedes($0.id, $1.id) }.map(\.object)
    }

    // Each object's JSON, encoded on first use and kept until the object changes
    private func rows() throws -> [CompiledQuery.Row<T>] {
        var rows: [CompiledQuery.Row<T>] = []
        rows.reserveCapacity(entries.count)
        for (key, entry) in entries {
            let json: [String: Any]
            if let cached = entry.json {
                json = cached
            } else {
                json = (try JSONSerialization.jsonObject(with: JSONFile.encode(entry.object)) as? [String: Any]) ?? [:]
                entries[key]?.json = json
            }
            rows.append(CompiledQuery.Row(object: entry.object, json: json, id: entry.id))
        }
        return rows
    }

    private static func entry(_ object: T) throws -> Entry {
        Entry(object: object, id: try CompiledQuery.idText(object.id), json: nil)
    }
}

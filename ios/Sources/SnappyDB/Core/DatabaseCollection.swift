import Foundation

// MARK: - Sync Rows

// A write waiting for the remote, oldest first
package struct PendingChange: Sendable {
    package let id: String
    // The object's JSON, nil for a delete
    package let data: Data?
    package let sequence: Int64
}

// A row from the remote
package struct RemoteRow: Sendable {
    package let id: String
    // The object's JSON, nil once deleted
    package let payload: Data?
    package let version: Int
    // Where a pull would continue after this row; nil for a query's rows
    package let position: String?

    package init(id: String, payload: Data?, version: Int, position: String? = nil) {
        self.id = id
        self.payload = payload
        self.version = version
        self.position = position
    }
}

// MARK: - DatabaseCollection

// One SQLite file per type, <storageName>.sqlite: an objects table with each object's JSON as text, keyed by its id as JSON, and a meta table with type, schema and version.
// Nothing is kept in memory; queries run in the database with json_extract.
// A space's cache is <storageName>.<space>.remote.sqlite, beside the user's personal one.
// As a remote cache it's <storageName>.remote.sqlite, with a pending table of writes not pushed yet (data null for a delete) and a sync table holding the pull position and the user
package final class DatabaseCollection<T: Storable>: StoreBackend {

    // MARK: Private Properties
    private let folder: Folder
    private var database: SQLiteDatabase?
    private var watch: WipeWatch
    private let schema = 1
    private let synced: Bool
    private let space: String?
    private var fileName: String { T.storageName + (space.map { "." + $0 } ?? "") + (synced ? ".remote.sqlite" : ".sqlite") }
    private static var upsert: String { "INSERT INTO objects (id, data) VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET data = excluded.data" }

    // MARK: init
    // synced queues every save and delete for the remote
    package init(folder: Folder, wipes: WipeCounter, synced: Bool = false, space: String? = nil) {
        self.folder = folder
        self.space = space
        self.watch = WipeWatch(wipes)
        self.synced = synced
    }

    // MARK: Reads

    // Opens the file again, migrating it if needed; first launch returns an empty list
    package func load() throws -> [T] {
        database = nil
        return try all(in: open())
    }

    package func fetchAll() throws -> [T] {
        try all(in: open())
    }

    package func fetch(id: T.ID) throws -> T? {
        try object(CompiledQuery.idText(id), in: open())
    }

    package func fetch(_ query: Query<T>) throws -> [T] {
        let compiled = try CompiledQuery(query)
        let (filter, values) = DatabaseCollection.filter(compiled)
        var sql = "SELECT data FROM objects" + filter + " ORDER BY "
        var bindings = values
        for sort in compiled.sorts {
            sql += DatabaseCollection.field + (sort.order == .forward ? " ASC, " : " DESC, ")
            bindings += DatabaseCollection.path(sort.path)
        }
        sql += DatabaseCollection.idOrder + " LIMIT ? OFFSET ?"
        bindings += [.integer(compiled.maxCount.map(Int64.init) ?? -1), .integer(Int64(compiled.skipped))]
        var objects: [T] = []
        try open().run(sql, bindings) { objects.append(try Self.decode($0.data(0))) }
        return objects
    }

    package func count(_ query: Query<T>) throws -> Int {
        let (filter, values) = DatabaseCollection.filter(try CompiledQuery(query))
        var count = 0
        try open().run("SELECT count(*) FROM objects" + filter, values) { count = Int($0.integer(0)) }
        return count
    }

    // SQLite's quick_check, the type, schema and version, and every object decoded
    package func verify() throws {
        let database = try open()
        try database.quickCheck()
        _ = try meta(of: database)
        try database.run("SELECT data FROM objects") { _ = try Self.decode($0.data(0)) }
    }

    package func exists() throws -> Bool {
        FileManager.default.fileExists(atPath: try url().path)
    }

    package func exportAll() throws -> [T] {
        try all(in: open())
    }

    // MARK: Writes

    // Inserts or updates by id, all or nothing; a remote cache queues them in the same transaction
    package func save(_ objects: [T]) throws {
        try write(objects, queued: synced)
    }

    package func delete(_ ids: [T.ID]) throws {
        try remove(ids, queued: synced)
    }

    // Every object not in the list goes, in one transaction; a remote cache queues the deletes and saves
    package func replace(with objects: [T]) throws {
        let database = try open()
        try Background.finish {
            try database.transaction {
                let keep = try Set(objects.map { try CompiledQuery.idText($0.id) })
                var gone: [String] = []
                try database.run("SELECT id FROM objects") { row in
                    let id = row.text(0)
                    if !keep.contains(id) { gone.append(id) }
                }
                try removeRows(gone, queued: synced, in: database)
                try writeRows(objects, queued: synced, skippingQueued: false, in: database)
            }
        }
    }

    // Writes Supabase already took: an id saved again meanwhile keeps its newer queued object
    package func write(_ objects: [T], queued: Bool, skippingQueued: Bool = false) throws {
        let database = try open()
        try Background.finish {
            try database.transaction { try writeRows(objects, queued: queued, skippingQueued: skippingQueued, in: database) }
        }
    }

    package func remove(_ ids: [T.ID], queued: Bool, skippingQueued: Bool = false) throws {
        let database = try open()
        let texts = try ids.map { try CompiledQuery.idText($0) }
        try Background.finish {
            try database.transaction { try removeRows(texts, queued: queued, skippingQueued: skippingQueued, in: database) }
        }
    }

    // Deletes the database and starts empty; the migration copy is kept
    package func reset() throws {
        forgetIfWiped()
        database = nil
        try Background.finish { try removeDatabase(at: url()) }
        SnappyEvent.send("reset", collection: T.storageName)
    }

    // The database keeps no backup; transactions keep it whole instead
    package func restoreBackup() throws {
        throw SnappyError.backupNotFound
    }

    // Puts back the database from before the last migration, only if it can be read, and migrates it again.
    // The live file is checkpointed and closed, then replaced in one rename, so a crash leaves either it or the copy, never neither
    package func restoreMigrationCopy() throws {
        forgetIfWiped()
        let url = try url()
        let snapshot = url.appendingPathExtension("premigration")
        guard FileManager.default.fileExists(atPath: snapshot.path) else { throw SnappyError.backupNotFound }
        let copy = try SQLiteDatabase(path: snapshot.path, readOnly: true)
        try copy.quickCheck()
        _ = try meta(of: copy)
        try Background.finish {
            try checkpointAndClose(url)
            let temporary = url.appendingPathExtension("restoring")
            try? FileManager.default.removeItem(at: temporary)
            try FileManager.default.copyItem(at: snapshot, to: temporary)
            try removeDatabase(at: url, keepingFile: true)
            try FileOps.replace(url, with: temporary)
        }
        _ = try open()
        SnappyEvent.send("restored", collection: T.storageName, details: ["copy": "premigration"])
    }

    // The main file or its WAL, whichever changed last
    package func modified() throws -> Date {
        let url = try url()
        return ["", "-wal"].compactMap { suffix in
            (try? FileManager.default.attributesOfItem(atPath: url.path + suffix))?[.modificationDate] as? Date
        }.max() ?? .distantPast
    }

    // The WAL can hold writes the main file doesn't have yet, so both are needed
    package func storedFiles() throws -> [URL] {
        let url = try url()
        return [url, URL(fileURLWithPath: url.path + "-wal")].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // Built in a new file beside this one and renamed into place once complete, so a crash leaves no database or all of it
    package func importAll(_ objects: [T], queued: Bool) throws {
        let url = try url()
        let temporary = url.appendingPathExtension("moving")
        try removeDatabase(at: temporary)
        database = nil
        do {
            try Background.finish {
                let building = try SQLiteDatabase(path: temporary.path)
                try building.transaction {
                    try createTables(in: building)
                    try writeRows(objects, queued: queued, skippingQueued: false, in: building)
                }
                try building.close()
            }
            try FileOps.replace(url, with: temporary)
            try removeDatabase(at: temporary)
        } catch {
            try? removeDatabase(at: temporary)
            throw error
        }
    }

    package func removeFiles() throws {
        database = nil
        let url = try url()
        try removeDatabase(at: url)
        try FileOps.remove([url.appendingPathExtension("premigration")])
    }

    // MARK: Sync

    // Oldest first
    // Changes still to push, without the ones the remote refused at this version
    package func pending(limit: Int, notHeldAt version: Int) throws -> [PendingChange] {
        var changes: [PendingChange] = []
        try open().run("SELECT id, data, seq FROM pending WHERE held IS NOT ? ORDER BY seq LIMIT ?", [.integer(Int64(version)), .integer(Int64(limit))]) { row in
            changes.append(PendingChange(id: row.text(0), data: row.isNull(1) ? nil : row.data(1), sequence: row.integer(2)))
        }
        return changes
    }

    package func pendingCount() throws -> Int {
        var count = 0
        try open().run("SELECT count(*) FROM pending") { count = Int($0.integer(0)) }
        return count
    }

    // Only the changes as they were pushed: one saved again meanwhile stays queued
    // A change the remote refused because a newer app version wrote the row; it waits for an update, unless the id is saved again
    package func hold(_ change: PendingChange, at version: Int, newer: Int) throws {
        try Background.finish {
            try open().run("UPDATE pending SET held = ?, newer = ? WHERE id = ? AND seq = ?", [.integer(Int64(version)), .integer(Int64(newer)), .text(change.id), .integer(change.sequence)])
        }
    }

    // The newest version that refused a held change, nil when none is held at this version
    package func heldVersion(at version: Int) throws -> Int? {
        var newer: Int?
        try open().run("SELECT max(newer) FROM pending WHERE held = ?", [.integer(Int64(version))]) { row in
            if !row.isNull(0) { newer = Int(row.integer(0)) }
        }
        return newer
    }

    package func clearPending(_ changes: [PendingChange]) throws {
        let database = try open()
        try Background.finish {
            try database.transaction {
                let delete = try database.prepare("DELETE FROM pending WHERE id = ? AND seq = ?")
                for change in changes { try delete.run([.text(change.id), .integer(change.sequence)]) }
            }
        }
    }

    // A value in the sync table: the pull position, or the user the cache belongs to
    package func syncValue(_ key: String) throws -> String? {
        var value: String?
        try open().run("SELECT value FROM sync WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    package func setSyncValue(_ key: String, _ value: String) throws {
        try setSyncValue(key, value, in: open())
    }

    private func setSyncValue(_ key: String, _ value: String, in database: SQLiteDatabase) throws {
        try database.run("INSERT INTO sync (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)])
    }

    // A queued change the remote refused for good: it leaves the queue and the remote's row comes back, or the object goes when there is none the user may see.
    // One saved again meanwhile stays as it is
    package func undo(_ change: PendingChange, row: RemoteRow?) throws {
        let database = try open()
        try Background.finish {
            try database.transaction {
                try database.run("DELETE FROM pending WHERE id = ? AND seq = ?", [.text(change.id), .integer(change.sequence)])
                var queued = false
                try database.run("SELECT 1 FROM pending WHERE id = ?", [.text(change.id)]) { _ in queued = true }
                if queued { return }
                if let row, let payload = row.payload, row.version <= T.version {
                    let object = try DatabaseCollection.migrated(payload, from: row.version, id: row.id)
                    try database.run(DatabaseCollection.upsert, [.text(row.id), .text(JSONFile.text(object))])
                } else {
                    try database.run("DELETE FROM objects WHERE id = ?", [.text(change.id)])
                }
            }
        }
    }

    // The end of a pull from the start: what it didn't bring isn't the user's to see any more, unless it's still queued
    package func finishPull(seen: Set<String>, cursor: String?, access: String?) throws {
        let database = try open()
        try Background.finish {
            try database.transaction {
                var gone: [String] = []
                try database.run("SELECT id FROM objects WHERE id NOT IN (SELECT id FROM pending)") { row in
                    let id = row.text(0)
                    if !seen.contains(id) { gone.append(id) }
                }
                let delete = try database.prepare("DELETE FROM objects WHERE id = ?")
                for id in gone { try delete.run([.text(id)]) }
                try database.run("DELETE FROM sync WHERE key != 'user'")
                for (key, value) in [("cursor", cursor), ("access", access)] {
                    if let value { try setSyncValue(key, value, in: database) }
                }
            }
        }
    }

    // The user lost the space: its objects, the queue and the position go, the owner stays
    package func forget() throws {
        let database = try open()
        try Background.finish {
            try database.transaction {
                for table in ["objects", "pending"] { try database.run("DELETE FROM \(table)") }
                try database.run("DELETE FROM sync WHERE key != 'user'")
            }
        }
    }

    // Applies rows from the remote in one transaction, older ones migrated, and returns their objects; an id with a queued change keeps, and returns, the local one.
    // A row from a newer app version throws newerVersion and nothing is applied
    @discardableResult
    // A pull (with its page's cursor) applies rows up to the first one from a newer app version and moves the cursor just before it, returning that version;
    // without saving, the position stays where it was until finishPull.
    // A query (no cursor) never moves the cursor, and a newer row anywhere rolls the page back. A queued id keeps its local object, shown only while it still matches
    package func applyRemote(_ rows: [RemoteRow], pull cursor: String?, access: String? = nil, saving: Bool = true, matching filter: CompiledQuery?) throws -> (objects: [T], newer: Int?) {
        let database = try open()
        return try Background.finish {
            try database.transaction {
                let isQueued = try database.prepare("SELECT 1 FROM pending WHERE id = ?")
                let upsert = try database.prepare(DatabaseCollection.upsert)
                let delete = try database.prepare("DELETE FROM objects WHERE id = ?")
                var objects: [T] = []
                var newer: Int?
                var reached: String?
                for row in rows {
                    guard row.version <= T.version else {
                        guard cursor != nil else { throw SnappyError.newerVersion(row.version) }
                        newer = row.version
                        break
                    }
                    var queued = false
                    try isQueued.run([.text(row.id)]) { _ in queued = true }
                    if queued {
                        if let local = try object(row.id, in: database), try filter?.matches(JSONFile.dictionary(local)) ?? true { objects.append(local) }
                    } else if let payload = row.payload {
                        let object = try DatabaseCollection.migrated(payload, from: row.version, id: row.id)
                        objects.append(object)
                        try upsert.run([.text(row.id), .text(JSONFile.text(object))])
                    } else {
                        try delete.run([.text(row.id)])
                    }
                    reached = row.position
                }
                if saving, let cursor, let saved = newer == nil ? cursor : reached {
                    try setSyncValue("cursor", saved, in: database)
                    if let access { try setSyncValue("access", access, in: database) }
                }
                return (objects, newer)
            }
        }
    }

    // MARK: Private

    // Ties go by the id's value, so integer ids run 1, 2, 10; then by its stored text
    private static var idOrder: String { "(CASE WHEN json_type(id) IN ('object', 'array') THEN id ELSE json_extract(id, '$') END) ASC, id ASC" }

    // The value at a key as the in-memory query sees it: objects and arrays count as null
    private static var field: String { "(CASE WHEN json_type(data, ?) IN ('object', 'array') THEN NULL ELSE json_extract(data, ?) END)" }

    private static func path(_ keys: [String]) -> [Scalar] {
        let path = Scalar.text("$." + keys.joined(separator: "."))
        return [path, path]
    }

    // The WHERE clause, with the same rules as CompiledQuery.matches
    private static func filter(_ query: CompiledQuery) -> (sql: String, values: [Scalar]) {
        guard !query.conditions.isEmpty else { return ("", []) }
        var parts: [String] = []
        var values: [Scalar] = []
        for condition in query.conditions {
            let path = path(condition.path)
            if condition.value.isNull {
                switch condition.comparison {
                case .equals: parts.append(field + " IS NULL"); values += path
                case .notEquals: parts.append(field + " IS NOT NULL"); values += path
                default: parts.append("0")
                }
                continue
            }
            switch condition.comparison {
            case .equals: parts.append(field + " = ?")
            case .notEquals: parts.append(field + " != ?")
            case .lessThan: parts.append(field + " < ?")
            case .lessThanOrEqual: parts.append(field + " <= ?")
            case .greaterThan: parts.append(field + " > ?")
            case .greaterThanOrEqual: parts.append(field + " >= ?")
            case .contains: parts.append("(json_type(data, ?) = 'text' AND instr(json_extract(data, ?), ?) > 0)")
            }
            values += path + [condition.value]
        }
        return (" WHERE " + parts.joined(separator: " AND "), values)
    }

    // Each statement prepared once for the batch; the queue's next number read once and counted up in memory
    private func writeRows(_ objects: [T], queued: Bool, skippingQueued: Bool, in database: SQLiteDatabase) throws {
        let upsert = try database.prepare(DatabaseCollection.upsert)
        let isQueued = skippingQueued ? try database.prepare("SELECT 1 FROM pending WHERE id = ?") : nil
        var queue = queued ? try Queue(database) : nil
        for object in objects {
            let id = Scalar.text(try CompiledQuery.idText(object.id))
            if let isQueued {
                var waiting = false
                try isQueued.run([id]) { _ in waiting = true }
                if waiting { continue }
            }
            let data = Scalar.text(try JSONFile.text(object))
            try upsert.run([id, data])
            try queue?.add(id, data)
        }
    }

    private func removeRows(_ ids: [String], queued: Bool, skippingQueued: Bool = false, in database: SQLiteDatabase) throws {
        let delete = try database.prepare("DELETE FROM objects WHERE id = ?")
        let isQueued = skippingQueued ? try database.prepare("SELECT 1 FROM pending WHERE id = ?") : nil
        var queue = queued ? try Queue(database) : nil
        for id in ids {
            if let isQueued {
                var waiting = false
                try isQueued.run([.text(id)]) { _ in waiting = true }
                if waiting { continue }
            }
            try delete.run([.text(id)])
            try queue?.add(.text(id), .null)
        }
    }

    // The next change for an id replaces any queued one, at the end of the queue
    private struct Queue {
        private let statement: SQLiteDatabase.Statement
        private var next: Int64

        init(_ database: SQLiteDatabase) throws {
            statement = try database.prepare("INSERT INTO pending (id, data, seq) VALUES (?, ?, ?) ON CONFLICT (id) DO UPDATE SET data = excluded.data, seq = excluded.seq, held = NULL, newer = NULL")
            var last: Int64 = 0
            try database.run("SELECT coalesce(max(seq), 0) FROM pending") { last = $0.integer(0) }
            next = last + 1
        }

        mutating func add(_ id: Scalar, _ data: Scalar) throws {
            try statement.run([id, data, .integer(next)])
            next += 1
        }
    }

    private func url() throws -> URL {
        try folder.url().appendingPathComponent(fileName)
    }

    // After a wipe the connection points at a deleted file, so it's opened again
    private func forgetIfWiped() {
        guard watch.wiped() else { return }
        database = nil
    }

    // Opens once, creating the tables in a new file and migrating an older one
    private func open() throws -> SQLiteDatabase {
        forgetIfWiped()
        if let database { return database }
        let url = try url()
        let opened = try SQLiteDatabase(path: url.path)
        if let stored = try meta(of: opened) {
            if stored < T.version { try migrate(opened, from: stored, snapshot: url.appendingPathExtension("premigration")) }
        } else {
            try Background.finish { try opened.transaction { try createTables(in: opened) } }
        }
        if synced { try addHeldColumn(to: opened) }
        database = opened
        return opened
    }

    // A new file's tables; a cache also keeps its queue and sync position. A queued change the remote refused as too old is held at this version
    private func createTables(in database: SQLiteDatabase) throws {
        try database.execute("CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value NOT NULL)")
        try database.execute("CREATE TABLE objects (id TEXT PRIMARY KEY NOT NULL, data TEXT NOT NULL)")
        if synced {
            try database.execute("CREATE TABLE pending (id TEXT PRIMARY KEY NOT NULL, data TEXT, seq INTEGER NOT NULL, held INTEGER, newer INTEGER)")
            try database.execute("CREATE INDEX pending_seq ON pending (seq)")
            try database.execute("CREATE TABLE sync (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)")
        }
        try database.run("INSERT INTO meta (key, value) VALUES ('type', ?), ('schema', ?), ('version', ?)", [.text(T.storageName), .integer(Int64(schema)), .integer(Int64(T.version))])
    }

    // A cache made before the held column gets it
    private func addHeldColumn(to database: SQLiteDatabase) throws {
        var columns: [String] = []
        try database.run("PRAGMA table_info(pending)") { columns.append($0.text(1)) }
        if !columns.contains("held") { try database.execute("ALTER TABLE pending ADD COLUMN held INTEGER") }
        if !columns.contains("newer") { try database.execute("ALTER TABLE pending ADD COLUMN newer INTEGER") }
    }

    // The stored version, nil for a new empty file; another app's database or a newer one is never touched
    private func meta(of database: SQLiteDatabase) throws -> Int? {
        var tables: [String] = []
        try database.run("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.append($0.text(0)) }
        guard !tables.isEmpty else { return nil }
        guard Set(tables) == (synced ? ["meta", "objects", "pending", "sync"] : ["meta", "objects"]) else { throw SnappyError.corrupted }
        var values: [String: Any] = [:]
        try database.run("SELECT key, value FROM meta") { row in
            values[row.text(0)] = row.text(0) == "type" ? row.text(1) as Any : row.integer(1) as Any
        }
        guard values["type"] as? String == T.storageName, let schema = values["schema"] as? Int64, let version = values["version"] as? Int64 else { throw SnappyError.corrupted }
        guard schema <= self.schema else { throw SnappyError.unsupportedSchema(Int(schema)) }
        guard version <= T.version else { throw SnappyError.newerVersion(Int(version)) }
        return Int(version)
    }

    // Copies the file first, replacing the last copy only once the new one is written, then runs every step on every object in one transaction,
    // 500 at a time so a big table never sits in memory; any failure leaves the database as it was
    private func migrate(_ database: SQLiteDatabase, from stored: Int, snapshot: URL) throws {
        try Background.finish {
            let fresh = snapshot.appendingPathExtension("new")
            try? FileManager.default.removeItem(at: fresh)
            try database.run("VACUUM INTO ?", [.text(fresh.path)])
            try FileOps.replace(snapshot, with: fresh)
            do {
                try database.transaction {
                    let objects = try database.prepare("UPDATE objects SET data = ? WHERE rowid = ?")
                    try DatabaseCollection.migrateRows(in: database, from: stored, select: "SELECT rowid, id, data FROM objects WHERE rowid > ? ORDER BY rowid LIMIT 500") { migrated, rowid in
                        try objects.run([.text(JSONFile.text(migrated)), .integer(rowid)])
                    }
                    if synced {
                        let pending = try database.prepare("UPDATE pending SET data = ? WHERE rowid = ?")
                        try DatabaseCollection.migrateRows(in: database, from: stored, select: "SELECT rowid, id, data FROM pending WHERE rowid > ? AND data IS NOT NULL ORDER BY rowid LIMIT 500") { migrated, rowid in
                            try pending.run([.text(JSONFile.text(migrated)), .integer(rowid)])
                        }
                    }
                    try database.run("UPDATE meta SET value = ? WHERE key = 'version'", [.integer(Int64(T.version))])
                }
                SnappyEvent.send("migrated", collection: T.storageName, details: ["from": String(stored), "to": String(T.version)])
            } catch let error as SnappyError where error == .corrupted || error.version != nil {
                throw error
            } catch {
                throw SnappyError.migrationFailed(stored, reason: error.localizedDescription)
            }
        }
    }

    // Runs the steps on every row the select returns, 500 at a time by rowid, handing each migrated object to update
    private static func migrateRows(in database: SQLiteDatabase, from stored: Int, select: String, update: (T, Int64) throws -> Void) throws {
        let page = try database.prepare(select)
        var last: Int64 = 0
        while true {
            var rows: [(rowid: Int64, id: String, data: Data)] = []
            try page.run([.integer(last)]) { rows.append(($0.integer(0), $0.text(1), $0.data(2))) }
            guard let tail = rows.last else { return }
            last = tail.rowid
            for row in rows { try update(migrated(row.data, from: stored, id: row.id), row.rowid) }
        }
    }

    // One object moved up to the current model; its id must still be the one it's stored under
    private static func migrated(_ data: Data, from stored: Int, id: String) throws -> T {
        let object = try Migrator.decode(data, from: stored, as: T.self)
        let storedID = try CompiledQuery.idText(object.id)
        guard stored == T.version || storedID == id else {
            throw SnappyError.migrationFailed(stored, reason: "a migration step changed the id")
        }
        return object
    }

    private func object(_ id: String, in database: SQLiteDatabase) throws -> T? {
        var found: T?
        try database.run("SELECT data FROM objects WHERE id = ?", [.text(id)]) { found = try Self.decode($0.data(0)) }
        return found
    }

    private func all(in database: SQLiteDatabase) throws -> [T] {
        var objects: [T] = []
        try database.run("SELECT data FROM objects ORDER BY " + DatabaseCollection.idOrder) { objects.append(try Self.decode($0.data(0))) }
        return T.defaultSort.isEmpty ? objects : objects.sorted(using: T.defaultSort)
    }

    private static func decode(_ data: Data) throws -> T {
        guard let object = try? JSONDecoder().decode(T.self, from: data) else { throw SnappyError.corrupted }
        return object
    }

    // Folds the WAL into the file and closes it, so its WAL and shared-memory files hold nothing; a file that won't open has nothing to fold
    private func checkpointAndClose(_ url: URL) throws {
        let live = database ?? (FileManager.default.fileExists(atPath: url.path) ? try? SQLiteDatabase(path: url.path) : nil)
        database = nil
        try live?.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    // The file with its WAL and shared-memory files; missing ones count as deleted
    private func removeDatabase(at url: URL, keepingFile: Bool = false) throws {
        try FileOps.remove((keepingFile ? ["-wal", "-shm"] : ["", "-wal", "-shm"]).map { URL(fileURLWithPath: url.path + $0) })
    }
}

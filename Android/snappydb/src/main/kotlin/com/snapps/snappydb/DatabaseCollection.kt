package com.snapps.snappydb

import kotlinx.serialization.json.JsonObject
import java.io.File

// A write waiting for the remote, oldest first; data is the object's JSON, null for a delete
internal class PendingChange(val id: String, val data: String?, val sequence: Long)

// A row from the remote; payload is null once deleted, position is where a pull would continue after it, null for a query's rows
internal class RemoteRow(val id: String, val payload: JsonObject?, val version: Int, val position: String? = null)

// One SQLite file per type, <storageName>.sqlite: an objects table with each object's JSON as text, keyed by its id as JSON, and a meta table with type, schema and version.
// Nothing is kept in memory; queries run in the database with json_extract.
// As a remote cache it's <storageName>.remote.sqlite, with a pending table of writes not pushed yet (data null for a delete) and a sync table holding the pull position and the user
internal class DatabaseCollection<T : Storable>(
    private val model: Model<T>,
    private val folder: Folder,
    private val driver: SqliteDriver,
    wipes: WipeCounter,
    private val synced: Boolean = false,
    // A space's cache has its own file, beside the user's personal one
    private val space: String? = null,
) : StoreBackend<T> {
    private val watch = WipeWatch(wipes)
    private var database: SqliteDatabase? = null

    // Reads

    // Opens the file again, migrating it if needed; first launch returns an empty list
    override fun load(): List<T> { closeDatabase(); return fetchAll() }
    override fun fetchAll() = model.sorted(exportAll())
    override fun exportAll() = objects("SELECT data FROM objects ORDER BY $ID_ORDER")
    override fun fetch(id: Any) = find(CompiledQuery.idText(id))

    override fun fetch(query: Query): List<T> {
        val compiled = CompiledQuery(query)
        val (filter, values) = filter(compiled)
        val sorts = compiled.sorts.joinToString("") { "$FIELD ${if (it.order == SortOrder.FORWARD) "ASC" else "DESC"}, " }
        val bindings = values + compiled.sorts.flatMap { path(it.path) } + Scalar.Integer(compiled.maxCount?.toLong() ?: -1) + Scalar.Integer(compiled.skipped.toLong())
        return objects("SELECT data FROM objects$filter ORDER BY $sorts$ID_ORDER LIMIT ? OFFSET ?", *bindings.toTypedArray())
    }

    override fun count(query: Query): Int {
        val (filter, values) = filter(CompiledQuery(query))
        return long("SELECT count(*) FROM objects$filter", *values.toTypedArray()).toInt()
    }

    // SQLite's quick_check, the type, schema and version, and every object decoded
    override fun verify() {
        val database = open()
        database.quickCheck()
        version(database)
        exportAll()
    }

    override fun exists() = file().exists()

    // Writes: all or nothing; a remote cache queues them in the same transaction

    override fun save(objects: List<T>) = write(objects, queued = synced)
    override fun delete(objects: List<T>) = remove(objects, queued = synced)

    // Every object not in the list goes
    override fun replace(objects: List<T>) = open().run { transaction {
        val keep = objects.mapTo(HashSet()) { model.row(it).id }
        val gone = mutableListOf<String>()
        run("SELECT id FROM objects") { row -> row.text(0).let { if (it !in keep) gone += it } }
        removeRows(this, gone, synced, skippingQueued = false)
        writeRows(this, objects, synced, skippingQueued = false)
    } }

    // skippingQueued is for writes Supabase already took: an id saved again meanwhile keeps its newer queued object
    fun write(objects: List<T>, queued: Boolean, skippingQueued: Boolean = false) = open().run { transaction { writeRows(this, objects, queued, skippingQueued) } }
    fun remove(objects: List<T>, queued: Boolean, skippingQueued: Boolean = false) = open().run { transaction { removeRows(this, objects.map { model.row(it).id }, queued, skippingQueued) } }

    // Deletes the database and starts empty; the migration copy is kept
    override fun reset() {
        closeDatabase()
        removeDatabase(file())
        SnappyEvent.send("reset", model.storageName)
    }

    // The database keeps no backup; transactions keep it whole instead
    override fun restoreBackup() = throw SnappyError.of(SnappyError.Kind.BACKUP_NOT_FOUND)

    // Puts back the database from before the last migration, only if it can be read, and migrates it again.
    // The live file is checkpointed and closed, then replaced in one rename, so a crash leaves either it or the copy, never neither
    override fun restoreMigrationCopy() {
        val file = file()
        val snapshot = file.suffixed(FileStore.SNAPSHOT)
        if (!snapshot.exists()) throw SnappyError.of(SnappyError.Kind.BACKUP_NOT_FOUND)
        // Checked on a copy, so opening it never changes the one that's kept
        val temporary = file.suffixed(".restoring")
        removeDatabase(temporary)
        try {
            snapshot.copyTo(temporary)
            SqliteDatabase(temporary.path, driver).use { it.quickCheck(); version(it); it.checkpoint() }
            checkpointAndClose(file)
            FileOps.remove(WAL.map(file::suffixed))
            FileOps.replace(file, with = temporary)
        } finally {
            removeDatabase(temporary)
        }
        open()
        SnappyEvent.send("restored", model.storageName, details = mapOf("copy" to "premigration"))
    }

    // The main file or its WAL, whichever changed last
    override fun modified() = file().let { maxOf(it.lastModified(), it.suffixed("-wal").lastModified()) }

    // The WAL can hold writes the main file doesn't have yet, so both are needed
    override fun storedFiles() = file().let { listOf(it, it.suffixed("-wal")) }.filter(File::exists)

    // Built in a new file beside this one and renamed into place once complete, so a crash leaves no database or all of it
    override fun importAll(objects: List<T>, queued: Boolean) {
        val file = file()
        val temporary = file.suffixed(".moving")
        removeDatabase(temporary)
        closeDatabase()
        try {
            SqliteDatabase(temporary.path, driver).use { building ->
                building.transaction {
                    createTables(building)
                    writeRows(building, objects, queued, skippingQueued = false)
                }
                building.checkpoint()
            }
            FileOps.replace(file, with = temporary)
        } finally {
            removeDatabase(temporary)
        }
    }

    override fun removeFiles() {
        closeDatabase()
        val file = file()
        removeDatabase(file)
        FileOps.remove(listOf(file.suffixed(FileStore.SNAPSHOT)))
    }

    // Sync

    // Oldest first, without the ones the remote refused at this version
    fun pending(limit: Int, notHeldAt: Int): List<PendingChange> = buildList {
        open().run("SELECT id, data, seq FROM pending WHERE held IS NOT ? ORDER BY seq LIMIT ?", Scalar.Integer(notHeldAt.toLong()), Scalar.Integer(limit.toLong())) {
            add(PendingChange(it.text(0), if (it.isNull(1)) null else it.text(1), it.long(2)))
        }
    }

    fun pendingCount() = long("SELECT count(*) FROM pending").toInt()

    // A change the remote refused because a newer app version wrote the row; it waits for an update, unless the id is saved again
    fun hold(change: PendingChange, at: Int, newer: Int) =
        open().run("UPDATE pending SET held = ?, newer = ? WHERE id = ? AND seq = ?", Scalar.Integer(at.toLong()), Scalar.Integer(newer.toLong()), Scalar.Text(change.id), Scalar.Integer(change.sequence))

    // The newest version that refused a held change, null when none is held at this version
    fun heldVersion(at: Int): Int? {
        var newer: Int? = null
        open().run("SELECT max(newer) FROM pending WHERE held = ?", Scalar.Integer(at.toLong())) { if (!it.isNull(0)) newer = it.long(0).toInt() }
        return newer
    }

    // Only the changes as they were pushed: one saved again meanwhile stays queued
    fun clearPending(changes: List<PendingChange>) = open().run { transaction {
        prepare("DELETE FROM pending WHERE id = ? AND seq = ?").use { delete -> changes.forEach { delete.run(Scalar.Text(it.id), Scalar.Integer(it.sequence)) } }
    } }

    // A value in the sync table: the pull position, or the user the cache belongs to
    fun syncValue(key: String): String? {
        var value: String? = null
        open().run("SELECT value FROM sync WHERE key = ?", Scalar.Text(key)) { value = it.text(0) }
        return value
    }

    fun setSyncValue(key: String, value: String) = setSyncValue(open(), key, value)

    private fun setSyncValue(database: SqliteDatabase, key: String, value: String) =
        database.run("INSERT INTO sync (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", Scalar.Text(key), Scalar.Text(value))

    class Applied<T>(val objects: List<T>, val newer: Int?)

    // A queued change the remote refused for good: it leaves the queue and the remote's row comes back, or the object goes when there is none the user may see.
    // One saved again meanwhile stays as it is
    fun undo(change: PendingChange, row: RemoteRow?) = open().run { transaction {
        run("DELETE FROM pending WHERE id = ? AND seq = ?", Scalar.Text(change.id), Scalar.Integer(change.sequence))
        var queued = false
        run(IS_QUEUED, Scalar.Text(change.id)) { queued = true }
        if (!queued) {
            if (row?.payload != null && row.version <= model.version) run(UPSERT, Scalar.Text(row.id), Scalar.Text(JsonFile.text(model.row(migrated(row.payload, row.version, row.id)).json)))
            else run("DELETE FROM objects WHERE id = ?", Scalar.Text(change.id))
        }
    } }

    // The end of a pull from the start: what it didn't bring isn't the user's to see any more, unless it's still queued
    fun finishPull(seen: Set<String>, position: Map<String, String?>) = open().run { transaction {
        val gone = mutableListOf<String>()
        run("SELECT id FROM objects WHERE id NOT IN (SELECT id FROM pending)") { row -> row.text(0).let { if (it !in seen) gone += it } }
        prepare("DELETE FROM objects WHERE id = ?").use { delete -> gone.forEach { delete.run(Scalar.Text(it)) } }
        position.forEach { (key, value) -> if (value == null) run("DELETE FROM sync WHERE key = ?", Scalar.Text(key)) else setSyncValue(this, key, value) }
    } }

    // The user lost the space: its objects, the queue and the position go, the owner stays
    fun forget() = open().run { transaction {
        for (table in listOf("objects", "pending")) run("DELETE FROM $table")
        run("DELETE FROM sync WHERE key != 'user'")
    } }

    // Applies rows from the remote in one transaction, older ones migrated, and returns their objects.
    // A pull (with its page's cursor) applies rows up to the first one from a newer app version and moves the cursor just before it, returning that version;
    // without saving, the position stays where it was until finishPull.
    // A query (no cursor) never moves the cursor, and a newer row anywhere rolls the page back. A queued id keeps its local object, shown only while it still matches
    fun applyRemote(rows: List<RemoteRow>, cursor: String? = null, access: String? = null, saving: Boolean = true, filter: CompiledQuery? = null): Applied<T> = open().run { transaction {
        val objects = mutableListOf<T>()
        var newer: Int? = null
        var reached: String? = null
        prepare(IS_QUEUED).use { isQueued -> prepare(UPSERT).use { upsert -> prepare("DELETE FROM objects WHERE id = ?").use { delete ->
            for (row in rows) {
                if (row.version > model.version) {
                    if (cursor == null) throw SnappyError.newerVersion(row.version)
                    newer = row.version
                    break
                }
                var queued = false
                isQueued.run(Scalar.Text(row.id)) { queued = true }
                if (queued) {
                    find(row.id)?.let { if (filter?.matches(model.row(it).json) != false) objects += it }
                } else if (row.payload != null) {
                    val value = migrated(row.payload, row.version, row.id)
                    objects += value
                    upsert.run(Scalar.Text(row.id), Scalar.Text(JsonFile.text(model.row(value).json)))
                } else {
                    delete.run(Scalar.Text(row.id))
                }
                reached = row.position
            }
        } } }
        if (cursor != null && saving) (if (newer == null) cursor else reached)?.let {
            setSyncValue(this, "cursor", it)
            if (access != null) setSyncValue(this, "access", access)
        }
        Applied(objects, newer)
    } }

    // Rows

    // Each statement prepared once for the batch
    private fun writeRows(database: SqliteDatabase, objects: List<T>, queued: Boolean, skippingQueued: Boolean) {
        val queue = if (queued) Queue(database) else null
        try {
            database.prepare(UPSERT).use { upsert -> database.prepare(isQueued(skippingQueued)).use { isQueued ->
                for (value in objects) {
                    val row = model.row(value)
                    val id = Scalar.Text(row.id)
                    var waiting = false
                    if (skippingQueued) isQueued.run(id) { waiting = true }
                    if (waiting) continue
                    val data = Scalar.Text(JsonFile.text(row.json))
                    upsert.run(id, data)
                    queue?.add(id, data)
                }
            } }
        } finally { queue?.close() }
    }

    private fun removeRows(database: SqliteDatabase, ids: List<String>, queued: Boolean, skippingQueued: Boolean) {
        val queue = if (queued) Queue(database) else null
        try {
            database.prepare("DELETE FROM objects WHERE id = ?").use { delete -> database.prepare(isQueued(skippingQueued)).use { isQueued ->
                for (text in ids) {
                    val id = Scalar.Text(text)
                    var waiting = false
                    if (skippingQueued) isQueued.run(id) { waiting = true }
                    if (waiting) continue
                    delete.run(id)
                    queue?.add(id, Scalar.Null)
                }
            } }
        } finally { queue?.close() }
    }

    // Only a cache has a queue to look in
    private fun isQueued(skippingQueued: Boolean) = if (skippingQueued) IS_QUEUED else "SELECT 1"

    // The next change for an id replaces any queued one, at the end of the queue; its next number is read once and counted up in memory
    private class Queue(database: SqliteDatabase) : AutoCloseable {
        private var next = 1L
        private val insert = database.prepare("INSERT INTO pending (id, data, seq) VALUES (?, ?, ?) ON CONFLICT (id) DO UPDATE SET data = excluded.data, seq = excluded.seq, held = NULL, newer = NULL")
        init { database.run("SELECT coalesce(max(seq), 0) FROM pending") { next = it.long(0) + 1 } }
        fun add(id: Scalar, data: Scalar) { insert.run(id, data, Scalar.Integer(next)); next += 1 }
        override fun close() = insert.close()
    }

    private fun objects(sql: String, vararg values: Scalar): List<T> = buildList {
        open().run(sql, *values) { add(JsonFile.decode(model.codec, JsonFile.parse(it.text(0))) ?: throw SnappyError.corrupted()) }
    }

    private fun find(id: String) = objects("SELECT data FROM objects WHERE id = ?", Scalar.Text(id)).firstOrNull()

    private fun long(sql: String, vararg values: Scalar): Long {
        var result = 0L
        open().run(sql, *values) { result = it.long(0) }
        return result
    }

    // One object moved up to the current model; its id must still be the one it's stored under
    private fun migrated(json: JsonObject, stored: Int, id: String): T = Migrator.decode(json, stored, model).also {
        if (stored < model.version && model.row(it).id != id) throw SnappyError.migrationFailed(stored, "a migration step changed the id")
    }

    // The file

    private fun file() = File(folder.file(), model.storageName + (if (space != null) ".$space" else "") + (if (synced) ".remote.sqlite" else ".sqlite"))

    private fun closeDatabase() {
        try { database?.close() } finally { database = null }
    }

    // Opens once, creating the tables in a new file and migrating an older one. After a wipe the connection points at a deleted file, so it's opened again
    private fun open(): SqliteDatabase {
        if (watch.wiped()) try { closeDatabase() } catch (_: Exception) {}
        database?.let { return it }
        val file = file()
        val opened = SqliteDatabase(file.path, driver)
        try {
            val stored = version(opened)
            if (stored == null) opened.transaction { createTables(opened) }
            else if (stored < model.version) migrate(opened, stored, file.suffixed(FileStore.SNAPSHOT))
            if (synced) addHeldColumns(opened)
        } catch (error: Exception) {
            opened.close()
            throw error
        }
        return opened.also { database = it }
    }

    private fun createTables(database: SqliteDatabase) = with(database) {
        run("CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value NOT NULL)")
        run("CREATE TABLE objects (id TEXT PRIMARY KEY NOT NULL, data TEXT NOT NULL)")
        if (synced) {
            run("CREATE TABLE pending (id TEXT PRIMARY KEY NOT NULL, data TEXT, seq INTEGER NOT NULL, held INTEGER, newer INTEGER)")
            run("CREATE INDEX pending_seq ON pending (seq)")
            run("CREATE TABLE sync (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)")
        }
        run("INSERT INTO meta (key, value) VALUES ('type', ?), ('schema', ?), ('version', ?)", Scalar.Text(model.storageName), Scalar.Integer(SCHEMA), Scalar.Integer(model.version.toLong()))
    }

    // A cache made before the held columns gets them
    private fun addHeldColumns(database: SqliteDatabase) {
        val columns = mutableListOf<String>()
        database.run("PRAGMA table_info(pending)") { columns += it.text(1) }
        for (column in listOf("held", "newer") - columns.toSet()) database.run("ALTER TABLE pending ADD COLUMN $column INTEGER")
    }

    // The stored version, null for a new empty file; another app's database or a newer one is never touched
    private fun version(database: SqliteDatabase): Int? {
        val tables = mutableSetOf<String>()
        database.run("SELECT name FROM sqlite_master WHERE type = 'table'") { tables += it.text(0) }
        if (tables.isEmpty()) return null
        if (tables != if (synced) setOf("meta", "objects", "pending", "sync") else setOf("meta", "objects")) throw SnappyError.corrupted()
        var type: String? = null
        val numbers = mutableMapOf<String, Int>()
        database.run("SELECT key, value FROM meta") { if (it.text(0) == "type") type = it.text(1) else numbers[it.text(0)] = it.long(1).toInt() }
        val schema = numbers["schema"]
        val version = numbers["version"]
        if (type != model.storageName || schema == null || version == null) throw SnappyError.corrupted()
        if (schema > SCHEMA) throw SnappyError.unsupportedSchema(schema)
        if (version > model.version) throw SnappyError.newerVersion(version)
        return version
    }

    // Copies the file first, replacing the last copy only once the new one is written, then runs every step on every object in one transaction,
    // 500 at a time so a big table never sits in memory; any failure leaves the database as it was
    private fun migrate(database: SqliteDatabase, stored: Int, snapshot: File) {
        val fresh = snapshot.suffixed(".new")
        FileOps.remove(listOf(fresh))
        database.run("VACUUM INTO ?", Scalar.Text(fresh.path))
        FileOps.replace(snapshot, with = fresh)
        database.transaction {
            migrateRows(database, "objects", stored)
            if (synced) migrateRows(database, "pending", stored)
            database.run("UPDATE meta SET value = ? WHERE key = 'version'", Scalar.Integer(model.version.toLong()))
        }
        SnappyEvent.send("migrated", model.storageName, details = mapOf("from" to stored.toString(), "to" to model.version.toString()))
    }

    private fun migrateRows(database: SqliteDatabase, table: String, stored: Int) {
        class Row(val rowid: Long, val id: String, val data: String)
        database.prepare("SELECT rowid, id, data FROM $table WHERE rowid > ? AND data IS NOT NULL ORDER BY rowid LIMIT 500").use { page ->
            database.prepare("UPDATE $table SET data = ? WHERE rowid = ?").use { update ->
                var last = 0L
                while (true) {
                    val rows = buildList { page.run(Scalar.Integer(last)) { add(Row(it.long(0), it.text(1), it.text(2))) } }
                    if (rows.isEmpty()) return
                    last = rows.last().rowid
                    for (row in rows) {
                        val json = JsonFile.parse(row.data) as? JsonObject ?: throw SnappyError.corrupted()
                        update.run(Scalar.Text(JsonFile.text(model.row(migrated(json, stored, row.id)).json)), Scalar.Integer(row.rowid))
                    }
                }
            }
        }
    }

    // Folds the WAL into the file and closes it; a file that won't open has nothing to fold
    private fun checkpointAndClose(file: File) {
        val live = database ?: if (file.exists()) try { SqliteDatabase(file.path, driver) } catch (_: Exception) { null } else null
        database = null
        live?.use { it.checkpoint() }
    }

    // The file with its WAL and shared-memory files; missing ones count as deleted
    private fun removeDatabase(file: File) = FileOps.remove(listOf(file) + WAL.map(file::suffixed))

    private companion object {
        const val SCHEMA = 1L
        val WAL = listOf("-wal", "-shm")
        const val UPSERT = "INSERT INTO objects (id, data) VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET data = excluded.data"
        const val IS_QUEUED = "SELECT 1 FROM pending WHERE id = ?"

        // Ties go by the id's value, so integer ids run 1, 2, 10; then by its stored text
        const val ID_ORDER = "(CASE WHEN json_type(id) IN ('object', 'array') THEN id ELSE json_extract(id, '$') END) ASC, id ASC"

        // The value at a key as the in-memory query sees it: objects and arrays count as null
        const val FIELD = "(CASE WHEN json_type(data, ?) IN ('object', 'array') THEN NULL ELSE json_extract(data, ?) END)"

        fun path(keys: List<String>): List<Scalar> = Scalar.Text("$." + keys.joinToString(".")).let { listOf(it, it) }

        // The WHERE clause, with the same rules as CompiledQuery.matches
        fun filter(query: CompiledQuery): Pair<String, List<Scalar>> {
            if (query.conditions.isEmpty()) return "" to emptyList()
            val values = mutableListOf<Scalar>()
            val parts = query.conditions.map { condition ->
                val isNull = condition.value == Scalar.Null
                if (isNull && condition.comparison != Comparison.EQUALS && condition.comparison != Comparison.NOT_EQUALS) return@map "0"
                values += path(condition.path)
                if (isNull) return@map if (condition.comparison == Comparison.EQUALS) "$FIELD IS NULL" else "$FIELD IS NOT NULL"
                values += condition.value
                if (condition.comparison == Comparison.CONTAINS) "(json_type(data, ?) = 'text' AND instr(json_extract(data, ?), ?) > 0)" else "$FIELD ${condition.comparison.sql} ?"
            }
            return " WHERE " + parts.joinToString(" AND ") to values
        }
    }
}

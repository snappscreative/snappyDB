package com.snapps.snappydb

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import java.io.File

// Where a collection lives; called by its one Collection, under its lock
internal interface StoreBackend<T : Storable> {
    fun load(): List<T>
    fun fetchAll(): List<T>
    fun fetch(id: Any): T?
    fun fetch(query: Query): List<T>
    fun count(query: Query): Int
    fun save(objects: List<T>)
    fun delete(objects: List<T>)
    fun replace(objects: List<T>)
    fun reset()
    fun restoreBackup()
    fun restoreMigrationCopy()
    fun verify()
    // The stored file is there, so data can move in from another backend only when it isn't
    fun exists(): Boolean
    // Every object as stored, for moving to another backend
    fun exportAll(): List<T>
    // When the stored file last changed, to pick the newest source when more than one is left
    fun modified(): Long
    // Fills a backend that has no file yet, all or nothing; queued for the remote when this is a cache
    fun importAll(objects: List<T>, queued: Boolean)
    // The files that hold the data now, for copying them aside before a reset
    fun storedFiles(): List<File>
    // The stored file and its copies, after the data moved to another backend
    fun removeFiles()
}

// An object as it's stored: its JSON, and its id as JSON text
internal fun <T : Storable> Model<T>.row(value: T): CompiledQuery.Row<T> {
    val json = JsonFile.element(codec, value) as JsonObject
    // A computed id, such as a MemberKeyed one, isn't in the JSON
    return CompiledQuery.Row(value, json, JsonFile.text(json["id"] ?: JsonFile.element(value.id)))
}

// One JSON file per type, <storageName>.json, held in memory once read
internal class FileCollection<T : Storable>(private val model: Model<T>, private val files: FileStore, wipes: WipeCounter) : StoreBackend<T> {
    private val name = "${model.storageName}.json"
    private val watch = WipeWatch(wipes)
    // By id as stored, in id order; null until the file is read
    private var rows: List<CompiledQuery.Row<T>>? = null

    // Reads

    // Reads the file again; first launch returns an empty list
    override fun load(): List<T> { rows = null; return fetchAll() }
    override fun fetchAll() = model.sorted(exportAll())
    override fun fetch(id: Any) = CompiledQuery.idText(id).let { text -> current().firstOrNull { it.id == text }?.value }
    // Runs in memory with the database's rules, so every backend gives the same results
    override fun fetch(query: Query) = CompiledQuery(query).run(current())
    override fun count(query: Query) = CompiledQuery(query).let { compiled -> current().count { compiled.matches(it.json) } }
    // Reads and decodes the file without keeping it, so a damaged file shows up before the next write
    override fun verify() { files.read(name)?.let { decode(it.data) } }
    override fun exists() = files.modified(name) != null
    override fun exportAll() = current().map { it.value }

    // Writes: memory changes only after the file is written

    override fun save(objects: List<T>) = write(current().associateBy { it.id } + objects.map(model::row).associateBy { it.id })
    override fun delete(objects: List<T>) = write(current().associateBy { it.id } - objects.map { model.row(it).id }.toSet())
    override fun replace(objects: List<T>) { current(); write(objects.map(model::row).associateBy { it.id }) }

    // Deletes the stored file without reading it and starts empty
    override fun reset() {
        watch.wiped()
        files.reset(name)
        rows = emptyList()
        SnappyEvent.send("reset", model.storageName)
    }

    override fun restoreBackup() {
        files.restoreBackup(name) { decode(it) }
        load()
        SnappyEvent.send("restored", model.storageName, details = mapOf("copy" to "backup"))
    }

    override fun restoreMigrationCopy() {
        files.restoreSnapshot(name) { decode(it) }
        load()
        SnappyEvent.send("restored", model.storageName, details = mapOf("copy" to "premigration"))
    }

    override fun modified() = files.modified(name) ?: 0
    override fun storedFiles() = files.storedFiles(name)
    override fun importAll(objects: List<T>, queued: Boolean) = replace(objects)
    override fun removeFiles() { files.removeAll(name); rows = null }

    // Writes before a load would otherwise replace the file with only the new objects. After a wipe the objects are dropped
    private fun current(): List<CompiledQuery.Row<T>> {
        if (watch.wiped()) rows = null
        return rows ?: read().also { rows = it }
    }

    private fun write(updated: Map<String, CompiledQuery.Row<T>>) {
        val ordered = order(updated.values)
        files.write(encode(ordered), name)
        rows = ordered
    }

    // Rewrites the file after a migration, keeping a copy first, or when encryption was switched on or off.
    // Once an encrypted file is plain again and no encrypted copy is left, its key goes
    private fun read(): List<CompiledQuery.Row<T>> {
        val file = files.read(name) ?: return emptyList()
        val (loaded, migrated) = decode(file.data)
        if (migrated) {
            files.writeSnapshot(file.raw, name)
            SnappyEvent.send("migrated", model.storageName, details = mapOf("to" to model.version.toString()))
        }
        if (migrated || file.needsConversion) {
            files.write(encode(loaded), name)
            if (file.needsConversion && Crypt.isEncrypted(file.raw) && !files.hasEncryptedCopies(name)) try { files.deleteKey() } catch (_: Exception) {}
        }
        return loaded
    }

    private fun decode(data: ByteArray): Pair<List<CompiledQuery.Row<T>>, Boolean> {
        val json = JsonFile.parse(String(data))
        val stored = JsonFile.version(json, model.storageName, SCHEMA, model.version)
        val items = (json as JsonObject)["items"] as? JsonArray ?: throw SnappyError.corrupted()
        val rows = items.map { model.row(Migrator.decode(it, stored, model)) }
        // SnappyDB never writes duplicate ids, so one means the file was changed elsewhere
        if (rows.distinctBy { it.id }.size != rows.size) throw SnappyError.corrupted()
        return order(rows) to (stored < model.version)
    }

    private fun encode(rows: List<CompiledQuery.Row<T>>) = JsonFile.file(model.storageName, SCHEMA, model.version, "items" to JsonArray(rows.map { it.json }))
    private fun order(rows: Iterable<CompiledQuery.Row<T>>) = rows.sortedWith(compareBy(CompiledQuery.idOrder) { it.id })

    private companion object { const val SCHEMA = 1 }
}

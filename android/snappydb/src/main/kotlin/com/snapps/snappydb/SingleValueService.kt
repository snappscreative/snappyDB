package com.snapps.snappydb

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonObject
import java.io.File
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/** The calls every [SingleValueService] answers, so you can pass a fake in tests. */
interface SingleValueServiceProtocol<T : Any> {
    val storedValue: T?
    suspend fun load(): T?
    suspend fun save(value: T)
    suspend fun delete()
    suspend fun reset()
}

/**
 * One value, such as settings or a session: a JSON file, or the preferences for small values read at launch.
 * `SingleValueService("Settings", Settings.serializer())` is `values/Settings.json`; keep the name once shipped.
 * Pass a [Versioned] to migrate it; the copy from before a migration is kept, in the preferences too.
 */
class SingleValueService<T : Any> internal constructor(name: String, serializer: KSerializer<T>, versions: Versioned?, kind: Kind, environment: Environment = Environment()) : SingleValueServiceProtocol<T> {

    internal sealed interface Kind {
        // What two services for one value have to agree on
        val options: String
        class File(val location: Location, val encrypted: Boolean, val backups: Boolean) : Kind { override val options get() = "file encrypted: $encrypted backups: $backups" }
        class Prefs(val preferences: Preferences, val encrypted: Boolean) : Kind { override val options get() = "preferences encrypted: $encrypted" }
    }

    /** A file, optionally encrypted, and with a copy of the previous value that [restoreBackup] puts back. */
    constructor(name: String, serializer: KSerializer<T>, versions: Versioned? = null, location: Location = Location.local, encryptionEnabled: Boolean = false, backupEnabled: Boolean = false) :
        this(name, serializer, versions, Kind.File(location, encryptionEnabled, backupEnabled))

    /** In the preferences as `SnappyDB.<name>`, without backups. */
    constructor(name: String, serializer: KSerializer<T>, preferences: Preferences, versions: Versioned? = null, encryptionEnabled: Boolean = false) :
        this(name, serializer, versions, Kind.Prefs(preferences, encryptionEnabled))

    private val storage: Result<ValueState<T>> = runCatching {
        if (!FileName.isPlain(name)) throw SnappyError.of(SnappyError.Kind.INVALID_NAME)
        val key = when (kind) { is Kind.File -> "value:${kind.location.id}/$name"; is Kind.Prefs -> "preferences:${kind.preferences.id}/$name" }
        Registry.shared(key, "${serializer.descriptor.serialName} ${kind.options}") {
            fun crypt(encrypted: Boolean) = Crypt(encrypted, Lazily { environment.keyStore("values.$name") }, environment.wipes)
            when (kind) {
                is Kind.File -> ValueState(name, "$name.json", serializer, versions, FileStore(Folder(kind.location, "values", environment.wipes)::file, crypt(kind.encrypted), kind.backups), environment.wipes)
                is Kind.Prefs -> ValueState(name, name, serializer, versions, PreferencesStore(kind.preferences, crypt(kind.encrypted)), environment.wipes)
            }
        }
    }

    /** What was last loaded or saved, without reading; null before the first load and after a wipe. */
    override val storedValue: T? get() = storage.getOrNull()?.current

    /** Reads the value again; null until a value has been saved. */
    override suspend fun load(): T? = io { it.load() }
    override suspend fun save(value: T) = io { it.save(value) }

    /** Removes the value; with backups on, [restoreBackup] brings it back. */
    override suspend fun delete() = io { it.delete() }

    /** Deletes the stored value without reading it, only when the app decides unreadable data can go. */
    override suspend fun reset() { io { it.reset(null) } }

    /** Copies the stored file into a folder, then resets. Returns the copies: none when nothing was stored yet, or the value is in the preferences. */
    suspend fun reset(keepingCopyIn: File): List<File> = io { it.reset(keepingCopyIn) }

    /** Puts back the value from before the last migration and migrates it again; a save made since then is lost. */
    suspend fun restoreMigrationCopy() = io { it.restore(snapshot = true) }

    /** Replaces the value with the copy kept before its last write, only if that copy can be read. */
    suspend fun restoreBackup() = io { it.restore(snapshot = false) }

    private suspend fun <R> io(body: (ValueState<T>) -> R): R = withContext(Dispatchers.IO) { body(storage.getOrThrow()) }
}

// The value and its store, shared by every SingleValueService for one name
internal class ValueState<T : Any>(
    private val name: String,
    private val fileName: String,
    private val codec: KSerializer<T>,
    private val versions: Versioned?,
    private val store: ByteStore,
    private val wipes: WipeCounter,
) {
    private val lock = ReentrantLock()
    private val watch = WipeWatch(wipes)
    private val version = versions?.version ?: 1
    private var stored: T? = null
    private var isLoaded = false

    val current: T? get() = lock.withLock { forgetIfWiped(); stored }

    fun load(): T? = locked("load") { reload(); stored }

    // A write never replaces a value that could not be read
    fun save(value: T) = locked("save") {
        if (!isLoaded) reload()
        store.write(encode(value), fileName)
        stored = value
    }

    fun delete() = locked("delete") {
        if (!isLoaded) reload()
        store.delete(fileName)
        stored = null
    }

    fun reset(keepingCopyIn: File?): List<File> = locked("reset") {
        val copies = keepingCopyIn?.let { FileOps.copy(store.storedFiles(fileName), it) }.orEmpty()
        store.reset(fileName)
        stored = null
        isLoaded = true
        SnappyEvent.send("reset", name)
        copies
    }

    // Only a copy that can be read replaces the value
    fun restore(snapshot: Boolean) = locked("restore") {
        if (snapshot) store.restoreSnapshot(fileName) { decode(it) } else store.restoreBackup(fileName) { decode(it) }
        reload()
        SnappyEvent.send("restored", name, details = mapOf("copy" to if (snapshot) "premigration" else "backup"))
    }

    // One operation at a time, waiting while a wipe runs
    private inline fun <R> locked(operation: String, body: () -> R): R = lock.withLock { wipes.guarded(name, operation) { forgetIfWiped(); body() } }

    // Rewrites the value after a migration, keeping a copy first, or when encryption was switched on or off; an encrypted value made plain with no encrypted copy left drops its key
    private fun reload() {
        val file = store.read(fileName)
        if (file != null) {
            val (value, migrated) = decode(file.data)
            if (migrated) {
                store.writeSnapshot(file.raw, fileName)
                store.write(encode(value), fileName)
                SnappyEvent.send("migrated", name, details = mapOf("to" to version.toString()))
            } else if (file.needsConversion) {
                store.write(file.data, fileName)
            }
            if (file.needsConversion && Crypt.isEncrypted(file.raw) && !store.hasEncryptedCopies(fileName)) try { store.deleteKey() } catch (_: Exception) {}
            stored = value
        } else {
            stored = null
        }
        isLoaded = true
    }

    private fun forgetIfWiped() {
        if (watch.wiped()) { stored = null; isLoaded = false }
    }

    private fun encode(value: T) = JsonFile.file(name, SCHEMA, version, "value" to JsonFile.element(codec, value))

    // A value that isn't an object has nothing for the steps to change
    private fun decode(data: ByteArray): Pair<T, Boolean> {
        val json = JsonFile.parse(String(data))
        val from = JsonFile.version(json, name, SCHEMA, version)
        val body = (json as JsonObject)["value"] ?: throw SnappyError.corrupted()
        if (versions == null || from >= version) return (JsonFile.decode(codec, body) ?: throw SnappyError.corrupted()) to false
        val moved = if (body is JsonObject) Migrator.run(body, from, versions, keepsId = false) else body
        return (JsonFile.decode(codec, moved) ?: throw Migrator.mismatch(from)) to true
    }

    private companion object { const val SCHEMA = 1 }
}

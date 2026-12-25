package com.snapps.snappydb

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/** The calls every [BlobService] answers, so you can pass a fake in tests. */
interface BlobServiceProtocol {
    suspend fun names(): List<String>
    suspend fun load(name: String): ByteArray?
    suspend fun save(data: ByteArray, name: String)
    suspend fun delete(name: String)
    suspend fun reset()
}

/** Raw files, such as photos, audio or exports, in a folder of their own: `blobs/<folder>` in the location. */
class BlobService internal constructor(private val folder: String, location: Location, encrypted: Boolean, backups: Boolean, environment: Environment) : BlobServiceProtocol {

    /** Optionally each file encrypted, with its key behind the Android Keystore, and with a copy of its previous bytes that [restoreBackup] puts back. */
    constructor(folder: String, location: Location = Location.local, encryptionEnabled: Boolean = false, backupEnabled: Boolean = false) :
        this(folder, location, encryptionEnabled, backupEnabled, Environment())

    private val lock = ReentrantLock()
    private val wipes = environment.wipes
    private val files: Result<FileStore> = runCatching {
        if (!FileName.isPlain(folder)) throw SnappyError.of(SnappyError.Kind.INVALID_NAME)
        FileStore(Folder(location, "blobs/$folder", wipes)::file, Crypt(encrypted, Lazily { environment.keyStore("blobs.$folder") }, wipes, passesUndecryptable = true), backups)
    }

    /** Stored names in order, copies left out. */
    override suspend fun names(): List<String> = io { wipes.guarded(folder, "names") { it.names() } }

    /** Null when nothing is stored under the name. Reads run side by side. */
    override suspend fun load(name: String): ByteArray? = io(name) { files ->
        val file = wipes.guarded(folder, "load") { files.read(name) } ?: return@io null
        if (!file.needsConversion) return@io file.data
        // Converted under the write lock; read again there, so a newer save is never overwritten
        writing("load") { files.read(name)?.also { if (it.needsConversion) files.write(it.data, name) }?.data }
    }

    /** Replaces whatever is stored under the name without reading it first. */
    override suspend fun save(data: ByteArray, name: String): Unit = io(name) { files -> writing("save") { files.write(data, name) } }

    /** With backups on, [restoreBackup] brings it back. */
    override suspend fun delete(name: String): Unit = io(name) { files -> writing("delete") { files.delete(name) } }

    /** Deletes the folder, every file and copy in it. */
    override suspend fun reset() = io { files ->
        writing("reset") { files.deleteFolder() }
        SnappyEvent.send("reset", folder)
    }

    /** Moves every file to another folder; each file goes only after its copy is saved. */
    suspend fun moveAll(to: BlobService) {
        for (name in names()) {
            to.save(load(name) ?: continue, name)
            io { files -> writing("moveAll") { files.reset(name) } }
        }
        SnappyEvent.send("moved", folder)
    }

    /** Replaces the file with the copy kept before its last write, only if that copy can be read. */
    suspend fun restoreBackup(name: String) = io(name) { files ->
        writing("restoreBackup") { files.restoreBackup(name) {} }
        SnappyEvent.send("restored", folder, details = mapOf("copy" to "backup"))
    }

    // Writes one at a time, so backups keep their order; all wait while a wipe runs
    private inline fun <R> writing(operation: String, body: () -> R): R = lock.withLock { wipes.guarded(folder, operation) { body() } }

    private suspend fun <R> io(name: String? = null, body: (FileStore) -> R): R = withContext(Dispatchers.IO) {
        if (name != null && !FileName.isPlain(name)) throw SnappyError.of(SnappyError.Kind.INVALID_NAME)
        body(files.getOrThrow())
    }
}

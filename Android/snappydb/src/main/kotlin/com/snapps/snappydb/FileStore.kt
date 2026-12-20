package com.snapps.snappydb

import java.io.File

internal class Stored(val data: ByteArray, val raw: ByteArray, val needsConversion: Boolean)

// Where a single value keeps its bytes: a file, or the preferences
internal interface ByteStore {
    fun read(name: String): Stored?
    fun write(data: ByteArray, name: String)
    fun delete(name: String)
    fun reset(name: String)
    fun writeSnapshot(raw: ByteArray, name: String)
    fun restoreSnapshot(name: String, validate: (ByteArray) -> Unit)
    fun restoreBackup(name: String, validate: (ByteArray) -> Unit)
    fun hasEncryptedCopies(name: String): Boolean
    fun deleteKey()
    // The file that holds the value; none in the preferences
    fun storedFiles(name: String): List<File>
}

// Bytes on disk in one folder, with optional encryption and backups; not locked itself, its owner calls it one operation at a time
internal class FileStore(private val folder: () -> File, private val crypt: Crypt, private val backups: Boolean) : ByteStore {

    // Null when the file is missing; raw is the bytes on disk, needsConversion when they are in the other format
    override fun read(name: String): Stored? = FileOps.locked {
        val file = file(name).takeIf(File::exists) ?: return null
        val raw = file.readBytes()
        val opened = crypt.open(raw)
        Stored(opened.data, raw, opened.needsConversion)
    }

    // The file is written first, then the backup is updated from the previous bytes; with backups off, a backup left from before goes
    override fun write(data: ByteArray, name: String): Unit = FileOps.locked {
        val encrypted = crypt.encrypt(data)
        val file = file(name)
        val previous = if (backups && file.exists()) file.readBytes() else null
        FileOps.write(encrypted, file)
        // Best effort, the write already succeeded. A backup beside an encrypted file is encrypted too; one that fails to encrypt is left as it was
        try {
            val backup = file(name + BACKUP)
            if (previous == null) FileOps.remove(listOf(backup))
            else FileOps.write(if (crypt.isEnabled && !Crypt.isEncrypted(previous)) crypt.encrypt(previous) else previous, backup)
        } catch (_: Exception) {}
    }

    // Counts as a write; with backups the file is renamed to its backup in one step, so a crash can't lose it
    override fun delete(name: String): Unit = FileOps.locked {
        val file = file(name)
        if (!file.exists()) return
        if (backups) FileOps.replace(file(name + BACKUP), with = file) else FileOps.remove(listOf(file))
    }

    // Deletes the file without reading it; the backup and migration copy are kept
    override fun reset(name: String) = FileOps.locked { FileOps.remove(listOf(file(name))) }

    override fun storedFiles(name: String) = listOf(file(name)).filter(File::exists)

    fun deleteFolder() = FileOps.locked { FileOps.removeFolder(folder()) }

    // The bytes from before a migration, as they were on disk; replaces the last copy and leaves the rolling backup alone
    override fun writeSnapshot(raw: ByteArray, name: String) = FileOps.locked { FileOps.write(raw, file(name + SNAPSHOT)) }

    // The file, its backup and its migration copy, once the data moved to another backend
    fun removeAll(name: String) = FileOps.locked { FileOps.remove(listOf(file(name), file(name + BACKUP), file(name + SNAPSHOT))) }

    // Stored file names in order, without copies or hidden files
    fun names(): List<String> = FileOps.locked {
        folder().list().orEmpty().filter { !it.startsWith(".") && !it.endsWith(BACKUP) && !it.endsWith(SNAPSHOT) }.sortedWith(Scalar::bytes)
    }

    fun modified(name: String): Long? = file(name).takeIf(File::exists)?.lastModified()

    // Checks the copy can be read before it replaces the file
    override fun restoreBackup(name: String, validate: (ByteArray) -> Unit) = restore(name, BACKUP, validate)
    override fun restoreSnapshot(name: String, validate: (ByteArray) -> Unit) = restore(name, SNAPSHOT, validate)

    private fun restore(name: String, suffix: String, validate: (ByteArray) -> Unit) = FileOps.locked {
        val copy = file(name + suffix)
        if (!copy.exists()) throw SnappyError.of(SnappyError.Kind.BACKUP_NOT_FOUND)
        val raw = copy.readBytes()
        validate(crypt.open(raw).data)
        FileOps.write(raw, file(name))
    }

    // A backup or migration copy that only the key can open
    override fun hasEncryptedCopies(name: String) = listOf(BACKUP, SNAPSHOT).map { file(name + it) }.any { it.exists() && Crypt.isEncrypted(it.readBytes()) }

    override fun deleteKey() = crypt.deleteKey()

    private fun file(name: String) = File(folder(), name)

    companion object {
        const val BACKUP = ".backup"
        const val SNAPSHOT = ".premigration"
    }
}

// Small values in the preferences as SnappyDB.<name>, with the copy from before a migration as SnappyDB.<name>.premigration; no backups
internal class PreferencesStore(private val preferences: Preferences, private val crypt: Crypt) : ByteStore {
    override fun read(name: String): Stored? {
        val raw = preferences.read(key(name)) ?: return null
        val opened = crypt.open(raw)
        return Stored(opened.data, raw, opened.needsConversion)
    }

    override fun write(data: ByteArray, name: String) = preferences.write(key(name), crypt.encrypt(data))
    override fun delete(name: String) = preferences.remove(key(name))
    override fun reset(name: String) = delete(name)
    override fun storedFiles(name: String) = emptyList<File>()
    override fun writeSnapshot(raw: ByteArray, name: String) = preferences.write(key(name) + FileStore.SNAPSHOT, raw)

    override fun restoreSnapshot(name: String, validate: (ByteArray) -> Unit) {
        val raw = preferences.read(key(name) + FileStore.SNAPSHOT) ?: throw SnappyError.of(SnappyError.Kind.BACKUP_NOT_FOUND)
        validate(crypt.open(raw).data)
        preferences.write(key(name), raw)
    }

    override fun restoreBackup(name: String, validate: (ByteArray) -> Unit) = throw SnappyError.of(SnappyError.Kind.BACKUP_NOT_FOUND)
    override fun hasEncryptedCopies(name: String) = preferences.read(key(name) + FileStore.SNAPSHOT)?.let(Crypt::isEncrypted) ?: false
    override fun deleteKey() = crypt.deleteKey()

    private fun key(name: String) = Wipe.PREFIX + name
}

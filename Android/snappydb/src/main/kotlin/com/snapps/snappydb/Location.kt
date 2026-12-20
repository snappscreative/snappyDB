package com.snapps.snappydb

import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

/** Where SnappyDB keeps its files. */
class Location private constructor(internal val id: String, private val folder: () -> File) {

    // Creates the folder when missing
    internal fun file(): File = FileOps.locked { folder().also(FileOps::makeFolder) }

    override fun equals(other: Any?) = other is Location && other.id == id
    override fun hashCode() = id.hashCode()
    override fun toString() = "Location($id)"

    companion object {
        /** The app's private `files/SnappyDB`. [SnappyOperation.wipe] deletes it. */
        val local = Location("local") { localFolder() }

        /** A folder of its own inside the local folder, for a library built on SnappyDB; wiped with it. */
        fun subfolder(name: String) = Location("local/$name") {
            if (!FileName.isPlain(name)) throw SnappyError.of(SnappyError.Kind.INVALID_NAME)
            File(localFolder(), name)
        }

        /** Any folder you choose; wipe it by passing it to [SnappyOperation.wipe]. */
        fun directory(folder: File) = Location("dir:" + folder.absoluteFile.normalize().path) { folder }

        internal fun localFolder() = File(SnappyPlatform.current.filesDir, "SnappyDB")
    }
}

// A location's folder, looked up and created once, and again after a wipe deleted it. path is a subfolder, such as values or blobs/<folder>
internal class Folder(private val location: Location, private val path: String? = null, wipes: WipeCounter) {
    private val watch = WipeWatch(wipes)
    private var cached: File? = null

    @Synchronized fun file(): File {
        if (watch.wiped()) cached = null
        return cached ?: (path?.let { File(location.file(), it) } ?: location.file()).also { FileOps.locked { FileOps.makeFolder(it) }; cached = it }
    }
}

internal object FileName {
    // No slashes, colons or control characters, no leading dot and no backup or migration-copy suffix, so nothing lands outside its folder or over a copy
    fun isPlain(name: String): Boolean = name.isNotEmpty() && name.codePointCount(0, name.length) <= 200 && !name.startsWith(".") &&
        !name.endsWith(FileStore.BACKUP) && !name.endsWith(FileStore.SNAPSHOT) && name.none { it == '/' || it == '\\' || it == ':' || it.isISOControl() }
}

internal object FileOps {
    fun makeFolder(folder: File) { Files.createDirectories(folder.toPath()) }

    // One rename, so the destination is always either the old file or the new one
    fun replace(file: File, with: File) { Files.move(with.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING) }

    // Written beside the file, flushed to the disk and renamed over it, so a crash leaves the old bytes or the new ones
    fun write(bytes: ByteArray, to: File) {
        val temporary = File(to.parentFile, ".${to.name}.${UUID.randomUUID()}")
        try {
            temporary.outputStream().use { it.write(bytes); it.fd.sync() }
            replace(to, with = temporary)
        } catch (error: Exception) {
            temporary.delete()
            throw error
        }
    }

    // Missing files count as removed
    fun remove(files: List<File>) = files.forEach { Files.deleteIfExists(it.toPath()) }

    fun removeFolder(folder: File) {
        if (folder.exists() && !folder.deleteRecursively()) throw java.io.IOException("${folder.name} could not be deleted")
    }

    // Each copy starts with the time, so an older one is never replaced
    fun copy(files: List<File>, into: File): List<File> {
        if (files.isEmpty()) return emptyList()
        makeFolder(into)
        val prefix = Instant.now().truncatedTo(ChronoUnit.SECONDS).toString().replace(':', '-') + "-" + UUID.randomUUID().toString().take(4) + "-"
        return files.map { file -> File(into, prefix + file.name).also { Files.copy(file.toPath(), it.toPath()) } }
    }

    // An app that runs before the first unlock can't reach its files yet
    inline fun <R> locked(body: () -> R): R = try { body() } catch (error: java.io.IOException) {
        throw if (SnappyPlatform.isLocked()) SnappyError.of(SnappyError.Kind.DEVICE_LOCKED, error) else error
    }
}

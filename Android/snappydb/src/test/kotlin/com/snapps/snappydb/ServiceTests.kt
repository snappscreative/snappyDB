package com.snapps.snappydb

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.coroutineScope
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

// What a file and a database both promise, then what only the file does
class ServiceTests {
    private val both: List<(Temp) -> Service<Note>> = listOf({ files(Note, it) }, { database(Note, it) })
    private suspend fun onBoth(body: suspend (Temp, (Temp) -> Service<Note>) -> Unit) = both.forEach { body(Temp(), it) }
    private fun Service<Note>.titles() = kotlinx.coroutines.runBlocking { fetchAll().map { it.title } }

    @Test fun firstLaunchIsEmpty() = test { onBoth { temp, open -> assertEquals(emptyList<Note>(), open(temp).load()); assertEquals(0, open(temp).count()) } }

    @Test fun savesSurviveAReloadInSortOrder() = test { onBoth { temp, open ->
        val service = open(temp)
        service.save(listOf(Note("1", "b"), Note("2", "a")))
        assertEquals(listOf("a", "b"), service.load().map { it.title })
    } }

    @Test fun saveUpdatesAndDeleteRemovesById() = test { onBoth { temp, open ->
        val service = open(temp)
        service.save(listOf(Note("1", "a"), Note("2", "b")))
        service.save(Note("1", "z"))
        assertEquals("z", service.fetch("1")?.title)
        service.delete(Note("2", "whatever"))
        assertEquals(listOf("z"), service.titles())
        assertNull(service.fetch("2"))
    } }

    @Test fun replaceMakesTheCollectionExactlyThis() = test { onBoth { temp, open ->
        val service = open(temp)
        service.save(listOf(Note("1", "a"), Note("2", "b")))
        service.replace(listOf(Note("2", "c"), Note("3", "d")))
        assertEquals(listOf("2", "3"), service.fetchAll().map { it.id })
    } }

    @Test fun concurrentSavesAreAllKept() = test { onBoth { temp, open ->
        val service = open(temp)
        coroutineScope { repeat(50) { launch(Dispatchers.Default) { service.save(Note("$it", "n$it")) } } }
        assertEquals(50, service.count())
    } }

    @Test fun twoServicesForOneFileShareEveryWrite() = test { onBoth { temp, open ->
        val first = open(temp)
        val second = open(temp)
        first.save(Note("1", "a"))
        second.save(Note("2", "b"))
        assertEquals(listOf("a", "b"), first.titles())
    } }

    @Test fun integerIdsRunInNumberOrder() = test {
        for (service in listOf(files(Task, Temp()), database(Task, Temp()))) {
            service.save(listOf(10, 2, 1).map { Task(it, "t") })
            assertEquals(listOf(1, 2, 10), service.fetchAll().map { it.id })
            assertEquals(2, service.fetch(2)?.id)
        }
    }

    @Test fun emojiSortTheSameInMemoryAndInTheDatabase() = test {
        val titles = listOf("\uFFFD", "😀", "é", "z", "")
        val sorted = listOf(files(Task, Temp()), database(Task, Temp())).map { service ->
            service.save(titles.mapIndexed { index, title -> Task(index, title) })
            service.fetch(Query().sortedBy("title")).map { it.title }
        }
        assertEquals(sorted[0], sorted[1])
        assertEquals("😀", sorted[0].last())
    }

    @Test fun aQueryThatCantRunThrows() = test { onBoth { temp, open ->
        val service = open(temp)
        for (query in listOf(Query().where("a; DROP", Comparison.EQUALS, 1), Query().where("done", Comparison.CONTAINS, 1), Query().where("done", Comparison.EQUALS, listOf(1)), Query().sortedBy(""))) {
            refused(SnappyError.Kind.INVALID_QUERY) { service.fetch(query) }
            refused(SnappyError.Kind.INVALID_QUERY) { service.changes(query).collect {} }
        }
    } }

    @Test fun movingBetweenAFileAndADatabaseKeepsTheData() = test {
        val temp = Temp()
        files(Note, temp).save(Note("1", "a"))
        relaunch()
        assertEquals(listOf("a"), database(Note, temp).titles())
        assertFalse(temp.file("Note.json").exists())
        relaunch()
        assertEquals(listOf("a"), files(Note, temp).titles())
        assertFalse(temp.file("Note.sqlite").exists())
    }

    @Test fun sameFileWithOtherOptionsIsMisconfigured() = test {
        val temp = Temp()
        val plain = files(Note, temp)
        plain.save(Note("1", "a"))
        refused(SnappyError.Kind.MISCONFIGURED) { files(Note, temp, encrypted = true).fetchAll() }
        refused(SnappyError.Kind.MISCONFIGURED) { database(Note, temp).fetchAll() }
        assertEquals(listOf("a"), plain.titles())
    }

    @Test fun damagedDataIsReportedKeptAndResettable() = test { onBoth { temp, open ->
        val file = temp.file(if (open === both[0]) "Note.json" else "Note.sqlite")
        file.writeText("this is not what SnappyDB wrote, and it is long enough to be looked at")
        val service = open(temp)
        assertTrue(refused(SnappyError.Kind.CORRUPTED) { service.fetchAll() }.canReset)
        refused(SnappyError.Kind.CORRUPTED) { service.save(Note("1", "a")) }
        assertTrue(file.readText().startsWith("this is not"))
        assertTrue(service.reset(keepingCopyIn = temp.file("kept")).single().readText().startsWith("this is not"))
        service.save(Note("1", "a"))
        service.verify()
        assertEquals(listOf("a"), service.titles())
    } }

    @Test fun resetGetsPastADamagedFileFromBeforeASwitch() = test {
        val temp = Temp()
        temp.file("Note.json").writeText("nope")
        val service = database(Note, temp)
        refused(SnappyError.Kind.CORRUPTED) { service.fetchAll() }
        assertEquals("nope", service.reset(keepingCopyIn = temp.file("kept")).single().readText())
        assertEquals(emptyList<Note>(), service.fetchAll())
        assertFalse(temp.file("Note.json").exists())
    }

    @Test fun failedCopyResetsNothing() = test { onBoth { temp, open ->
        val service = open(temp)
        service.save(Note("1", "a"))
        temp.file("blocked").writeText("a file, not a folder")
        try { service.reset(keepingCopyIn = temp.file("blocked")); org.junit.Assert.fail() } catch (_: java.io.IOException) {}
        assertEquals(listOf("a"), service.titles())
    } }

    @Test fun headersAreCheckedBeforeTheBody() = test {
        suspend fun load(json: String): SnappyError? {
            val temp = Temp()
            temp.file("Note.json").writeText(json)
            return try { files(Note, temp).fetchAll(); null } catch (error: SnappyError) { error }.also { assertEquals(json, temp.file("Note.json").readText()) }
        }
        assertEquals(SnappyError.unsupportedSchema(9), load("""{"type":"Note","schema":9,"anything":true}"""))
        assertEquals(SnappyError.newerVersion(4), load("""{"type":"Note","schema":1,"version":4,"items":"?"}"""))
        assertTrue(load("""{"type":"Note","schema":1,"version":4,"items":[]}""")!!.needsAppUpdate)
        for (bad in listOf("""{"type":"Other","schema":1,"version":1,"items":[]}""", """{"type":"Note","schema":1,"items":[]}""", """{"type":"Note","schema":1,"version":1,"items":[{"id":1}]}""", "[]", "", "{",
            """{"type":"Note","schema":1,"version":1,"items":[{"id":"1","title":"a"},{"id":"1","title":"b"}]}""")) assertEquals(bad, SnappyError.corrupted(), load(bad))
    }

    @Test fun badNamesAreRefused() = test {
        for (name in listOf("", "a/b", "a\\b", "a:b", ".hidden", "a.backup", "a.premigration", "a\nb", "x".repeat(201))) {
            assertFalse(name, FileName.isPlain(name))
            refused(SnappyError.Kind.INVALID_NAME) { blobs(Temp(), folder = name).names() }
        }
        assertTrue(FileName.isPlain("Überblick 😀"))
    }

    @Test fun aFolderWrittenTwoWaysIsOneFolder() { assertEquals(Location.directory(File("/tmp/a/")), Location.directory(File("/tmp/b/../a"))) }

    // Backups

    @Test fun backupHoldsTheFileFromBeforeTheLastWrite() = test {
        val temp = Temp()
        val service = files(Note, temp, backups = true)
        service.save(Note("1", "a"))
        assertFalse(temp.file("Note.json.backup").exists())
        val before = temp.file("Note.json").readBytes()
        service.save(Note("2", "b"))
        assertArrayEquals(before, temp.file("Note.json.backup").readBytes())
        service.restoreBackup()
        assertEquals(listOf("a"), service.titles())
        assertEquals(setOf("Note.json", "Note.json.backup"), temp.folder.list()!!.toSet())
    }

    @Test fun anUnreadableBackupIsRejected() = test {
        val temp = Temp()
        val service = files(Note, temp, backups = true)
        service.save(Note("1", "a"))
        refused(SnappyError.Kind.BACKUP_NOT_FOUND) { service.restoreBackup() }
        temp.file("Note.json.backup").writeText("nope")
        refused(SnappyError.Kind.CORRUPTED) { service.restoreBackup() }
        assertEquals(listOf("a"), service.titles())
        refused(SnappyError.Kind.BACKUP_NOT_FOUND) { database(Note, Temp()).restoreBackup() }
    }

    @Test fun turningBackupsOffRemovesTheBackup() = test {
        val temp = Temp()
        files(Note, temp, backups = true).run { save(Note("1", "a")); save(Note("2", "b")) }
        relaunch()
        files(Note, temp).save(Note("3", "c"))
        assertFalse(temp.file("Note.json.backup").exists())
    }

    // Encryption

    @Test fun encryptionConvertsTheFileBothWays() = test {
        val temp = Temp()
        val keys = MemoryKeyStore()
        files(Note, temp, keys = keys).save(Note("1", "secret"))
        assertEquals(0, keys.reads)
        relaunch()
        assertEquals(listOf("secret"), files(Note, temp, encrypted = true, keys = keys).titles())
        assertTrue(Crypt.isEncrypted(temp.file("Note.json").readBytes()))
        relaunch()
        assertEquals(listOf("secret"), files(Note, temp, keys = keys).titles())
        assertTrue(temp.file("Note.json").readText().contains("secret"))
        assertNull(keys.key)
    }

    @Test fun aWrongOrMissingKeyKeepsTheFile() = test {
        val temp = Temp()
        files(Note, temp, encrypted = true).save(Note("1", "a"))
        val sealed = temp.file("Note.json").readBytes()
        for ((keys, kind) in listOf(MemoryKeyStore(ByteArray(32)) to SnappyError.Kind.DECRYPTION_FAILED, MemoryKeyStore() to SnappyError.Kind.KEY_NOT_FOUND)) {
            relaunch()
            val service = files(Note, temp, encrypted = true, keys = keys)
            assertTrue(refused(kind) { service.save(Note("2", "b")) }.canReset)
            assertArrayEquals(sealed, temp.file("Note.json").readBytes())
        }
    }

    @Test fun aBackupBesideAnEncryptedFileIsEncryptedToo() = test {
        val temp = Temp()
        files(Note, temp, backups = true).save(Note("1", "a"))
        relaunch()
        files(Note, temp, encrypted = true, backups = true).save(Note("2", "b"))
        assertTrue(Crypt.isEncrypted(temp.file("Note.json.backup").readBytes()))
    }

    // A phone's key store can fail for a moment. A new key then would lock the old data away for good
    @Test fun aFailingKeyStoreNeverGetsANewKey() = test {
        val temp = Temp()
        val keys = object : KeyStore {
            var fails = false
            val memory = MemoryKeyStore()
            override fun read() = if (fails) throw java.security.ProviderException("busy") else memory.read()
            override fun save(key: ByteArray) = memory.save(key)
            override fun delete() = memory.delete()
        }
        files(Note, temp, encrypted = true, keys = keys).save(Note("1", "a"))
        val key = keys.memory.key
        relaunch()
        keys.fails = true
        refused(SnappyError.Kind.KEY_STORE) { files(Note, temp, encrypted = true, keys = keys).save(Note("2", "b")) }
        keys.fails = false
        assertEquals(listOf("a"), files(Note, temp, encrypted = true, keys = keys).titles())
        assertTrue(key === keys.memory.key)
    }

    @Test fun errorsCompareByKindAndNumber() {
        assertEquals(SnappyError.httpStatus(503, "a"), SnappyError.httpStatus(503, "b"))
        assertFalse(SnappyError.httpStatus(503) == SnappyError.httpStatus(500))
        assertEquals(mapOf("error" to "newerVersion", "code" to "2"), SnappyError.newerVersion(2).report)
        assertTrue(SnappyError.Kind.entries.all { SnappyError.of(it).message.endsWith(".") })
    }
}

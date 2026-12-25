package com.snapps.snappydb

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ValueAndBlobTests {
    private val bytes = byteArrayOf(0, 1, 2, -1)

    @Test fun valueRoundTrips() = test {
        val temp = Temp()
        val service = settings(temp)
        assertNull(service.load())
        service.save(Settings("dark", 1))
        assertEquals(Settings("dark", 1), settings(temp).storedValue)
        service.delete()
        assertNull(service.load())
        assertFalse(temp.file("values/Settings.json").exists())
    }

    @Test fun anUnreadableValueBlocksSavesUntilReset() = test {
        val temp = Temp()
        temp.file("values").mkdir()
        temp.file("values/Settings.json").writeText("nope")
        val service = settings(temp)
        refused(SnappyError.Kind.CORRUPTED) { service.save(Settings("dark", 1)) }
        assertEquals("nope", service.reset(keepingCopyIn = temp.file("kept")).single().readText())
        service.save(Settings("dark", 1))
        assertEquals(1, service.load()?.count)
    }

    @Test fun valueBackupsUndoASaveAndADelete() = test {
        val service = settings(Temp(), backups = true)
        service.save(Settings("a", 1))
        service.save(Settings("b", 2))
        service.restoreBackup()
        assertEquals("a", service.storedValue?.theme)
        service.delete()
        assertNull(service.load())
        service.restoreBackup()
        assertEquals("a", service.storedValue?.theme)
    }

    @Test fun preferencesHoldAnEncryptedValue() = test {
        val preferences = MemoryPreferences()
        val keys = MemoryKeyStore()
        fun open(encrypted: Boolean) = SingleValueService("Session", Settings.serializer(), null, SingleValueService.Kind.Prefs(preferences, encrypted), environment(keys))
        open(true).save(Settings("dark", 1))
        assertTrue(Crypt.isEncrypted(preferences.values["SnappyDB.Session"]!!))
        relaunch()
        assertEquals("dark", open(false).load()?.theme)
        assertFalse(Crypt.isEncrypted(preferences.values["SnappyDB.Session"]!!))
        assertNull(keys.key)
        refused(SnappyError.Kind.BACKUP_NOT_FOUND) { open(false).restoreBackup() }
    }

    @Test fun blobsRoundTripAsTheirRawBytes() = test {
        val temp = Temp()
        val service = blobs(temp, backups = true)
        assertNull(service.load("a.m4a"))
        service.save(bytes, "b.m4a")
        service.save(bytes, "a.m4a")
        service.save(byteArrayOf(9), "a.m4a")
        temp.file("blobs/Recordings/.hidden").writeText("")
        assertArrayEquals(byteArrayOf(9), temp.file("blobs/Recordings/a.m4a").readBytes())
        assertEquals(listOf("a.m4a", "b.m4a"), service.names())
        service.restoreBackup("a.m4a")
        assertArrayEquals(bytes, service.load("a.m4a"))
        service.delete("a.m4a")
        assertNull(service.load("a.m4a"))
        for (name in listOf("../x", "", ".x", "x.backup")) refused(SnappyError.Kind.INVALID_NAME) { service.save(bytes, name) }
        service.reset()
        assertEquals(emptyList<String>(), service.names())
    }

    @Test fun blobsConvertWhenEncryptionChanges() = test {
        val temp = Temp()
        val keys = MemoryKeyStore()
        blobs(temp, keys = keys).save(bytes, "a")
        assertArrayEquals(bytes, blobs(temp, encrypted = true, keys = keys).load("a"))
        assertTrue(Crypt.isEncrypted(temp.file("blobs/Recordings/a").readBytes()))
        refused(SnappyError.Kind.DECRYPTION_FAILED) { blobs(temp, encrypted = true, keys = MemoryKeyStore(ByteArray(32))).load("a") }
        assertArrayEquals(bytes, blobs(temp, keys = keys).load("a"))
        assertArrayEquals(bytes, temp.file("blobs/Recordings/a").readBytes())
    }

    @Test fun aBlobThatOnlyLooksEncryptedLoadsUnchanged() = test {
        val odd = "SNAPPYDB1 is how this file starts".toByteArray()
        val service = blobs(Temp())
        service.save(odd, "a")
        assertArrayEquals(odd, service.load("a"))
    }

    @Test fun blobsMoveBetweenFolders() = test {
        val temp = Temp()
        val from = blobs(temp, "Old")
        val to = blobs(temp, "New")
        from.save(bytes, "a")
        from.moveAll(to)
        assertEquals(emptyList<String>(), from.names())
        assertArrayEquals(bytes, to.load("a"))
    }
}

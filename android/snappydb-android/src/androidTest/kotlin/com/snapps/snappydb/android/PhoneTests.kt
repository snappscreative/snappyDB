package com.snapps.snappydb.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.snapps.snappydb.Model
import com.snapps.snappydb.Query
import com.snapps.snappydb.Comparison
import com.snapps.snappydb.Service
import com.snapps.snappydb.SingleValueService
import com.snapps.snappydb.SnappyOperation
import com.snapps.snappydb.Storable
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

// What only a phone can show: the app starts SnappyDB by itself, the bundled SQLite runs, and the Keystore keeps the keys. The rest is tested in :snappydb
@RunWith(AndroidJUnit4::class)
class PhoneTests {
    @Serializable data class Note(override val id: Int, val title: String) : Storable { companion object : Model<Note>("Note", { Note.serializer() }) }
    @Serializable data class Diary(override val id: Int, val text: String) : Storable { companion object : Model<Diary>("Diary", { Diary.serializer() }) }
    @Serializable data class Session(val user: String)

    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val folder = File(context.filesDir, "SnappyDB")

    @After fun wipe() = runBlocking { SnappyOperation.wipe() }

    @Test fun databaseQueriesJson() = runBlocking {
        val notes = Service(Note, database = true)
        notes.save(listOf(Note(10, "b"), Note(2, "a")))
        assertEquals(listOf(2, 10), notes.fetchAll().map { it.id })
        assertEquals(listOf(10), notes.fetch(Query().where("title", Comparison.CONTAINS, "b")).map { it.id })
    }

    @Test fun encryptedFileAndItsKeyAreWiped() = runBlocking {
        val diary = Service(Diary, encryptionEnabled = true)
        diary.save(Diary(1, "secret"))
        assertFalse(File(folder, "Diary.json").readText(Charsets.ISO_8859_1).contains("secret"))
        // Another reader has only what's on the phone: the wrapped key and the Keystore
        assertEquals(32, KeystoreKeys(context).store("SnappyDB.Diary").read()?.size)
        SnappyOperation.wipe()
        assertFalse(folder.exists())
        assertNull(KeystoreKeys(context).store("SnappyDB.Diary").read())
        assertTrue(diary.fetchAll().isEmpty())
    }

    @Test fun preferencesHoldAnEncryptedValue() = runBlocking {
        val store = SharedPreferencesStore(context, "SnappyDB")
        SingleValueService("Session", Session.serializer(), store, encryptionEnabled = true).save(Session("ann"))
        assertEquals("SNAPPYDB1", String(store.read("SnappyDB.Session")!!.copyOf(9)))
    }

}

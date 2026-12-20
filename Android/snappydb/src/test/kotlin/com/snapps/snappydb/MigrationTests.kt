package com.snapps.snappydb

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MigrationTests {
    // The same file as Task, with steps that go wrong
    @Serializable data class Broken(override val id: Int, val name: String) : Storable {
        companion object : Model<Broken>("Task", { Broken.serializer() }, version = 2) { override fun migrate(json: MutableMap<String, JsonElement>, from: Int) = error("this task can't be migrated") }
    }
    @Serializable data class Forgetful(override val id: Int, val name: String) : Storable { companion object : Model<Forgetful>("Task", { Forgetful.serializer() }, version = 2) }
    @Serializable data class Renumbered(override val id: Int, val title: String) : Storable {
        companion object : Model<Renumbered>("Task", { Renumbered.serializer() }, version = 2) { override fun migrate(json: MutableMap<String, JsonElement>, from: Int) { json["id"] = JsonPrimitive(7) } }
    }
    @Serializable data class Profile(val fullName: String)
    private object ProfileVersions : Versioned {
        override val version = 2
        override fun migrate(json: MutableMap<String, JsonElement>, from: Int) { json["fullName"] = json.remove("name")!! }
    }

    private suspend fun old(inDatabase: Boolean, count: Int = 2): Temp = Temp().also { temp ->
        (if (inDatabase) database(Task, temp) else files(Task, temp)).save((1..count).map { Task(it, "t$it") })
        relaunch()
    }
    private fun <T : Storable> open(model: Model<T>, temp: Temp, inDatabase: Boolean) = if (inDatabase) database(model, temp) else files(model, temp)

    @Test fun olderDataMigratesAndKeepsACopy() = test { for (inDatabase in listOf(false, true)) {
        val temp = old(inDatabase)
        val service = open(TaskV2, temp, inDatabase)
        assertEquals(listOf("t1", "t2"), service.fetchAll().map { it.name })
        assertTrue(temp.file(if (inDatabase) "Task.sqlite.premigration" else "Task.json.premigration").exists())
        service.save(TaskV2(3, "new"))
        service.restoreMigrationCopy()
        assertEquals(listOf("t1", "t2"), service.fetchAll().map { it.name })
        assertTrue(temp.folder.list()!!.none { "restoring" in it || "moving" in it || it.endsWith(".new") })
        relaunch()
        refused(SnappyError.Kind.NEWER_VERSION, 2) { open(Task, temp, inDatabase).fetchAll() }
    } }

    @Test fun migrationWalksMoreThanOnePage() = test {
        val temp = old(inDatabase = true, count = 1201)
        assertEquals("t1201", database(TaskV2, temp).fetchAll().last().name)
        assertEquals(1201, database(TaskV2, temp).count())
    }

    @Test fun aStepThatGoesWrongChangesNothing() = test { for (inDatabase in listOf(false, true)) {
        val temp = old(inDatabase)
        val error = refused(SnappyError.Kind.MIGRATION_FAILED, 1) { open(Broken, temp, inDatabase).fetchAll() }
        assertTrue(error.message, "this task can't be migrated" in error.message)
        refused(SnappyError.Kind.MIGRATION_FAILED, 1) { open(Broken, temp, inDatabase).save(Broken(9, "x")) }
        relaunch()
        refused(SnappyError.Kind.MIGRATION_FAILED, 1) { open(Forgetful, temp, inDatabase).fetchAll() }
        relaunch()
        assertTrue("changed the id" in refused(SnappyError.Kind.MIGRATION_FAILED, 1) { open(Renumbered, temp, inDatabase).fetchAll() }.message)
        relaunch()
        assertEquals(listOf("t1", "t2"), open(Task, temp, inDatabase).fetchAll().map { it.title })
    } }

    @Test fun aCurrentFileIsNotRewritten() = test {
        val temp = Temp()
        files(Memo, temp).save(Memo(java.util.UUID.randomUUID(), "hi", true))
        val written = temp.file("Memo.json").readBytes()
        val time = temp.file("Memo.json").lastModified()
        relaunch()
        files(Memo, temp).load()
        assertArrayEquals(written, temp.file("Memo.json").readBytes())
        assertEquals(time, temp.file("Memo.json").lastModified())
        assertFalse(temp.file("Memo.json.premigration").exists())
    }

    @Test fun valuesMigrateInAFileAndInThePreferences() = test {
        val temp = Temp()
        val preferences = MemoryPreferences()
        val old = """{"schema":1,"type":"Profile","value":{"name":"Ann"},"version":1}"""
        temp.file("values").mkdir()
        temp.file("values/Profile.json").writeText(old)
        preferences.values["SnappyDB.Profile"] = old.toByteArray()
        for (kind in listOf(SingleValueService.Kind.File(temp.location, false, false), SingleValueService.Kind.Prefs(preferences, false))) {
            val service = SingleValueService("Profile", Profile.serializer(), ProfileVersions, kind, environment())
            assertEquals(Profile("Ann"), service.load())
            service.save(Profile("Bo"))
            service.restoreMigrationCopy()
            assertEquals(Profile("Ann"), service.storedValue)
        }
        assertEquals(old, temp.file("values/Profile.json.premigration").readText())
        assertEquals(old, String(preferences.values["SnappyDB.Profile.premigration"]!!))
    }
}

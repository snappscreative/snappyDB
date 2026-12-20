package com.snapps.snappydb

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.int
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant
import java.util.UUID

// The checked-in bytes both platforms read and write the same way
class FixtureTests {
    @Serializable data class Owner(val name: String)
    @Serializable data class Item(override val id: Int, val title: String, val done: Boolean, val priority: Int? = null, val score: Double, val tags: List<String>, val owner: Owner? = null) : Storable {
        companion object : Model<Item>("Item", { Item.serializer() })
    }

    @Test fun versionOneCollectionMigratesToTheCheckedInBytes() = test {
        val temp = Temp()
        temp.file("Memo.json").writeBytes(fixture("memo-v1.json"))
        assertEquals(listOf("hi", "there"), files(Memo, temp).fetchAll().map { it.body })
        assertEquals(String(fixture("memo-v3.json")), temp.file("Memo.json").readText())
        assertArrayEquals(fixture("memo-v1.json"), temp.file("Memo.json.premigration").readBytes())
    }

    @Test fun valueFileMatchesTheCheckedInBytes() = test {
        val temp = Temp()
        settings(temp).save(Settings("dark", 1))
        assertEquals(String(fixture("settings.json")), temp.file("values/Settings.json").readText())
    }

    // Marker, 12-byte nonce, ciphertext, 16-byte tag
    @Test fun encryptedFormatOpensWithTheKey() {
        val keys = MemoryKeyStore(ByteArray(32) { it.toByte() })
        assertArrayEquals(fixture("settings.json"), Crypt(true, keys, WipeCounter()).open(fixture("settings.encrypted")).data)
    }

    @Test fun databaseHasTheCheckedInSchema() = test {
        val temp = Temp()
        database(Note, temp).save(Note("1", "a"))
        val tables = buildList { SqliteDatabase(temp.file("Note.sqlite").path, sqlite).use { it.run("SELECT sql FROM sqlite_master WHERE type = 'table' ORDER BY name") { row -> add(row.text(0)) } } }
        assertEquals(String(fixture("sqlite-schema.sql")).trim().lines().map { it.removeSuffix(";") }, tables)
    }

    @Test fun queriesGiveTheCheckedInResults() = test {
        val json = JsonFile.parse(String(fixture("queries.json"))) as JsonObject
        val items = (json["items"] as JsonArray).map { JsonFile.decode(Item.serializer(), it)!! }
        fun text(element: JsonElement) = (element as JsonPrimitive).content
        for (service in listOf(files(Item, Temp()), database(Item, Temp()))) {
            service.save(items)
            (json["cases"] as JsonArray).map { it as JsonObject }.forEachIndexed { index, case ->
                var query = Query()
                for (c in case["where"] as JsonArray) (c as JsonArray).let { query = query.where(text(it[0]), Comparison.entries.first { op -> op.op == text(it[1]) }, it[2].takeIf { v -> v !is JsonNull }) }
                for (s in case["sort"] as JsonArray) (s as JsonArray).let { query = query.sortedBy(text(it[0]), if (text(it[1]) == "desc") SortOrder.REVERSE else SortOrder.FORWARD) }
                case["limit"]?.let { query = query.limit((it as JsonPrimitive).int, (case["offset"] as JsonPrimitive?)?.int ?: 0) }
                assertEquals("case $index", (case["ids"] as JsonArray).map { (it as JsonPrimitive).int }, service.fetch(query).map { it.id })
            }
        }
    }

    // Ids are keys in Supabase, so both platforms have to write the same text. encoding.json holds what Swift's JSONEncoder wrote
    @Test fun textIsWhatSwiftWrites() {
        for (case in (JsonFile.parse(String(fixture("encoding.json"))) as JsonArray).map { it as JsonObject }) {
            assertEquals((case["text"] as JsonPrimitive).content, JsonFile.text(case.getValue("value")))
        }
        assertEquals("[1e+20,-0,1]", JsonFile.text(SupabaseClient.json(listOf(1e20, -0.0, 1.0))))
        assertEquals("\"ABCDEF00-1234-5678-9ABC-DEF012345678\"", CompiledQuery.idText(UUID.fromString("abcdef00-1234-5678-9abc-def012345678")))
        assertEquals("787881600.25", JsonFile.text(JsonFile.element(DateSerializer, Instant.ofEpochMilli(1766188800250))))
        assertEquals("\"AQL6\\/w==\"", JsonFile.text(JsonFile.element(DataSerializer, byteArrayOf(1, 2, -6, -1))))
        assertEquals(Instant.ofEpochMilli(1766188800250), JsonFile.decode(DateSerializer, JsonPrimitive(787881600.25)))
        assertArrayEquals(byteArrayOf(1, 2, -6, -1), JsonFile.decode(DataSerializer, JsonPrimitive("AQL6/w==")))
    }
}

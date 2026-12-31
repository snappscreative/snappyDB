package com.snapps.snappydb

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import java.io.File
import java.nio.file.Files

@Serializable
data class Note(override val id: String, val title: String, val done: Boolean = false) : Storable {
    companion object : Model<Note>("Note", { Note.serializer() }) {
        override val defaultSort = compareBy<Note> { it.title }
    }
}

@Serializable
data class Task(override val id: Int, val title: String, val done: Boolean = false) : Storable {
    companion object : Model<Task>("Task", { Task.serializer() })
}

@Serializable
data class TaskV2(override val id: Int, val name: String, val done: Boolean = false) : Storable {
    companion object : Model<TaskV2>("Task", { TaskV2.serializer() }, version = 2) {
        override fun migrate(json: MutableMap<String, JsonElement>, from: Int) { if (from == 1) json["name"] = json.remove("title")!! }
    }
}

// Version 1 had text, version 2 renamed it to body, version 3 added pinned
@Serializable
data class Memo(@Serializable(UUIDSerializer::class) override val id: java.util.UUID, val body: String, val pinned: Boolean) : Storable {
    companion object : Model<Memo>("Memo", { Memo.serializer() }, version = 3) {
        override fun migrate(json: MutableMap<String, JsonElement>, from: Int) {
            when (from) {
                1 -> json["body"] = json.remove("text")!!
                2 -> json["pinned"] = JsonPrimitive(false)
            }
        }
    }
}

@Serializable data class Settings(val theme: String, val count: Int)

class MemoryKeyStore(var key: ByteArray? = null) : KeyStore {
    var reads = 0
    var deletes = 0
    override fun read(): ByteArray? { reads += 1; return key }
    override fun save(key: ByteArray) { this.key = key }
    override fun delete() { deletes += 1; key = null }
}

class MemoryPreferences(override val id: String = java.util.UUID.randomUUID().toString()) : Preferences {
    val values = java.util.concurrent.ConcurrentHashMap<String, ByteArray>()
    override fun read(key: String) = values[key]
    override fun write(key: String, bytes: ByteArray) { values[key] = bytes }
    override fun remove(key: String) { values.remove(key) }
    override fun keys() = values.keys.toSet()
}

// The bundled SQLite that phones get, unless a machine without it names another
internal val sqlite: SqliteDriver = System.getProperty("snappydb.sqlite")?.let { Class.forName(it).getField("INSTANCE").get(null) as SqliteDriver } ?: BundledSqlite

// The files the Swift tests check against too
fun fixture(name: String) = File(System.getProperty("snappydb.fixtures") ?: "../../ios/Tests/SnappyDBTests/Fixtures", name).readBytes()

internal fun environment(keys: KeyStore = MemoryKeyStore(), wipes: WipeCounter = WipeCounter()) = Environment(wipes, { keys }, sqlite)

// A folder of its own for one test
class Temp { val folder: File = Files.createTempDirectory("snappydb").toFile(); val location = Location.directory(folder); fun file(name: String) = File(folder, name) }

internal fun <T : Storable> files(model: Model<T>, temp: Temp, encrypted: Boolean = false, backups: Boolean = false, keys: KeyStore = MemoryKeyStore(), wipes: WipeCounter = WipeCounter()) =
    Service(model, Service.Kind.File(encrypted, backups), temp.location, environment = environment(keys, wipes))

internal fun <T : Storable> database(model: Model<T>, temp: Temp, wipes: WipeCounter = WipeCounter()) = Service(model, Service.Kind.Database, temp.location, environment = environment(wipes = wipes))

internal fun blobs(temp: Temp, folder: String = "Recordings", encrypted: Boolean = false, backups: Boolean = false, keys: KeyStore = MemoryKeyStore(), wipes: WipeCounter = WipeCounter()) =
    BlobService(folder, temp.location, encrypted, backups, environment(keys, wipes))

internal fun settings(temp: Temp, name: String = "Settings", encrypted: Boolean = false, backups: Boolean = false, keys: KeyStore = MemoryKeyStore(), wipes: WipeCounter = WipeCounter()) =
    SingleValueService(name, Settings.serializer(), null, SingleValueService.Kind.File(temp.location, encrypted, backups), environment(keys, wipes))

// The process keeps every opened store; a relaunch starts without them
fun relaunch() = Registry.clear()

fun test(body: suspend CoroutineScope.() -> Unit) = runBlocking { withTimeout(20_000, body) }

suspend fun refused(kind: SnappyError.Kind, number: Int? = null, body: suspend () -> Unit): SnappyError {
    try { body() } catch (error: SnappyError) {
        assertEquals(kind, error.kind)
        if (number != null) assertEquals(number, error.version ?: error.schema ?: error.statusCode ?: error.code)
        return error
    }
    fail("expected $kind")
    error("unreachable")
}

suspend fun eventually(condition: suspend () -> Boolean) { withTimeout(5_000) { while (!condition()) { yield(); kotlinx.coroutines.delay(2) } } }

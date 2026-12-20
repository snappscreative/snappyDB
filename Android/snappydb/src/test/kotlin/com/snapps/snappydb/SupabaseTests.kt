package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.Base64

// A Supabase stand-in for one test: the objects table and the snappy_pull, query and count functions, with Row Level Security by the bearer token and switchable failures.
// The SQL itself is checked against Postgres in CI
internal class MockSupabase : Transport {
    data class Row(val user: String, val collection: String, val id: String, val payload: JsonElement, val version: Int, val deleted: Boolean, val tick: Int, val key: Long)

    val rows = LinkedHashMap<String, Row>()
    val requests = mutableListOf<String>()
    val events = mutableListOf<Pair<JsonObject, Boolean>>()
    var failure: Any? = null // a status, or a SnappyError
    // A transaction still running holds rows back from pulls until it ends
    var horizon = Int.MAX_VALUE
    private val gates = mutableMapOf<String, Pair<CompletableDeferred<Unit>, CompletableDeferred<Unit>>>()
    private var tick = 1000
    private var nextKey = 1L

    fun connection(token: suspend () -> String?) = SupabaseConnection("https://mock.test", "publishable", "snappy_objects", 1000, this, token)
    fun connection(user: String?) = connection { user?.let(::token) }
    fun token(user: String) = "h." + Base64.getUrlEncoder().withoutPadding().encodeToString("""{"sub":"$user"}""".toByteArray()) + ".s"

    // The next request to the path waits until the test completes the second; the first completes once it is waiting
    fun hold(path: String) = (CompletableDeferred<Unit>() to CompletableDeferred<Unit>()).also { gates[path] = it }

    fun rows(user: String) = synchronized(this) { rows.values.filter { it.user == user }.sortedBy { it.key } }
    fun insert(user: String, id: String, payload: String, version: Int) = synchronized(this) { tick += 1; put(user, "Task", id, JsonFile.parse(payload), version, false) }
    private fun put(user: String, collection: String, id: String, payload: JsonElement, version: Int, deleted: Boolean) {
        val name = "$user|$collection|$id"
        rows[name] = Row(user, collection, id, payload, version, deleted, tick, rows[name]?.key ?: nextKey++)
    }

    override suspend fun post(url: String, headers: Map<String, String>, body: String, timeoutMillis: Int): Transport.Response {
        val path = url.removePrefix("https://mock.test/rest/v1/").substringBefore('?')
        val failure = failure
        synchronized(this) { requests += path }
        gates.remove(path)?.let { (entered, release) -> entered.complete(Unit); release.await() }
        if (failure is SnappyError) throw failure
        if (failure is Int) return Transport.Response(failure, """{"message":"mock failure"}""")
        val user = headers["Authorization"]?.removePrefix("Bearer ")?.let(SupabaseClient::subject)
        val json = JsonFile.parse(body)
        if (path == "snappy_events") return Transport.Response(201, "").also { events += (json as JsonObject) to (user != null) }
        if (user == null) return Transport.Response(401, """{"message":"JWT required"}""")
        return synchronized(this) { when (path) {
            "snappy_objects" -> upsert((json as JsonArray).map { it as JsonObject }, user)
            "rpc/snappy_pull" -> Transport.Response(200, encode(pull(json as JsonObject, user)))
            "rpc/snappy_query" -> Transport.Response(200, encode(query(json as JsonObject, user)))
            "rpc/snappy_count" -> Transport.Response(200, query(json as JsonObject, user).size.toString())
            else -> Transport.Response(404, "")
        } }
    }

    private fun text(json: JsonObject, key: String) = (json[key] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.content

    // One statement, as Postgres runs it: the schema's trigger refuses an older app version over a newer row, and then nothing in the request is written
    private fun upsert(changes: List<JsonObject>, user: String): Transport.Response {
        for (change in changes) rows["$user|${text(change, "collection")}|${text(change, "id")}"]?.let {
            if (text(change, "version")!!.toInt() < it.version) return Transport.Response(400, """{"code":"P0001","message":"snappy_newer_version","details":"${it.version}"}""")
        }
        tick += 1
        for (change in changes) put(user, text(change, "collection")!!, text(change, "id")!!, change.getValue("payload"), text(change, "version")!!.toInt(), text(change, "deleted") == "true")
        return Transport.Response(201, "")
    }

    private fun pull(p: JsonObject, user: String): List<Row> {
        val after = text(p, "p_after_xid")?.toInt() ?: Int.MIN_VALUE
        val key = text(p, "p_after_key")!!.toLong()
        return rows.values.filter { it.user == user && it.collection == text(p, "p_collection") && it.tick < horizon && (it.tick > after || it.tick == after && it.key > key) }
            .sortedWith(compareBy({ it.tick }, { it.key })).take(text(p, "p_limit")!!.toInt())
    }

    private fun query(p: JsonObject, user: String): List<Row> {
        fun path(json: JsonObject) = (json["path"] as JsonArray).map { (it as JsonPrimitive).content }
        val compiled = CompiledQuery(
            (p["p_conditions"] as JsonArray).map { it as JsonObject }.map { c -> CompiledQuery.Condition(path(c), Comparison.entries.first { it.op == text(c, "op") }, Scalar.of(c["value"])) },
            (p["p_sorts"] as? JsonArray).orEmpty().map { it as JsonObject }.map { CompiledQuery.Sort(path(it), if (text(it, "desc") == "true") SortOrder.REVERSE else SortOrder.FORWARD) },
            text(p, "p_limit")?.toInt(), text(p, "p_offset")?.toInt() ?: 0,
        )
        return compiled.run(rows.values.filter { it.user == user && it.collection == text(p, "p_collection") && !it.deleted }.map { CompiledQuery.Row(it, it.payload as JsonObject, it.id) })
    }

    private fun encode(rows: List<Row>) = JsonFile.text(JsonArray(rows.map { SupabaseClient.json(mapOf(
        "id" to it.id, "collection" to it.collection, "version" to it.version, "deleted" to it.deleted, "payload" to it.payload, "xid" to it.tick.toString(), "row_key" to it.key)) }))
}

class SupabaseTests {
    private val server = MockSupabase()

    private fun <T : Storable> synced(model: Model<T>, connection: SupabaseConnection = server.connection("ann"), temp: Temp = Temp(), wipes: WipeCounter = WipeCounter()) =
        Service(model, Service.Kind.Remote(connection.url), temp.location, SupabaseClient(connection, model.storageName), environment(wipes = wipes))
    // One device: its own cache folder
    private fun device(user: String? = "ann") = synced(Task, server.connection(user))
    private suspend fun Service<Task>.titles() = fetchAll().map { it.title }

    @Test fun queuedSaveStaysOnThePhoneUntilSync() = test {
        val phone = device()
        phone.save(Task(1, "a"))
        assertTrue(server.requests.isEmpty())
        assertEquals(1, phone.pendingCount())
        phone.sync()
        assertEquals(0, phone.pendingCount())
        assertEquals(listOf("1"), server.rows("ann").map { it.id })
    }

    @Test fun anotherDevicePullsChangesAndDeletes() = test {
        val phone = device()
        val tablet = device()
        phone.save(listOf(Task(1, "a"), Task(2, "b")))
        phone.sync(); tablet.sync()
        assertEquals(listOf("a", "b"), tablet.titles())
        phone.delete(Task(1, "a"), WritePolicy.REMOTE)
        tablet.sync()
        assertEquals(listOf("b"), tablet.titles())
        assertTrue(server.rows("ann").first { it.id == "1" }.deleted)
    }

    @Test fun pushAndPullPageThroughManyRows() = test {
        val phone = device()
        val tablet = device()
        phone.save((1..1234).map { Task(it, "t$it") })
        phone.sync(); tablet.sync()
        assertEquals(1234, tablet.count())
        val before = server.requests.size
        tablet.sync()
        assertEquals(1, server.requests.size - before)
    }

    @Test fun aQueuedChangeWinsOverAPulledOne() = test {
        val phone = device()
        val tablet = device()
        phone.save(Task(1, "phone"), WritePolicy.REMOTE)
        tablet.save(Task(1, "tablet"))
        tablet.sync(); phone.sync()
        assertEquals(listOf("tablet"), tablet.titles())
        assertEquals(listOf("tablet"), phone.titles())
    }

    @Test fun usersSeeOnlyTheirRows() = test {
        device("ann").save(Task(1, "ann's"), WritePolicy.REMOTE)
        val bo = device("bo")
        bo.sync()
        assertEquals(emptyList<Task>(), bo.fetchAll())
        assertEquals(emptyList<Task>(), bo.fetch(from = ReadPolicy.REMOTE_ONLY).value)
    }

    @Test fun readPoliciesChooseWhoAnswers() = test {
        val phone = device()
        phone.save((1..12).map { Task(it, "t$it", done = it % 3 == 0) }, WritePolicy.REMOTE)
        val page = phone.fetch(Query().where("done", Comparison.EQUALS, false).limit(3, offset = 2), ReadPolicy.REMOTE_ONLY)
        assertEquals(listOf(4, 5, 7), page.value.map { it.id })
        assertTrue(page.fromRemote)
        assertEquals(4, phone.count(Query().where("done", Comparison.EQUALS, true), ReadPolicy.REMOTE_ONLY).value)

        server.failure = 503
        val down = phone.fetch(from = ReadPolicy.REMOTE_FIRST)
        assertEquals(12, down.value.size)
        assertFalse(down.fromRemote)
        assertEquals(503, down.reason?.statusCode)
        server.failure = SnappyError.of(SnappyError.Kind.TIMED_OUT)
        assertEquals(SnappyError.Kind.TIMED_OUT, phone.count(from = ReadPolicy.REMOTE_FIRST).reason?.kind)
        refused(SnappyError.Kind.TIMED_OUT) { phone.fetch(from = ReadPolicy.REMOTE_ONLY) }

        val asked = server.requests.size
        assertNull(phone.fetch(from = ReadPolicy.CACHE_ONLY).reason)
        assertEquals(asked, server.requests.size)
    }

    @Test fun remoteReadsPushQueuedChangesFirst() = test {
        val phone = device()
        phone.save(Task(1, "a"))
        assertEquals(listOf("a"), phone.fetch(from = ReadPolicy.REMOTE_ONLY).value.map { it.title })
        assertEquals(0, phone.pendingCount())
    }

    @Test fun offlineWritesDependOnThePolicy() = test {
        val phone = device()
        server.failure = SnappyError.of(SnappyError.Kind.UNREACHABLE)
        refused(SnappyError.Kind.UNREACHABLE) { phone.save(Task(1, "a"), WritePolicy.REMOTE) }
        assertEquals(emptyList<Task>(), phone.fetchAll())
        phone.save(Task(1, "a"), WritePolicy.QUEUED)
        refused(SnappyError.Kind.UNREACHABLE) { phone.sync() }
        assertEquals(1, phone.pendingCount())
        server.failure = null
        phone.sync()
        assertEquals(1, server.rows("ann").size)
    }

    @Test fun signedOutReadsTheCacheOnly() = test {
        val phone = device(user = null)
        phone.save(Task(1, "a"))
        refused(SnappyError.Kind.NOT_SIGNED_IN) { phone.sync() }
        assertEquals(SnappyError.Kind.NOT_SIGNED_IN, phone.fetch(from = ReadPolicy.REMOTE_FIRST).reason?.kind)
        assertEquals(listOf("a"), phone.titles())
    }

    @Test fun anotherUsersTokenIsRefusedUntilAWipe() = test {
        var user = "ann"
        val temp = Temp()
        val wipes = WipeCounter()
        val phone = synced(Task, server.connection { server.token(user) }, temp, wipes)
        phone.save(Task(1, "ann's"))
        user = "bo"
        refused(SnappyError.Kind.DIFFERENT_USER) { phone.fetchAll() }
        refused(SnappyError.Kind.DIFFERENT_USER) { phone.sync() }
        refused(SnappyError.Kind.DIFFERENT_USER) { phone.changes().collect {} }
        Wipe.run(listOf(temp.folder), emptyList(), wipes) {}
        assertEquals(emptyList<Task>(), phone.fetchAll())
        assertEquals(0, phone.pendingCount())
        phone.sync()
        assertTrue(server.rows.isEmpty())
    }

    @Test fun tokenSubjectIsRead() {
        assertEquals("ann", SupabaseClient.subject(server.token("ann")))
        for (bad in listOf("", "a.b", "a.!!.c", "h." + Base64.getUrlEncoder().encodeToString("[]".toByteArray()) + ".s")) assertNull(SupabaseClient.subject(bad))
    }

    // Versions

    @Test fun olderRowsMigrateOnTheWayInAndOlderAppsStopAtNewerOnes() = test {
        server.insert("ann", "1", """{"id":1,"title":"old","done":false}""", 1)
        server.insert("ann", "2", """{"id":2,"name":"new","done":false}""", 2)
        server.insert("ann", "3", """{"id":3,"title":"later","done":false}""", 1)
        val current = synced(TaskV2)
        current.sync()
        assertEquals(listOf("old", "new", "later"), current.fetchAll().map { it.name })
        val temp = Temp()
        val old = synced(Task, temp = temp)
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.sync() }
        assertEquals(listOf("old"), old.titles())
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.fetch(from = ReadPolicy.REMOTE_FIRST) }
        assertEquals(listOf("old"), old.titles())
        // After the update it goes on from the row it stopped at
        relaunch()
        val updated = synced(TaskV2, temp = temp)
        updated.sync()
        assertEquals(listOf("old", "new", "later"), updated.fetchAll().map { it.name })
    }

    @Test fun aRefusedChangeIsHeldUntilTheAppUpdates() = test {
        val temp = Temp()
        server.insert("ann", "1", """{"id":1,"name":"theirs","done":false}""", 2)
        val old = synced(Task, temp = temp)
        old.save(listOf(Task(1, "mine"), Task(2, "fine")))
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.sync() }
        assertEquals(listOf("1", "2"), server.rows("ann").map { it.id })
        assertEquals(1, old.pendingCount())
        val pushes = server.requests.count { it == "snappy_objects" }
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.sync() }
        assertEquals("a held change isn't sent again", pushes, server.requests.count { it == "snappy_objects" })
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.save(Task(1, "again"), WritePolicy.REMOTE) }
        relaunch()
        val updated = synced(TaskV2, temp = temp)
        updated.sync()
        assertEquals(0, updated.pendingCount())
        assertTrue(JsonFile.text(server.rows("ann").first().payload).contains("mine"))
    }

    // Order and timing

    @Test fun aLateCommitIsPulledLater() = test {
        device().save(Task(1, "a"), WritePolicy.REMOTE)
        val phone = device()
        server.horizon = 1001
        phone.sync()
        assertEquals(emptyList<String>(), phone.titles())
        server.horizon = Int.MAX_VALUE
        phone.sync()
        assertEquals(listOf("a"), phone.titles())
    }

    @Test fun remoteSaveKeepsANewerQueuedEdit() = test {
        val phone = device()
        val (entered, release) = server.hold("snappy_objects")
        val saving = async { phone.save(Task(1, "first"), WritePolicy.REMOTE) }
        entered.await()
        phone.save(Task(1, "second"))
        release.complete(Unit)
        saving.await()
        assertEquals(listOf("second"), phone.titles())
        assertEquals(1, phone.pendingCount())
        phone.sync()
        assertTrue(JsonFile.text(server.rows("ann").single().payload).contains("second"))
    }

    @Test fun overlappingRemoteSavesKeepTheLast() = test {
        val phone = device()
        val (entered, release) = server.hold("snappy_objects")
        val first = async { phone.save(Task(1, "first"), WritePolicy.REMOTE) }
        entered.await()
        val second = async { phone.save(Task(1, "second"), WritePolicy.REMOTE) }
        release.complete(Unit)
        awaitAll(first, second)
        assertTrue(JsonFile.text(server.rows("ann").single().payload).contains("second"))
        assertEquals(listOf("second"), phone.titles())
    }

    @Test fun aQueuedEditThatNoLongerMatchesIsLeftOut() = test {
        val phone = device()
        phone.save(listOf(Task(1, "a"), Task(2, "b")), WritePolicy.REMOTE)
        val (entered, release) = server.hold("rpc/snappy_query")
        val reading = async { phone.fetch(Query().where("done", Comparison.EQUALS, false), ReadPolicy.REMOTE_ONLY) }
        entered.await()
        phone.save(listOf(Task(1, "a", done = true), Task(2, "edited")))
        release.complete(Unit)
        assertEquals(listOf("edited"), reading.await().value.map { it.title })
    }

    @Test fun aSaveMadeDuringASyncIsInTheNextOne() = test {
        val phone = device()
        val (entered, release) = server.hold("rpc/snappy_pull")
        val running = async { phone.sync() }
        entered.await()
        phone.save(Task(1, "meanwhile"))
        val waiting = List(5) { async { phone.sync() } }
        kotlinx.coroutines.yield()
        release.complete(Unit)
        running.await(); waiting.awaitAll()
        assertEquals(0, phone.pendingCount())
        assertEquals(2, server.requests.count { it == "rpc/snappy_pull" })
    }

    @Test fun aWipeDuringASyncWritesNothingBack() = test {
        device().save(Task(1, "a"), WritePolicy.REMOTE)
        val temp = Temp()
        val wipes = WipeCounter()
        val phone = synced(Task, temp = temp, wipes = wipes)
        val (entered, release) = server.hold("rpc/snappy_pull")
        var cancelled = false
        val syncing = launch { try { phone.sync() } catch (error: CancellationException) { cancelled = true } }
        entered.await()
        Wipe.run(listOf(temp.folder), emptyList(), wipes) {}
        release.complete(Unit)
        syncing.join()
        assertTrue(cancelled)
        assertEquals(emptyList<String>(), phone.titles())
    }

    @Test fun changesFollowASync() = test {
        device().save(Task(1, "a"), WritePolicy.REMOTE)
        val phone = device()
        val changes = phone.changes().produceIn(this)
        assertEquals(emptyList<Task>(), changes.receive())
        phone.sync()
        assertEquals(listOf("a"), changes.receive().map { it.title })
        changes.cancel()
    }

    // Local data and local services

    @Test fun localDataMovesIntoTheQueue() = test {
        val temp = Temp()
        files(Task, temp).save(Task(1, "a"))
        relaunch()
        val phone = synced(Task, temp = temp)
        assertEquals(1, phone.pendingCount())
        assertFalse(temp.file("Task.json").exists())
        phone.sync()
        assertEquals(1, server.rows("ann").size)
    }

    @Test fun localServicesIgnoreThePolicy() = test {
        val service = files(Task, Temp())
        service.save(Task(1, "a"), WritePolicy.REMOTE)
        val fetched = service.fetch(from = ReadPolicy.REMOTE_ONLY)
        assertEquals(listOf("a"), fetched.value.map { it.title })
        assertFalse(fetched.fromRemote)
        service.sync()
        assertEquals(0, service.pendingCount())
    }

    @Test fun reporterSendsWithoutTheUser() = test {
        SnappyPlatform.install(SnappyPlatform(Temp().folder, MemoryPreferences(), { MemoryKeyStore() }, {}, appId = "com.example"))
        SupabaseReporter(server.connection("ann")).send(SnappyEvent("sync", "Task", mapOf("pulled" to "3")))
        eventually { server.events.isNotEmpty() }
        val (row, signedIn) = server.events.single()
        assertFalse(signedIn)
        assertEquals("""{"app":"com.example","app_version":"unknown","collection":"Task","details":{"pulled":"3"},"name":"sync","os":"unknown"}""", JsonFile.text(row))
    }

    // The real transport, against a server on this machine
    @Test fun httpTransportSendsAndFails() = test {
        val http = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        http.executor = java.util.concurrent.Executors.newCachedThreadPool { Thread(it).apply { isDaemon = true } }
        http.createContext("/echo") { e -> (e.requestMethod + e.requestHeaders.getFirst("apikey") + String(e.requestBody.readBytes())).toByteArray().let { e.sendResponseHeaders(200, it.size.toLong()); e.responseBody.write(it); e.close() } }
        http.createContext("/bad") { e -> "no".toByteArray().let { e.sendResponseHeaders(400, it.size.toLong()); e.responseBody.write(it); e.close() } }
        http.createContext("/slow") { Thread.sleep(3000) }
        http.start()
        val base = "http://127.0.0.1:${http.address.port}"
        try {
            HttpTransport.post("$base/echo", mapOf("apikey" to "k"), "é", 1000).let { assertEquals(200, it.status); assertEquals("POSTké", it.body) }
            HttpTransport.post("$base/bad", emptyMap(), "", 1000).let { assertEquals(400, it.status); assertEquals("no", it.body) }
            refused(SnappyError.Kind.TIMED_OUT) { HttpTransport.post("$base/slow", emptyMap(), "", 100) }
            val started = System.nanoTime()
            val job = launch { HttpTransport.post("$base/slow", emptyMap(), "", 10_000); fail() }
            kotlinx.coroutines.delay(100)
            job.cancel(); job.join()
            assertTrue(System.nanoTime() - started < 2_000_000_000)
        } finally { http.stop(0) }
        refused(SnappyError.Kind.UNREACHABLE) { HttpTransport.post("$base/echo", emptyMap(), "", 1000) }
    }
}

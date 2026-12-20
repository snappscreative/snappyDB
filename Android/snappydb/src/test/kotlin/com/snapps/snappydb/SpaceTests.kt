package com.snapps.snappydb

import com.snapps.snappydb.SupabaseApi.Companion.text
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64
import kotlin.time.Duration.Companion.seconds

// One space as spaces.sql keeps it. The SQL is tested against Postgres in CI; here every call is checked against its signature there, so the two can't drift apart
internal class MockSpace : Transport {
    data class Person(var name: String, var role: String = "member", var status: String = "pending", var details: JsonElement = JsonObject(emptyMap()))
    data class Row(val collection: String, val id: String, val owner: String, val payload: JsonElement, val version: Int, val tick: Int, val key: Long)
    private class Raise(val message0: String, val detail: String? = null) : Exception()

    val id = "00000000-0000-0000-0000-0000000000aa"
    var code: String? = "WINTER-26"
    val people = linkedMapOf<String, Person>()
    // collection to read and write rule
    val rules = mutableMapOf("Game" to ("member" to "admin"), "Rsvp" to ("member" to "owner"), "Rating" to ("owner" to "owner"))
    val rows = linkedMapOf<String, Row>()
    val calls = mutableListOf<String>()
    // An app's own trigger
    var trigger: (JsonObject) -> String? = { null }
    var offline = false
    // Runs while a call is on its way
    var during: suspend (String) -> Unit = {}
    private var tick = 0
    private var nextKey = 1L

    fun connection(user: String) = SupabaseConnection("https://mock.test", "publishable", "snappy_objects", 1000, this) {
        "h." + Base64.getUrlEncoder().withoutPadding().encodeToString("""{"sub":"$user"}""".toByteArray()) + ".s"
    }

    fun put(collection: String, id: String, payload: String, version: Int = 1, owner: String = "x") = write(collection, JsonFile.text(JsonFile.element(id)), owner, JsonFile.parse(payload), version, newTick = true)
    private fun write(collection: String, id: String, owner: String, payload: JsonElement, version: Int, newTick: Boolean) {
        if (newTick) tick += 1
        rows["$collection|$id"] = Row(collection, id, owner, payload, version, tick, rows["$collection|$id"]?.key ?: nextKey++)
    }

    override suspend fun post(url: String, headers: Map<String, String>, body: String, timeoutMillis: Int): Transport.Response {
        if (offline) throw SnappyError.of(SnappyError.Kind.UNREACHABLE)
        val function = url.removePrefix("https://mock.test/rest/v1/rpc/")
        val user = SupabaseApi.subject(headers.getValue("Authorization").removePrefix("Bearer "))!!
        val p = JsonFile.parse(body) as JsonObject
        assertEquals("$function takes ${signatures[function]}", emptySet<String>(), p.keys - signatures.getValue(function).keys)
        assertEquals("$function needs more", emptySet<String>(), signatures.getValue(function).filterValues { !it }.keys - p.keys)
        calls += function
        during(function)
        return try { Transport.Response(200, JsonFile.text(answer(function, p, user))) } catch (raise: Raise) {
            Transport.Response(400, JsonFile.text(SupabaseApi.json(mapOf("code" to "P0001", "message" to raise.message0, "details" to raise.detail))))
        }
    }

    private fun role(user: String): String {
        val person = people[user] ?: throw Raise("snappy_not_member")
        if (person.status != "approved") throw Raise("snappy_pending")
        return person.role
    }
    private fun access(user: String, collection: String): String {
        val role = role(user)
        val (read, _) = rules[collection] ?: throw Raise("snappy_no_rule", collection)
        return if (role == "admin" || read == "member") "all" else "own"
    }
    private fun visible(user: String, collection: String) = access(user, collection).let { access -> rows.values.filter { it.collection == collection && (access == "all" || it.owner == user) } }
    private fun admin(user: String) { if (role(user) != "admin") throw Raise("snappy_not_allowed") }

    private fun answer(function: String, p: JsonObject, user: String): JsonElement {
        val collection = p.text("p_collection").orEmpty()
        val other = p.text("p_user").orEmpty()
        fun json(value: Any?) = SupabaseApi.json(value)
        fun place(person: Person) = mapOf("space_id" to id, "space_name" to "League", "role" to person.role, "status" to person.status, "name" to person.name, "details" to person.details)
        return when (function) {
            "snappy_space_join" -> {
                if (p.text("p_code")!!.trim().lowercase() != code?.lowercase()) throw Raise("snappy_wrong_code")
                if (p.text("p_name")!!.isBlank()) throw Raise("snappy_name_required")
                val person = people.getOrPut(user) { Person("") }
                person.name = p.text("p_name")!!.trim()
                p["p_details"]?.takeIf { it !is JsonNull }?.let { person.details = it }
                json(listOf(place(person)))
            }
            "snappy_space_mine" -> json(listOfNotNull(people[user]?.let(::place)))
            "snappy_space_people" -> { admin(user); json(people.map { (id, person) -> place(person) + ("user_id" to id) }) }
            "snappy_space_code" -> { admin(user); json(code) }
            "snappy_space_set_code" -> { admin(user); code = p.text("p_code"); JsonNull }
            "snappy_space_update_me" -> { people.getValue(user).name = p.text("p_name")!!; JsonNull }
            "snappy_space_set_member" -> { admin(user); people.getValue(other).run { p.text("p_status")?.let { status = it }; p.text("p_role")?.let { role = it } }; JsonNull }
            "snappy_space_remove_member" -> { if (other != user) admin(user); if (people.values.count { it.role == "admin" } == 1 && people[other]?.role == "admin") throw Raise("snappy_last_admin"); people.remove(other); JsonNull }
            "snappy_space_save" -> save(p, collection, user)
            "snappy_space_pull" -> {
                val access = access(user, collection)
                val after = p.text("p_after_xid")?.toInt()
                if (after != null && p.text("p_access") != access) throw Raise("snappy_access_changed", access)
                val key = p.text("p_after_key")!!.toLong()
                json(visible(user, collection).filter { after == null || it.tick > after || it.tick == after && it.key > key }.sortedWith(compareBy({ it.tick }, { it.key })).take(p.text("p_limit")!!.toInt())
                    .map { row(it) + mapOf("xid" to it.tick.toString(), "row_key" to it.key, "access" to access) })
            }
            "snappy_space_query" -> json(visible(user, collection).filter { it.payload !is JsonNull }.sortedWith(compareBy(CompiledQuery.idOrder) { it.id }).map(::row))
            "snappy_space_count" -> json(visible(user, collection).count { it.payload !is JsonNull })
            else -> error(function)
        }
    }

    private fun row(it: Row) = mapOf("id" to it.id, "payload" to it.payload, "version" to it.version, "deleted" to (it.payload is JsonNull))

    private fun save(p: JsonObject, collection: String, user: String): JsonElement {
        val role = role(user)
        val (_, write) = rules[collection] ?: throw Raise("snappy_no_rule", collection)
        val before = rows.toMap()
        tick += 1
        val refused = (p["p_changes"] as JsonArray).map { it as JsonObject }.mapNotNull { change ->
            val id = change.text("id")!!
            val payload = change.getValue("payload")
            val key = Regex("\"(.+):([^:]+)\"").matchEntire(id)?.groupValues
            val old = rows["$collection|$id"]
            val message = (payload as? JsonObject)?.let(trigger)
            val reason = when {
                write == "admin" && role != "admin" -> "not_allowed"
                write == "owner" && (key == null || payload is JsonObject && (payload.text("parentID") != key[1] || payload.text("memberID") != key[2])) -> "bad_id"
                write == "owner" && key!![2] != user && role != "admin" -> "not_allowed"
                old != null && old.version > p.text("p_version")!!.toInt() -> "newer_version"
                message != null -> "refused"
                else -> null.also { write(collection, id, key?.get(2) ?: user, payload, p.text("p_version")!!.toInt(), newTick = false) }
            } ?: return@mapNotNull null
            if (p.text("p_atomic") == "true") { rows.clear(); rows.putAll(before); throw Raise("snappy_$reason", if (reason == "newer_version") old!!.version.toString() else message ?: id) }
            val seen = old?.takeIf { access(user, collection) == "all" || it.owner == user }
            mapOf("id" to id, "reason" to reason, "message" to message, "found" to (seen != null), "version" to seen?.version, "payload" to seen?.payload, "deleted" to (seen?.payload is JsonNull))
        }
        return SupabaseApi.json(refused)
    }

    companion object {
        // Function to its parameters, true for those with a default
        val signatures: Map<String, Map<String, Boolean>> by lazy {
            val sql = File(System.getProperty("snappydb.sql") ?: "../../Supabase/spaces.sql").readText()
            Regex("create or replace function public\\.(\\w+)\\((.*?)\\)\\s*returns", RegexOption.DOT_MATCHES_ALL).findAll(sql).associate { match ->
                match.groupValues[1] to match.groupValues[2].split(Regex(",\\s*(?=p_)")).filter { it.isNotBlank() }.associate { it.trim().substringBefore(' ') to (" default " in it) }
            }
        }
    }
}

class SpaceTests {
    @Serializable data class Game(override val id: String, val score: Int) : Storable { companion object : Model<Game>("Game", { Game.serializer() }) }
    @Serializable data class Rsvp(override val parentID: String, override val memberID: String, val response: String) : MemberKeyed { companion object : Model<Rsvp>("Rsvp", { Rsvp.serializer() }) }
    @Serializable data class Rating(override val parentID: String, override val memberID: String, val stars: Int) : MemberKeyed { companion object : Model<Rating>("Rating", { Rating.serializer() }) }

    private val server = MockSpace().apply { people["org"] = MockSpace.Person("Org", "admin", "approved"); people["ann"] = MockSpace.Person("Ann", status = "approved"); people["bo"] = MockSpace.Person("Bo", status = "approved") }
    private fun space(user: String) = Space(server.connection(user), server.id)
    private fun <T : Storable> open(model: Model<T>, user: String, temp: Temp = Temp(), wipes: WipeCounter = WipeCounter()) = space(user).let {
        Service(model, Service.Kind.Shared(it.connection.url, it.id), temp.location, SpaceClient(it.connection, it.id, model.storageName), environment(wipes = wipes))
    }

    @Test fun joiningWaitsForAnAdmin() = test {
        val connection = server.connection("cy")
        refused(SnappyError.Kind.WRONG_CODE) { Space.join(connection, "SUMMER", "Cy") }
        refused(SnappyError.Kind.NAME_REQUIRED) { Space.join(connection, "WINTER-26", " ") }
        assertEquals(emptyList<Space.Membership>(), Space.mine(connection))
        val mine = Space.join(connection, " winter-26 ", "Cy", mapOf("mobile" to "555-0101"))
        assertEquals(Space.Membership(server.id, "League", Space.Member("cy", "Cy", Space.Role.MEMBER, Space.Status.PENDING, mapOf("mobile" to "555-0101"))), mine)
        val league = Space(connection, mine.spaceID)
        val games = open(Game, "cy")
        refused(SnappyError.Kind.PENDING_APPROVAL) { games.sync() }
        refused(SnappyError.Kind.NOT_ALLOWED) { space("ann").approve("cy") }
        space("org").approve("cy")
        assertTrue(league.membership()!!.me.isApproved)
        games.sync()
        assertEquals("555-0101", space("org").members().first { it.id == "cy" }.details["mobile"])
        assertEquals("555-0101", Space.join(connection, "WINTER-26", "Cyril").me.details["mobile"])
    }

    @Test fun adminsManageTheSpace() = test {
        val org = space("org")
        assertEquals("WINTER-26", org.code())
        org.setCode(null)
        assertNull(org.code())
        refused(SnappyError.Kind.LAST_ADMIN) { org.leave() }
        org.setRole(Space.Role.ADMIN, "ann")
        assertTrue(space("ann").membership()!!.me.isAdmin)
        org.setPending("ann"); org.remove("bo"); org.updateMe("Organiser")
        assertEquals(listOf("Organiser/APPROVED", "Ann/PENDING"), org.members().map { "${it.name}/${it.status}" })
        assertNull(space("bo").membership())
        space("ann").leave()
        assertEquals(setOf("org"), server.people.keys)
    }

    @Test fun membershipIsKeptForTheNextLaunch() = test {
        val temp = Temp()
        val mine = space("ann").membership()!!
        SingleValueService("Membership", Space.Membership.serializer(), null, SingleValueService.Kind.File(temp.location, false, false), environment()).save(mine)
        assertTrue(temp.file("values/Membership.json").readText().contains("\"role\":\"member\",\"status\":\"approved\""))
        relaunch()
        assertEquals(mine, SingleValueService("Membership", Space.Membership.serializer(), null, SingleValueService.Kind.File(temp.location, false, false), environment()).load())
    }

    @Test fun membersReadWhatTheAdminWrites() = test {
        val org = open(Game, "org")
        org.save(Game("g1", 1)); org.save(Game("g2", 2), WritePolicy.REMOTE)
        val ann = open(Game, "ann")
        ann.sync()
        assertEquals(listOf(1, 2), ann.fetchAll().map { it.score })
        assertEquals(2, ann.fetch(from = ReadPolicy.REMOTE_ONLY).value.size)
        assertEquals(2, ann.count(from = ReadPolicy.REMOTE_ONLY).value)
        org.delete(Game("g1", 1), WritePolicy.REMOTE)
        ann.sync()
        assertEquals(listOf("g2"), ann.fetchAll().map { it.id })
    }

    @Test fun aRefusedChangeIsUndoneAndTheRestIsSaved() = test {
        server.put("Game", "g1", """{"id":"g1","score":1}""")
        val ann = open(Game, "ann")
        ann.sync()
        val changes = ann.changes().produceIn(this)
        changes.receive()
        ann.save(listOf(Game("g1", 99), Game("g9", 9)))
        assertEquals(listOf(99, 9), ann.fetchAll().map { it.score })
        refused(SnappyError.Kind.NOT_ALLOWED) { ann.sync() }
        assertEquals(listOf(1), ann.fetchAll().map { it.score })
        assertEquals(0, ann.pendingCount())
        ann.sync() // told once, and nothing is stuck
        eventually { changes.receive().map { it.score } == listOf(1) }
        changes.cancel()

        server.trigger = { if (it.text("parentID") == "past") "rsvp_closed" else null }
        val rsvps = open(Rsvp, "ann")
        rsvps.save(listOf(Rsvp("past", "ann", "yes"), Rsvp("n2", "ann", "yes")))
        assertEquals("rsvp_closed", refused(SnappyError.Kind.REFUSED) { rsvps.sync() }.reason)
        assertEquals(listOf("n2"), rsvps.fetchAll().map { it.parentID })
        assertEquals("rsvp_closed", refused(SnappyError.Kind.REFUSED) { rsvps.save(Rsvp("past", "ann", "yes"), WritePolicy.REMOTE) }.reason)
    }

    @Test fun aRefusalDuringAReadIsToldAtTheNextSync() = test {
        val ann = open(Game, "ann")
        ann.save(Game("g9", 9))
        assertEquals(emptyList<Game>(), ann.fetch(from = ReadPolicy.REMOTE_ONLY).value)
        assertEquals(emptyList<Game>(), ann.fetchAll())
        refused(SnappyError.Kind.NOT_ALLOWED) { ann.sync() }
        ann.sync()
    }

    @Test fun anEditMadeWhileAnotherIsRefusedStaysQueued() = test {
        server.put("Rsvp", "n1:ann", """{"parentID":"n1","memberID":"ann","response":"maybe"}""", owner = "ann")
        val ann = open(Rsvp, "ann")
        lateinit var edit: suspend () -> Unit
        server.trigger = { json -> if (json.text("response") == "yes") { kotlinx.coroutines.runBlocking { edit() }; "no" } else null }
        edit = { ann.save(Rsvp("n1", "ann", "no")) }
        ann.save(Rsvp("n1", "ann", "yes"))
        refused(SnappyError.Kind.REFUSED) { ann.sync() }
        assertEquals("no", ann.fetchAll().single().response)
        ann.sync()
        assertEquals(0, ann.pendingCount())
        assertTrue(JsonFile.text(server.rows.values.single().payload).contains("\"no\""))
    }

    @Test fun everyMemberHasOneAnswer() = test {
        val ann = open(Rsvp, "ann")
        val bo = open(Rsvp, "bo")
        ann.save(Rsvp("n1", "ann", "yes")); bo.save(Rsvp("n1", "bo", "no"))
        ann.sync(); bo.sync(); ann.sync()
        assertEquals(listOf("yes", "no"), ann.fetchAll().map { it.response })
        ann.save(Rsvp("n1", "ann", "maybe"), WritePolicy.REMOTE)
        assertEquals(2, server.rows.size)
        assertEquals("maybe", ann.fetch(MemberKeyed.id("n1", "ann"))?.response)
        refused(SnappyError.Kind.NOT_ALLOWED) { ann.save(Rsvp("n1", "bo", "yes"), WritePolicy.REMOTE) }
        assertEquals("no", ann.fetch("n1:bo")?.response)
    }

    @Test fun aNewRolePullsFromTheStartAndAnOldOneForgets() = test {
        for (who in listOf("ann", "bo")) open(Rating, who).save(Rating("n1", who, 3), WritePolicy.REMOTE)
        val bo = open(Rating, "bo")
        bo.sync()
        assertEquals(listOf("bo"), bo.fetchAll().map { it.memberID })
        server.calls.clear()
        bo.sync()
        assertEquals(listOf("snappy_space_pull"), server.calls)
        server.people.getValue("bo").role = "admin"
        bo.sync()
        assertEquals(listOf("ann", "bo"), bo.fetchAll().map { it.memberID })
        server.people.getValue("bo").role = "member"
        bo.save(Rating("n2", "bo", 5))
        bo.sync()
        assertEquals(listOf("n1:bo", "n2:bo"), bo.fetchAll().map { it.id })
        val pulls = server.calls.count { it == "snappy_space_pull" }
        bo.sync()
        assertEquals("the position is good again", 1, server.calls.count { it == "snappy_space_pull" } - pulls)
    }

    @Test fun anObjectSavedDuringAPullFromTheStartStays() = test {
        val bo = open(Rating, "bo")
        bo.save(Rating("n1", "bo", 3), WritePolicy.REMOTE)
        bo.sync()
        server.people.getValue("bo").role = "admin"
        server.during = { if (it == "snappy_space_pull") { server.during = {}; bo.save(Rating("n2", "bo", 4)) } }
        bo.sync()
        assertEquals(listOf("n1:bo", "n2:bo"), bo.fetchAll().map { it.id })
        bo.sync()
        assertEquals(2, server.rows.size)
    }

    @Test fun aPullFromTheStartGoesThroughEveryPage() = test {
        val bo = open(Rating, "bo")
        open(Rating, "bo").save(Rating("n0", "bo", 1), WritePolicy.REMOTE)
        bo.sync()
        repeat(1203) { server.put("Rating", "p$it:ann", """{"parentID":"p$it","memberID":"ann","stars":1}""", owner = "ann") }
        server.people.getValue("bo").role = "admin"
        bo.sync()
        assertEquals(1204, bo.count())
    }

    @Test fun aRemovedMembersPhoneKeepsNothing() = test {
        server.put("Game", "g1", """{"id":"g1","score":1}""")
        val temp = Temp()
        val ann = open(Game, "ann", temp)
        ann.sync()
        val changes = ann.changes().produceIn(this)
        assertEquals(1, changes.receive().size)
        ann.save(Game("g2", 2))
        server.offline = true
        refused(SnappyError.Kind.UNREACHABLE) { ann.sync() }
        assertEquals(2, ann.fetchAll().size)
        server.offline = false
        server.people.remove("ann")
        refused(SnappyError.Kind.NOT_MEMBER) { ann.fetch(from = ReadPolicy.REMOTE_FIRST) }
        assertEquals(emptyList<Game>(), ann.fetchAll())
        assertEquals(0, ann.pendingCount())
        eventually { changes.receive().isEmpty() }
        changes.cancel()
        // Back in: everything comes again
        server.people["ann"] = MockSpace.Person("Ann", status = "approved")
        ann.sync()
        assertEquals(1, ann.fetchAll().size)
    }

    @Test fun personalDataNeverMovesIntoASpace() = test {
        val temp = Temp()
        files(Game, temp).save(Game("mine", 1))
        val shared = open(Game, "org", temp)
        shared.sync()
        assertEquals(emptyList<Game>(), shared.fetchAll())
        assertTrue(server.rows.isEmpty())
        assertEquals(1, files(Game, temp).fetchAll().size)
        assertTrue(temp.file("Game.${server.id}.remote.sqlite").exists())
    }

    @Test fun versionsWorkAsInPersonalSync() = test {
        server.put("Task", "x", "{}")
        server.rows.clear()
        server.rules["Task"] = "member" to "member"
        server.rows["Task|1"] = MockSpace.Row("Task", "1", "x", JsonFile.parse("""{"id":1,"name":"new","done":false}"""), 2, 1, 1)
        val old = open(Task, "ann")
        old.save(listOf(Task(1, "mine"), Task(2, "fine")))
        refused(SnappyError.Kind.NEWER_VERSION, 2) { old.sync() }
        assertEquals(1, old.pendingCount())
        assertEquals(2, server.rows.size)
        assertEquals("mine", old.fetch(1)?.title)
    }

    @Test fun aMissingRuleSaysSo() = test {
        val error = refused(SnappyError.Kind.NOT_ALLOWED) { open(Note, "ann").sync() }
        assertTrue(error.message, "no rule for the collection Note" in error.message)
    }

    @Test fun keepSyncedGoesOnAfterErrors() = test {
        val ann = open(Game, "ann")
        val errors = mutableListOf<SnappyError.Kind>()
        server.offline = true
        val job = launch { ann.keepSynced(1.seconds) { errors += (it as SnappyError).kind } }
        eventually { errors.isNotEmpty() }
        server.offline = false
        server.put("Game", "g1", """{"id":"g1","score":1}""")
        eventually { ann.fetchAll().isNotEmpty() }
        job.cancel()
        assertEquals(SnappyError.Kind.UNREACHABLE, errors.first())
        assertFalse(errors.any { it != SnappyError.Kind.UNREACHABLE })
    }
}

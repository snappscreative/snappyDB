package com.snapps.snappydb

import com.snapps.snappydb.SupabaseApi.Companion.text
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Data that the members of a league, a club or a team share, from `Supabase/spaces.sql` in the SnappyDB repo.
 *
 * ```
 * val mine = Space.join(connection, code, name, mapOf("mobile" to mobile))   // PENDING until an admin approves
 * val league = Space(connection, mine.spaceID)
 * val games = Service(Game, league)                                          // the same calls as any Service
 * ```
 * The rules for each collection are set up in the database, once. Every call asks Supabase; keep a [Membership] in a [SingleValueService] for the next launch.
 */
class Space(val connection: SupabaseConnection, id: String) {
    val id = id.lowercase()

    @Serializable enum class Role {
        /** Approves and removes members, and writes every collection. */
        @SerialName("admin") ADMIN,
        @SerialName("member") MEMBER,
    }

    @Serializable enum class Status {
        /** Waits for an admin, and can read nothing yet. */
        @SerialName("pending") PENDING,
        @SerialName("approved") APPROVED,
    }

    /** Someone in the space. [details] is what only they and the admins can see, such as a mobile number. */
    @Serializable data class Member(val id: String, val name: String, val role: Role, val status: Status, val details: Map<String, String> = emptyMap()) {
        val isApproved get() = status == Status.APPROVED
        val isAdmin get() = isApproved && role == Role.ADMIN
    }

    /** The signed-in user's place in a space. `me.id` is the `memberID` for a [MemberKeyed] object. */
    @Serializable data class Membership(val spaceID: String, val spaceName: String, val me: Member)

    private val api = SupabaseApi(connection)

    /** The user's place in the space now, null when they aren't in it. Ask again while they wait for an admin. */
    suspend fun membership(): Membership? = mine(connection).firstOrNull { it.spaceID == id }

    /** The user's own name, and their details; null keeps them. */
    suspend fun updateMe(name: String, details: Map<String, String>? = null) { api.rpc("snappy_space_update_me", "p_space" to id, "p_name" to name, "p_details" to details) }

    /** Takes the user out of the space. What they wrote stays. */
    suspend fun leave() = remove(api.signedIn()?.id ?: throw SnappyError.of(SnappyError.Kind.NOT_SIGNED_IN))

    // For admins

    /** Everyone in the space, in the order they joined. */
    suspend fun members(): List<Member> = api.rows("snappy_space_people", "p_space" to id).map { member(it, it.text("user_id").orEmpty()) }

    suspend fun approve(memberID: String) = set(memberID, status = "approved")

    /** Back to waiting: their phone drops the space's data at its next call. */
    suspend fun setPending(memberID: String) = set(memberID, status = "pending")

    suspend fun setRole(role: Role, memberID: String) = set(memberID, role = role.name.lowercase())

    /** Also for a registration nobody wants. What they wrote stays. */
    suspend fun remove(memberID: String) { api.rpc("snappy_space_remove_member", "p_space" to id, "p_user" to memberID) }

    /** What people type to join; null when nobody can. */
    suspend fun code(): String? = (JsonFile.parse(api.rpc("snappy_space_code", "p_space" to id)) as? JsonPrimitive)?.takeIf { it.isString }?.content

    /** A new join code of at least 6 characters, or null so nobody can join. Members stay. */
    suspend fun setCode(code: String?) { api.rpc("snappy_space_set_code", "p_space" to id, "p_code" to code) }

    private suspend fun set(memberID: String, status: String? = null, role: String? = null) {
        api.rpc("snappy_space_set_member", "p_space" to id, "p_user" to memberID, "p_status" to status, "p_role" to role)
    }

    companion object {
        /**
         * Asks to join the space with this code, and waits for an admin. Capitals and spaces around the code don't matter.
         * Someone already in the space keeps their role and approval; their name changes, and their [details] when given.
         */
        suspend fun join(connection: SupabaseConnection, code: String, name: String, details: Map<String, String>? = null): Membership {
            val joined = SupabaseApi(connection).rows("snappy_space_join", "p_code" to code, "p_name" to name, "p_details" to details).first().text("space_id")
            return mine(connection).first { it.spaceID == joined }
        }

        /** Every space the user is in, waiting ones included, such as at launch. */
        suspend fun mine(connection: SupabaseConnection): List<Membership> {
            val api = SupabaseApi(connection)
            val me = api.signedIn()?.id ?: throw SnappyError.of(SnappyError.Kind.NOT_SIGNED_IN)
            return api.rows("snappy_space_mine").map { Membership(it.text("space_id").orEmpty(), it.text("space_name").orEmpty(), member(it, me)) }
        }

        // A role or status from a later version gives the least
        private fun member(row: JsonObject, id: String) = Member(
            id.lowercase(), row.text("name").orEmpty(),
            if (row.text("role") == "admin") Role.ADMIN else Role.MEMBER,
            if (row.text("status") == "approved") Status.APPROVED else Status.PENDING,
            (row["details"] as? JsonObject).orEmpty().mapNotNull { (key, value) -> (value as? JsonPrimitive)?.let { key to it.content } }.toMap(),
        )
    }
}

/**
 * One object per member and parent, such as an RSVP for a night or a rating of it, for a collection whose write rule is `owner`. The database refuses any other id, so nobody answers twice or for someone else.
 *
 * ```
 * @Serializable
 * data class Rsvp(override val parentID: String, override val memberID: String, val response: String) : MemberKeyed {
 *     companion object : Model<Rsvp>("Rsvp", { Rsvp.serializer() })
 * }
 * ```
 */
interface MemberKeyed : Storable {
    /** What it belongs to, such as the night's id. */
    val parentID: String
    /** From `membership.me.id`. */
    val memberID: String
    override val id: String get() = id(parentID, memberID)

    companion object {
        fun id(parentID: String, memberID: String) = "$parentID:$memberID"
    }
}

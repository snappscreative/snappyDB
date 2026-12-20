package com.snapps.snappydb

import com.snapps.snappydb.SupabaseApi.Companion.text
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.util.Base64
import kotlin.coroutines.resumeWithException

/**
 * Where a [Service] syncs: the project's URL, its publishable key, and the signed-in user's access token from the app's own sign-in.
 * @param table from `Supabase/schema.sql` in the SnappyDB repo, with its functions
 * @param accessToken returns null when nobody is signed in, otherwise a token that hasn't expired. It runs on every call, so keep it cheap.
 */
class SupabaseConnection internal constructor(val url: String, val apiKey: String, val table: String, val timeoutMillis: Int, internal val transport: Transport, internal val accessToken: suspend () -> String?) {
    constructor(url: String, apiKey: String, table: String = "snappy_objects", timeoutMillis: Int = 15_000, accessToken: suspend () -> String?) :
        this(url.trimEnd('/'), apiKey, table, timeoutMillis, HttpTransport, accessToken)
}

/** Where a read is answered from. */
enum class ReadPolicy {
    /** Supabase or an error, for screens that must be current, such as sign-in. */
    REMOTE_ONLY,
    /** Supabase when it answers, otherwise the cache with the reason. */
    REMOTE_FIRST,
    /** The cache alone, without asking Supabase. */
    CACHE_ONLY,
}

/** Where a write goes first. */
enum class WritePolicy {
    /** Supabase must take it, otherwise it throws and nothing changes on the phone. */
    REMOTE,
    /** The cache now, Supabase at the next sync, remote read or remote write. */
    QUEUED,
}

/**
 * An answer with where it came from.
 * @property fromRemote false when the cache answered
 * @property reason why Supabase didn't answer; null when it did, when the policy asked for the cache, or when the Service isn't synced
 */
data class Fetched<R>(val value: R, val fromRemote: Boolean, val reason: SnappyError?)

// One POST; a failure on the way is a SnappyError
internal fun interface Transport {
    class Response(val status: Int, val body: String)
    suspend fun post(url: String, headers: Map<String, String>, body: String, timeoutMillis: Int): Response
}

internal object HttpTransport : Transport {
    // Cancelling closes the connection, which ends the blocked read
    override suspend fun post(url: String, headers: Map<String, String>, body: String, timeoutMillis: Int): Transport.Response = suspendCancellableCoroutine { continuation ->
        val connection = URI(url).toURL().openConnection() as HttpURLConnection
        continuation.invokeOnCancellation { connection.disconnect() }
        Dispatchers.IO.asExecutor().execute {
            val result = runCatching {
                connection.requestMethod = "POST"
                connection.connectTimeout = timeoutMillis
                connection.readTimeout = timeoutMillis
                connection.doOutput = true
                headers.forEach(connection::setRequestProperty)
                connection.outputStream.use { it.write(body.toByteArray()) }
                val status = connection.responseCode
                val stream = if (status in 200..299) connection.inputStream else connection.errorStream
                Transport.Response(status, stream?.use { it.readBytes().toString(Charsets.UTF_8) }.orEmpty())
            }
            if (!continuation.isActive) return@execute
            result.fold({ continuation.resumeWith(Result.success(it)) }) { continuation.resumeWithException(failure(it)) }
        }
    }

    fun failure(error: Throwable) = when (error) {
        is SocketTimeoutException -> SnappyError.of(SnappyError.Kind.TIMED_OUT, error)
        is IOException -> SnappyError.of(SnappyError.Kind.UNREACHABLE, error)
        else -> error
    }
}

// Calls to one project; every failure becomes a SnappyError
internal class SupabaseApi(private val connection: SupabaseConnection) {

    suspend fun signedIn(): RemoteSource.User? {
        val token = connection.accessToken() ?: return null
        return RemoteSource.User(token, subject(token) ?: throw SnappyError.of(SnappyError.Kind.NOT_SIGNED_IN))
    }

    suspend fun rpc(function: String, vararg parameters: Pair<String, Any?>) = send("rest/v1/rpc/$function", JsonFile.text(json(parameters.toMap())))

    suspend fun rows(function: String, vararg parameters: Pair<String, Any?>): List<JsonObject> = rpc(function, *parameters).let { body ->
        try { (JsonFile.parse(body) as JsonArray).map { it as JsonObject } } catch (error: Exception) { throw SnappyError.httpStatus(200, "the response wasn't a list of rows") }
    }

    // Signed in sends the user's token, so Row Level Security sees the user; null from the app means nobody is signed in
    suspend fun send(path: String, body: String, prefer: String? = null, signedIn: Boolean = true): String {
        val headers = buildMap {
            put("Content-Type", "application/json")
            put("Accept", "application/json")
            put("apikey", connection.apiKey)
            if (prefer != null) put("Prefer", prefer)
            if (signedIn) put("Authorization", "Bearer " + (connection.accessToken() ?: throw SnappyError.of(SnappyError.Kind.NOT_SIGNED_IN)))
        }
        val response = connection.transport.post("${connection.url}/$path", headers, body, connection.timeoutMillis)
        if (response.status in 200..299) return response.body
        if (response.status == 401) throw SnappyError.of(SnappyError.Kind.NOT_SIGNED_IN)
        val error = try { JsonFile.parse(response.body) as? JsonObject } catch (_: SnappyError) { null }
        val message = error?.text("message")
        throw refusal(message?.removePrefix("snappy_").takeIf { it != message }, error?.text("details")) ?: SnappyError.httpStatus(response.status, message)
    }

    companion object {
        fun JsonObject.text(key: String) = (get(key) as? JsonPrimitive)?.takeIf { it !is JsonNull }?.content

        // What the schema's functions and triggers raise
        fun refusal(reason: String?, detail: String?): Exception? = when (reason) {
            "newer_version" -> SnappyError.newerVersion(detail?.toIntOrNull() ?: 0)
            "access_changed" -> RemoteSource.AccessChanged()
            "not_member" -> SnappyError.of(SnappyError.Kind.NOT_MEMBER)
            "pending" -> SnappyError.of(SnappyError.Kind.PENDING_APPROVAL)
            "not_allowed" -> SnappyError.notAllowed()
            "no_rule" -> SnappyError.notAllowed("it has no rule for the collection $detail")
            "bad_id" -> SnappyError.notAllowed("the object's id isn't its parentID and the member's id")
            "refused" -> SnappyError.refused(detail)
            "wrong_code" -> SnappyError.of(SnappyError.Kind.WRONG_CODE)
            "name_required" -> SnappyError.of(SnappyError.Kind.NAME_REQUIRED)
            "last_admin" -> SnappyError.of(SnappyError.Kind.LAST_ADMIN)
            "code_taken" -> SnappyError.of(SnappyError.Kind.CODE_TAKEN)
            "bad_code" -> SnappyError.of(SnappyError.Kind.CODE_TOO_SHORT)
            else -> null
        }

        fun json(value: Any?): JsonElement = when (value) {
            is Map<*, *> -> JsonObject(value.entries.associate { (key, item) -> key as String to json(item) })
            is List<*> -> JsonArray(value.map(::json))
            else -> JsonFile.element(value)
        }

        // The sub claim from the JWT's middle part, base64url without padding
        fun subject(token: String): String? = try {
            val parts = token.split('.')
            if (parts.size != 3) null
            else ((JsonFile.parse(String(Base64.getUrlDecoder().decode(parts[1]))) as? JsonObject)?.get("sub") as? JsonPrimitive)?.takeIf { it.isString }?.content
        } catch (_: Exception) { null }

        // A deleted row has no payload
        fun remoteRow(row: JsonObject, position: String? = null): RemoteRow {
            val id = (row["id"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            val version = row.text("version")?.toIntOrNull()
            if (id == null || version == null) throw SnappyError.httpStatus(200, "a row had no id or version")
            return RemoteRow(id, (row["payload"] as? JsonObject).takeIf { row.text("deleted") != "true" }, version, position)
        }

        // The position after the last row is its transaction id and row number, "xid key"
        fun page(rows: List<JsonObject>, after: String?): RemoteSource.Page {
            val read = rows.map { row ->
                remoteRow(row, listOf("xid", "row_key").joinToString(" ") { row.text(it) ?: throw SnappyError.httpStatus(200, "the pull returned a row without a position") })
            }
            return RemoteSource.Page(read, read.lastOrNull()?.position ?: after, rows.lastOrNull()?.text("access"))
        }

        fun position(after: String?): Array<Pair<String, Any?>> {
            val (xid, key) = after?.split(' ')?.takeIf { it.size == 2 && it[0].toULongOrNull() != null && it[1].toLongOrNull() != null } ?: listOf(null, "0")
            return arrayOf("p_after_xid" to xid, "p_after_key" to key!!.toLong())
        }
    }
}

// A user's own rows, in the table from schema.sql
internal class SupabaseClient(private val connection: SupabaseConnection, private val collection: String) : RemoteSource {
    private val api = SupabaseApi(connection)
    private val name = JsonFile.text(JsonPrimitive(collection))

    override suspend fun signedIn() = api.signedIn()

    // Upserts objects and deletes as one request; deletes stay on the server as markers so other devices learn of them.
    // Each payload is spliced in as it was stored, without parsing it again
    override suspend fun push(changes: List<RemoteSource.Change>, version: Int, allOrNothing: Boolean): List<RemoteSource.Refusal> {
        val body = changes.joinToString(",", "[", "]") {
            """{"collection":$name,"id":${JsonFile.text(JsonPrimitive(it.id))},"version":$version,"deleted":${it.payload == null},"payload":${it.payload ?: "null"}}"""
        }
        api.send("rest/v1/${connection.table}?on_conflict=user_id,collection,id", body, prefer = "resolution=merge-duplicates,missing=default,return=minimal")
        return emptyList()
    }

    // Only from transactions that can no longer commit behind the position
    override suspend fun pull(after: String?, access: String?, limit: Int) =
        SupabaseApi.page(api.rows("snappy_pull", "p_collection" to collection, "p_limit" to limit, *SupabaseApi.position(after)), after)

    // The query run by the snappy_query function, with the same rules as the phone
    override suspend fun query(query: CompiledQuery) =
        api.rows("snappy_query", "p_collection" to collection, "p_conditions" to query.remoteConditions, "p_sorts" to query.remoteSorts, "p_limit" to query.maxCount, "p_offset" to query.skipped).map { SupabaseApi.remoteRow(it) }

    override suspend fun count(query: CompiledQuery): Int =
        api.rpc("snappy_count", "p_collection" to collection, "p_conditions" to query.remoteConditions).trim().toIntOrNull() ?: throw SnappyError.httpStatus(200, "the count wasn't a number")
}

// A space's rows, through the functions from spaces.sql
internal class SpaceClient(connection: SupabaseConnection, private val space: String, private val collection: String) : RemoteSource {
    private val api = SupabaseApi(connection)
    private val scope = arrayOf<Pair<String, Any?>>("p_space" to space, "p_collection" to collection)

    override suspend fun signedIn() = api.signedIn()

    override suspend fun push(changes: List<RemoteSource.Change>, version: Int, allOrNothing: Boolean): List<RemoteSource.Refusal> {
        val batch = JsonArray(changes.map { JsonObject(mapOf("id" to JsonPrimitive(it.id), "payload" to (it.payload?.let(JsonFile::parse) ?: JsonNull))) })
        return api.rows("snappy_space_save", *scope, "p_version" to version, "p_changes" to batch, "p_atomic" to allOrNothing).map { row ->
            val found = row.text("found") == "true"
            val reason = row.text("reason")
            val detail = if (reason == "newer_version") row.text("version") else row.text("message")
            RemoteSource.Refusal(row.text("id").orEmpty(), SupabaseApi.refusal(reason, detail) as? SnappyError ?: SnappyError.notAllowed(reason), if (found) SupabaseApi.remoteRow(row) else null)
        }
    }

    override suspend fun pull(after: String?, access: String?, limit: Int) =
        SupabaseApi.page(api.rows("snappy_space_pull", *scope, "p_access" to access, "p_limit" to limit, *SupabaseApi.position(after)), after)

    override suspend fun query(query: CompiledQuery) =
        api.rows("snappy_space_query", *scope, "p_conditions" to query.remoteConditions, "p_sorts" to query.remoteSorts, "p_limit" to query.maxCount, "p_offset" to query.skipped).map { SupabaseApi.remoteRow(it) }

    override suspend fun count(query: CompiledQuery): Int =
        api.rpc("snappy_space_count", *scope, "p_conditions" to query.remoteConditions).trim().toIntOrNull() ?: throw SnappyError.httpStatus(200, "the count wasn't a number")
}

/**
 * Inserts each event into the `snappy_events` table from the repo's schema, as a dashboard; sent in the background with the publishable key only, so rows carry no user.
 * Events while offline are dropped. Pass it on: `SnappyEvent.report(SupabaseReporter(connection)::send)`.
 */
class SupabaseReporter(connection: SupabaseConnection, private val table: String = "snappy_events") {
    private val api = SupabaseApi(connection)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    fun send(event: SnappyEvent) {
        val platform = SnappyPlatform.current
        val body = JsonFile.text(SupabaseApi.json(mapOf(
            "app" to platform.appId, "app_version" to platform.appVersion, "os" to platform.os,
            "name" to event.name, "collection" to event.collection, "details" to event.details,
        )))
        scope.launch { try { api.send("rest/v1/$table", body, prefer = "return=minimal", signedIn = false) } catch (_: Exception) {} }
    }
}

package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.channelFlow
import java.io.File
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/** The calls [LiveCollection] and most screens need, so you can pass a fake in tests and previews. */
interface ServiceProtocol<T : Storable> {
    suspend fun fetchAll(): List<T>
    suspend fun fetch(id: Any): T?
    suspend fun fetch(query: Query): List<T>
    suspend fun count(query: Query = Query()): Int
    suspend fun save(objects: List<T>)
    suspend fun delete(objects: List<T>)
    suspend fun reset()
    fun changes(query: Query? = null): Flow<List<T>>
}

/**
 * Typed storage for one model: `Service(Note)` is `Note.json`, read into memory on first use; `Service(Note, database = true)` is `Note.sqlite`, for collections too big to keep in memory.
 * Data from the other kind moves in once, so switching is a one-line change. Calls can come from any thread. Every Service for one file shares its state.
 */
class Service<T : Storable> internal constructor(private val model: Model<T>, kind: Kind, location: Location, remote: RemoteSource? = null, environment: Environment = Environment()) : ServiceProtocol<T> {

    internal sealed interface Kind {
        data class File(val encrypted: Boolean, val backups: Boolean) : Kind
        data object Database : Kind
        data class Remote(val id: String) : Kind
        data class Shared(val url: String, val space: String) : Kind
    }

    constructor(model: Model<T>, location: Location = Location.local, database: Boolean = false) :
        this(model, if (database) Kind.Database else Kind.File(encrypted = false, backups = false), location)

    /**
     * A JSON file encrypted with AES-256-GCM, its key created on first use and kept behind the Android Keystore. Turning encryption on or off converts the file on the next read;
     * once a file is plain again with no encrypted copy left, the key is deleted.
     * With backups, the file as it was before the last write is kept as `<storageName>.json.backup`; [restoreBackup] puts it back.
     */
    constructor(model: Model<T>, encryptionEnabled: Boolean, backupEnabled: Boolean = false, location: Location = Location.local) :
        this(model, Kind.File(encryptionEnabled, backupEnabled), location)

    /**
     * Synced with Supabase, with a SQLite cache on the phone (`<storageName>.remote.sqlite`) that answers when Supabase can't.
     * The calls without a policy use the cache, and their saves and deletes are queued for the next sync. Local data of the same type moves in once and is queued for upload.
     * The cache belongs to the first user who syncs it. Every call throws DIFFERENT_USER while another user's token is in use, so run [SnappyOperation.wipe] at sign-out.
     */
    constructor(model: Model<T>, supabase: SupabaseConnection, cache: Location = Location.local) :
        this(model, Kind.Remote("${supabase.url}#${supabase.table}"), cache, SupabaseClient(supabase, model.storageName))

    /**
     * Shared with everyone in a [Space], as the space's rules allow, with the same calls and a cache of its own on the phone.
     * A queued change the rules refuse is undone on the phone, and the next [sync] throws NOT_ALLOWED or REFUSED once.
     * When the user is removed from the space, calls throw NOT_MEMBER and the cache is emptied. Local data of the same type is never moved in.
     */
    constructor(model: Model<T>, space: Space, cache: Location = Location.local) :
        this(model, Kind.Shared(space.connection.url, space.id), cache, SpaceClient(space.connection, space.id, model.storageName))

    // A name or an option that can't work is thrown by every call, not by the constructor, so a Service can be a property
    private val storage: Result<Collection<T>> = runCatching {
        if (!FileName.isPlain(model.storageName)) throw SnappyError.of(SnappyError.Kind.INVALID_NAME)
        val file = model.storageName + if (kind is Kind.Shared) ".${kind.space}" else ""
        Registry.shared("${location.id}/$file", "${model.javaClass.name} $kind") {
            val folder = Folder(location, wipes = environment.wipes)
            fun file(encrypted: Boolean, backups: Boolean) =
                FileCollection(model, FileStore(folder::file, Crypt(encrypted, Lazily { environment.keyStore(model.storageName) }, environment.wipes), backups), environment.wipes)
            val database = DatabaseCollection(model, folder, environment.sqlite, environment.wipes)
            val cache = DatabaseCollection(model, folder, environment.sqlite, environment.wipes, synced = true)
            when (kind) {
                is Kind.File -> Collection(model, file(kind.encrypted, kind.backups), movable = listOf(database, cache), wipes = environment.wipes)
                Kind.Database -> Collection(model, database, movable = listOf(file(encrypted = false, backups = false), cache), wipes = environment.wipes)
                is Kind.Remote -> Collection(model, cache, cache, remote, listOf(file(encrypted = false, backups = false), database), environment.wipes)
                // Nothing moves in: what the user kept on the phone isn't for the whole space
                is Kind.Shared -> DatabaseCollection(model, folder, environment.sqlite, environment.wipes, synced = true, space = kind.space).let { Collection(model, it, it, remote, emptyList(), environment.wipes) }
            }
        }
    }

    // Reads

    /** Reads the stored data again; the first launch returns an empty list. */
    suspend fun load(): List<T> = collection().load()

    /** Everything, in the model's `defaultSort` order or else id order; reads the stored data first when needed. */
    override suspend fun fetchAll(): List<T> = collection().fetchAll()

    override suspend fun fetch(id: Any): T? = collection().fetch(id)

    /** Filters in memory; on a database every object is read, so prefer a [Query] there. */
    suspend fun fetch(where: (T) -> Boolean): List<T> = fetchAll().filter(where)

    /** Filters, sorts and pages by stored JSON keys, with the same results on a file and a database. */
    override suspend fun fetch(query: Query): List<T> = collection().fetch(query)

    /** The objects matching the query's conditions, ignoring its limit and offset. */
    override suspend fun count(query: Query): Int = collection().count(query)

    // Writes

    /** Inserts or updates by id. */
    suspend fun save(value: T) = save(listOf(value))

    /** Inserts or updates by id, in one write. */
    override suspend fun save(objects: List<T>) = collection().save(objects)

    /** Makes the collection exactly these objects, in one write: for seeding, mock data or a full refresh. */
    suspend fun replace(objects: List<T>) = collection().replace(objects)

    suspend fun delete(value: T) = delete(listOf(value))
    override suspend fun delete(objects: List<T>) = collection().delete(objects)

    // Recovery

    /** Deletes the stored data and starts empty. Call it only when the app decides unreadable data can go: see [SnappyError.canReset]. */
    override suspend fun reset() { collection().reset() }

    /**
     * Copies the stored file into a folder, then resets. Returns the copies: none when nothing was stored yet.
     * Throws without resetting when the copy fails. An encrypted file is copied as it is, so it can only be read with its key.
     */
    suspend fun reset(keepingCopyIn: File): List<File> = collection().reset(keepingCopyIn)

    /** Puts back the data from before the last migration and migrates it again; saves made since then are lost. */
    suspend fun restoreMigrationCopy() = collection().restoreMigrationCopy()

    /** Replaces the file with the copy kept before the last write, only if that copy can be read. A database keeps no backup and throws BACKUP_NOT_FOUND. */
    suspend fun restoreBackup() = collection().restoreBackup()

    /** Throws CORRUPTED when the stored data is damaged, before the next write finds out. */
    suspend fun verify() = collection().verify()

    // Changes

    /**
     * Every object now, then after every change, from any Service for this model, and after a wipe. With a query, that query's results; give a database query a limit, so each change reads one page.
     * A slow collector gets the newest only. Collecting throws when the data can't open, or when another Supabase user is signed in than the one the cache belongs to.
     */
    override fun changes(query: Query?): Flow<List<T>> = channelFlow {
        val collection = collection()
        query?.let(::CompiledQuery) // a query that can't run throws here instead of staying silent
        val key = Any()
        // The collector can leave while observe is still returning, so this isn't awaitClose, which would never be reached then
        try {
            collection.observe(key, query) { trySend(it) }
            awaitCancellation()
        } finally {
            collection.stopObserving(key)
        }
    }.buffer(Channel.CONFLATED)

    // Supabase

    /**
     * REMOTE_ONLY asks Supabase or throws, REMOTE_FIRST falls back to the cache with the reason, CACHE_ONLY never asks.
     * A Service that isn't synced answers from its own storage. Fetched objects are kept in the cache for the next offline read; [sync] makes it complete.
     */
    suspend fun fetch(query: Query = Query(), from: ReadPolicy): Fetched<List<T>> = collection().fetch(query, from).let { Fetched(it.value, it.fromRemote, it.reason) }

    /** The same choice for a count, which ignores the query's limit and offset. */
    suspend fun count(query: Query = Query(), from: ReadPolicy): Fetched<Int> = collection().count(query, from).let { Fetched(it.value, it.fromRemote, it.reason) }

    /**
     * REMOTE: queued changes go first, then these, and the cache changes only once Supabase stored them. A newer app version's row throws NEWER_VERSION and changes nothing.
     * QUEUED: the cache now, Supabase later.
     */
    suspend fun save(objects: List<T>, to: WritePolicy) = if (to == WritePolicy.REMOTE) collection().saveRemote(objects) else save(objects)
    suspend fun save(value: T, to: WritePolicy) = save(listOf(value), to)
    suspend fun delete(objects: List<T>, to: WritePolicy) = if (to == WritePolicy.REMOTE) collection().deleteRemote(objects) else delete(objects)
    suspend fun delete(value: T, to: WritePolicy) = delete(listOf(value), to)

    /** Pushes queued changes, then pulls every change since the last sync, deletes included, so the cache mirrors Supabase. */
    suspend fun sync() = collection().sync()

    /**
     * Syncs now and then every few seconds until it's cancelled, for a screen that has to stay current, such as a live score. Each sync is one small request when nothing changed.
     * @param onError every failure, such as UNREACHABLE while offline or NOT_MEMBER; it goes on after each
     */
    suspend fun keepSynced(every: Duration = 10.seconds, onError: (Exception) -> Unit = {}) {
        while (true) {
            try { sync() } catch (_: CancellationException) {
                // A wipe cancels the sync, not this
                currentCoroutineContext().ensureActive()
            } catch (error: Exception) { onError(error) }
            delay(every.coerceAtLeast(1.seconds))
        }
    }

    /** Saves and deletes not in Supabase yet. */
    suspend fun pendingCount(): Int = collection().pendingCount()

    // The open collection, or why it couldn't open; a synced one first checks the signed-in user owns its cache
    internal suspend fun collection(): Collection<T> = storage.getOrThrow().also { it.checkUser() }
}

// The key store looked up on first use, so a Service without encryption never touches it; what it throws becomes a SnappyError
internal class Lazily(make: () -> KeyStore) : KeyStore {
    private val store by lazy(make)
    override fun read() = refusing { store.read() }
    override fun save(key: ByteArray) = refusing { store.save(key) }
    override fun delete() = refusing { store.delete() }

    private inline fun <R> refusing(body: () -> R): R = try { body() } catch (error: Exception) {
        throw when {
            error is SnappyError -> error
            SnappyPlatform.isLocked() -> SnappyError.of(SnappyError.Kind.DEVICE_LOCKED, error)
            else -> SnappyError.keyStore(error)
        }
    }
}

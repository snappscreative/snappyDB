package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

// What a BaaS provides: a few calls the sync engine runs; every failure is a SnappyError
internal interface RemoteSource {
    class User(val token: String, val id: String)
    class Change(val id: String, val payload: String?)
    // What the user may read, when the remote says: the position is only good while it's the same
    class Page(val rows: List<RemoteRow>, val cursor: String?, val access: String? = null)
    // A change it won't take, with its own row when the user may see one
    class Refusal(val id: String, val error: SnappyError, val row: RemoteRow?)
    // The position isn't good any more: pull from the start
    class AccessChanged : Exception()

    // The current token and the user it belongs to; null when signed out, notSignedIn for a token that names no user
    suspend fun signedIn(): User?
    // Returns what it refused. All or nothing throws the first refusal instead
    suspend fun push(changes: List<Change>, version: Int, allOrNothing: Boolean): List<Refusal>
    // Changes after a position, oldest first, with the position after the last one
    suspend fun pull(after: String?, access: String?, limit: Int): Page
    suspend fun query(query: CompiledQuery): List<RemoteRow>
    suspend fun count(query: CompiledQuery): Int
}

// One per stored file in the process, shared by every Service for it, so two never overwrite each other's writes and every change stream sees every change
internal class Collection<T : Storable>(
    private val model: Model<T>,
    private val backend: StoreBackend<T>,
    // Set together for a synced collection: the backend is the cache
    private val cache: DatabaseCollection<T>? = null,
    private val remote: RemoteSource? = null,
    // Other backends' files for the same type, moved in once when this one has none
    private val movable: List<StoreBackend<T>>,
    private val wipes: WipeCounter,
) {
    private class Observer<T>(val query: Query?, val send: (List<T>) -> Unit)
    class Answer<R>(val value: R, val fromRemote: Boolean, val reason: SnappyError?)

    private val lock = ReentrantLock()
    private val name = model.storageName
    private var checkedMove = false
    private val observers = LinkedHashMap<Any, Observer<T>>()
    // Remote calls run one at a time, in the order they came in, so an older push can never land after a newer one
    private val remoteTurn = Mutex()
    // Syncs waiting behind a running one share a single next one
    private val syncTurn = Mutex()
    private var syncs = 0
    // A queued change the remote refused since the last sync, which tells the app
    private var refused: SnappyError? = null
    // The token last checked against the cache's owner, valid until the next wipe
    private var checked: Pair<String, Int>? = null

    // Open change streams, for tests
    val observerCount get() = lock.withLock { observers.size }

    init { wipes.observe(::notifyObservers) }

    // Local

    suspend fun load() = io("load") { backend.load() }.also { notifyObservers() }
    suspend fun fetchAll() = io("fetchAll") { backend.fetchAll() }
    suspend fun fetch(id: Any) = io("fetch") { backend.fetch(id) }
    suspend fun fetch(query: Query) = io("fetch") { backend.fetch(query) }
    suspend fun count(query: Query) = io("count") { backend.count(query) }
    suspend fun save(objects: List<T>) = changing("save") { backend.save(objects) }
    suspend fun delete(objects: List<T>) = changing("delete") { backend.delete(objects) }
    suspend fun replace(objects: List<T>) = changing("replace") { backend.replace(objects) }
    suspend fun restoreBackup() = changing("restoreBackup") { backend.restoreBackup() }
    suspend fun restoreMigrationCopy() = changing("restoreMigrationCopy") { backend.restoreMigrationCopy() }
    suspend fun verify() = io("verify") { backend.verify() }

    // A file another backend left, not moved in yet, is part of the stored data. It goes without being read: a damaged one would otherwise block the move, and so the reset, for good.
    // With a folder, nothing is reset unless every file was copied there
    suspend fun reset(keepingCopyIn: File? = null): List<File> = withContext(Dispatchers.IO) {
        lock.withLock {
            wipes.guarded(name, "reset") {
                val left = movable.filter { it.exists() }
                val copies = keepingCopyIn?.let { FileOps.copy((left + backend).flatMap { source -> source.storedFiles() }, it) }.orEmpty()
                left.forEach { it.removeFiles() }
                checkedMove = true
                backend.reset()
                copies
            }
        }
    }.also { notifyObservers() }

    // Sends the objects now, then after every change and after a wipe; a failed read sends nothing and the error comes from your own calls
    suspend fun observe(key: Any, query: Query?, send: (List<T>) -> Unit) = withContext(Dispatchers.IO) {
        lock.withLock {
            observers[key] = Observer(query, send)
            read(query)?.let(send)
        }
    }

    fun stopObserving(key: Any) { lock.withLock { observers.remove(key) } }

    // Remote

    // remoteOnly asks the remote or throws, remoteFirst falls back to the cache with the reason, cacheOnly never asks.
    // Without a remote the collection answers from its own storage, with no reason. Fetched rows are kept in the cache for the next offline read;
    // a queued object stands in for its row only while it still matches
    suspend fun fetch(query: Query, policy: ReadPolicy): Answer<List<T>> {
        if (cache == null || remote == null || policy == ReadPolicy.CACHE_ONLY) return Answer(fetch(query), false, null)
        val compiled = CompiledQuery(query)
        return answer(policy, local = { cache.fetch(query) }) { epoch ->
            val rows = remote.query(compiled)
            io("fetch", epoch) { cache.applyRemote(rows, filter = compiled).objects }
        }.also { notifyObservers() }
    }

    suspend fun count(query: Query, policy: ReadPolicy): Answer<Int> {
        if (cache == null || remote == null || policy == ReadPolicy.CACHE_ONLY) return Answer(count(query), false, null)
        val compiled = CompiledQuery(query)
        return answer(policy, local = { cache.count(query) }) { remote.count(compiled) }
    }

    private suspend fun <R> answer(policy: ReadPolicy, local: () -> R, ask: suspend (epoch: Int) -> R): Answer<R> = oneRemoteCall { epoch ->
        try {
            prepareRemote(epoch)
            Answer(ask(epoch), true, null)
        } catch (error: SnappyError) {
            if (!error.isRemote || policy != ReadPolicy.REMOTE_FIRST) throw error
            SnappyEvent.send("fetch.cache", name, error)
            Answer(io("fetch", epoch) { local() }, false, error)
        }
    }

    // Queued changes go first, then these, and the cache changes only once the remote accepted them; an id saved again meanwhile keeps its newer queued object
    suspend fun saveRemote(objects: List<T>) {
        if (cache == null || remote == null) return save(objects)
        pushNow(objects.map { value -> model.row(value).let { RemoteSource.Change(it.id, JsonFile.text(it.json)) } }) { cache.write(objects, queued = false, skippingQueued = true) }
    }

    suspend fun deleteRemote(objects: List<T>) {
        if (cache == null || remote == null) return delete(objects)
        pushNow(objects.map { RemoteSource.Change(model.row(it).id, null) }) { cache.remove(objects, queued = false, skippingQueued = true) }
    }

    private suspend fun pushNow(changes: List<RemoteSource.Change>, apply: () -> Unit) {
        oneRemoteCall { epoch ->
            prepareRemote(epoch)
            remote!!.push(changes, model.version, allOrNothing = true)
            io("save", epoch) { apply() }
        }
        notifyObservers()
    }

    // Pushes queued changes, then pulls every change since the last sync, deletes included, so the cache mirrors the remote.
    // Calls made while one runs share the next one, so a save made meanwhile is never left out; without a remote there's nothing to sync
    suspend fun sync() {
        if (cache == null) return
        val asked = lock.withLock { syncs }
        syncTurn.withLock {
            // Two finished since this was asked for, so the second started after it
            if (lock.withLock { syncs } >= asked + 2) return
            try {
                runSync()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                SnappyEvent.send("sync.failed", name, error)
                throw error
            }
            lock.withLock { syncs += 1 }
        }
    }

    // The cache belongs to the user who first synced it: another user's token is refused until a wipe, and a token that names no user is notSignedIn.
    // Signed out, the device's own data stays readable. A token already checked since the last wipe isn't checked again
    suspend fun checkUser() {
        if (cache == null || remote == null) return
        val user = remote.signedIn() ?: return
        val epoch = wipes.current
        if (lock.withLock { checked } == user.token to epoch) return
        io("checkUser", epoch) {
            val owner = cache.syncValue("user")
            if (owner == null) cache.setSyncValue("user", user.id)
            else if (owner != user.id) throw SnappyError.of(SnappyError.Kind.DIFFERENT_USER)
            checked = user.token to epoch
        }
    }

    // Saves and deletes not on the remote yet
    suspend fun pendingCount() = if (cache == null) 0 else io("pendingCount") { cache.pendingCount() }

    // Private

    // Every backend call runs here: waiting while a wipe runs, cancelled when a wipe finished since issued, and after moving in another backend's data once
    private suspend fun <R> io(operation: String, issued: Int = wipes.current, body: () -> R): R = withContext(Dispatchers.IO) { run(operation, issued, body) }

    private suspend fun changing(operation: String, body: () -> Unit) {
        io(operation) { body() }
        notifyObservers()
    }

    private fun <R> run(operation: String, issued: Int, body: () -> R): R = lock.withLock {
        wipes.guarded(name, operation, issued) { moveInIfNeeded(); body() }
    }

    // A type that moved to another backend keeps its data: when this backend has no file yet, the newest other backend's objects are imported
    // (queued for the remote when this is a cache), then every other backend's files and copies are removed. While a source is left nothing else runs,
    // so this backend is never written to before the move finished; a source left beside an existing file means the import finished and only removal is repeated
    private fun moveInIfNeeded() {
        if (checkedMove) return
        val sources = movable.filter { it.exists() }
        if (sources.isNotEmpty()) {
            if (!backend.exists()) {
                val objects = sources.maxBy { it.modified() }.exportAll()
                backend.importAll(objects, queued = cache != null)
                SnappyEvent.send("moved", name, details = mapOf("count" to objects.size.toString()))
            }
            sources.forEach { it.removeFiles() }
        }
        checkedMove = true
    }

    // One issued before a wipe, or cancelled while waiting, gives up its turn without running
    private suspend fun <R> oneRemoteCall(body: suspend (epoch: Int) -> R): R {
        val epoch = wipes.current
        return remoteTurn.withLock {
            currentCoroutineContext().ensureActive()
            if (wipes.current != epoch) throw CancellationException("SnappyDB was wiped")
            try {
                body(epoch)
            } catch (error: SnappyError) {
                // Out of the space: the phone keeps nothing of it
                if (cache != null && (error.kind == SnappyError.Kind.NOT_MEMBER || error.kind == SnappyError.Kind.PENDING_APPROVAL)) {
                    io("forget", epoch) { cache.forget() }
                    notifyObservers()
                }
                throw error
            }
        }
    }

    // The user check, then queued changes go first
    private suspend fun prepareRemote(epoch: Int) {
        checkUser()
        push(epoch)
    }

    // Queued changes oldest first, a page a request; a change saved again meanwhile stays queued for the next push.
    // A page the remote refuses as older than its rows is sent again one change at a time, and the refused ones are held at this version,
    // so the rest still sync; after an app update raises the version they're pushed again and replace the remote row
    private suspend fun push(epoch: Int) {
        val cache = cache ?: return
        while (true) {
            val changes = io("push", epoch) { cache.pending(PAGE, notHeldAt = model.version) }
            if (changes.isEmpty()) return
            try {
                push(changes, epoch)
            } catch (error: SnappyError) {
                if (error.kind != SnappyError.Kind.NEWER_VERSION) throw error
                for (change in changes) try {
                    push(listOf(change), epoch)
                } catch (error: SnappyError) {
                    if (error.kind != SnappyError.Kind.NEWER_VERSION) throw error
                    io("push", epoch) { cache.hold(change, at = model.version, newer = error.version?.takeIf { it > 0 } ?: (model.version + 1)) }
                }
            }
            if (changes.size < PAGE) return
        }
    }

    // A space refuses one change at a time and takes the rest. A change that's only too old for a newer row is held like above, any other refusal is final:
    // left in the queue it would be refused again before every sync
    private suspend fun push(changes: List<PendingChange>, epoch: Int) {
        val cache = cache!!
        val refusals = remote!!.push(changes.map { RemoteSource.Change(it.id, it.data) }, model.version, allOrNothing = false).associateBy { it.id }
        io("push", epoch) {
            cache.clearPending(changes.filter { it.id !in refusals })
            for (change in changes) {
                val refusal = refusals[change.id] ?: continue
                if (refusal.error.kind == SnappyError.Kind.NEWER_VERSION) {
                    cache.hold(change, at = model.version, newer = refusal.error.version ?: (model.version + 1))
                } else {
                    cache.undo(change, refusal.row)
                    refused = refusal.error
                    SnappyEvent.send("refused", name, refusal.error)
                }
            }
        }
        if (refusals.isNotEmpty()) notifyObservers()
    }

    // Pulls page by page; a row from a newer app version stops the pull just before it, so it comes again after an update.
    // Streams hear about every page applied, even when a later one fails
    private suspend fun runSync() {
        val cache = cache!!
        try {
            oneRemoteCall { epoch ->
                prepareRemote(epoch)
                var pulled: Int? = null
                var fromStart = false
                while (pulled == null) try { pulled = pull(epoch, fromStart) } catch (_: RemoteSource.AccessChanged) { fromStart = true }
                SnappyEvent.send("sync", name, details = mapOf("pulled" to pulled.toString()))
                io("sync", epoch) { refused.also { refused = null } }?.let { throw it }
                io("sync", epoch) { cache.heldVersion(at = model.version) }?.let { throw SnappyError.newerVersion(it) }
            }
        } finally {
            notifyObservers()
        }
    }

    // From the start, the saved position stays as it was until everything came, so an interrupted pull begins again
    private suspend fun pull(epoch: Int, fromStart: Boolean): Int {
        val cache = cache!!
        var cursor = if (fromStart) null else io("sync", epoch) { cache.syncValue("cursor") }
        var access = if (fromStart) null else io("sync", epoch) { cache.syncValue("access") }
        val seen = HashSet<String>()
        var pulled = 0
        while (true) {
            val page = remote!!.pull(cursor, access, PAGE)
            if (page.rows.isEmpty()) break
            io("sync", epoch) { cache.applyRemote(page.rows, page.cursor, page.access, saving = !fromStart) }.newer?.let { throw SnappyError.newerVersion(it) }
            if (fromStart) page.rows.mapTo(seen) { it.id }
            cursor = page.cursor
            access = page.access
            pulled += page.rows.size
            if (page.rows.size < PAGE) break
        }
        if (fromStart) io("sync", epoch) { cache.finishPull(seen, mapOf("cursor" to cursor, "access" to access)) }
        return pulled
    }

    // Skipped without streams; streams without a query share one read, and a wipe reads the now empty store
    private fun notifyObservers(): Unit = lock.withLock {
        if (observers.isEmpty()) return
        val all by lazy { read(null) }
        for (observer in observers.values.toList()) (if (observer.query == null) all else read(observer.query))?.let(observer.send)
    }

    private fun read(query: Query?): List<T>? = try {
        run("changes", wipes.current) { query?.let(backend::fetch) ?: backend.fetchAll() }
    } catch (_: Exception) { null }

    private companion object { const val PAGE = 500 }
}

// The open collection for each stored file, kept until the app ends. Letting go of unused ones would leave it to the garbage collector when a file may be opened with other options
internal object Registry {
    private class Entry(val open: Any, val signature: String)
    private val entries = HashMap<String, Entry>()

    // The one already open for the key, or a new one; the same file opened with other options or another backend is misconfigured
    @Suppress("UNCHECKED_CAST")
    @Synchronized fun <O : Any> shared(key: String, signature: String, make: () -> O): O {
        val entry = entries.getOrPut(key) { Entry(make(), signature) }
        if (entry.signature != signature) throw SnappyError.misconfigured("$key is open as ${entry.signature}, not $signature")
        return entry.open as O
    }

    // What a relaunch does, for tests
    @Synchronized fun clear() = entries.clear()
}

// What tests replace: the wipe counter, the key store and the SQLite driver
internal class Environment(
    val wipes: WipeCounter = WipeCounter.shared,
    val keyStore: (name: String) -> KeyStore = { SnappyPlatform.current.keyStore(Wipe.PREFIX + it) },
    val sqlite: SqliteDriver = BundledSqlite,
)

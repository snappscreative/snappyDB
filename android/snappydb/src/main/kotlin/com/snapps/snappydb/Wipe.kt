package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.write

// Counts wipes, so everything cached before one is dropped
internal class WipeCounter {
    private val value = AtomicInteger()
    // Operations share it, a wipe holds it alone; fair, so a wipe isn't kept waiting by new reads
    private val gate = ReentrantReadWriteLock(true)
    private val observers = CopyOnWriteArrayList<() -> Unit>()

    val current get() = value.get()

    // Waits while a wipe runs. An operation issued before a wipe that has since finished belonged to the previous user and is cancelled;
    // pass issued for work that started before a suspension, so a wipe meanwhile cancels what follows. Failures are reported as a SnappyEvent
    inline fun <R> guarded(collection: String, operation: String, issued: Int = current, body: () -> R): R = try {
        guarded(issued, body)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        SnappyEvent.send("failed", collection, error, mapOf("operation" to operation))
        throw error
    }

    inline fun <R> guarded(issued: Int, body: () -> R): R = gate.read {
        if (current != issued) throw CancellationException("SnappyDB was wiped")
        body()
    }

    // Waits for operations in progress, then wipes with none running. The count goes up inside the lock, so nothing issued before slips through;
    // the observers run once it's released, so they may use the store
    fun <R> wipe(body: () -> R): R = try {
        gate.write { try { body() } finally { value.incrementAndGet() } }
    } finally {
        callObservers()
    }

    // Counts a wipe without running one, for tests
    fun bump() { value.incrementAndGet(); callObservers() }

    fun observe(observer: () -> Unit) { observers += observer }
    private fun callObservers() = observers.forEach { it() }

    companion object { val shared = WipeCounter() }
}

// The wipe count last seen by one cache
internal class WipeWatch(private val wipes: WipeCounter) {
    private var seen = wipes.current

    // True once after each wipe, so the caller drops what it cached
    fun wiped(): Boolean {
        val current = wipes.current
        return (seen != current).also { seen = current }
    }
}

internal object Wipe {
    const val PREFIX = "SnappyDB."

    // Files and preferences first, then the keys only if those went, so a failed delete never leaves encrypted files without their key.
    // Every file step runs even when one fails, and the first error is thrown
    fun run(folders: List<File>, preferences: List<Preferences>, wipes: WipeCounter, deleteKeys: () -> Unit) {
        var first: Exception? = null
        fun attempt(step: () -> Unit) = try { step() } catch (error: Exception) { first = first ?: error }
        wipes.wipe {
            folders.forEach { attempt { FileOps.removeFolder(it) } }
            preferences.forEach { store -> attempt { store.keys().filter { it.startsWith(PREFIX) }.forEach(store::remove) } }
            if (first == null) attempt(deleteKeys)
        }
        SnappyEvent.send("wipe", error = first)
        first?.let { throw it }
    }
}

/** An operation across everything SnappyDB keeps. */
object SnappyOperation {
    /**
     * For sign-out: deletes the local folder with every collection, database, value, blob and copy in it, the `SnappyDB.*` keys in each preferences store, and the encryption keys.
     * Folders passed as [Location.directory] and Supabase's own rows go only when passed or reset by the app.
     *
     * Waits for operations already running; anything that was waiting for it is cancelled, and open services forget what they loaded.
     * Files go before the keys, so a failed delete never leaves encrypted files without their key; run it again after an error.
     */
    suspend fun wipe(directories: List<File> = emptyList(), preferences: List<Preferences> = listOf(SnappyPlatform.current.preferences)) = withContext(Dispatchers.IO) {
        Wipe.run(listOf(Location.localFolder()) + directories, preferences, WipeCounter.shared, SnappyPlatform.current.deleteAllKeys)
    }
}

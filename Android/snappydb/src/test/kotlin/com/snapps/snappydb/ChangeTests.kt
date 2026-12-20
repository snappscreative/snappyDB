package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.produceIn
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread

class ChangeTests {
    private fun wipe(temp: Temp, wipes: WipeCounter) = Wipe.run(listOf(temp.folder), emptyList(), wipes) {}

    @Test fun changesStartWithTheObjectsThenFollowWritesAndWipes() = test {
        for (inDatabase in listOf(false, true)) {
            val temp = Temp()
            val wipes = WipeCounter()
            val service = if (inDatabase) database(Note, temp, wipes) else files(Note, temp, wipes = wipes)
            service.save(Note("1", "a"))
            val changes = service.changes().produceIn(this)
            assertEquals(listOf("a"), changes.receive().map { it.title })
            service.save(Note("2", "b"))
            assertEquals(listOf("a", "b"), changes.receive().map { it.title })
            wipe(temp, wipes)
            assertEquals(emptyList<Note>(), changes.receive())
            changes.cancel()
            eventually { service.collection().observerCount == 0 }
        }
    }

    @Test fun everyCollectorGetsItsOwnQuery() = test {
        val service = files(Note, Temp())
        val open = service.changes(Query().where("done", Comparison.EQUALS, false)).produceIn(this)
        val done = service.changes(Query().where("done", Comparison.EQUALS, true)).produceIn(this)
        open.receive(); done.receive()
        service.save(listOf(Note("1", "a"), Note("2", "b", done = true)))
        assertEquals(listOf("a"), open.receive().map { it.title })
        assertEquals(listOf("b"), done.receive().map { it.title })
        open.cancel(); done.cancel()
    }

    @Test fun aCollectorThatLeavesAtOnceIsForgotten() = test {
        val service = files(Note, Temp())
        repeat(200) { service.changes().first() }
        eventually { service.collection().observerCount == 0 }
    }

    @Test fun theLastQueryShownWins() = test {
        val service = files(Note, Temp())
        service.save((1..9).map { Note("$it", "n$it") })
        val scope = CoroutineScope(Dispatchers.Default + Job())
        val live = LiveCollection(service, scope)
        repeat(100) { live.show(Query().limit(it % 9 + 1)) }
        live.show(Query().limit(3))
        live.state.first { it.items.size == 3 }
        kotlinx.coroutines.delay(50)
        assertEquals(3, live.items.size)
        scope.cancel()
    }

    @Test fun liveCollectionFollowsItsQueryAndReportsDamage() = test {
        val temp = Temp()
        temp.file("Note.json").writeText("nope")
        val service = files(Note, temp)
        val scope = CoroutineScope(Dispatchers.Default + Job())
        val live = LiveCollection(service, scope)
        assertFalse(live.state.value.isLoaded)
        assertEquals(SnappyError.corrupted(), live.state.first { it.error != null }.error)
        service.reset()
        live.state.first { it.isLoaded && it.error == null }
        service.save((1..5).map { Note("$it", "n$it") })
        live.state.first { it.items.size == 5 }
        live.show(Query().sortedBy("title", SortOrder.REVERSE).limit(2))
        assertEquals(listOf("n5", "n4"), live.state.first { it.items.size == 2 }.items.map { it.title })
        eventually { service.collection().observerCount == 1 }
        scope.cancel()
        eventually { service.collection().observerCount == 0 }
    }

    // Wipe

    @Test fun wipeDeletesEverythingAndOpenServicesForget() = test {
        val temp = Temp()
        val wipes = WipeCounter()
        val keys = MemoryKeyStore()
        val notes = files(Note, temp, encrypted = true, keys = keys, wipes = wipes)
        val value = settings(temp, wipes = wipes)
        val photos = blobs(temp, wipes = wipes)
        notes.save(Note("1", "a")); value.save(Settings("a", 1)); photos.save(byteArrayOf(1), "p")
        val preferences = MemoryPreferences().apply { values["SnappyDB.a"] = byteArrayOf(); values["other"] = byteArrayOf() }
        Wipe.run(listOf(temp.folder), listOf(preferences), wipes) { keys.delete() }
        assertFalse(temp.folder.exists())
        assertEquals(setOf("other"), preferences.keys())
        assertNull(value.storedValue)
        assertEquals(emptyList<Note>(), notes.fetchAll())
        assertEquals(emptyList<String>(), photos.names())
        notes.save(Note("2", "b"))
        assertTrue(Crypt.isEncrypted(temp.file("Note.json").readBytes()))
        assertTrue(keys.key != null)
    }

    @Test fun keysStayWhenFilesRemain() {
        val keys = MemoryKeyStore(ByteArray(32))
        val stuck = object : Preferences by MemoryPreferences() { override fun keys() = throw java.io.IOException("stuck") }
        try { Wipe.run(emptyList(), listOf(stuck), WipeCounter()) { keys.delete() }; fail() } catch (_: java.io.IOException) {}
        assertEquals(0, keys.deletes)
    }

    @Test fun workIssuedBeforeAWipeIsCancelledAndWorkAfterItRuns() {
        val wipes = WipeCounter()
        val issued = wipes.current
        wipes.bump()
        try { wipes.guarded(issued) { fail() }; fail() } catch (_: CancellationException) {}
        assertEquals(1, wipes.guarded(wipes.current) { 1 })
    }

    @Test fun wipeWaitsForWorkInProgress() {
        val wipes = WipeCounter()
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val order = java.util.Collections.synchronizedList(mutableListOf<String>())
        val work = thread { wipes.guarded("x", "save") { started.countDown(); release.await(); order += "work" } }
        started.await()
        val wipe = thread { wipes.wipe { order += "wipe" } }
        Thread.sleep(30)
        release.countDown()
        work.join(); wipe.join()
        assertEquals(listOf("work", "wipe"), order)
    }

    @Test fun eventsNameTheOperationAndNothingPrivate() = test {
        val events = java.util.Collections.synchronizedList(mutableListOf<SnappyEvent>())
        val temp = Temp()
        temp.file("Task.json").writeText("nope")
        SnappyEvent.report { if (it.collection == "Task") events += it }
        try { refused(SnappyError.Kind.CORRUPTED) { files(Task, temp).save(Task(1, "secret")) } } finally { SnappyEvent.report(null) }
        assertEquals(listOf(SnappyEvent("failed", "Task", mapOf("operation" to "save", "error" to "corrupted"))), events)
    }
}

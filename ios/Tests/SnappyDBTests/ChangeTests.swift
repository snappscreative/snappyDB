import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Helpers


// MARK: - Tests

@Suite struct StoreTests {

    @Test func firstLaunchFetchesEmpty() async throws {
        let store = makeService(tempLocation())
        #expect(try await store.fetchAll().isEmpty)
    }

    @Test func saveSurvivesReloadInSortOrder() async throws {
        let location = tempLocation()
        let a = Note(title: "a"), b = Note(title: "b")
        try await makeService(location).save([b, a])
        #expect(try await makeService(location).fetchAll() == [a, b])
    }

    @Test func fetchLoadsFirst() async throws {
        let location = tempLocation()
        let note = Note(title: "a")
        try await makeService(location).save(note)
        let store = makeService(location)
        #expect(try await store.fetch(with: note.id) == note)
        #expect(try await store.fetch(where: { $0.title == "a" }) == [note])
        #expect(try await store.fetch(matching: #Predicate<Note> { $0.title == "a" }) == [note])
    }

    @Test func saveBeforeFetchKeepsExistingItems() async throws {
        let location = tempLocation()
        let a = Note(title: "a"), b = Note(title: "b")
        try await makeService(location).save(a)
        try await makeService(location).save(b)
        #expect(try await makeService(location).fetchAll() == [a, b])
    }

    @Test func deleteRemovesById() async throws {
        let store = makeService(tempLocation())
        let a = Note(title: "a"), b = Note(title: "b")
        try await store.save([a, b])
        try await store.delete(a)
        #expect(try await store.fetchAll() == [b])
    }

    @Test func readsAndWritesTheServiceFile() async throws {
        let location = tempLocation()
        let note = Note(title: "a")
        try await makeService(location).save(note)
        #expect(try await makeService(location).fetchAll() == [note])
    }

    @Test func unreadableFileBlocksWrites() async throws {
        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let store = makeService(location)
        await #expect(throws: SnappyError.corrupted) { try await store.save(Note(title: "a")) }
        #expect(try rawFile(location) == Data("nope".utf8))
        try await store.reset()
        #expect(try await store.fetchAll().isEmpty)
    }

    @Test func encryptedRoundTrip() async throws {
        let location = tempLocation(), keys = MemoryKeyStore()
        let note = Note(title: "secret")
        try await makeService(location, encrypted: true, keys: keys).save(note)
        #expect(Crypt.isEncrypted(try rawFile(location)))
        #expect(try await makeService(location, encrypted: true, keys: keys).fetchAll() == [note])
    }

    @Test func restoreBackupUndoesLastSave() async throws {
        let store = makeService(tempLocation(), backup: true)
        let a = Note(title: "a")
        try await store.save(a)
        try await store.save(Note(title: "b"))
        try await store.restoreBackup()
        #expect(try await store.fetchAll() == [a])
    }

    // MARK: Changes

    @Test func changesStartWithCurrentObjectsThenFollowWrites() async throws {
        let store = makeService(tempLocation())
        var changes = try await store.changes().makeAsyncIterator()
        #expect(await changes.next() == [])
        let a = Note(title: "a")
        try await store.save(a)
        #expect(await changes.next() == [a])
        try await store.delete(a)
        #expect(await changes.next() == [])
    }

    @Test func everyCallerGetsItsOwnStream() async throws {
        let store = makeService(tempLocation())
        var first = try await store.changes().makeAsyncIterator()
        var second = try await store.changes().makeAsyncIterator()
        _ = await first.next()
        _ = await second.next()
        let note = Note(title: "a")
        try await store.save(note)
        #expect(await first.next() == [note])
        #expect(await second.next() == [note])
    }

    @Test func failedWriteYieldsNothing() async throws {
        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let store = makeService(location)
        let stream = try await store.changes()
        await #expect(throws: SnappyError.corrupted) { try await store.save(Note(title: "a")) }
        try await store.reset()
        var changes = stream.makeAsyncIterator()
        #expect(await changes.next() == [])
    }

    @Test func wipeYieldsEmptyStore() async throws {
        let location = tempLocation(), wipes = WipeCounter()
        let store = makeService(location, wipes: wipes)
        try await store.save(Note(title: "a"))
        var changes = try await store.changes().makeAsyncIterator()
        #expect(await changes.next()?.count == 1)
        try Wipe.run(folders: [location.url()], userDefaults: [], wipes: wipes) {}
        #expect(await changes.next() == [])
        #expect(try await store.fetchAll().isEmpty)
    }

    @Test func cancelledStreamIsDropped() async throws {
        let store = makeService(tempLocation())
        let stream = try await store.changes()
        let task = Task { for await _ in stream {} }
        #expect(await (try? await store.collection())?.observerCount == 1)
        task.cancel()
        #expect(await eventually { await (try? await store.collection())?.observerCount == 0 })
    }

    @Test func releasedStoreStopsObservingWipes() async throws {
        let wipes = WipeCounter()
        var store: Service<Note>? = makeService(tempLocation(), wipes: wipes)
        let stream = try await store!.changes()
        store = nil
        var changes = stream.makeAsyncIterator()
        _ = await changes.next()
        #expect(await changes.next() == nil)
        wipes.bump()
    }
}

// MARK: - Error Flags

@Suite struct SnappyErrorFlagTests {

    @Test func resettableErrors() {
        #expect([SnappyError.corrupted, .keyNotFound, .decryptionFailed].allSatisfy { $0.canReset })
        #expect(![SnappyError.deviceLocked, .newerVersion(2), .unsupportedSchema(2), .migrationFailed(1), .backupNotFound].contains { $0.canReset })
    }

    @Test func updateErrors() {
        #expect([SnappyError.newerVersion(2), .unsupportedSchema(2)].allSatisfy { $0.needsAppUpdate })
        #expect(![SnappyError.corrupted, .deviceLocked, .migrationFailed(1), .keyNotFound].contains { $0.needsAppUpdate })
    }
}

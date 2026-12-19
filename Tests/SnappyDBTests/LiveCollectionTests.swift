import Foundation
import Observation
import Testing
@testable import SnappyDB

// MARK: - Helpers

// Waits on the main actor for a live collection to catch up
@MainActor
private func becomes(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return false
}

// MARK: - Tests

@MainActor
@Suite struct LiveCollectionTests {

    @Test(arguments: [false, true]) func startsWithCurrentItemsThenFollowsWrites(inDatabase: Bool) async throws {
        let service = inDatabase ? makeDatabase(tempLocation()) : makeService(tempLocation())
        let a = Note(title: "a"), b = Note(title: "b")
        try await service.save(a)
        let live = LiveCollection(service)
        #expect(!live.isLoaded)
        #expect(await becomes { live.items == [a] })
        #expect(live.isLoaded)
        try await service.save(b)
        #expect(await becomes { live.items == [a, b] })
        try await service.delete(a)
        #expect(await becomes { live.items == [b] })
    }

    @Test func emptyIsLoadedToo() async throws {
        let live = LiveCollection(makeService(tempLocation()))
        #expect(await becomes { live.isLoaded })
        #expect(live.items.isEmpty)
        #expect(live.error == nil)
    }

    @Test func showsTheNextPageAndDropsTheOldQuery() async throws {
        let service = makeDatabase(tempLocation())
        let notes = ["a", "b", "c"].map { Note(title: $0) }
        try await service.save(notes)
        let live = LiveCollection(service, matching: Query().sorted(by: "title").limit(1))
        #expect(await becomes { live.items == [notes[0]] })
        live.show(Query().sorted(by: "title", .reverse).limit(2))
        #expect(await becomes { live.items == [notes[2], notes[1]] })
        let last = Note(title: "d")
        try await service.save(last)
        #expect(await becomes { live.items == [last, notes[2]] })
    }

    @Test func tellsObservers() async throws {
        let service = makeService(tempLocation())
        let live = LiveCollection(service)
        #expect(await becomes { live.isLoaded })
        await confirmation { changed in
            await withCheckedContinuation { continuation in
                withObservationTracking { _ = live.items } onChange: {
                    changed()
                    continuation.resume()
                }
                Task { try await service.save(Note(title: "a")) }
            }
        }
    }

    @Test func reportsDamagedDataAndRecoversAfterReset() async throws {
        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let service = makeService(location)
        let live = LiveCollection(service)
        #expect(await becomes { live.error != nil })
        #expect(live.error as? SnappyError == .corrupted)
        #expect(!live.isLoaded)
        try await service.reset()
        #expect(await becomes { live.isLoaded })
        #expect(live.error == nil)
    }

    @Test func lettingGoEndsTheStream() async throws {
        let service = makeService(tempLocation())
        var live: LiveCollection<Note>? = LiveCollection(service)
        #expect(await becomes { live?.isLoaded == true })
        weak var gone = live
        let collection = try await service.collection()
        #expect(await collection.observerCount == 1)
        live = nil
        #expect(gone == nil)
        #expect(await becomes { await collection.observerCount == 0 })
    }
}

@Suite struct ResetKeepingCopyTests {

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("Damaged")
    }

    @Test func damagedFileIsCopiedThenReset() async throws {
        let location = tempLocation(), folder = folder()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let service = makeService(location)
        let copies = try await service.reset(keepingCopyIn: folder)
        #expect(try copies.map { try Data(contentsOf: $0) } == [Data("nope".utf8)])
        #expect(try await service.fetchAll().isEmpty)
        // A second copy doesn't replace the first
        try await service.save(Note(title: "a"))
        try await service.reset(keepingCopyIn: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func databaseCopyHoldsTheUncheckpointedWrites() async throws {
        let location = tempLocation(), folder = folder()
        let note = Note(title: "a"), service = makeDatabase(location)
        try await service.save(note)
        let copies = try await service.reset(keepingCopyIn: folder)
        #expect(try await service.fetchAll().isEmpty)
        // Put back as Note.sqlite, the copy opens with the note in it
        let restored = tempLocation()
        for copy in copies {
            let name = copy.lastPathComponent.hasSuffix("-wal") ? "Note.sqlite-wal" : "Note.sqlite"
            try FileManager.default.copyItem(at: copy, to: restored.url().appendingPathComponent(name))
        }
        #expect(try await makeDatabase(restored).fetchAll() == [note])
    }

    @Test func singleValueIsCopiedAndNothingStoredCopiesNothing() async throws {
        let folder = folder()
        let value = makeValue(Int.self, name: "Count", location: tempLocation())
        #expect(try await value.reset(keepingCopyIn: folder).isEmpty)
        try await value.save(3)
        #expect(try await value.reset(keepingCopyIn: folder).count == 1)
        #expect(try await value.load() == nil)
    }

    @Test func failedCopyResetsNothing() async throws {
        let location = tempLocation(), note = Note(title: "a"), service = makeService(location)
        try await service.save(note)
        // A file where the folder should be
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: blocked)
        await #expect(throws: (any Error).self) { try await service.reset(keepingCopyIn: blocked) }
        #expect(try await service.fetchAll() == [note])
    }

    // A damaged file left by the other backend is copied too
    @Test func copiesADamagedFileFromBeforeTheSwitch() async throws {
        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let service = makeDatabase(location)
        let copies = try await service.reset(keepingCopyIn: folder())
        #expect(try copies.map { try Data(contentsOf: $0) } == [Data("nope".utf8)])
        #expect(try await service.fetchAll().isEmpty)
    }
}

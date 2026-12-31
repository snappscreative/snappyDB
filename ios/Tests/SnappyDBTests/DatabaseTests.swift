import Foundation
import SQLite3
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Models

// Two versions of one stored type
private struct DocV1: Storable {
    var id: Int
    var text: String

    static var storageName: String { "Doc" }
}

private struct DocV2: Storable {
    var id: Int
    var body: String

    static var storageName: String { "Doc" }
    static var version: Int { 2 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["body"] = object.removeValue(forKey: "text") }
    }
}

private struct StepFailed: Error {}

private struct DocBroken: Storable {
    var id: Int
    var body: String

    static var storageName: String { "Doc" }
    static var version: Int { 2 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        throw StepFailed()
    }
}

// A version bump without the step that renames text
private struct DocNoStep: Storable {
    var id: Int
    var body: String

    static var storageName: String { "Doc" }
    static var version: Int { 2 }
}

// MARK: - Tests

@Suite struct DatabaseTests {

    @Test func firstLaunchIsEmpty() async throws {
        let store = makeDatabase(tempLocation())
        #expect(try await store.load().isEmpty)
        #expect(try await store.count() == 0)
    }

    @Test func saveSurvivesReloadInSortOrder() async throws {
        let location = tempLocation()
        let a = Note(title: "a"), b = Note(title: "b")
        try await makeDatabase(location).save([b, a])
        let reloaded = makeDatabase(location)
        #expect(try await reloaded.fetchAll() == [a, b])
        #expect(try await reloaded.fetch(with: a.id) == a)
        #expect(try await reloaded.fetch(with: UUID()) == nil)
    }

    @Test func saveUpdatesById() async throws {
        let store = makeDatabase(tempLocation())
        var note = Note(title: "a")
        try await store.save(note)
        note.title = "b"
        try await store.save(note)
        #expect(try await store.fetchAll() == [note])
    }

    @Test func deleteRemovesById() async throws {
        let store = makeDatabase(tempLocation())
        let a = Note(title: "a"), b = Note(title: "b")
        try await store.save([a, b])
        try await store.delete(a)
        #expect(try await store.fetchAll() == [b])
    }

    @Test func storesReadableJSON() async throws {
        let location = tempLocation()
        let note = Note(title: "hello")
        try await makeDatabase(location).save(note)
        let database = try SQLiteDatabase(path: databaseURL(location).path, readOnly: true)
        var titles: [String] = []
        try database.run("SELECT json_extract(data, '$.title') FROM objects") { titles.append($0.text(0)) }
        #expect(titles == ["hello"])
    }

    @Test func resetDeletesTheDatabase() async throws {
        let location = tempLocation()
        let store = makeDatabase(location)
        try await store.save(Note(title: "a"))
        try await store.reset()
        #expect(!FileManager.default.fileExists(atPath: try databaseURL(location).path))
        #expect(try await store.fetchAll().isEmpty)
    }

    @Test func noBackups() async throws {
        let store = makeDatabase(tempLocation())
        await #expect(throws: SnappyError.backupNotFound) { try await store.restoreBackup() }
        await #expect(throws: SnappyError.backupNotFound) { try await store.restoreMigrationCopy() }
    }

    @Test func verifyPassesOnAGoodDatabase() async throws {
        let store = makeDatabase(tempLocation())
        try await store.save(Note(title: "a"))
        try await store.verify()
    }

    @Test func garbageIsCorruptedAndKept() async throws {
        let location = tempLocation()
        let garbage = Data(repeating: 7, count: 4096)
        try garbage.write(to: databaseURL(location))
        let store = makeDatabase(location)
        await #expect(throws: SnappyError.corrupted) { try await store.load() }
        await #expect(throws: SnappyError.corrupted) { try await store.verify() }
        await #expect(throws: SnappyError.corrupted) { try await store.save(Note(title: "a")) }
        #expect(try Data(contentsOf: databaseURL(location)) == garbage)
        try await store.reset()
        #expect(try await store.fetchAll().isEmpty)
    }

    // A damaged file left by the other backend blocks the move, and only a reset gets past it
    @Test func resetGetsPastADamagedFileFromBeforeTheSwitch() async throws {
        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let store = makeDatabase(location)
        await #expect(throws: SnappyError.corrupted) { try await store.fetchAll() }
        try await store.reset()
        #expect(try await store.fetchAll().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: try location.url().appendingPathComponent("Note.json").path))
    }

    @Test func anotherDatabaseIsCorrupted() async throws {
        let location = tempLocation()
        let other = try SQLiteDatabase(path: databaseURL(location).path)
        try other.execute("CREATE TABLE people (name TEXT)")
        await #expect(throws: SnappyError.corrupted) { try await makeDatabase(location).fetchAll() }
    }

    @Test func otherTypeIsCorrupted() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save(DocV1(id: 1, text: "a"))
        try FileManager.default.moveItem(at: databaseURL(location, "Doc"), to: databaseURL(location))
        await #expect(throws: SnappyError.corrupted) { try await makeDatabase(location).fetchAll() }
    }

    @Test func newerVersionIsNeverTouched() async throws {
        let location = tempLocation()
        try await database(DocV2.self, location, wipes: WipeCounter()).save(DocV2(id: 1, body: "a"))
        do {
            let older = database(DocV1.self, location, wipes: WipeCounter())
            await #expect(throws: SnappyError.newerVersion(2)) { try await older.fetchAll() }
            await #expect(throws: SnappyError.newerVersion(2)) { try await older.save(DocV1(id: 2, text: "b")) }
        }
        #expect(try await database(DocV2.self, location, wipes: WipeCounter()).fetchAll() == [DocV2(id: 1, body: "a")])
    }

    // MARK: Migrations

    @Test func olderDatabaseMigratesAndKeepsACopy() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save([DocV1(id: 1, text: "a"), DocV1(id: 2, text: "b")])
        let store = database(DocV2.self, location, wipes: WipeCounter())
        #expect(try await store.fetchAll().map(\.body).sorted() == ["a", "b"])
        #expect(try await store.fetch(Query().where("body", .equals, "b")).map(\.id) == [2])
        let copy = try databaseURL(location, "Doc").appendingPathExtension("premigration")
        #expect(FileManager.default.fileExists(atPath: copy.path))

        try await store.save(DocV2(id: 3, body: "c"))
        try await store.restoreMigrationCopy()
        #expect(try await store.fetchAll().map(\.id).sorted() == [1, 2])
    }

    @Test func migrationWalksMoreThanOnePage() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save((1...1234).map { DocV1(id: $0, text: "t\($0)") })
        let store = database(DocV2.self, location, wipes: WipeCounter())
        #expect(try await store.count() == 1234)
        #expect(try await store.fetch(Query().where("body", .equals, "t1234")).map(\.id) == [1234])
        #expect(try await store.fetch(Query().limit(3)).map(\.id) == [1, 2, 3])
    }

    @Test func restoreLeavesNoTemporaryFiles() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save(DocV1(id: 1, text: "a"))
        let store = database(DocV2.self, location, wipes: WipeCounter())
        try await store.save(DocV2(id: 2, body: "b"))
        try await store.restoreMigrationCopy()
        try await store.restoreMigrationCopy()
        #expect(try await store.fetchAll().map(\.id) == [1])
        let files = try FileManager.default.contentsOfDirectory(atPath: location.url().path).sorted()
        #expect(files.allSatisfy { !$0.hasSuffix(".restoring") && !$0.hasSuffix(".new") })
        #expect(files.contains("Doc.sqlite.premigration"))
    }

    @Test func failedStepChangesNothing() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save(DocV1(id: 1, text: "a"))
        do {
            let broken = database(DocBroken.self, location, wipes: WipeCounter())
            await #expect(throws: SnappyError.migrationFailed(1)) { try await broken.fetchAll() }
            await #expect(throws: SnappyError.migrationFailed(1)) { try await broken.save(DocBroken(id: 2, body: "b")) }
        }
        #expect(try await database(DocV1.self, location, wipes: WipeCounter()).fetchAll() == [DocV1(id: 1, text: "a")])
    }

    @Test func modelMismatchAfterStepsFails() async throws {
        let location = tempLocation()
        try await database(DocV1.self, location, wipes: WipeCounter()).save(DocV1(id: 1, text: "a"))
        do {
            let forgotten = database(DocNoStep.self, location, wipes: WipeCounter())
            await #expect(throws: SnappyError.migrationFailed(1)) { try await forgotten.fetchAll() }
        }
        #expect(try await database(DocV1.self, location, wipes: WipeCounter()).fetchAll() == [DocV1(id: 1, text: "a")])
    }

    // MARK: Changes and wipe

    @Test func changesFollowAQuery() async throws {
        let store = makeDatabase(tempLocation())
        var changes = try await store.changes(matching: Query().where("title", .contains, "a").sorted(by: "title")).makeAsyncIterator()
        #expect(await changes.next() == [])
        let apple = Note(title: "apple"), kiwi = Note(title: "kiwi"), banana = Note(title: "banana")
        try await store.save([kiwi, banana, apple])
        #expect(await changes.next() == [apple, banana])
    }

    @Test func wipeDeletesTheDatabase() async throws {
        let location = tempLocation(), wipes = WipeCounter()
        let store = makeDatabase(location, wipes: wipes)
        try await store.save(Note(title: "a"))
        var changes = try await store.changes().makeAsyncIterator()
        #expect(await changes.next()?.count == 1)
        try Wipe.run(folders: [location.url()], userDefaults: [], wipes: wipes) {}
        #expect(await changes.next() == [])
        #expect(try await store.fetchAll().isEmpty)
        try await store.save(Note(title: "b"))
        #expect(try await makeDatabase(location).fetchAll().map(\.title) == ["b"])
    }

    @Test func manyObjectsSaveInOneTransaction() async throws {
        let store = makeDatabase(tempLocation())
        try await store.save((0..<2000).map { Note(title: String(format: "%04d", $0)) })
        #expect(try await store.count() == 2000)
        #expect(try await store.fetch(Query().sorted(by: "title", .reverse).limit(2)).map(\.title) == ["1999", "1998"])
    }
}

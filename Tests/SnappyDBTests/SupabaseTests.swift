import Foundation
import Synchronization
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Models

private struct Task2: Storable {
    var id: Int
    var title: String
    var done = false

    static var storageName: String { "Task" }
}

private struct TaskV2: Storable {
    var id: Int
    var name: String
    var done = false

    static var storageName: String { "Task" }
    static var version: Int { 2 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["name"] = object.removeValue(forKey: "title") }
    }
}

// Its own storageName, so events from tests running alongside don't mix in
private struct Reported: Storable {
    var id = UUID()
    var title: String

    static var storageName: String { "Reported" }
}

// MARK: - Helpers

// One device: its own cache folder, signed in as user
private func device(_ server: MockSupabase, user: String? = "ann", wipes: WipeCounter = WipeCounter()) -> Service<Task2> {
    synced(Task2.self, server.connection(user: user), cache: tempLocation(), wipes: wipes)
}

private func titles(_ tasks: [Task2]) -> [String] {
    tasks.map(\.title)
}

// MARK: - Tests

@Suite struct SupabaseTests {

    // MARK: Queued writes and sync

    @Test func queuedSaveStaysOnTheDeviceUntilSync() async throws {
        let server = MockSupabase()
        let phone = device(server)
        try await phone.save(Task2(id: 1, title: "a"))
        #expect(server.requests.isEmpty)
        #expect(try await phone.pendingCount() == 1)
        #expect(try await titles(phone.fetchAll()) == ["a"])
        try await phone.sync()
        #expect(try await phone.pendingCount() == 0)
        #expect(server.rows(for: "ann").map(\.id) == ["1"])
    }

    @Test func anotherDevicePullsChanges() async throws {
        let server = MockSupabase()
        let phone = device(server), tablet = device(server)
        try await phone.save([Task2(id: 1, title: "a"), Task2(id: 2, title: "b")], to: .queued)
        try await phone.sync()
        try await tablet.sync()
        #expect(try await titles(tablet.fetchAll()).sorted() == ["a", "b"])

        try await phone.delete(Task2(id: 1, title: "a"), to: .remote)
        try await tablet.sync()
        #expect(try await titles(tablet.fetchAll()) == ["b"])
        #expect(server.rows(for: "ann").first { $0.id == "1" }?.deleted == true)
    }

    @Test func pullPagesThroughRowsWrittenTogether() async throws {
        let server = MockSupabase()
        let phone = device(server), tablet = device(server)
        try await phone.save((1...1234).map { Task2(id: $0, title: "t\($0)") })
        try await phone.sync()
        try await tablet.sync()
        #expect(try await tablet.count() == 1234)
        try await tablet.sync()
        #expect(try await tablet.count() == 1234)
    }

    @Test func aQueuedChangeWinsOverAPulledOne() async throws {
        let server = MockSupabase()
        let phone = device(server), tablet = device(server)
        try await phone.save(Task2(id: 1, title: "phone"), to: .remote)
        try await tablet.save(Task2(id: 1, title: "tablet"))
        try await tablet.sync()
        #expect(try await titles(tablet.fetchAll()) == ["tablet"])
        try await phone.sync()
        #expect(try await titles(phone.fetchAll()) == ["tablet"])
    }

    @Test func usersSeeOnlyTheirRows() async throws {
        let server = MockSupabase()
        try await device(server, user: "ann").save(Task2(id: 1, title: "ann's"), to: .remote)
        let bo = device(server, user: "bo")
        try await bo.sync()
        #expect(try await bo.fetchAll().isEmpty)
        #expect(try await bo.fetch(Query(), from: .remoteOnly).objects.isEmpty)
    }

    // MARK: Read policies

    @Test func remoteFirstAnswersFromSupabaseAndCaches() async throws {
        let server = MockSupabase()
        try await device(server).save([Task2(id: 1, title: "a"), Task2(id: 2, title: "b", done: true)], to: .remote)
        let phone = device(server)
        let open = try await phone.fetch(Query().where("done", .equals, false), from: .remoteFirst)
        #expect(open.source == .remote)
        #expect(titles(open.objects) == ["a"])
        #expect(try await titles(phone.fetchAll()) == ["a"])
    }

    @Test func remoteFirstFallsBackWithTheReason() async throws {
        let server = MockSupabase()
        let phone = device(server)
        try await phone.save(Task2(id: 1, title: "a"), to: .remote)

        server.fail(.offline)
        let offline = try await phone.fetch(from: .remoteFirst)
        #expect(offline.source == .cache(.unreachable))
        #expect(titles(offline.objects) == ["a"])

        server.fail(.status(503))
        let down = try await phone.fetch(from: .remoteFirst)
        guard case .cache(let reason) = down.source else { Issue.record("expected the cache"); return }
        #expect(reason?.statusCode == 503)
        #expect(reason?.isRemote == true)

        server.fail(.timeout)
        #expect(try await phone.count(from: .remoteFirst).source == .cache(.timedOut))
    }

    @Test func remoteOnlyThrows() async throws {
        let server = MockSupabase()
        let phone = device(server)
        server.fail(.offline)
        await #expect(throws: SnappyError.unreachable) { try await phone.fetch(from: .remoteOnly) }
    }

    @Test func cacheOnlyNeverAsks() async throws {
        let server = MockSupabase()
        let phone = device(server)
        try await phone.save(Task2(id: 1, title: "a"))
        let cached = try await phone.fetch(from: .cacheOnly)
        #expect(cached.source == .cache(nil))
        #expect(titles(cached.objects) == ["a"])
        #expect(server.requests.isEmpty)
    }

    @Test func remoteReadsPushQueuedChangesFirst() async throws {
        let server = MockSupabase()
        let phone = device(server)
        try await phone.save(Task2(id: 1, title: "a"))
        #expect(try await titles(phone.fetch(from: .remoteOnly).objects) == ["a"])
        #expect(try await phone.pendingCount() == 0)
    }

    @Test func remoteQueryKeepsTheDeviceRules() async throws {
        let server = MockSupabase()
        let phone = device(server)
        try await phone.save((1...12).map { Task2(id: $0, title: "t\($0)", done: $0.isMultiple(of: 3)) }, to: .remote)
        let page = try await phone.fetch(Query().where("done", .equals, false).limit(3, offset: 2), from: .remoteOnly)
        #expect(page.objects.map(\.id) == [4, 5, 7])
        #expect(try await phone.count(Query().where("done", .equals, true), from: .remoteOnly).value == 4)
    }

    // MARK: Write policies

    @Test func remoteSaveOfflineChangesNothing() async throws {
        let server = MockSupabase()
        let phone = device(server)
        server.fail(.offline)
        await #expect(throws: SnappyError.unreachable) { try await phone.save(Task2(id: 1, title: "a"), to: .remote) }
        #expect(try await phone.fetchAll().isEmpty)
        #expect(try await phone.pendingCount() == 0)
        server.fail(nil)
        try await phone.save(Task2(id: 1, title: "a"), to: .remote)
        #expect(try await titles(phone.fetchAll()) == ["a"])
        #expect(server.rows(for: "ann").count == 1)
    }

    @Test func queuedSaveWorksOffline() async throws {
        let server = MockSupabase()
        let phone = device(server)
        server.fail(.offline)
        try await phone.save(Task2(id: 1, title: "a"), to: .queued)
        await #expect(throws: SnappyError.unreachable) { try await phone.sync() }
        #expect(try await phone.pendingCount() == 1)
        server.fail(nil)
        try await phone.sync()
        #expect(try await phone.pendingCount() == 0)
    }

    // MARK: Sign-in and versions

    @Test func signedOutIsNotSignedIn() async throws {
        let server = MockSupabase()
        let phone = device(server, user: nil)
        try await phone.save(Task2(id: 1, title: "a"))
        await #expect(throws: SnappyError.notSignedIn) { try await phone.sync() }
        #expect(try await phone.fetch(from: .remoteFirst).source == .cache(.notSignedIn))
    }

    @Test func olderRowsAreMigratedOnTheWayIn() async throws {
        let server = MockSupabase()
        server.insert(user: "ann", collection: "Task", id: "1", payload: #"{"id":1,"title":"old","done":false}"#, version: 1)
        let phone = synced(TaskV2.self, server.connection(user: "ann"), cache: tempLocation(), wipes: WipeCounter())
        try await phone.sync()
        #expect(try await phone.fetchAll().map(\.name) == ["old"])
    }

    @Test func newerRowsStopTheSync() async throws {
        let server = MockSupabase()
        server.insert(user: "ann", collection: "Task", id: "1", payload: #"{"id":1,"name":"new","done":false}"#, version: 2)
        let phone = device(server)
        await #expect(throws: SnappyError.newerVersion(2)) { try await phone.sync() }
        #expect(try await phone.fetchAll().isEmpty)
    }

    // MARK: Streams, wipe and local stores

    @Test func changesFollowASync() async throws {
        let server = MockSupabase()
        try await device(server).save(Task2(id: 1, title: "a"), to: .remote)
        let phone = device(server)
        var changes = try await phone.changes().makeAsyncIterator()
        #expect(await changes.next() == [])
        try await phone.sync()
        #expect(await changes.next().map(titles) == ["a"])
    }

    @Test func wipeDeletesTheCacheAndItsQueue() async throws {
        let server = MockSupabase(), wipes = WipeCounter()
        let location = tempLocation()
        let phone = synced(Task2.self, server.connection(user: "ann"), cache: location, wipes: wipes)
        try await phone.save(Task2(id: 1, title: "a"))
        try Wipe.run(folders: [location.url()], userDefaults: [], wipes: wipes) {}
        #expect(try await phone.fetchAll().isEmpty)
        #expect(try await phone.pendingCount() == 0)
    }

    @Test func localStoresIgnoreThePolicy() async throws {
        let store = makeService(tempLocation())
        try await store.save(Note(title: "a"), to: .remote)
        let fetched = try await store.fetch(from: .remoteOnly)
        #expect(fetched.source == .cache(nil))
        #expect(fetched.objects.map(\.title) == ["a"])
        try await store.sync()
        #expect(try await store.pendingCount() == 0)
    }
}

// MARK: - Events

@Suite(.serialized) struct EventTests {

    @Test func failuresAreReported() async throws {
        let events = Mutex<[SnappyEvent]>([])
        SnappyEvent.report { event in events.withLock { $0.append(event) } }
        defer { SnappyEvent.report(to: nil) }

        let location = tempLocation()
        try Data("nope".utf8).write(to: location.url().appendingPathComponent("Reported.json"))
        let store = fileService(Reported.self, location, wipes: WipeCounter())
        await #expect(throws: SnappyError.corrupted) { try await store.save(Reported(title: "a")) }
        let failed = events.withLock { $0.filter { $0.collection == "Reported" } }
        #expect(failed.map(\.name) == ["failed"])
        #expect(failed.first?.details == ["operation": "save", "error": "corrupted"])
    }

    @Test func reporterSendsWithoutTheUser() async throws {
        let server = MockSupabase()
        let reporter = SupabaseReporter(connection: server.connection(user: "ann"))
        reporter.send(SnappyEvent(name: "sync", collection: "Task", details: ["pulled": "3"]))
        for _ in 0..<200 where server.state.withLock({ $0.events.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        let sent = try #require(server.state.withLock { $0.events.first })
        #expect(!sent.authorized)
        let row = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(row["name"] as? String == "sync")
        #expect(row["details"] as? [String: String] == ["pulled": "3"])
    }
}

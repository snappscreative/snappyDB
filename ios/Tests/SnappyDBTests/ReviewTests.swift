import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Models

private struct Ticket: Storable {
    static let storageName = "Ticket"

    var id: Int
    var title: String
}

private struct TicketV2: Storable {
    static let storageName = "Ticket"
    static var version: Int { 2 }

    var id: Int
    var name: String

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["name"] = object.removeValue(forKey: "title") }
    }
}

// MARK: - Helpers

private func wait(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { continuation in
        onThread {
            semaphore.wait()
            continuation.resume()
        }
    }
}

// True when the work ends within the time, false when it's still running, as a deadlock would be
private func finishes(within seconds: Double, _ work: @escaping @Sendable () async -> Void) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask { await work(); return true }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return false }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}

private func ticketPayloads(_ server: MockSupabase, user: String) -> [String] {
    server.rows(for: user).compactMap { $0.payload.map { String(decoding: $0, as: UTF8.self) } }
}

// MARK: - Remote

@Suite struct RemoteOrderTests {

    // Two remote saves of one id: the second waits for the first, so the server and the cache end with the second
    @Test func overlappingRemoteSavesKeepTheLast() async throws {
        let server = MockSupabase()
        let phone = synced(Ticket.self, server.connection(user: "ann"), cache: tempLocation())
        let gate = server.hold("/rest/v1/snappy_objects")
        let first = Task { try await phone.save(Ticket(id: 1, title: "first"), to: .remote) }
        await wait(gate.entered)
        let second = Task { try await phone.save(Ticket(id: 1, title: "second"), to: .remote) }
        try await Task.sleep(for: .milliseconds(50))
        gate.release.signal()
        try await first.value
        try await second.value
        #expect(ticketPayloads(server, user: "ann").first?.contains("second") == true)
        #expect(try await phone.fetchAll().map(\.title) == ["second"])
    }

    // A call waiting for its turn when a wipe runs gives up without sending anything
    @Test func waitingCallIsCancelledByAWipe() async throws {
        let server = MockSupabase(), wipes = WipeCounter()
        let phone = synced(Ticket.self, server.connection(user: "ann"), cache: tempLocation(), wipes: wipes)
        try await phone.sync()
        let gate = server.hold("/rest/v1/snappy_objects")
        let first = Task { try await phone.save(Ticket(id: 1, title: "first"), to: .remote) }
        await wait(gate.entered)
        let second = Task { try await phone.save(Ticket(id: 2, title: "second"), to: .remote) }
        try await Task.sleep(for: .milliseconds(50))
        wipes.bump()
        gate.release.signal()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(server.requests.filter { $0 == "/rest/v1/snappy_objects" }.count == 1)
        #expect(try await phone.fetchAll().isEmpty)
    }

    // A queued edit that a remote query swapped in is left out once it no longer matches
    @Test func queuedEditThatNoLongerMatchesIsLeftOut() async throws {
        let server = MockSupabase()
        let phone = synced(Ticket.self, server.connection(user: "ann"), cache: tempLocation())
        try await phone.save(Ticket(id: 1, title: "server"), to: .remote)
        let gate = server.hold("/rest/v1/rpc/snappy_query")
        let read = Task { try await phone.fetch(Query().where("title", .equals, "server"), from: .remoteOnly) }
        await wait(gate.entered)
        try await phone.save(Ticket(id: 1, title: "edited"))
        gate.release.signal()
        #expect(try await read.value.objects.isEmpty)
    }
}

// MARK: - Newer Versions

@Suite struct NewerVersionTests {

    // An old app's remote save over a newer row throws, and its cache keeps what it had
    @Test func remoteSaveOverANewerRowThrows() async throws {
        let server = MockSupabase()
        try await synced(TicketV2.self, server.connection(user: "ann"), cache: tempLocation()).save(TicketV2(id: 1, name: "new"), to: .remote)
        let tablet = synced(Ticket.self, server.connection(user: "ann"), cache: tempLocation())
        await #expect(throws: SnappyError.newerVersion(2)) { try await tablet.save(Ticket(id: 1, title: "old"), to: .remote) }
        #expect(try await tablet.fetchAll().isEmpty)
        #expect(ticketPayloads(server, user: "ann") == [#"{"id":1,"name":"new"}"#])
    }

    // One refused change is held: the rest of the queue uploads, the pull runs, and after an update the held edit uploads and wins
    @Test func refusedChangeIsHeldUntilTheAppUpdates() async throws {
        let server = MockSupabase(), cache = tempLocation()
        try await synced(TicketV2.self, server.connection(user: "ann"), cache: tempLocation()).save(TicketV2(id: 1, name: "phone"), to: .remote)
        server.insert(user: "ann", collection: "Ticket", id: "3", payload: #"{"id":3,"title":"from the server"}"#, version: 1)
        do {
            let tablet = synced(Ticket.self, server.connection(user: "ann"), cache: cache)
            try await tablet.save([Ticket(id: 1, title: "tablet edit"), Ticket(id: 2, title: "tablet new")])
            await #expect(throws: SnappyError.newerVersion(2)) { try await tablet.sync() }
            #expect(server.rows(for: "ann").map(\.id).sorted() == ["1", "2", "3"])
            #expect(try await tablet.fetchAll().map(\.id).contains(2))
            #expect(try await tablet.pendingCount() == 1)
            // Held: the next sync doesn't send it again
            let before = server.requests.filter { $0 == "/rest/v1/snappy_objects" }.count
            await #expect(throws: SnappyError.newerVersion(2)) { try await tablet.sync() }
            #expect(server.requests.filter { $0 == "/rest/v1/snappy_objects" }.count == before)
        }
        let updated = synced(TicketV2.self, server.connection(user: "ann"), cache: cache)
        #expect(await eventually { (try? await updated.sync()) != nil })
        #expect(try await updated.pendingCount() == 0)
        let row = try #require(server.rows(for: "ann").first { $0.id == "1" })
        #expect(row.version == 2)
        #expect(String(decoding: try #require(row.payload), as: UTF8.self).contains("tablet edit"))
    }

    // A pull keeps the rows before a newer one and stops there, telling streams; it starts there again after an update
    @Test func pullStopsBeforeANewerRow() async throws {
        let server = MockSupabase(), cache = tempLocation()
        server.insert(user: "ann", collection: "Ticket", id: "1", payload: #"{"id":1,"title":"one"}"#, version: 1)
        server.insert(user: "ann", collection: "Ticket", id: "2", payload: #"{"id":2,"name":"two"}"#, version: 2)
        server.insert(user: "ann", collection: "Ticket", id: "3", payload: #"{"id":3,"title":"three"}"#, version: 1)
        do {
            let old = synced(Ticket.self, server.connection(user: "ann"), cache: cache)
            var changes = try await old.changes().makeAsyncIterator()
            #expect(await changes.next()?.isEmpty == true)
            await #expect(throws: SnappyError.newerVersion(2)) { try await old.sync() }
            #expect(await changes.next()?.map(\.id) == [1])
            await #expect(throws: SnappyError.newerVersion(2)) { try await old.sync() }
            #expect(try await old.fetchAll().map(\.id) == [1])
        }
        let updated = synced(TicketV2.self, server.connection(user: "ann"), cache: cache)
        #expect(await eventually { (try? await updated.sync()) != nil })
        #expect(try await updated.fetchAll().map(\.id) == [1, 2, 3])
    }

    // A remote query with a newer row anywhere rolls the page back and leaves the pull position alone
    @Test func remoteQueryWithANewerRowRollsBack() async throws {
        let server = MockSupabase()
        server.insert(user: "ann", collection: "Ticket", id: "1", payload: #"{"id":1,"title":"one"}"#, version: 1)
        server.insert(user: "ann", collection: "Ticket", id: "2", payload: #"{"id":2,"name":"two"}"#, version: 2)
        let phone = synced(Ticket.self, server.connection(user: "ann"), cache: tempLocation())
        await #expect(throws: SnappyError.newerVersion(2)) { try await phone.fetch(from: .remoteOnly) }
        #expect(try await phone.fetchAll().isEmpty)
        await #expect(throws: SnappyError.newerVersion(2)) { try await phone.sync() }
        #expect(try await phone.fetchAll().map(\.id) == [1])
    }

    // After a wipe the same token is checked again, so the new cache records its owner
    @Test func wipeChecksTheSameTokenAgain() async throws {
        let server = MockSupabase(), wipes = WipeCounter(), location = tempLocation()
        let phone = synced(Ticket.self, server.connection(user: "ann"), cache: location, wipes: wipes)
        try await phone.sync()
        try wipes.wipe { try FileManager.default.removeItem(at: location.url()) }
        try await phone.save(Ticket(id: 1, title: "after"))
        let owner = try await phone.collection().cacheOwner()
        #expect(owner == "ann")
    }
}

// MARK: - Moving

@Suite struct MoveSafetyTests {

    // Only the newest source is imported, so a delete in it isn't undone by an older file; every source and copy goes
    @Test func onlyTheNewestSourceIsImported() async throws {
        let location = tempLocation()
        try await fileService(Ticket.self, location, backup: true).save([Ticket(id: 1, title: "a"), Ticket(id: 2, title: "b")])
        try await fileService(Ticket.self, location, backup: true).save(Ticket(id: 1, title: "a"))
        let json = try location.url().appendingPathComponent("Ticket.json")
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: json.path)
        let older = try Data(contentsOf: json)
        try FileManager.default.removeItem(at: json)
        try await database(Ticket.self, location).save(Ticket(id: 1, title: "a"))
        try older.write(to: json)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: json.path)
        let phone = synced(Ticket.self, MockSupabase().connection(user: "ann"), cache: location)
        #expect(try await phone.fetchAll().map(\.id) == [1])
        #expect(try await phone.pendingCount() == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: location.url().path).filter { $0.hasPrefix("Ticket.json") || $0.hasPrefix("Ticket.sqlite") }
        #expect(left.isEmpty)
    }

    // A source left beside an existing destination means the import finished: it's only removed
    @Test func leftoverSourceIsOnlyRemoved() async throws {
        let location = tempLocation()
        try await database(Ticket.self, location).save(Ticket(id: 9, title: "leftover"))
        let sqlite = try databaseURL(location, "Ticket")
        let saved = try FileManager.default.contentsOfDirectory(atPath: location.url().path).filter { $0.hasPrefix("Ticket.sqlite") }
        let copies = try saved.map { ($0, try Data(contentsOf: location.url().appendingPathComponent($0))) }
        // The first open moves the database in; deleting 9 afterwards must stick even when the old database reappears
        do {
            let file = fileService(Ticket.self, location)
            try await file.save(Ticket(id: 1, title: "kept"))
            try await file.delete(Ticket(id: 9, title: "leftover"))
        }
        for (name, data) in copies { try data.write(to: location.url().appendingPathComponent(name)) }
        #expect(FileManager.default.fileExists(atPath: sqlite.path))
        let reopened = fileService(Ticket.self, location, wipes: WipeCounter())
        #expect(try await reopened.fetchAll().map(\.title) == ["kept"])
        #expect(!FileManager.default.fileExists(atPath: sqlite.path))
    }

    // An import leaves one complete database: every row after reopening, no temporary file, WAL or shared memory left
    @Test func importLeavesOneCompleteDatabase() async throws {
        let location = tempLocation()
        try await fileService(Ticket.self, location).save((1...300).map { Ticket(id: $0, title: "t\($0)") })
        try Data("left by a crash".utf8).write(to: databaseURL(location, "Ticket").appendingPathExtension("moving"))
        #expect(try await database(Ticket.self, location).count() == 300)
        let names = try FileManager.default.contentsOfDirectory(atPath: location.url().path)
        #expect(!names.contains { $0.contains(".moving") || $0.hasPrefix("Ticket.json") })
        #expect(try await database(Ticket.self, location, wipes: WipeCounter()).count() == 300)
    }
}

// MARK: - Local

@Suite struct LocalReviewTests {

    // Bytes that only look encrypted, in a blob with encryption off, are the app's own data
    @Test func blobStartingWithTheMarkerLoadsUnchanged() async throws {
        let store = blobs(tempLocation())
        let data = Data("SNAPPYDB1 is how this recording starts".utf8)
        try await store.save(data, named: "clip")
        #expect(try await store.load(named: "clip") == data)
    }

    // Loads converting blobs, saves and wipes at once never wait on each other forever
    @Test func blobConversionSaveAndWipeDontDeadlock() async throws {
        let location = tempLocation(), keys = MemoryKeyStore(), wipes = WipeCounter()
        let plain = blobs(location, keys: keys, wipes: wipes)
        for index in 0..<40 { try await plain.save(Data("plain \(index)".utf8), named: "b\(index)") }
        let encrypted = blobs(location, encrypted: true, keys: keys, wipes: wipes)
        let done = await finishes(within: 10) {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<40 {
                    group.addTask { _ = try? await encrypted.load(named: "b\(index)") }
                    group.addTask { try? await encrypted.save(Data("new \(index)".utf8), named: "b\(index)") }
                    if index % 10 == 0 { group.addTask { wipes.wipe {} } }
                }
            }
        }
        #expect(done)
    }

    // A wipe handler that uses the store runs once the wipe lock is released
    @Test func wipeHandlerCanUseTheStore() async {
        let wipes = WipeCounter(), id = UUID()
        wipes.observe(id) { _ = try? wipes.guarded("handler") { 1 } }
        let done = await finishes(within: 10) { await wait(onThread { wipes.wipe {} }) }
        #expect(done)
        wipes.stopObserving(id)
    }

    // Turning encryption on with backups stores the backup encrypted too
    @Test func backupBesideAnEncryptedFileIsEncrypted() async throws {
        let location = tempLocation(), keys = MemoryKeyStore()
        let service = makeService(location, encrypted: true, backup: true, keys: keys)
        try await service.save(Note(title: "a"))
        try await service.save(Note(title: "b"))
        #expect(Crypt.isEncrypted(try Data(contentsOf: backupURL(location))))
    }

    // A shared suite's value is read again before a write, so one the other process left unreadable isn't replaced
    @Test func sharedValueIsReadAgainBeforeAWrite() async throws {
        let suite = "snappydb.review.\(UUID().uuidString)"
        let app = makeValue(String.self, name: "Flag", userDefaults: UserDefaults(suiteName: suite)!)
        try await app.save("one")
        UserDefaults(suiteName: suite)!.set(Data("not json".utf8), forKey: "SnappyDB.Flag")
        await #expect(throws: SnappyError.corrupted) { try await app.save("two") }
        UserDefaults().removePersistentDomain(forName: suite)
    }

    // Without a group, a miss looks again across every group in the data protection keychain
    @Test func keychainFallbackSearchesEveryGroup() throws {
        let query = try #require(Keychain(name: "review").fallbackQuery)
        #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(query[kSecAttrAccessGroup as String] == nil)
        #expect(Keychain(name: "review", accessGroup: "TEAM.group").fallbackQuery == nil)
    }
}

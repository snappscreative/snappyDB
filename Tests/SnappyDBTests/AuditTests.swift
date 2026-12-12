import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Models

private struct Job: Storable {
    static let storageName = "Job"

    var id: Int
    var title: String
}

private struct JobV2: Storable {
    static let storageName = "Job"
    static var version: Int { 2 }

    var id: Int
    var name: String

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["name"] = object.removeValue(forKey: "title") }
    }
}

// A step that renumbers ids, which would split one object into two rows
private struct Renumbered: Storable {
    static let storageName = "Job"
    static var version: Int { 2 }

    var id: Int
    var title: String

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        object["id"] = (object["id"] as? Int ?? 0) + 1000
    }
}

// No defaultSort, so the order is the id order
private struct Plain: Storable {
    static let storageName = "Plain"

    var id: String
}

// MARK: - Helpers

// Waits on a semaphore without holding a thread from the shared pool
private func wait(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { continuation in
        onThread {
            semaphore.wait()
            continuation.resume()
        }
    }
}

private func folder(_ location: Location) throws -> URL {
    try location.url()
}

// MARK: - Supabase

@Suite struct RemoteSafetyTests {

    // Finding 1: a wipe while a request is out cancels the cache write that would follow it
    @Test func wipeDuringSyncWritesNothingBack() async throws {
        let server = MockSupabase()
        server.insert(user: "ann", collection: "Job", id: "1", payload: #"{"id":1,"title":"a"}"#, version: 1)
        let location = tempLocation(), wipes = WipeCounter()
        let phone = synced(Job.self, server.connection(user: "ann"), cache: location, wipes: wipes)
        let gate = server.hold("/rest/v1/rpc/snappy_pull")
        let sync = Task { try await phone.sync() }
        await wait(gate.entered)
        try Wipe.run(folders: [location.url()], userDefaults: [], wipes: wipes) {}
        gate.release.signal()
        _ = try? await sync.value
        #expect(try await phone.fetchAll().isEmpty)
    }

    // Finding 2: a cache belongs to the user who first synced it
    @Test func anotherUsersTokenIsRefused() async throws {
        let server = MockSupabase()
        let location = tempLocation()
        do {
            let ann = synced(Job.self, server.connection(user: "ann"), cache: location)
            try await ann.sync()
            try await ann.save(Job(id: 1, title: "ann's"))
        }
        do {
            let bob = synced(Job.self, server.connection(user: "bob"), cache: location)
            await #expect(throws: SnappyError.differentUser) { try await bob.sync() }
            await #expect(throws: SnappyError.differentUser) { try await bob.fetch(from: .remoteOnly) }
            await #expect(throws: SnappyError.differentUser) { try await bob.fetchAll() }
            await #expect(throws: SnappyError.differentUser) { try await bob.changes() }
            await #expect(throws: SnappyError.differentUser) { try await bob.save(Job(id: 2, title: "bob's")) }
        }
        #expect(server.rows(for: "bob").isEmpty)
        // The cache belongs to ann, with her queued save still in it
        let ann = synced(Job.self, server.connection(user: "ann"), cache: location)
        #expect(await eventually { (try? await ann.pendingCount()) == 1 })
    }

    // Finding 3: an older app's write never replaces a newer row
    @Test func olderAppNeverOverwritesANewerRow() async throws {
        let server = MockSupabase()
        try await synced(JobV2.self, server.connection(user: "ann"), cache: tempLocation()).save(JobV2(id: 1, name: "new"), to: .remote)
        let tablet = synced(Job.self, server.connection(user: "ann"), cache: tempLocation())
        try await tablet.save(Job(id: 1, title: "old"))
        await #expect(throws: SnappyError.newerVersion(2)) { try await tablet.sync() }
        let row = try #require(server.rows(for: "ann").first)
        #expect(row.version == 2)
        #expect(String(decoding: try #require(row.payload), as: UTF8.self).contains("new"))
    }

    // Finding 5: a remote save that returns after a newer queued save keeps the newer one
    @Test func remoteSaveKeepsANewerQueuedEdit() async throws {
        let server = MockSupabase()
        let phone = synced(Job.self, server.connection(user: "ann"), cache: tempLocation())
        let gate = server.hold("/rest/v1/snappy_objects")
        let remote = Task { try await phone.save(Job(id: 1, title: "sent"), to: .remote) }
        await wait(gate.entered)
        try await phone.save(Job(id: 1, title: "typed later"))
        gate.release.signal()
        try await remote.value
        #expect(try await phone.fetchAll().map(\.title) == ["typed later"])
        #expect(try await phone.pendingCount() == 1)
    }

    // Finding 6: a queued object is what a remote read returns for its id
    @Test func remoteReadReturnsTheQueuedObject() async throws {
        let server = MockSupabase()
        let phone = synced(Job.self, server.connection(user: "ann"), cache: tempLocation())
        try await phone.save(Job(id: 1, title: "server"), to: .remote)
        let gate = server.hold("/rest/v1/rpc/snappy_query")
        let read = Task { try await phone.fetch(from: .remoteFirst) }
        await wait(gate.entered)
        try await phone.save(Job(id: 1, title: "local edit"))
        gate.release.signal()
        let fetched = try await read.value
        #expect(fetched.objects.map(\.title) == ["local edit"])
        #expect(try await phone.fetchAll().map(\.title) == ["local edit"])
    }

    // Finding 9: rows from a transaction still running come in a later pull, not never
    @Test func lateCommitIsPulledLater() async throws {
        let server = MockSupabase()
        let phone = synced(Job.self, server.connection(user: "ann"), cache: tempLocation())
        server.insert(user: "ann", collection: "Job", id: "1", payload: #"{"id":1,"title":"early"}"#, version: 1)
        let late = server.state.withLock { $0.tick + 1 }
        server.insert(user: "ann", collection: "Job", id: "2", payload: #"{"id":2,"title":"late"}"#, version: 1)
        server.insert(user: "ann", collection: "Job", id: "3", payload: #"{"id":3,"title":"after"}"#, version: 1)
        server.holdPulls(below: late)
        try await phone.sync()
        #expect(try await phone.fetchAll().map(\.id) == [1])
        server.holdPulls(below: nil)
        try await phone.sync()
        #expect(try await phone.fetchAll().map(\.id) == [1, 2, 3])
    }

    @Test func tokenSubjectIsRead() {
        #expect(SupabaseClient.subject(of: MockSupabase.token("user-1")) == "user-1")
        #expect(SupabaseClient.subject(of: "not a jwt") == nil)
    }
}

// MARK: - Local

@Suite struct LocalSafetyTests {

    // Finding 4: two Services for one file share it, so neither write is lost
    @Test func twoServicesForOneFileKeepEveryWrite() async throws {
        let location = tempLocation()
        let first = makeService(location), second = makeService(location)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                group.addTask { try await (i.isMultiple(of: 2) ? first : second).save(Note(title: "\(i)")) }
            }
            try await group.waitForAll()
        }
        #expect(try await makeService(location).fetchAll().count == 40)
    }

    @Test func sameFileWithOtherOptionsIsMisconfigured() async throws {
        let location = tempLocation()
        let plain = makeService(location)
        try await plain.save(Note(title: "a"))
        let encrypted = makeService(location, encrypted: true)
        await #expect(throws: SnappyError.misconfigured) { try await encrypted.fetchAll() }
    }

    // Finding 8: a migration may not change an id, on a file or a database
    @Test func migrationThatChangesAnIDFails() async throws {
        for useDatabase in [false, true] {
            let location = tempLocation()
            try await (useDatabase ? database(Job.self, location) : fileService(Job.self, location)).save(Job(id: 1, title: "a"))
            let renumbered = useDatabase ? database(Renumbered.self, location) : fileService(Renumbered.self, location)
            await #expect(throws: SnappyError.migrationFailed(1)) { try await renumbered.fetchAll() }
        }
    }

    // Finding 10: keys go only after the files did, so a failed wipe never strands ciphertext without its key
    @Test func wipeKeepsKeysWhenFilesRemain() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let locked = parent.appendingPathComponent("SnappyDB")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("Note.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
        var keysDeleted = false
        #expect(throws: (any Error).self) { try Wipe.run(folders: [locked], userDefaults: [], wipes: WipeCounter()) { keysDeleted = true } }
        #expect(!keysDeleted)
    }

    // Finding 13: the same objects always give the same bytes, in id order, matching an empty query
    @Test func fileBytesAreInIDOrder() async throws {
        let first = tempLocation(), second = tempLocation()
        let objects = (1...20).map { Plain(id: String(format: "%02d", $0)) }
        try await fileService(Plain.self, first).save(objects)
        try await fileService(Plain.self, second).save(objects.reversed())
        let bytes = try Data(contentsOf: first.url().appendingPathComponent("Plain.json"))
        #expect(bytes == (try Data(contentsOf: second.url().appendingPathComponent("Plain.json"))))
        let service = fileService(Plain.self, first)
        #expect(try await service.fetchAll() == objects)
        #expect(try await service.fetch(Query()) == objects)
    }

    @Test func replaceMakesTheCollectionExactlyThis() async throws {
        for useDatabase in [false, true] {
            let location = tempLocation()
            let service = useDatabase ? database(Note.self, location) : makeService(location)
            try await service.save([Note(title: "a"), Note(title: "b")])
            let fresh = [Note(title: "c")]
            try await service.replace(with: fresh)
            #expect(try await service.fetchAll() == fresh)
        }
    }

    @Test func invalidStorageNameIsRefused() async throws {
        struct Slashed: Storable {
            static let storageName = "a/b"
            var id = UUID()
        }
        await #expect(throws: SnappyError.invalidName) { try await Service<Slashed>(location: tempLocation()).fetchAll() }
    }

    // Where macOS lets any process write group containers, as on CI runners with privacy protections relaxed, there is no refusal to turn into the error
    @Test(.enabled(if: groupContainersAreProtected(), "this machine lets a process without the capability write group containers"))
    func appGroupWithoutTheCapabilityThrows() async throws {
        let service = Service<Note>(location: .appGroup("group.snappydb.missing"))
        await #expect(throws: SnappyError.appGroupUnavailable) { try await service.fetchAll() }
    }

    // App groups: a write another process made is read again before the next read
    @Test func sharedFileReadsAnotherProcessWrite() async throws {
        let location = tempLocation()
        func process() -> FileCollection<Note> {
            let files = FileStore(directory: { try location.url() }, crypt: nil, backupEnabled: false, coordinated: true)
            return FileCollection(files: files, shared: true, wipes: WipeCounter())
        }
        let app = process(), widget = process()
        let a = Note(title: "a"), b = Note(title: "b")
        try app.save([a])
        try widget.save([b])
        #expect(try app.fetchAll() == [a, b])
        try app.delete([a.id])
        #expect(try widget.fetchAll() == [b])
    }

    // Finding 11: a permission error from a protected folder reads as a locked device
    @Test func protectedFolderErrorIsDeviceLocked() {
        let error = CocoaError(.fileWriteNoPermission, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        #expect(SnappyError.lockedIfProtected(error, dataProtection: true) as? SnappyError == .deviceLocked)
        #expect(SnappyError.lockedIfProtected(error, dataProtection: false) as? SnappyError == nil)
    }
}

// MARK: - Coexistence

@Suite struct CoexistenceTests {

    @Test func valueAndCollectionWithOneNameDontClash() async throws {
        let location = tempLocation()
        let notes = makeService(location)
        try await notes.save(Note(title: "a"))
        let value = makeValue(Settings.self, name: "Note", location: location)
        try await value.save(Settings(theme: "dark"))
        try await value.reset()
        #expect(try await notes.fetchAll().map(\.title) == ["a"])
    }

    @Test func movingToADatabaseKeepsTheData() async throws {
        let location = tempLocation()
        try await makeService(location).save([Note(title: "a"), Note(title: "b")])
        let moved = database(Note.self, location)
        #expect(try await moved.fetchAll().map(\.title) == ["a", "b"])
        #expect(!FileManager.default.fileExists(atPath: try folder(location).appendingPathComponent("Note.json").path))
    }

    @Test func movingBackToAFileKeepsTheData() async throws {
        let location = tempLocation()
        try await database(Note.self, location).save([Note(title: "a")])
        #expect(try await makeService(location).fetchAll().map(\.title) == ["a"])
        #expect(!FileManager.default.fileExists(atPath: try databaseURL(location).path))
    }

    @Test func localDataMovesIntoTheSupabaseQueue() async throws {
        let server = MockSupabase()
        let location = tempLocation()
        try await fileService(Job.self, location).save([Job(id: 1, title: "a"), Job(id: 2, title: "b")])
        let synced = synced(Job.self, server.connection(user: "ann"), cache: location)
        #expect(try await synced.pendingCount() == 2)
        try await synced.sync()
        #expect(server.rows(for: "ann").count == 2)
    }

    @Test func turningEncryptionOffConvertsAndDeletesTheKey() async throws {
        let location = tempLocation(), keys = MemoryKeyStore()
        let note = Note(title: "a")
        try await makeService(location, encrypted: true, keys: keys).save(note)
        #expect(Crypt.isEncrypted(try rawFile(location)))
        #expect(try await makeService(location, keys: keys).fetchAll() == [note])
        #expect(!Crypt.isEncrypted(try rawFile(location)))
        #expect(keys.data == nil)
    }

    @Test func turningBackupsOffRemovesTheBackup() async throws {
        let location = tempLocation()
        do {
            let service = makeService(location, backup: true)
            try await service.save(Note(title: "a"))
            try await service.save(Note(title: "b"))
        }
        #expect(FileManager.default.fileExists(atPath: try backupURL(location).path))
        try await makeService(location).save(Note(title: "c"))
        #expect(!FileManager.default.fileExists(atPath: try backupURL(location).path))
    }

    @Test func blobsMoveBetweenFolders() async throws {
        let location = tempLocation()
        let source = blobs(location, folder: "Cloud"), destination = blobs(location, folder: "Local")
        try await source.save(Data("1".utf8), named: "a.m4a")
        try await source.moveAll(to: destination)
        #expect(try await source.names().isEmpty)
        #expect(try await destination.load(named: "a.m4a") == Data("1".utf8))
    }
}

// MARK: - Group Containers

// False where a process without the App Groups capability can still create folders in a group container, so the refusal can't be tested
private func groupContainersAreProtected() -> Bool {
    guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.snappydb.probe") else { return true }
    do {
        try FileManager.default.createDirectory(at: container.appendingPathComponent("probe", isDirectory: true), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: container)
        return false
    } catch {
        return true
    }
}

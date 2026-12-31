import Foundation
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Helpers

// Keeps tests off the real Keychain unless they ask for it
final class MemoryKeyStore: KeyStore, @unchecked Sendable {
    var data: Data?
    var reads = 0
    var deletes = 0

    func read() throws -> Data? {
        reads += 1
        return data
    }

    func save(_ data: Data) throws {
        self.data = data
    }

    func delete() throws {
        deletes += 1
        data = nil
    }
}

// A thread of its own, so a blocked test never waits for a slot in a shared pool; the semaphore signals when it's done
@discardableResult
func onThread(_ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    Thread {
        body()
        done.signal()
    }.start()
    return done
}

func tempLocation() -> Location {
    .directory(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

func environment(keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared) -> Environment {
    var environment = Environment()
    environment.keyStore = { _, _ in keys }
    environment.wipes = wipes
    return environment
}

func makeService(_ location: Location, encrypted: Bool = false, backup: Bool = false, keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared) -> Service<Note> {
    Service<Note>(.file(encrypted: encrypted, backups: backup, accessGroup: nil), location: location, environment: environment(keys: keys, wipes: wipes))
}

func makeDatabase(_ location: Location, wipes: WipeCounter = .shared) -> Service<Note> {
    Service<Note>(.database, location: location, environment: environment(wipes: wipes))
}

func rawFile(_ location: Location) throws -> Data {
    try Data(contentsOf: location.url().appendingPathComponent("Note.json"))
}

func backupURL(_ location: Location) throws -> URL {
    try location.url().appendingPathComponent("Note.json.backup")
}

func databaseURL(_ location: Location, _ name: String = "Note") throws -> URL {
    try location.url().appendingPathComponent("\(name).sqlite")
}

// Waits for an async effect such as a stream's termination reaching the actor
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if await condition() { return true }
        await Task.yield()
    }
    return false
}

func database<T: Storable>(_ type: T.Type, _ location: Location, wipes: WipeCounter = WipeCounter()) -> Service<T> {
    Service<T>(.database, location: location, environment: environment(wipes: wipes))
}

func fileService<T: Storable>(_ type: T.Type, _ location: Location, encrypted: Bool = false, backup: Bool = false, keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared) -> Service<T> {
    Service<T>(.file(encrypted: encrypted, backups: backup, accessGroup: nil), location: location, environment: environment(keys: keys, wipes: wipes))
}

func blobs(_ location: Location, folder: String = "Recordings", encrypted: Bool = false, backup: Bool = false, keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared) -> BlobService {
    BlobService(folder: folder, files: BlobService.local(folder: folder, location: location, encrypted: encrypted, backups: backup, environment: environment(keys: keys, wipes: wipes)), wipes: wipes)
}

func makeValue<T: Codable & Sendable>(_ type: T.Type, name: String, location: Location, encrypted: Bool = false, backup: Bool = false, keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared) -> SingleValueService<T> {
    SingleValueService<T>(name: name, kind: .file(location: location, encrypted: encrypted, backups: backup), environment: environment(keys: keys, wipes: wipes))
}

func makeValue<T: Codable & Sendable>(_ type: T.Type, name: String, userDefaults: UserDefaults, encrypted: Bool = false, keys: any KeyStore = MemoryKeyStore(), wipes: WipeCounter = .shared, protectedData: @escaping () -> Bool = { true }) -> SingleValueService<T> {
    var environment = environment(keys: keys, wipes: wipes)
    environment.isProtectedDataAvailable = protectedData
    return SingleValueService<T>(name: name, kind: .defaults(suite: SingleValueService<T>.suiteID(userDefaults), encrypted: encrypted, accessGroup: nil), userDefaults: userDefaults, environment: environment)
}

func synced<T: Storable>(_ type: T.Type, _ connection: SupabaseConnection, cache: Location, wipes: WipeCounter = WipeCounter()) -> Service<T> {
    Service<T>(.remote(id: connection.url.absoluteString), location: cache, remote: SupabaseClient(connection: connection, collection: T.storageName), environment: environment(wipes: wipes))
}

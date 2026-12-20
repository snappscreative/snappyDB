import Foundation
import Synchronization

// MARK: - Remote

// A change pushed to the remote: the object's JSON, or nil for a delete
package struct RemoteChange: Sendable {
    package let id: String
    package let payload: Data?
}

// Rows with the position after the last one, and what the user may read when the remote says: the position is only good while that's the same
package struct RemotePage: Sendable {
    package let rows: [RemoteRow]
    package let cursor: String?
    package let access: String?

    package init(rows: [RemoteRow], cursor: String?, access: String? = nil) {
        self.rows = rows
        self.cursor = cursor
        self.access = access
    }
}

// A change the remote won't take, with its own row when the user may see one
package struct RemoteRefusal: Sendable {
    package let id: String
    package let error: SnappyError
    package let row: RemoteRow?

    package init(id: String, error: SnappyError, row: RemoteRow?) {
        self.id = id
        self.error = error
        self.row = row
    }
}

// The position isn't good any more: pull from the start
package struct AccessChanged: Error {
    package init() {}
}

// What a BaaS add-on provides: a few calls the sync engine runs; every failure is a SnappyError
package protocol RemoteSource: Sendable {
    // The current token and the user it belongs to; nil when signed out, notSignedIn for a token that names no user
    func signedIn() async throws -> (token: String, user: String)?
    // Returns what it refused. All or nothing throws the first refusal instead
    func push(_ changes: [RemoteChange], version: Int, allOrNothing: Bool) async throws -> [RemoteRefusal]
    // Changes after a position, oldest first
    func pull(after cursor: String?, access: String?, limit: Int) async throws -> RemotePage
    func query(_ query: CompiledQuery) async throws -> [RemoteRow]
    func count(_ query: CompiledQuery) async throws -> Int
}

// Where a read is answered from
package enum RemoteRead: Sendable {
    case remoteOnly
    case remoteFirst
    case cacheOnly
}

// MARK: - Collection

// One per stored file in the process, shared by every Service for it, so two never overwrite each other's writes and every change stream sees every change
package actor Collection<T: Storable> {

    // MARK: Private Properties
    private let backend: any StoreBackend<T>
    // Set together for a synced collection: the backend is the cache
    private let cache: DatabaseCollection<T>?
    private let remote: (any RemoteSource)?
    // Other backends' files for the same type, moved in once when this one has none
    private let movable: [any StoreBackend<T>]
    private var checkedMove = false
    private var syncing: Task<Void, Error>?
    private var remoteBusy = false
    private var remoteWaiters: [CheckedContinuation<Void, Never>] = []
    // A queued change the remote refused since the last sync, which tells the app
    private var refused: SnappyError?
    // The token last checked against the cache's owner, valid until the next wipe
    private var checked: (token: String, epoch: Int)?
    private let wipes: WipeCounter
    private let wipeObservation = UUID()
    private var observers: [UUID: (query: Query<T>?, continuation: AsyncStream<[T]>.Continuation)] = [:]
    private static var pageSize: Int { 500 }

    // MARK: Public Properties
    // Open change streams, for tests
    package var observerCount: Int { observers.count }

    // MARK: init
    package init(backend: any StoreBackend<T>, cache: DatabaseCollection<T>? = nil, remote: (any RemoteSource)? = nil, movable: [any StoreBackend<T>], wipes: WipeCounter) {
        self.backend = backend
        self.cache = cache
        self.remote = remote
        self.movable = movable
        self.wipes = wipes
        observeWipes()
    }

    deinit {
        wipes.stopObserving(wipeObservation)
        for observer in observers.values { observer.continuation.finish() }
    }

    // MARK: Local

    package func load() throws -> [T] {
        let all = try run { try backend.load() }
        notify()
        return all
    }

    package func fetchAll() throws -> [T] {
        try run { try backend.fetchAll() }
    }

    package func fetch(id: T.ID) throws -> T? {
        try run { try backend.fetch(id: id) }
    }

    package func fetch(_ query: Query<T>) throws -> [T] {
        try run { try backend.fetch(query) }
    }

    package func count(_ query: Query<T>) throws -> Int {
        try run { try backend.count(query) }
    }

    package func save(_ objects: [T]) throws {
        try run { try backend.save(objects) }
        notify()
    }

    package func delete(_ ids: [T.ID]) throws {
        try run { try backend.delete(ids) }
        notify()
    }

    package func replace(with objects: [T]) throws {
        try run { try backend.replace(with: objects) }
        notify()
    }

    // A file another backend left, not moved in yet, is part of the stored data. It goes without being read: a damaged one would otherwise block the move, and so the reset, for good
    package func reset() throws {
        try wipes.guarded(T.storageName, operation: #function) {
            for source in movable where try source.exists() { try source.removeFiles() }
            checkedMove = true
            try backend.reset()
        }
        notify()
    }

    // Nothing is reset unless every file was copied
    package func reset(keepingCopyIn folder: URL) throws -> [URL] {
        let copies = try wipes.guarded(T.storageName, operation: #function) {
            try FileOps.copy((movable.filter { try $0.exists() } + [backend]).flatMap { try $0.storedFiles() }, into: folder)
        }
        try reset()
        return copies
    }

    package func restoreBackup() throws {
        try run { try backend.restoreBackup() }
        notify()
    }

    package func restoreMigrationCopy() throws {
        try run { try backend.restoreMigrationCopy() }
        notify()
    }

    package func verify() throws {
        try run { try backend.verify() }
    }

    // A stream per caller: the objects now, then after every change and after a wipe; a failed read yields nothing and the error comes from your own calls
    package func changes(matching query: Query<T>?) async throws -> AsyncStream<[T]> {
        try await checkUser()
        let (stream, continuation) = AsyncStream.makeStream(of: [T].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stopObserving(id) }
        }
        observers[id] = (query, continuation)
        if let current = try? run(operation: "changes", { try query.map(backend.fetch) ?? backend.fetchAll() }) { continuation.yield(current) }
        return stream
    }

    // MARK: Remote

    // remoteOnly asks the remote or throws, remoteFirst falls back to the cache with the reason, cacheOnly never asks.
    // Without a remote the collection answers from its own storage, with no reason. Fetched rows are kept in the cache for the next offline read;
    // a queued object stands in for its row only while it still matches
    package func fetch(_ query: Query<T>, from read: RemoteRead) async throws -> (objects: [T], fromRemote: Bool, reason: SnappyError?) {
        guard let cache, let remote, read != .cacheOnly else { return (try fetch(query), false, nil) }
        let compiled = try CompiledQuery(query)
        defer { notify() }
        return try await oneRemoteCall { epoch in
            do {
                try await prepareRemote(epoch)
                let rows = try await remote.query(compiled)
                let objects = try run(issued: epoch) { try cache.applyRemote(rows, pull: nil, matching: compiled).objects }
                return (objects, true, nil)
            } catch let error as SnappyError where error.isRemote && read == .remoteFirst {
                SnappyEvent.send("fetch.cache", collection: T.storageName, error: error)
                return (try run(issued: epoch) { try cache.fetch(query) }, false, error)
            }
        }
    }

    // The same choice for a count, which ignores the query's limit and offset
    package func count(_ query: Query<T>, from read: RemoteRead) async throws -> (value: Int, fromRemote: Bool, reason: SnappyError?) {
        guard let cache, let remote, read != .cacheOnly else { return (try count(query), false, nil) }
        let compiled = try CompiledQuery(query)
        return try await oneRemoteCall { epoch in
            do {
                try await prepareRemote(epoch)
                return (try await remote.count(compiled), true, nil)
            } catch let error as SnappyError where error.isRemote && read == .remoteFirst {
                return (try run(issued: epoch) { try cache.count(query) }, false, error)
            }
        }
    }

    // Remote: queued changes go first, then these, and the cache changes only once the remote accepted them; an id saved again meanwhile keeps its newer queued object
    package func saveRemote(_ objects: [T]) async throws {
        guard let cache, let remote else { return try save(objects) }
        let changes = try objects.map { RemoteChange(id: try CompiledQuery.idText($0.id), payload: try JSONFile.encode($0)) }
        defer { notify() }
        try await oneRemoteCall { epoch in
            try await prepareRemote(epoch)
            _ = try await remote.push(changes, version: T.version, allOrNothing: true)
            try run(issued: epoch) { try cache.write(objects, queued: false, skippingQueued: true) }
        }
    }

    package func deleteRemote(_ ids: [T.ID]) async throws {
        guard let cache, let remote else { return try delete(ids) }
        let changes = try ids.map { RemoteChange(id: try CompiledQuery.idText($0), payload: nil) }
        defer { notify() }
        try await oneRemoteCall { epoch in
            try await prepareRemote(epoch)
            _ = try await remote.push(changes, version: T.version, allOrNothing: true)
            try run(issued: epoch) { try cache.remove(ids, queued: false, skippingQueued: true) }
        }
    }

    // Pushes queued changes, then pulls every change since the last sync, deletes included, so the cache mirrors the remote.
    // A sync already running is joined; without a remote there's nothing to sync
    package func sync() async throws {
        guard cache != nil else { return }
        if let syncing { return try await syncing.value }
        let task = Task { try await runSync() }
        syncing = task
        defer { syncing = nil }
        do {
            try await task.value
        } catch {
            SnappyEvent.send("sync.failed", collection: T.storageName, error: error)
            throw error
        }
    }

    // The cache belongs to the user who first synced it: another user's token is refused until a wipe, and a token that names no user is notSignedIn.
    // Signed out, the device's own data stays readable. A token already checked since the last wipe isn't checked again
    package func checkUser() async throws {
        guard let cache, let remote else { return }
        guard let (token, user) = try await remote.signedIn() else { return }
        let epoch = wipes.current
        if let checked, checked.token == token, checked.epoch == epoch { return }
        let owner = try run(issued: epoch) { try cache.syncValue("user") }
        if owner == nil { try run(issued: epoch) { try cache.setSyncValue("user", user) } }
        guard owner == nil || owner == user else { throw SnappyError.differentUser }
        checked = (token, epoch)
    }

    // The user the cache belongs to, for tests
    package func cacheOwner() throws -> String? {
        guard let cache else { return nil }
        return try run { try cache.syncValue("user") }
    }

    // Saves and deletes not on the remote yet
    package func pendingCount() throws -> Int {
        guard let cache else { return 0 }
        return try run { try cache.pendingCount() }
    }

    // MARK: Private

    // Every backend call runs here: waiting while a wipe runs, cancelled when a wipe finished since issued, and after moving in another backend's data once
    private func run<R>(issued: Int? = nil, operation: String = #function, _ body: () throws -> R) throws -> R {
        try wipes.guarded(T.storageName, issued: issued, operation: operation) {
            try moveInIfNeeded()
            return try body()
        }
    }

    // A type that moved to another backend keeps its data: when this backend has no file yet, the newest other backend's objects are imported
    // (queued for the remote when this is a cache), then every other backend's files and copies are removed. While a source is left nothing else runs,
    // so this backend is never written to before the move finished; a source left beside an existing file means the import finished and only removal is repeated
    private func moveInIfNeeded() throws {
        guard !checkedMove else { return }
        let sources = try movable.filter { try $0.exists() }
        if !sources.isEmpty {
            if try !backend.exists(), let newest = try sources.max(by: { try $0.modified() < $1.modified() }) {
                let objects = try newest.exportAll()
                try backend.importAll(objects, queued: cache != nil)
                SnappyEvent.send("moved", collection: T.storageName, details: ["count": String(objects.count)])
            }
            for source in sources { try source.removeFiles() }
        }
        checkedMove = true
    }

    // Remote calls run one at a time, in the order they came in, so an older push can never land after a newer one.
    // One issued before a wipe, or cancelled while waiting, gives up its turn without running
    private func oneRemoteCall<R>(_ body: (_ epoch: Int) async throws -> R) async throws -> R {
        let epoch = wipes.current
        if remoteBusy {
            await withCheckedContinuation { remoteWaiters.append($0) }
        } else {
            remoteBusy = true
        }
        defer {
            if remoteWaiters.isEmpty { remoteBusy = false } else { remoteWaiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        guard wipes.current == epoch else { throw CancellationError() }
        do {
            return try await body(epoch)
        } catch let error as SnappyError where error == .notMember || error == .pendingApproval {
            // Out of the space: the device keeps nothing of it
            if let cache {
                try run(issued: epoch) { try cache.forget() }
                notify()
            }
            throw error
        }
    }

    // The user check, then queued changes go first
    private func prepareRemote(_ epoch: Int) async throws {
        try await checkUser()
        try await push(epoch)
    }

    // Queued changes oldest first, a page a request; a change saved again meanwhile stays queued for the next push.
    // A page the remote refuses as older than its rows is sent again one change at a time, and the refused ones are held at this version,
    // so the rest still sync; after an app update raises the version they're pushed again and replace the remote row
    private func push(_ epoch: Int) async throws {
        guard let cache else { return }
        while true {
            let changes = try run(issued: epoch) { try cache.pending(limit: Self.pageSize, notHeldAt: T.version) }
            guard !changes.isEmpty else { return }
            do {
                try await push(changes, epoch)
            } catch let error as SnappyError where error.isNewerVersion {
                for change in changes {
                    do {
                        try await push([change], epoch)
                    } catch let error as SnappyError where error.isNewerVersion {
                        try run(issued: epoch) { try cache.hold(change, at: T.version, newer: error.version ?? T.version + 1) }
                    }
                }
            }
            guard changes.count == Self.pageSize else { return }
        }
    }

    // A space refuses one change at a time and takes the rest. A change that's only too old for a newer row is held like above, any other refusal is final:
    // left in the queue it would be refused again before every sync
    private func push(_ changes: [PendingChange], _ epoch: Int) async throws {
        guard let cache, let remote else { return }
        let list = try await remote.push(changes.map { RemoteChange(id: $0.id, payload: $0.data) }, version: T.version, allOrNothing: false)
        let refusals = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        try run(issued: epoch) {
            try cache.clearPending(changes.filter { refusals[$0.id] == nil })
            for change in changes {
                guard let refusal = refusals[change.id] else { continue }
                if refusal.error.isNewerVersion {
                    try cache.hold(change, at: T.version, newer: refusal.error.version ?? T.version + 1)
                } else {
                    try cache.undo(change, row: refusal.row)
                    refused = refusal.error
                    SnappyEvent.send("refused", collection: T.storageName, error: refusal.error)
                }
            }
        }
        if !refusals.isEmpty { notify() }
    }

    // Pulls page by page; a row from a newer app version stops the pull just before it, so it comes again after an update.
    // Streams hear about every page applied, even when a later one fails
    private func runSync() async throws {
        guard let cache else { return }
        defer { notify() }
        try await oneRemoteCall { epoch in
            try await prepareRemote(epoch)
            var pulled: Int?
            var fromStart = false
            while pulled == nil {
                do { pulled = try await pull(epoch, fromStart: fromStart) } catch is AccessChanged { fromStart = true }
            }
            SnappyEvent.send("sync", collection: T.storageName, details: ["pulled": String(pulled ?? 0)])
            if let error = refused {
                refused = nil
                throw error
            }
            if let held = try run(issued: epoch, { try cache.heldVersion(at: T.version) }) { throw SnappyError.newerVersion(held) }
        }
    }

    // From the start, the saved position stays as it was until everything came, so an interrupted pull begins again
    private func pull(_ epoch: Int, fromStart: Bool) async throws -> Int {
        guard let cache, let remote else { return 0 }
        var cursor = fromStart ? nil : try run(issued: epoch) { try cache.syncValue("cursor") }
        var access = fromStart ? nil : try run(issued: epoch) { try cache.syncValue("access") }
        var seen: Set<String> = []
        var pulled = 0
        while true {
            let page = try await remote.pull(after: cursor, access: access, limit: Self.pageSize)
            guard !page.rows.isEmpty else { break }
            let applied = try run(issued: epoch) { try cache.applyRemote(page.rows, pull: page.cursor, access: page.access, saving: !fromStart, matching: nil) }
            if let newer = applied.newer { throw SnappyError.newerVersion(newer) }
            if fromStart { seen.formUnion(page.rows.map(\.id)) }
            cursor = page.cursor
            access = page.access
            pulled += page.rows.count
            guard page.rows.count == Self.pageSize else { break }
        }
        if fromStart { try run(issued: epoch) { try cache.finishPull(seen: seen, cursor: cursor, access: access) } }
        return pulled
    }

    // Called once from init, after every property is set
    private nonisolated func observeWipes() {
        wipes.observe(wipeObservation) { [weak self] in
            Task { await self?.notify() }
        }
    }

    // Skipped without streams; streams without a query share one read, and a wipe reads the now empty store
    private func notify() {
        guard !observers.isEmpty else { return }
        var all: [T]?
        for observer in observers.values {
            let current: [T]?
            if let query = observer.query {
                current = try? run(operation: "changes") { try backend.fetch(query) }
            } else {
                if all == nil { all = try? run(operation: "changes") { try backend.fetchAll() } }
                current = all
            }
            if let current { observer.continuation.yield(current) }
        }
    }

    private func stopObserving(_ id: UUID) {
        observers[id] = nil
    }
}

// MARK: - Registry

// The open collection for each stored file, kept only while a Service uses it
package enum Registry {

    // MARK: Private Properties
    private struct Entry {
        weak var object: AnyObject?
        let signature: String
    }

    private static let entries = Mutex<[String: Entry]>([:])

    // MARK: Registry Operations

    // The collection already open for the key, or a new one; the same file opened with other options or another backend is misconfigured
    package static func shared<O: AnyObject>(key: String, signature: String, make: () -> O) -> Result<O, SnappyError> {
        entries.withLock { entries in
            if let entry = entries[key], let object = entry.object {
                guard entry.signature == signature, let typed = object as? O else {
                    return .failure(.misconfigured("\(key) is open as \(entry.signature), not \(signature)"))
                }
                return .success(typed)
            }
            let object = make()
            entries[key] = Entry(object: object, signature: signature)
            return .success(object)
        }
    }
}

// MARK: - Environment

// What tests replace: the wipe counter, the key store and the unlock check
package struct Environment: @unchecked Sendable {

    // MARK: Public Properties
    package var wipes: WipeCounter = .shared
    package var keyStore: (_ name: String, _ accessGroup: String?) -> any KeyStore = { Keychain(name: $0, accessGroup: $1) }
    package var isProtectedDataAvailable: () -> Bool = DefaultsStore.probeProtectedData

    // MARK: init
    package init() {}

    package static var live: Environment { Environment() }
}

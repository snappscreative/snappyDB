@_exported import SnappyDB
@_exported import SnappyDBAdvanced
import Foundation

// MARK: - SupabaseConnection

/// Where a Service syncs: the project's URL, its publishable key, and the signed-in user's access token from the app's own sign-in.
public struct SupabaseConnection: Sendable {

    // MARK: Public Properties
    public let url: URL
    public let apiKey: String
    public let table: String
    public let timeout: TimeInterval
    let accessToken: @Sendable () async throws -> String?
    let session: URLSession

    // MARK: init
    /// `accessToken` returns nil when nobody is signed in, otherwise a token that hasn't expired. It runs on every call, so keep it cheap. The table and its functions come from `supabase/schema.sql` in the repo.
    public init(url: URL, apiKey: String, table: String = "snappy_objects", timeout: TimeInterval = 15, accessToken: @escaping @Sendable () async throws -> String?) {
        self.init(url: url, apiKey: apiKey, table: table, timeout: timeout, session: .shared, accessToken: accessToken)
    }

    package init(url: URL, apiKey: String, table: String = "snappy_objects", timeout: TimeInterval = 15, session: URLSession, accessToken: @escaping @Sendable () async throws -> String?) {
        self.url = url
        self.apiKey = apiKey
        self.table = table
        self.timeout = timeout
        self.session = session
        self.accessToken = accessToken
    }
}

// MARK: - Policies

/// Where a read is answered from.
public enum ReadPolicy: Sendable {
    /// Supabase or an error, for screens that must be current, such as sign-in.
    case remoteOnly
    /// Supabase when it answers, otherwise the cache with the reason.
    case remoteFirst
    /// The cache alone, without asking Supabase.
    case cacheOnly
}

/// Where a write goes first.
public enum WritePolicy: Sendable {
    /// Supabase must take it, otherwise it throws and nothing changes on the device.
    case remote
    /// The cache now, Supabase at the next sync, remote read or remote write.
    case queued
}

// MARK: - Fetched

/// Objects with where they came from.
public struct Fetched<T: Storable>: Sendable {

    // MARK: Public Properties
    public enum Source: Sendable, Equatable {
        case remote
        /// Why Supabase didn't answer; nil when the policy asked for the cache, or the Service isn't synced.
        case cache(SnappyError?)
    }

    /// A count with where it came from.
    public struct Count: Sendable {
        public let value: Int
        public let source: Source
    }

    public let objects: [T]
    public let source: Source
}

// MARK: - Service

public extension Service {

    /// Synced with Supabase, with a SQLite cache on the device (`<storageName>.remote.sqlite` in the location) that answers when Supabase can't.
    /// The calls without a policy use the cache, and their saves and deletes are queued for the next sync. Local data of the same type moves in once and is queued for upload.
    /// The cache belongs to the first user who syncs it. Every call throws `differentUser` while another user's token is in use, so run `SnappyOperation.wipe()` at sign-out.
    init(supabase connection: SupabaseConnection, cache location: Location = .local) {
        self.init(.remote(id: connection.url.absoluteString + "#" + connection.table), location: location, remote: SupabaseClient(connection: connection, collection: T.storageName))
    }

    /// Shared with everyone in a `Space`, as the space's rules allow, with the same calls and a cache of its own on the device.
    /// A queued change the rules refuse is undone on the device, and the next `sync()` throws `notAllowed` or `refused` once.
    /// When the user is removed from the space, calls throw `notMember` and the cache is emptied. Local data of the same type is never moved in.
    init(space: Space, cache location: Location = .local) {
        self.init(.shared(id: space.connection.url.absoluteString, space: space.id), location: location, remote: SpaceClient(connection: space.connection, space: space.id, collection: T.storageName))
    }

    /// `remoteOnly` asks Supabase or throws, `remoteFirst` falls back to the cache with the reason, `cacheOnly` never asks.
    /// A Service that isn't synced answers from its own storage, as `.cache(nil)`. Fetched objects are kept in the cache for the next offline read; `sync()` makes it complete.
    func fetch(_ query: Query<T> = Query(), from policy: ReadPolicy) async throws -> Fetched<T> {
        let result = try await collection().fetch(query, from: policy.read)
        return Fetched(objects: result.objects, source: result.fromRemote ? .remote : .cache(result.reason))
    }

    /// The same choice for a count, which ignores the query's limit and offset.
    func count(_ query: Query<T> = Query(), from policy: ReadPolicy) async throws -> Fetched<T>.Count {
        let result = try await collection().count(query, from: policy.read)
        return Fetched<T>.Count(value: result.value, source: result.fromRemote ? .remote : .cache(result.reason))
    }

    /// `remote`: queued changes go first, then these, and the cache changes only once Supabase stored them. A newer app version's row throws `newerVersion` and changes nothing. `queued`: the cache now, Supabase later.
    func save(_ objects: [T], to policy: WritePolicy) async throws {
        switch policy {
        case .remote: try await collection().saveRemote(objects)
        case .queued: try await save(objects)
        }
    }

    func save(_ object: T, to policy: WritePolicy) async throws {
        try await save([object], to: policy)
    }

    func delete(_ objects: [T], to policy: WritePolicy) async throws {
        switch policy {
        case .remote: try await collection().deleteRemote(objects.map(\.id))
        case .queued: try await delete(objects)
        }
    }

    func delete(_ object: T, to policy: WritePolicy) async throws {
        try await delete([object], to: policy)
    }

    /// Pushes queued changes, then pulls every change since the last sync, deletes included, so the cache mirrors Supabase. A sync already running is joined.
    func sync() async throws {
        try await collection().sync()
    }

    /// Syncs now and then every few seconds until its task is cancelled, for a screen that has to stay current, such as a live score. Each sync is one small request when nothing changed.
    /// `onError` gets every failure, such as `unreachable` while offline or `notMember`; it goes on after each.
    func keepSynced(every interval: Duration = .seconds(10), onError: @Sendable (any Error) -> Void = { _ in }) async {
        while !Task.isCancelled {
            do { try await sync() } catch where !(error is CancellationError) { onError(error) } catch {}
            try? await Task.sleep(for: max(interval, .seconds(1)))
        }
    }

    /// Saves and deletes not in Supabase yet.
    func pendingCount() async throws -> Int {
        try await collection().pendingCount()
    }
}

// MARK: - ReadPolicy

private extension ReadPolicy {

    var read: RemoteRead {
        switch self {
        case .remoteOnly: return .remoteOnly
        case .remoteFirst: return .remoteFirst
        case .cacheOnly: return .cacheOnly
        }
    }
}

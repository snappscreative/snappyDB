import Foundation
import Synchronization
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - MockSupabase

// A Supabase stand-in for one test: the objects table, the snappy_pull/query/count functions and the events table,
// with Row Level Security by the bearer token and switchable failures. Each instance has its own host, so tests can run in parallel
final class MockSupabase: Sendable {

    // MARK: Public Properties
    enum Failure: Sendable {
        case offline
        case timeout
        case status(Int)
    }

    struct Row: Sendable {
        var user: String
        var collection: String
        var id: String
        var payload: Data?
        var version: Int
        var deleted: Bool
        var tick: Int
        var key: Int64
    }

    struct State: Sendable {
        var rows: [String: Row] = [:]
        var tick = 1000
        var nextKey: Int64 = 1
        var failure: Failure?
        var paths: [String] = []
        var events: [(body: Data, authorized: Bool)] = []
        var horizon: Int?
        var gates: [(path: String, entered: DispatchSemaphore, release: DispatchSemaphore)] = []
    }

    // A space, when the test has one
    let space: MockSpace?
    let host = "mock-\(UUID().uuidString.lowercased()).test"
    let state = Mutex(State())

    // MARK: Private Properties
    private static let servers = Mutex<[String: MockSupabase]>([:])

    // MARK: init
    init(space: MockSpace? = nil) {
        self.space = space
        MockSupabase.servers.withLock { $0[host] = self }
    }

    // MARK: Helpers

    // A connection signed in as user, or signed out with nil
    func connection(user: String?) -> SupabaseConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockSupabaseProtocol.self]
        let token = user.map(MockSupabase.token)
        return SupabaseConnection(url: URL(string: "https://\(host)")!, apiKey: "publishable", session: URLSession(configuration: configuration)) { token }
    }

    // A JWT whose sub claim is the user, unsigned, as the client only reads it
    static func token(_ user: String) -> String {
        let claims = try! JSONSerialization.data(withJSONObject: ["sub": user])
        let body = claims.base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "eyJhbGciOiJub25lIn0.\(body).signature"
    }

    // The next request to the path waits until the test releases it; entered signals once it is waiting
    func hold(_ path: String) -> (entered: DispatchSemaphore, release: DispatchSemaphore) {
        let gate = (path: path, entered: DispatchSemaphore(value: 0), release: DispatchSemaphore(value: 0))
        state.withLock { $0.gates.append(gate) }
        return (gate.entered, gate.release)
    }

    // A transaction still running holds rows back from pulls until it ends, as the xmin horizon does
    func holdPulls(below tick: Int?) {
        state.withLock { $0.horizon = tick }
    }

    func fail(_ failure: Failure?) {
        state.withLock { $0.failure = failure }
    }

    var requests: [String] { state.withLock { $0.paths } }

    // Rows as Supabase holds them, deletes included
    func rows(for user: String) -> [Row] {
        state.withLock { $0.rows.values.filter { $0.user == user }.sorted { $0.key < $1.key } }
    }

    // Writes a row as another device or an older app would
    func insert(user: String, collection: String, id: String, payload: String, version: Int) {
        state.withLock { state in
            state.tick += 1
            let key = state.nextKey
            state.nextKey += 1
            state.rows["\(user)|\(collection)|\(id)"] = Row(user: user, collection: collection, id: id, payload: Data(payload.utf8), version: version, deleted: false, tick: state.tick, key: key)
        }
    }

    // MARK: Handling

    // Every row written by one request shares a time, as rows in one Postgres transaction can
    func handle(_ request: URLRequest, body: Data) -> Result<(Int, Data), URLError> {
        let path = request.url?.path ?? ""
        let (failure, gate) = state.withLock { state -> (Failure?, (path: String, entered: DispatchSemaphore, release: DispatchSemaphore)?) in
            state.paths.append(path)
            guard let index = state.gates.firstIndex(where: { $0.path == path }) else { return (state.failure, nil) }
            return (state.failure, state.gates.remove(at: index))
        }
        if let gate {
            gate.entered.signal()
            gate.release.wait()
        }
        switch failure {
        case .offline: return .failure(URLError(.notConnectedToInternet))
        case .timeout: return .failure(URLError(.timedOut))
        case .status(let code): return .success((code, Data(#"{"message":"mock failure"}"#.utf8)))
        case nil: break
        }
        let bearer = request.value(forHTTPHeaderField: "Authorization").flatMap { SupabaseAPI.subject(of: String($0.dropFirst("Bearer ".count))) }
        if path == "/rest/v1/snappy_events" {
            state.withLock { $0.events.append((body, bearer != nil)) }
            return .success((201, Data()))
        }
        guard let user = bearer else { return .success((401, Data(#"{"message":"JWT required"}"#.utf8))) }
        let json = (try? JSONSerialization.jsonObject(with: body)) ?? [:]
        if let space, path.hasPrefix("/rest/v1/rpc/snappy_space_") { return .success(space.answer(String(path.dropFirst("/rest/v1/rpc/".count)), json as? [String: Any] ?? [:], user: user)) }
        switch path {
        case "/rest/v1/snappy_objects": return .success(upsert(json as? [[String: Any]] ?? [], user: user))
        case "/rest/v1/rpc/snappy_pull": return .success((200, pull(json as? [String: Any] ?? [:], user: user)))
        case "/rest/v1/rpc/snappy_query": return .success((200, query(json as? [String: Any] ?? [:], user: user, counting: false)))
        case "/rest/v1/rpc/snappy_count": return .success((200, query(json as? [String: Any] ?? [:], user: user, counting: true)))
        default: return .success((404, Data()))
        }
    }

    // MARK: Private

    // One statement, as Postgres runs it: the schema's trigger refuses an older app version over a newer row, and then nothing in the request is written
    private func upsert(_ rows: [[String: Any]], user: String) -> (Int, Data) {
        state.withLock { state in
            for row in rows {
                let name = "\(user)|\(row["collection"] as! String)|\(row["id"] as! String)"
                if let old = state.rows[name], (row["version"] as! Int) < old.version {
                    return (400, Data(#"{"code":"P0001","message":"snappy_newer_version","details":"\#(old.version)"}"#.utf8))
                }
            }
            state.tick += 1
            for row in rows {
                let collection = row["collection"] as! String, id = row["id"] as! String
                let name = "\(user)|\(collection)|\(id)"
                let payload = (row["payload"] is NSNull) ? nil : try! JSONSerialization.data(withJSONObject: row["payload"]!)
                let key = state.rows[name]?.key ?? state.nextKey
                if state.rows[name] == nil { state.nextKey += 1 }
                state.rows[name] = Row(user: user, collection: collection, id: id, payload: payload, version: row["version"] as! Int, deleted: row["deleted"] as! Bool, tick: state.tick, key: key)
            }
            return (201, Data())
        }
    }

    private func pull(_ parameters: [String: Any], user: String) -> Data {
        let collection = parameters["p_collection"] as! String
        let after = (parameters["p_after_xid"] as? String).flatMap(Int.init) ?? Int.min
        let afterKey = (parameters["p_after_key"] as? NSNumber)?.int64Value ?? 0
        let limit = parameters["p_limit"] as? Int ?? 500
        let (rows, horizon) = state.withLock { ($0.rows.values, $0.horizon ?? Int.max) }
        let filtered = rows
            .filter { $0.user == user && $0.collection == collection && $0.tick < horizon && ($0.tick, $0.key) > (after, afterKey) }
            .sorted { ($0.tick, $0.key) < ($1.tick, $1.key) }
            .prefix(limit)
        return encode(Array(filtered))
    }

    // The device's own rules stand in for the SQL function here; the SQL itself is checked against Postgres
    private func query(_ parameters: [String: Any], user: String, counting: Bool) -> Data {
        let collection = parameters["p_collection"] as! String
        let conditions = (parameters["p_conditions"] as? [[String: Any]] ?? []).map { condition in
            CompiledQuery.Condition(path: condition["path"] as! [String], comparison: MockSupabase.comparison(condition["op"] as! String), value: Scalar(json: condition["value"]))
        }
        let sorts = (parameters["p_sorts"] as? [[String: Any]] ?? []).map { ($0["path"] as! [String], ($0["desc"] as! Bool) ? SortOrder.reverse : .forward) }
        let compiled = CompiledQuery(conditions: conditions, sorts: sorts, maxCount: parameters["p_limit"] as? Int, skipped: parameters["p_offset"] as? Int ?? 0)
        let matching = state.withLock { $0.rows.values }
            .filter { $0.user == user && $0.collection == collection && !$0.deleted }
            .compactMap { row -> (Row, [String: Any])? in
                guard let object = row.payload.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }), compiled.matches(object) else { return nil }
                return (row, object)
            }
        if counting { return Data(String(matching.count).utf8) }
        let sorted = matching.sorted { lhs, rhs in
            for sort in compiled.sorts {
                let order = Scalar.compare(CompiledQuery.value(at: sort.path, in: lhs.1), CompiledQuery.value(at: sort.path, in: rhs.1))
                guard order == .orderedSame else { return sort.order == .forward ? order == .orderedAscending : order == .orderedDescending }
            }
            let byValue = Scalar.compare(CompiledQuery.idValue(lhs.0.id), CompiledQuery.idValue(rhs.0.id))
            return byValue == .orderedSame ? Scalar.bytes(lhs.0.id, rhs.0.id) == .orderedAscending : byValue == .orderedAscending
        }
        let page = sorted.dropFirst(compiled.skipped)
        return encode((compiled.maxCount.map { Array(page.prefix($0)) } ?? Array(page)).map(\.0))
    }

    private func encode(_ rows: [Row]) -> Data {
        let json: [[String: Any]] = rows.map { row in
            ["id": row.id, "collection": row.collection, "version": row.version, "deleted": row.deleted,
             "payload": row.payload.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull(),
             "xid": String(row.tick), "row_key": row.key]
        }
        return try! JSONSerialization.data(withJSONObject: json)
    }

    private static func comparison(_ op: String) -> Comparison {
        switch op {
        case "eq": return .equals
        case "ne": return .notEquals
        case "lt": return .lessThan
        case "le": return .lessThanOrEqual
        case "gt": return .greaterThan
        case "ge": return .greaterThanOrEqual
        default: return .contains
        }
    }
}

// MARK: - MockSupabaseProtocol

final class MockSupabaseProtocol: URLProtocol, @unchecked Sendable {

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = MockSupabase.lookup(request.url?.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch server.handle(request, body: MockSupabaseProtocol.body(of: request)) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let (status, data)):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    // URLSession hands a body over as a stream
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

extension MockSupabase {
    static func lookup(_ host: String?) -> MockSupabase? {
        guard let host else { return nil }
        return servers.withLock { $0[host] }
    }
}

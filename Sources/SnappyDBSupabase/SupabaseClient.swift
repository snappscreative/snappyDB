import Foundation
import SnappyDB

// MARK: - SupabaseAPI

// Calls to one project over URLSession; every failure becomes a SnappyError
package struct SupabaseAPI: Sendable {

    // MARK: Public Properties
    package let connection: SupabaseConnection

    // MARK: init
    package init(connection: SupabaseConnection) {
        self.connection = connection
    }

    // MARK: Requests

    // The access token and its subject; nil when nobody is signed in, notSignedIn for a token that isn't a JWT naming a user
    package func signedIn() async throws -> (token: String, user: String)? {
        guard let token = try await connection.accessToken() else { return nil }
        guard let user = SupabaseAPI.subject(of: token) else { throw SnappyError.notSignedIn }
        return (token, user)
    }

    @discardableResult
    func rpc(_ function: String, _ parameters: [String: Any] = [:]) async throws -> Data {
        try await rpc(function, body: JSONSerialization.data(withJSONObject: parameters))
    }

    func rpc(_ function: String, body: Data) async throws -> Data {
        try await send(path: "rest/v1/rpc/\(function)", body: body)
    }

    func rows(_ function: String, _ parameters: [String: Any] = [:]) async throws -> [[String: Any]] {
        try SupabaseAPI.rows(from: await rpc(function, parameters))
    }

    func count(_ function: String, _ parameters: [String: Any]) async throws -> Int {
        guard let count = try await SupabaseAPI.value(rpc(function, parameters)) as? NSNumber else { throw SnappyError.httpStatus(200, message: "the count wasn't a number") }
        return count.intValue
    }

    // Signed in sends the user's token, so Row Level Security sees the user; nil from the app means nobody is signed in
    func send(path: String, query: [URLQueryItem] = [], body: Data, prefer: String? = nil, signedIn: Bool = true) async throws -> Data {
        var components = URLComponents(url: connection.url.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw SnappyError.unreachable }
        var request = URLRequest(url: url, timeoutInterval: connection.timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(connection.apiKey, forHTTPHeaderField: "apikey")
        if let prefer { request.setValue(prefer, forHTTPHeaderField: "Prefer") }
        if signedIn {
            guard let token = try await connection.accessToken() else { throw SnappyError.notSignedIn }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await connection.session.data(for: request)
        } catch let error as URLError {
            throw SupabaseAPI.failure(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            guard status != 401 else { throw SnappyError.notSignedIn }
            let body = SupabaseAPI.value(data) as? [String: Any]
            let message = body?["message"] as? String
            if let message, message.hasPrefix("snappy_"), let refusal = SupabaseAPI.refusal(String(message.dropFirst("snappy_".count)), detail: body?["details"] as? String) { throw refusal }
            throw SnappyError.httpStatus(status, message: message)
        }
        return data
    }

    // MARK: Answers

    // What the schema's functions and triggers raise
    static func refusal(_ reason: String?, detail: String?) -> (any Error)? {
        switch reason {
        case "newer_version": return SnappyError.newerVersion(detail.flatMap { Int($0) } ?? 0)
        case "access_changed": return AccessChanged()
        case "not_member": return SnappyError.notMember
        case "pending": return SnappyError.pendingApproval
        case "not_allowed": return SnappyError.notAllowed
        case "no_rule": return SnappyError.notAllowed(reason: "it has no rule for the collection \(detail ?? "")")
        case "bad_id": return SnappyError.notAllowed(reason: "the object's id isn't its parentID and the member's id")
        case "refused": return SnappyError.refused(reason: detail)
        case "wrong_code": return SnappyError.wrongCode
        case "name_required": return SnappyError.nameRequired
        case "last_admin": return SnappyError.lastAdmin
        case "code_taken": return SnappyError.codeTaken
        case "bad_code": return SnappyError.codeTooShort
        default: return nil
        }
    }

    static func value(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    }

    static func rows(from data: Data) throws -> [[String: Any]] {
        guard let rows = value(data) as? [[String: Any]] else { throw SnappyError.httpStatus(200, message: "the response wasn't a list of rows") }
        return rows
    }

    // A deleted row has no payload
    static func remoteRow(_ row: [String: Any], position: String? = nil) throws -> RemoteRow {
        guard let id = row["id"] as? String, let version = (row["version"] as? NSNumber)?.intValue else { throw SnappyError.httpStatus(200, message: "a row had no id or version") }
        let deleted = row["deleted"] as? Bool ?? false
        let payload = deleted ? nil : try row["payload"].flatMap { $0 is NSNull ? nil : try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
        return RemoteRow(id: id, payload: payload, version: version, position: position)
    }

    static func page(_ rows: [[String: Any]], after cursor: String?) throws -> RemotePage {
        let read = try rows.map { row in
            guard let xid = (row["xid"] as? String) ?? (row["xid"] as? NSNumber)?.stringValue, let key = (row["row_key"] as? NSNumber)?.int64Value else { throw SnappyError.httpStatus(200, message: "the pull returned a row without a position") }
            return try remoteRow(row, position: "\(xid) \(key)")
        }
        return RemotePage(rows: read, cursor: read.last?.position ?? cursor, access: rows.last?["access"] as? String)
    }

    // The last pulled row's transaction id and row number, stored in the cache as "xid key"
    static func position(_ cursor: String?) -> [String: Any] {
        let parts = (cursor ?? "").split(separator: " ")
        guard parts.count == 2, UInt64(parts[0]) != nil, let key = Int64(parts[1]) else { return ["p_after_xid": NSNull(), "p_after_key": 0] }
        return ["p_after_xid": String(parts[0]), "p_after_key": key]
    }

    static func conditions(_ query: CompiledQuery) -> [String: Any] {
        ["p_conditions": query.remoteConditions]
    }

    static func query(_ query: CompiledQuery) -> [String: Any] {
        ["p_conditions": query.remoteConditions, "p_sorts": query.remoteSorts, "p_offset": query.skipped, "p_limit": query.maxCount ?? NSNull()]
    }

    static func quoted(_ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), as: UTF8.self)
    }

    // A JSON list with each change's fields, then its payload spliced in as the bytes it was stored as, without parsing it again
    static func list(_ changes: [RemoteChange], fields: (RemoteChange) throws -> String) rethrows -> Data {
        var body = Data("[".utf8)
        for (index, change) in changes.enumerated() {
            if index > 0 { body.append(Data(",".utf8)) }
            body.append(Data("{\(try fields(change)),\"payload\":".utf8))
            body.append(change.payload ?? Data("null".utf8))
            body.append(Data("}".utf8))
        }
        body.append(Data("]".utf8))
        return body
    }

    // Cancelling the task stays a cancellation; anything else on the way counts as unreachable
    package static func failure(_ error: URLError) -> Error {
        switch error.code {
        case .cancelled: return CancellationError()
        case .timedOut: return SnappyError.timedOut
        default: return SnappyError.unreachable
        }
    }

    // The sub claim from the JWT's middle part, base64url without padding
    package static func subject(of token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), let claims = value(data) as? [String: Any] else { return nil }
        return claims["sub"] as? String
    }
}

// MARK: - SupabaseClient

// A user's own rows, in the table from schema.sql
package struct SupabaseClient: RemoteSource {

    // MARK: Private Properties
    private let api: SupabaseAPI
    private let collection: String

    // MARK: init
    package init(connection: SupabaseConnection, collection: String) {
        self.api = SupabaseAPI(connection: connection)
        self.collection = collection
    }

    // MARK: RemoteSource

    package func signedIn() async throws -> (token: String, user: String)? {
        try await api.signedIn()
    }

    // Upserts objects and deletes as one request; deletes stay on the server as markers so other devices learn of them
    package func push(_ changes: [RemoteChange], version: Int, allOrNothing: Bool) async throws -> [RemoteRefusal] {
        let name = try SupabaseAPI.quoted(collection)
        let body = try SupabaseAPI.list(changes) { "\"collection\":\(name),\"id\":\(try SupabaseAPI.quoted($0.id)),\"version\":\(version),\"deleted\":\($0.payload == nil)" }
        _ = try await api.send(path: "rest/v1/\(api.connection.table)", query: [URLQueryItem(name: "on_conflict", value: "user_id,collection,id")], body: body, prefer: "resolution=merge-duplicates,missing=default,return=minimal")
        return []
    }

    // Only from transactions that can no longer commit behind the position
    package func pull(after cursor: String?, access: String?, limit: Int) async throws -> RemotePage {
        try SupabaseAPI.page(await api.rows("snappy_pull", scope(SupabaseAPI.position(cursor), ["p_limit": limit])), after: cursor)
    }

    // The query run by the snappy_query function, with the same rules as the device
    package func query(_ query: CompiledQuery) async throws -> [RemoteRow] {
        try await api.rows("snappy_query", scope(SupabaseAPI.query(query))).map { try SupabaseAPI.remoteRow($0) }
    }

    package func count(_ query: CompiledQuery) async throws -> Int {
        try await api.count("snappy_count", scope(SupabaseAPI.conditions(query)))
    }

    // MARK: Private

    private func scope(_ parameters: [String: Any]...) -> [String: Any] {
        parameters.reduce(into: ["p_collection": collection]) { $0.merge($1) { _, new in new } }
    }
}

// MARK: - SpaceClient

// A space's rows, through the functions from spaces.sql
package struct SpaceClient: RemoteSource {

    // MARK: Private Properties
    private let api: SupabaseAPI
    private let space: String
    private let collection: String

    // MARK: init
    package init(connection: SupabaseConnection, space: String, collection: String) {
        self.api = SupabaseAPI(connection: connection)
        self.space = space
        self.collection = collection
    }

    // MARK: RemoteSource

    package func signedIn() async throws -> (token: String, user: String)? {
        try await api.signedIn()
    }

    package func push(_ changes: [RemoteChange], version: Int, allOrNothing: Bool) async throws -> [RemoteRefusal] {
        var body = Data("{\"p_space\":\(try SupabaseAPI.quoted(space)),\"p_collection\":\(try SupabaseAPI.quoted(collection)),\"p_version\":\(version),\"p_atomic\":\(allOrNothing),\"p_changes\":".utf8)
        body.append(try SupabaseAPI.list(changes) { "\"id\":\(try SupabaseAPI.quoted($0.id))" })
        body.append(Data("}".utf8))
        return try SupabaseAPI.rows(from: await api.rpc("snappy_space_save", body: body)).map { row in
            let reason = row["reason"] as? String
            let detail = reason == "newer_version" ? (row["version"] as? NSNumber)?.stringValue : row["message"] as? String
            let error = SupabaseAPI.refusal(reason, detail: detail) as? SnappyError ?? .notAllowed(reason: reason)
            return RemoteRefusal(id: row["id"] as? String ?? "", error: error, row: row["found"] as? Bool == true ? try SupabaseAPI.remoteRow(row) : nil)
        }
    }

    package func pull(after cursor: String?, access: String?, limit: Int) async throws -> RemotePage {
        try SupabaseAPI.page(await api.rows("snappy_space_pull", scope(SupabaseAPI.position(cursor), ["p_access": access ?? NSNull(), "p_limit": limit])), after: cursor)
    }

    package func query(_ query: CompiledQuery) async throws -> [RemoteRow] {
        try await api.rows("snappy_space_query", scope(SupabaseAPI.query(query))).map { try SupabaseAPI.remoteRow($0) }
    }

    package func count(_ query: CompiledQuery) async throws -> Int {
        try await api.count("snappy_space_count", scope(SupabaseAPI.conditions(query)))
    }

    // MARK: Private

    private func scope(_ parameters: [String: Any]...) -> [String: Any] {
        parameters.reduce(into: ["p_space": space, "p_collection": collection]) { $0.merge($1) { _, new in new } }
    }
}

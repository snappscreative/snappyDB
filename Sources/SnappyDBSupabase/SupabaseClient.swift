import Foundation
import SnappyDB

// MARK: - SupabaseClient

// The few REST calls a synced Service needs, over URLSession; every failure becomes a SnappyError
package struct SupabaseClient: RemoteSource {

    // MARK: Public Properties
    package let connection: SupabaseConnection
    package let collection: String

    // MARK: init
    package init(connection: SupabaseConnection, collection: String) {
        self.connection = connection
        self.collection = collection
    }

    // MARK: Requests

    // The access token and its subject; nil when nobody is signed in, notSignedIn for a token that isn't a JWT naming a user
    package func signedIn() async throws -> (token: String, user: String)? {
        guard let token = try await connection.accessToken() else { return nil }
        guard let user = SupabaseClient.subject(of: token) else { throw SnappyError.notSignedIn }
        return (token, user)
    }

    // Upserts objects and deletes as one request; deletes stay on the server as markers so other devices learn of them.
    // Each payload is spliced in as the bytes it was stored as, without parsing it again
    package func push(_ changes: [RemoteChange], version: Int) async throws {
        var body = Data("[".utf8)
        for (index, change) in changes.enumerated() {
            if index > 0 { body.append(Data(",".utf8)) }
            body.append(Data("{\"collection\":\(try quoted(collection)),\"id\":\(try quoted(change.id)),\"version\":\(version),\"deleted\":\(change.payload == nil),\"payload\":".utf8))
            body.append(change.payload ?? Data("null".utf8))
            body.append(Data("}".utf8))
        }
        body.append(Data("]".utf8))
        _ = try await send(path: "rest/v1/\(connection.table)", query: [URLQueryItem(name: "on_conflict", value: "user_id,collection,id")], body: body, prefer: "resolution=merge-duplicates,missing=default,return=minimal")
    }

    // Changes after a position, oldest first, only from transactions that can no longer commit behind it
    package func pull(after cursor: String?, limit: Int) async throws -> (rows: [RemoteRow], cursor: String?) {
        var parameters: [String: Any] = ["p_collection": collection, "p_limit": limit]
        let position = cursor.flatMap(Position.init)
        parameters["p_after_xid"] = position?.xid ?? NSNull()
        parameters["p_after_key"] = position?.key ?? 0
        let data = try await rpc("snappy_pull", body(parameters))
        var last: Position?
        let rows = try rows(from: data).map { row in
            guard let xid = (row["xid"] as? String) ?? (row["xid"] as? NSNumber)?.stringValue, let key = (row["row_key"] as? NSNumber)?.int64Value else { throw SnappyError.httpStatus(200, message: "the pull returned a row without a position") }
            let position = Position(xid: xid, key: key)
            last = position
            return try remoteRow(row, position: position.text)
        }
        return (rows, last?.text ?? cursor)
    }

    // The query run by the snappy_query function, with the same rules as the device
    package func query(_ query: CompiledQuery) async throws -> [RemoteRow] {
        var parameters: [String: Any] = ["p_collection": collection, "p_conditions": query.remoteConditions, "p_sorts": query.remoteSorts, "p_offset": query.skipped]
        parameters["p_limit"] = query.maxCount ?? NSNull()
        let data = try await rpc("snappy_query", body(parameters))
        return try rows(from: data).map { try remoteRow($0) }
    }

    package func count(_ query: CompiledQuery) async throws -> Int {
        let data = try await rpc("snappy_count", body(["p_collection": collection, "p_conditions": query.remoteConditions]))
        guard let count = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) as? NSNumber else { throw SnappyError.httpStatus(200, message: "the count wasn't a number") }
        return count.intValue
    }

    // An event row, sent with the publishable key alone so it carries no user
    package func insertEvent(_ body: Data, table: String) async throws {
        _ = try await send(path: "rest/v1/\(table)", query: [], body: body, prefer: "return=minimal", signedIn: false)
    }

    // MARK: Position

    // The last pulled row's transaction id and row number, stored in the cache as "xid key"
    struct Position {
        let xid: String
        let key: Int64

        init(xid: String, key: Int64) {
            self.xid = xid
            self.key = key
        }

        init?(_ text: String) {
            let parts = text.split(separator: " ")
            guard parts.count == 2, UInt64(parts[0]) != nil, let key = Int64(parts[1]) else { return nil }
            self.xid = String(parts[0])
            self.key = key
        }

        var text: String { "\(xid) \(key)" }
    }

    // MARK: Private

    private func rpc(_ function: String, _ body: Data) async throws -> Data {
        try await send(path: "rest/v1/rpc/\(function)", query: [], body: body, prefer: nil)
    }

    private func body(_ parameters: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: parameters)
    }

    private func quoted(_ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), as: UTF8.self)
    }

    private func rows(from data: Data) throws -> [[String: Any]] {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { throw SnappyError.httpStatus(200, message: "the response wasn't a list of rows") }
        return rows
    }

    // A deleted row has no payload
    private func remoteRow(_ row: [String: Any], position: String? = nil) throws -> RemoteRow {
        guard let id = row["id"] as? String, let version = (row["version"] as? NSNumber)?.intValue else { throw SnappyError.httpStatus(200, message: "a row had no id or version") }
        let deleted = row["deleted"] as? Bool ?? false
        let payload = deleted ? nil : try row["payload"].flatMap { $0 is NSNull ? nil : try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
        return RemoteRow(id: id, payload: payload, version: version, position: position)
    }

    // Signed in sends the user's token, so Row Level Security sees the user; nil from the app means nobody is signed in
    private func send(path: String, query: [URLQueryItem], body: Data, prefer: String?, signedIn: Bool = true) async throws -> Data {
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
            throw SupabaseClient.failure(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            guard status != 401 else { throw SnappyError.notSignedIn }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            // The schema's trigger refuses a write from an older app version over a newer row
            if body?["message"] as? String == "snappy_newer_version" {
                throw SnappyError.newerVersion(Int(body?["details"] as? String ?? "") ?? 0)
            }
            throw SnappyError.httpStatus(status, message: body?["message"] as? String)
        }
        return data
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
        guard let data = Data(base64Encoded: base64), let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return claims["sub"] as? String
    }
}

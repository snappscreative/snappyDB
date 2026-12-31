import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBSupabase

// MARK: - MockSpace

// One space as spaces.sql keeps it. The SQL is tested against Postgres in CI; here every call is checked against its signature there, so the two can't drift apart
final class MockSpace: @unchecked Sendable {

    // MARK: Public Properties
    struct Person {
        var name: String
        var role = "member"
        var status = "approved"
        var details: [String: Any] = [:]
    }

    struct Row {
        let collection: String
        let id: String
        let owner: String
        // Nil once deleted
        let payload: [String: Any]?
        let version: Int
        let tick: Int
        let key: Int64
    }

    static let id = "00000000-0000-0000-0000-0000000000aa"

    // MARK: Private Properties
    private struct Raise: Error {
        let message: String
        var detail: String?
    }

    private let lock = NSRecursiveLock()
    private var state = State()

    struct State {
        var code: String? = "WINTER-26"
        // In the order they joined
        var people: [(id: String, person: Person)] = [("org", Person(name: "Org", role: "admin")), ("ann", Person(name: "Ann")), ("bo", Person(name: "Bo"))]
        var rules = ["Game": (read: "member", write: "admin"), "Rsvp": (read: "member", write: "owner"), "Rating": (read: "owner", write: "owner"), "Task": (read: "member", write: "member")]
        var rows: [String: Row] = [:]
        var calls: [String] = []
        // An app's own trigger
        var trigger: ([String: Any]) -> String? = { _ in nil }
        var tick = 0
        var nextKey: Int64 = 1

        subscript(user: String) -> Person? {
            get { people.first { $0.id == user }?.person }
            set {
                guard let index = people.firstIndex(where: { $0.id == user }) else { return newValue.map { people.append((user, $0)) } ?? () }
                if let newValue { people[index].person = newValue } else { people.remove(at: index) }
            }
        }

        mutating func write(_ collection: String, _ id: String, owner: String, _ payload: [String: Any]?, version: Int) {
            let name = "\(collection)|\(id)"
            let key = rows[name]?.key ?? nextKey
            if rows[name] == nil { nextKey += 1 }
            rows[name] = Row(collection: collection, id: id, owner: owner, payload: payload, version: version, tick: tick, key: key)
        }
    }

    // MARK: Helpers

    @discardableResult
    func with<R>(_ body: (inout State) -> R) -> R {
        lock.withLock { body(&state) }
    }

    // A row as another member's app would write it; id is the id's JSON
    func put(_ collection: String, _ id: String, _ payload: [String: Any], owner: String = "org", version: Int = 1) {
        with {
            $0.tick += 1
            $0.write(collection, id, owner: owner, payload, version: version)
        }
    }

    // Function to its parameters, true for those with a default
    static let signatures: [String: [String: Bool]] = {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../supabase/spaces.sql")
        let sql = try! String(contentsOf: file, encoding: .utf8)
        var found: [String: [String: Bool]] = [:]
        for part in sql.components(separatedBy: "create or replace function public.").dropFirst() {
            guard let open = part.firstIndex(of: "("), let close = part.range(of: "returns")?.lowerBound else { continue }
            let parameters = part[part.index(after: open)..<close].components(separatedBy: "p_").dropFirst()
            found[String(part[..<open])] = Dictionary(uniqueKeysWithValues: parameters.map { ("p_" + $0.prefix { $0 != " " }, $0.contains(" default ")) })
        }
        return found
    }()

    // MARK: Handling

    func answer(_ function: String, _ p: [String: Any], user: String) -> (Int, Data) {
        guard let signature = MockSpace.signatures[function] else {
            Issue.record("spaces.sql has no \(function)")
            return (404, Data())
        }
        #expect(Set(p.keys).isSubset(of: signature.keys), "\(function) takes \(signature.keys.sorted())")
        #expect(Set(signature.filter { !$0.value }.keys).isSubset(of: p.keys), "\(function) needs \(signature.keys.sorted())")
        return with { state in
            state.calls.append(function)
            let before = state
            do {
                return (200, try JSONSerialization.data(withJSONObject: MockSpace.run(function, p, user, &state), options: .fragmentsAllowed))
            } catch {
                state = before
                state.calls = before.calls
                let raise = error as! Raise
                return (400, try! JSONSerialization.data(withJSONObject: ["code": "P0001", "message": raise.message, "details": raise.detail ?? NSNull()] as [String: Any]))
            }
        }
    }

    // MARK: Private

    private static func role(_ user: String, _ state: State) throws -> String {
        guard let person = state[user] else { throw Raise(message: "snappy_not_member") }
        guard person.status == "approved" else { throw Raise(message: "snappy_pending") }
        return person.role
    }

    private static func admin(_ user: String, _ state: State) throws {
        guard try role(user, state) == "admin" else { throw Raise(message: "snappy_not_allowed") }
    }

    private static func access(_ user: String, _ collection: String, _ state: State) throws -> String {
        let role = try role(user, state)
        guard let rule = state.rules[collection] else { throw Raise(message: "snappy_no_rule", detail: collection) }
        return role == "admin" || rule.read == "member" ? "all" : "own"
    }

    private static func visible(_ user: String, _ collection: String, _ state: State) throws -> [Row] {
        let access = try access(user, collection, state)
        return state.rows.values.filter { $0.collection == collection && (access == "all" || $0.owner == user) }.sorted { ($0.tick, $0.key) < ($1.tick, $1.key) }
    }

    private static func json(_ row: Row) -> [String: Any] {
        ["id": row.id, "payload": row.payload ?? NSNull(), "version": row.version, "deleted": row.payload == nil]
    }

    private static func place(_ person: Person) -> [String: Any] {
        ["space_id": id, "space_name": "League", "role": person.role, "status": person.status, "name": person.name, "details": person.details]
    }

    private static func run(_ function: String, _ p: [String: Any], _ user: String, _ state: inout State) throws -> Any {
        let collection = p["p_collection"] as? String ?? ""
        let other = p["p_user"] as? String ?? ""
        switch function {
        case "snappy_space_join":
            guard let code = state.code, (p["p_code"] as! String).trimmingCharacters(in: .whitespaces).lowercased() == code.lowercased() else { throw Raise(message: "snappy_wrong_code") }
            let name = (p["p_name"] as! String).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw Raise(message: "snappy_name_required") }
            var person = state[user] ?? Person(name: name, status: "pending")
            person.name = name
            if let details = p["p_details"] as? [String: Any] { person.details = details }
            state[user] = person
            return [place(person)]
        case "snappy_space_mine":
            return state[user].map { [place($0)] } ?? []
        case "snappy_space_people":
            try admin(user, state)
            return state.people.map { place($0.person).merging(["user_id": $0.id]) { _, new in new } }
        case "snappy_space_code":
            try admin(user, state)
            return state.code ?? NSNull()
        case "snappy_space_set_code":
            try admin(user, state)
            state.code = p["p_code"] as? String
            return NSNull()
        case "snappy_space_update_me":
            state[user]?.name = p["p_name"] as! String
            return NSNull()
        case "snappy_space_set_member":
            try admin(user, state)
            if let status = p["p_status"] as? String { state[other]?.status = status }
            if let role = p["p_role"] as? String { state[other]?.role = role }
            return NSNull()
        case "snappy_space_remove_member":
            if other != user { try admin(user, state) }
            guard state[other]?.role != "admin" || state.people.filter({ $0.person.role == "admin" }).count > 1 else { throw Raise(message: "snappy_last_admin") }
            state[other] = nil
            return NSNull()
        case "snappy_space_save":
            return try save(p, collection, user, &state)
        case "snappy_space_pull":
            let access = try access(user, collection, state)
            let after = (p["p_after_xid"] as? String).flatMap { Int($0) }
            guard after == nil || p["p_access"] as? String == access else { throw Raise(message: "snappy_access_changed", detail: access) }
            let key = (p["p_after_key"] as! NSNumber).int64Value
            return try visible(user, collection, state).filter { row in after.map { (row.tick, row.key) > ($0, key) } ?? true }.prefix(p["p_limit"] as! Int)
                .map { json($0).merging(["xid": String($0.tick), "row_key": $0.key, "access": access]) { _, new in new } }
        case "snappy_space_query":
            return try visible(user, collection, state).filter { $0.payload != nil }.sorted { $0.id < $1.id }.map(json)
        case "snappy_space_count":
            return try visible(user, collection, state).filter { $0.payload != nil }.count
        default:
            Issue.record("MockSpace has no \(function)")
            return NSNull()
        }
    }

    private static func save(_ p: [String: Any], _ collection: String, _ user: String, _ state: inout State) throws -> Any {
        let role = try role(user, state)
        guard let rule = state.rules[collection] else { throw Raise(message: "snappy_no_rule", detail: collection) }
        let version = p["p_version"] as! Int
        state.tick += 1
        var refused: [[String: Any]] = []
        for change in p["p_changes"] as! [[String: Any]] {
            let id = change["id"] as! String
            let payload = change["payload"] as? [String: Any]
            let parts = id.trimmingCharacters(in: ["\""]).components(separatedBy: ":")
            let old = state.rows["\(collection)|\(id)"]
            let message = payload.flatMap(state.trigger)
            var reason: String?
            if rule.write == "admin", role != "admin" {
                reason = "not_allowed"
            } else if rule.write == "owner", parts.count != 2 || (payload != nil && (payload?["parentID"] as? String != parts[0] || payload?["memberID"] as? String != parts[1])) {
                reason = "bad_id"
            } else if rule.write == "owner", parts[1] != user, role != "admin" {
                reason = "not_allowed"
            } else if let old, old.version > version {
                reason = "newer_version"
            } else if message != nil {
                reason = "refused"
            }
            guard let reason else {
                state.write(collection, id, owner: rule.write == "owner" ? parts[1] : user, payload, version: version)
                continue
            }
            if p["p_atomic"] as? Bool == true { throw Raise(message: "snappy_" + reason, detail: reason == "newer_version" ? old.map { String($0.version) } : message ?? id) }
            let seen = try old.flatMap { try access(user, collection, state) == "all" || $0.owner == user ? $0 : nil }
            refused.append(["id": id, "reason": reason, "message": message ?? NSNull(), "found": seen != nil, "version": seen?.version ?? NSNull(), "payload": seen?.payload ?? NSNull(), "deleted": seen != nil && seen?.payload == nil])
        }
        return refused
    }
}

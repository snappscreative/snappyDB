import Foundation

// MARK: - Scalar

// A JSON value as SQLite compares it: null, then numbers, then text by its UTF-8 bytes.
// Booleans are the numbers 1 and 0; objects and arrays count as null
package enum Scalar: Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)

    // From JSONSerialization output
    package init(json: Any?) {
        switch json {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .integer(number.boolValue ? 1 : 0)
        case let number as NSNumber where CFNumberIsFloatType(number): self = .real(number.doubleValue)
        case let number as NSNumber: self = .integer(number.int64Value)
        case let text as String: self = .text(text)
        default: self = .null
        }
    }

    // A query value, encoded the way the objects are; objects and arrays aren't values
    package init(_ value: (any Encodable & Sendable)?) throws {
        guard let value else { self = .null; return }
        let json = try JSONSerialization.jsonObject(with: JSONFile.encode(value), options: .fragmentsAllowed)
        guard !(json is [Any]), !(json is [String: Any]) else { throw SnappyError.invalidQuery(reason: "a value must be text, a number, a Boolean or nil") }
        self.init(json: json)
    }

    // For a JSON body; Booleans are already 1 and 0
    package var json: Any {
        switch self {
        case .null: return NSNull()
        case .integer(let value): return value
        case .real(let value): return value
        case .text(let value): return value
        }
    }

    package var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    // SQLite's order across types
    package static func compare(_ lhs: Scalar, _ rhs: Scalar) -> ComparisonResult {
        switch (lhs, rhs) {
        case (.null, .null): return .orderedSame
        case (.null, _): return .orderedAscending
        case (_, .null): return .orderedDescending
        case (.text(let a), .text(let b)): return bytes(a, b)
        case (.text, _): return .orderedDescending
        case (_, .text): return .orderedAscending
        case (.integer(let a), .integer(let b)): return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        default:
            let a = lhs.double, b = rhs.double
            return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        }
    }

    package static func bytes(_ a: String, _ b: String) -> ComparisonResult {
        let a = Array(a.utf8), b = Array(b.utf8)
        return a.lexicographicallyPrecedes(b) ? .orderedAscending : a == b ? .orderedSame : .orderedDescending
    }

    private var double: Double {
        switch self {
        case .integer(let value): return Double(value)
        case .real(let value): return value
        default: return 0
        }
    }
}

// MARK: - Compiled

// A query with its keys checked and its values encoded, ready for either backend
package struct CompiledQuery: Sendable {

    // MARK: Public Properties
    package struct Condition: Sendable {
        package let path: [String]
        package let comparison: Comparison
        package let value: Scalar
    }

    package let conditions: [Condition]
    package let sorts: [(path: [String], order: SortOrder)]
    package let maxCount: Int?
    package let skipped: Int

    // MARK: init
    package init(conditions: [Condition], sorts: [(path: [String], order: SortOrder)], maxCount: Int?, skipped: Int) {
        self.conditions = conditions
        self.sorts = sorts
        self.maxCount = maxCount
        self.skipped = skipped
    }

    package init<T>(_ query: Query<T>) throws {
        conditions = try query.conditions.map { condition in
            let value = try Scalar(condition.value)
            if condition.comparison == .contains, case .text = value {} else if condition.comparison == .contains {
                throw SnappyError.invalidQuery(reason: "contains needs a text value")
            }
            return Condition(path: try CompiledQuery.path(condition.field), comparison: condition.comparison, value: value)
        }
        sorts = try query.sorts.map { (try CompiledQuery.path($0.field), $0.order) }
        maxCount = query.maxCount
        skipped = query.skipped
    }

    // MARK: Supabase

    // The conditions and sorts as the snappy_query function reads them
    package var remoteConditions: [[String: Any]] {
        conditions.map { condition in
            let op: String
            switch condition.comparison {
            case .equals: op = "eq"
            case .notEquals: op = "ne"
            case .lessThan: op = "lt"
            case .lessThanOrEqual: op = "le"
            case .greaterThan: op = "gt"
            case .greaterThanOrEqual: op = "ge"
            case .contains: op = "contains"
            }
            return ["path": condition.path, "op": op, "value": condition.value.json]
        }
    }

    package var remoteSorts: [[String: Any]] {
        sorts.map { ["path": $0.path, "desc": $0.order == .reverse] }
    }

    // MARK: Matching

    // The same rules the database applies: a null key fails every comparison except with nil
    package func matches(_ object: [String: Any]) -> Bool {
        conditions.allSatisfy { condition in
            let field = CompiledQuery.value(at: condition.path, in: object)
            guard !condition.value.isNull else {
                switch condition.comparison {
                case .equals: return field.isNull
                case .notEquals: return !field.isNull
                default: return false
                }
            }
            guard !field.isNull else { return false }
            let order = Scalar.compare(field, condition.value)
            switch condition.comparison {
            case .equals: return order == .orderedSame
            case .notEquals: return order != .orderedSame
            case .lessThan: return order == .orderedAscending
            case .lessThanOrEqual: return order != .orderedDescending
            case .greaterThan: return order == .orderedDescending
            case .greaterThanOrEqual: return order != .orderedAscending
            case .contains:
                guard case .text(let text) = field, case .text(let part) = condition.value else { return false }
                return part.isEmpty || Array(text.utf8).firstRange(of: Array(part.utf8)) != nil
            }
        }
    }

    // Runs the query over rows held in memory, each already encoded as it is stored
    package func run<T>(on rows: [Row<T>]) -> [T] {
        let matching = rows.filter { matches($0.json) }
        let sorted = matching.sorted { lhs, rhs in
            for sort in sorts {
                let order = Scalar.compare(CompiledQuery.value(at: sort.path, in: lhs.json), CompiledQuery.value(at: sort.path, in: rhs.json))
                guard order == .orderedSame else { return sort.order == .forward ? order == .orderedAscending : order == .orderedDescending }
            }
            return CompiledQuery.idPrecedes(lhs.id, rhs.id)
        }
        let page = sorted.dropFirst(skipped)
        return (maxCount.map { Array(page.prefix($0)) } ?? Array(page)).map(\.object)
    }

    // An object with its JSON and its id as stored
    package struct Row<T> {
        package let object: T
        package let json: [String: Any]
        package let id: String

        package init(object: T, json: [String: Any], id: String) {
            self.object = object
            self.json = json
            self.id = id
        }
    }

    // The order every backend stores and returns ids in: by the id's value, so integer ids run 1, 2, 10, then by its text
    package static func idPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let byValue = Scalar.compare(idValue(lhs), idValue(rhs))
        return byValue == .orderedSame ? Scalar.bytes(lhs, rhs) == .orderedAscending : byValue == .orderedAscending
    }

    // MARK: Keys

    // The id as stored in the database, so both backends break ties the same way
    package static func idText(_ id: some Encodable) throws -> String {
        String(decoding: try JSONFile.encode(id), as: UTF8.self)
    }

    // The id's value for ordering, as the database's json_extract gives it; an object or array id orders by its text
    package static func idValue(_ text: String) -> Scalar {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed), !(json is [Any]), !(json is [String: Any]) else { return .text(text) }
        return Scalar(json: json)
    }

    // A missing key, or a path through something that isn't an object, is null
    package static func value(at path: [String], in object: [String: Any]) -> Scalar {
        var current: Any? = object
        for key in path { current = (current as? [String: Any])?[key] }
        return Scalar(json: current)
    }

    // Letters, digits and underscores, with dots between nested keys
    private static func path(_ field: String) throws -> [String] {
        let keys = field.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard keys.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) } }) else {
            throw SnappyError.invalidQuery(reason: "\"\(field)\" isn't a key: use letters, digits and underscores, with dots between nested keys")
        }
        return keys
    }
}

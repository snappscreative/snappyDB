import Foundation

// MARK: - Enum

/// How a `Query` condition compares a stored value.
public enum Comparison: Sendable {
    case equals
    case notEquals
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    /// A text field that contains the value, case-sensitive.
    case contains
}

// MARK: - Query

/// Filters, order and paging over the stored JSON, by key as it is stored: `"done"`, or `"address.city"` for a nested one.
/// The same query gives the same results from a JSON file, a SQLite database and Supabase.
public struct Query<T: Storable>: Sendable {

    // MARK: Private Properties
    package struct Condition: Sendable {
        package let field: String
        package let comparison: Comparison
        package let value: (any Encodable & Sendable)?
    }

    package struct Sort: Sendable {
        package let field: String
        package let order: SortOrder
    }

    package private(set) var conditions: [Condition] = []
    package private(set) var sorts: [Sort] = []
    package private(set) var maxCount: Int?
    package private(set) var skipped = 0

    // MARK: init
    /// Everything, in id order.
    public init() {}

    // MARK: Building

    /// Every condition has to match; `nil` matches a missing key or `null`.
    public func `where`(_ field: String, _ comparison: Comparison, _ value: (any Encodable & Sendable)?) -> Query {
        var query = self
        query.conditions.append(Condition(field: field, comparison: comparison, value: value))
        return query
    }

    /// One key after another; objects that tie stay in id order, as do all of them without a sort.
    public func sorted(by field: String, _ order: SortOrder = .forward) -> Query {
        var query = self
        query.sorts.append(Sort(field: field, order: order))
        return query
    }

    /// A page: at most `count` objects after skipping `offset`; `count(_:)` ignores it.
    public func limit(_ count: Int, offset: Int = 0) -> Query {
        var query = self
        query.maxCount = max(0, count)
        query.skipped = max(0, offset)
        return query
    }
}

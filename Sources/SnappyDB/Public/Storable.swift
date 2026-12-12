import Foundation

// MARK: - Storable

/// A model SnappyDB stores: `Codable` with a stable `id`.
public protocol Storable: Codable, Identifiable, Hashable, Sendable, Versioned where ID: Codable & Hashable & Sendable {

    /// The stored name: the file, database or Supabase collection. Required, so renaming the type never loses its data; keep it once shipped.
    static var storageName: String { get }

    /// The order `fetchAll()` and `changes()` return; without it, objects come in id order, as they are stored.
    static var defaultSort: [KeyPathComparator<Self>] { get }
}

// MARK: Defaults

public extension Storable {

    static var defaultSort: [KeyPathComparator<Self>] { [] }
}

// MARK: - Versioned

/// A model whose stored JSON can change shape: bump `version` and move older objects up one version at a time.
public protocol Versioned {

    /// The model's version; bump it when the stored JSON shape changes.
    static var version: Int { get }

    /// Moves one stored object from `version` to `version + 1`. Throw to stop and keep the stored data as it is. The id must stay the same.
    static func migrate(_ object: inout [String: Any], from version: Int) throws
}

// MARK: Defaults

public extension Versioned {

    static var version: Int { 1 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {}
}

import Foundation
import SnappyDB

// MARK: - Note

/// A note in a JSON file, the Basic tier.
struct Note: Storable {
    static let storageName = "Note"
    static var defaultSort: [KeyPathComparator<Note>] { [KeyPathComparator(\.createdAt, order: .reverse)] }

    var id = UUID()
    var title: String
    var body: String = ""
    var createdAt: Date = .now
}

// MARK: - Entry

/// A row in a SQLite database, for a list too big to keep in memory.
struct Entry: Storable {
    static let storageName = "Entry"

    var id: Int
    var title: String
    var category: String

    /// The one Service for Entry.sqlite, used by the Search and Storage tabs
    static let service = Service<Entry>(database: .local)
}

// MARK: - Secret

/// A note kept encrypted with a backup, the Advanced tier.
struct Secret: Storable {
    static let storageName = "Secret"
    static var defaultSort: [KeyPathComparator<Secret>] { [KeyPathComparator(\.createdAt, order: .reverse)] }

    var id = UUID()
    var title: String
    var body: String = ""
    var createdAt: Date = .now
}

// MARK: - Task

/// A task synced with Supabase, the BaaS tier.
struct TaskItem: Storable {
    static let storageName = "Task"

    var id = UUID()
    var title: String
    var createdAt: Date = .now
}

// MARK: - Preferences

/// One value in UserDefaults, read at launch.
struct Preferences: Codable, Sendable, Equatable {
    var launches = 0
}

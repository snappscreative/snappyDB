import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Model

private struct Owner: Codable, Hashable, Sendable {
    var name: String
}

private struct Item: Storable {
    static let storageName = "Item"

    var id: Int
    var title: String
    var done = false
    var priority: Int?
    var score = 0.0
    var due: Date?
    var tags: [String] = []
    var owner: Owner?
}

private let day = Date(timeIntervalSinceReferenceDate: 86_400)

private let items = [
    Item(id: 1, title: "Apple", done: true, priority: 3, score: 1.5, due: day, tags: ["a"], owner: Owner(name: "Ann")),
    Item(id: 2, title: "apple", priority: 1, score: 2, owner: Owner(name: "Bo")),
    Item(id: 3, title: "Banana", done: true, score: -1),
    Item(id: 4, title: "\u{E9}clair", priority: 2, score: 1.5, due: day.addingTimeInterval(86_400)),
    Item(id: 5, title: "e\u{301}clair", priority: 3, score: 0.25),
    Item(id: 10, title: "Zucchini", priority: 1, score: 2, owner: Owner(name: "Ann")),
]

// MARK: - Helpers

// The same objects in a JSON file and in a database
private func stores() async throws -> (file: Service<Item>, database: Service<Item>) {
    let file = fileService(Item.self, tempLocation())
    let database = database(Item.self, tempLocation(), wipes: WipeCounter())
    try await file.save(items)
    try await database.save(items)
    return (file, database)
}

private func ids(_ items: [Item]) -> [Int] {
    items.map(\.id)
}

// MARK: - Tests

@Suite struct QueryTests {

    fileprivate static let queries: [(name: String, query: Query<Item>, expected: [Int]?)] = [
        ("all in id order", Query(), [1, 2, 3, 4, 5, 10]),
        ("bool", Query().where("done", .equals, true), [1, 3]),
        ("bool sorted", Query().where("done", .equals, false).sorted(by: "title"), [10, 2, 5, 4]),
        ("nil", Query().where("priority", .equals, nil), [3]),
        ("not nil", Query().where("priority", .notEquals, nil).sorted(by: "priority", .reverse), [1, 5, 4, 2, 10]),
        ("not equals skips null", Query().where("priority", .notEquals, 1), [1, 4, 5]),
        ("greater", Query().where("priority", .greaterThan, 2), [1, 5]),
        ("less or equal", Query().where("priority", .lessThanOrEqual, 2), [2, 4, 10]),
        ("double", Query().where("score", .greaterThanOrEqual, 1.5).sorted(by: "score"), [1, 4, 2, 10]),
        ("int against double", Query().where("score", .equals, 2), [2, 10]),
        ("contains", Query().where("title", .contains, "pp"), [1, 2]),
        ("contains empty", Query().where("title", .contains, ""), nil),
        ("nested", Query().where("owner.name", .equals, "Ann"), [1, 10]),
        ("object counts as null", Query().where("owner", .equals, nil), nil),
        ("array counts as null", Query().where("tags", .notEquals, nil), []),
        ("text by bytes", Query().sorted(by: "title"), [1, 3, 10, 2, 5, 4]),
        ("text by bytes reversed", Query().sorted(by: "title", .reverse), [4, 5, 2, 10, 3, 1]),
        ("composed is not decomposed", Query().where("title", .equals, "\u{E9}clair"), [4]),
        ("nulls first, then ties by id", Query().sorted(by: "priority"), [3, 2, 10, 4, 1, 5]),
        ("two sorts", Query().sorted(by: "priority", .reverse).sorted(by: "title", .reverse), [5, 1, 4, 2, 10, 3]),
        ("page", Query().sorted(by: "score").limit(2, offset: 1), [5, 1]),
        ("page past the end", Query().limit(5, offset: 10), []),
        ("date", Query().where("due", .lessThan, day.addingTimeInterval(1)), [1]),
        ("missing key equals nil", Query().where("nope", .equals, nil), nil),
        ("missing key equals value", Query().where("nope", .equals, 1), []),
        ("text sorts after numbers", Query().where("title", .greaterThan, 5), nil),
        ("comparing with nil", Query().where("priority", .lessThan, nil), []),
        ("deep missing path", Query().where("title.first", .equals, nil), nil),
    ]

    @Test(arguments: queries.indices)
    func bothBackendsAgree(_ index: Int) async throws {
        let (name, query, expected) = QueryTests.queries[index]
        let (file, database) = try await stores()
        let fromFile = try await ids(file.fetch(query)), fromDatabase = try await ids(database.fetch(query))
        #expect(fromFile == fromDatabase, "\(name)")
        if let expected { #expect(fromDatabase == expected, "\(name)") }
        #expect(try await file.count(query) == database.count(query), "\(name)")
    }

    @Test func countIgnoresThePage() async throws {
        let (file, database) = try await stores()
        let query = Query<Item>().where("priority", .notEquals, nil).limit(1, offset: 1)
        #expect(try await file.count(query) == 5)
        #expect(try await database.count(query) == 5)
        #expect(try await database.count() == 6)
    }

    @Test(arguments: ["", "a..b", ".a", "a-b", "a b", "é"])
    func badKeysThrow(_ key: String) async throws {
        let (file, database) = try await stores()
        await #expect(throws: SnappyError.invalidQuery) { try await file.fetch(Query().where(key, .equals, 1)) }
        await #expect(throws: SnappyError.invalidQuery) { try await database.fetch(Query().sorted(by: key)) }
    }

    @Test func badValuesThrow() async throws {
        let (file, database) = try await stores()
        await #expect(throws: SnappyError.invalidQuery) { try await file.fetch(Query().where("title", .contains, 1)) }
        await #expect(throws: SnappyError.invalidQuery) { try await database.fetch(Query().where("tags", .equals, ["a"])) }
        await #expect(throws: SnappyError.invalidQuery) { try await database.fetch(Query().where("owner", .equals, Owner(name: "Ann"))) }
    }
}

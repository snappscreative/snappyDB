import CryptoKit
import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced

// MARK: - Helpers

// The checked-in bytes another platform must read and write the same way
private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")))
}

private struct Item: Storable {
    static let storageName = "Item"

    struct Owner: Codable, Hashable, Sendable {
        var name: String
    }

    var id: Int
    var title: String
    var done: Bool
    var priority: Int?
    var score: Double
    var tags: [String]
    var owner: Owner?
}

private struct QueryFixture: Decodable {
    struct Case: Decodable {
        var `where`: [[Scalar]]
        var sort: [[String]]
        var limit: Int?
        var offset: Int?
        var ids: [Int]
    }

    var items: [Item]
    var cases: [Case]
}

// A JSON scalar from the fixture
private enum Scalar: Decodable {
    case text(String), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let bool = try? container.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? container.decode(Double.self) { self = .number(number) }
        else { self = .text(try container.decode(String.self)) }
    }

    var text: String {
        if case .text(let text) = self { return text }
        return ""
    }

    var value: (any Encodable & Sendable)? {
        switch self {
        case .text(let text): return text
        case .number(let number): return number
        case .bool(let bool): return bool
        case .null: return nil
        }
    }
}

private func comparison(_ op: String) -> Comparison {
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

// MARK: - Tests

@Suite struct FixtureTests {

    @Test func versionOneCollectionMigratesToTheCheckedInBytes() async throws {
        let location = tempLocation()
        try fixture("memo-v1.json").write(to: location.url().appendingPathComponent("Memo.json"))
        #expect(try await fileService(Memo.self, location).fetchAll().map(\.body) == ["hi", "there"])
        #expect(try rawFile(location, "Memo.json") == fixture("memo-v3.json"))
        #expect(try rawFile(location, "Memo.json.premigration") == fixture("memo-v1.json"))
    }

    @Test func valueFileMatchesTheCheckedInBytes() async throws {
        let location = tempLocation()
        try await makeValue(Settings.self, name: "Settings", location: location).save(Settings(theme: "dark", count: 1))
        #expect(try rawFile(location, "values/Settings.json") == fixture("settings.json"))
    }

    // Marker, 12-byte nonce, ciphertext, 16-byte tag, with the key from the Keychain
    @Test func encryptedFormatOpensWithTheKey() throws {
        let keys = MemoryKeyStore()
        keys.data = Data((0..<32).map { UInt8($0) })
        let sealed = try fixture("settings.encrypted")
        #expect(sealed.prefix(9) == Data("SNAPPYDB1".utf8))
        let opened = try Crypt(isEnabled: true, keyStore: keys, wipes: WipeCounter()).open(sealed)
        #expect(opened.data == (try fixture("settings.json")))
    }

    // Ids are keys in Supabase, so Android has to write the same text
    @Test func textIsWhatAndroidWrites() throws {
        let cases = try #require(JSONSerialization.jsonObject(with: fixture("encoding.json")) as? [[String: Any]])
        let first = try #require(cases[0]["value"] as? [String: Int]), numbers = try #require(cases[1]["value"] as? [Double]), text = try #require(cases[3]["value"] as? String)
        #expect(try JSONFile.text(first) == cases[0]["text"] as? String)
        #expect(try JSONFile.text(numbers) == cases[1]["text"] as? String)
        #expect(try JSONFile.text(text) == cases[3]["text"] as? String)
    }

    @Test func databaseHasTheCheckedInSchema() async throws {
        let location = tempLocation()
        try await database(Note.self, location).save(Note(title: "a"))
        let database = try SQLiteDatabase(path: databaseURL(location).path, readOnly: true)
        var tables: [String] = []
        try database.run("SELECT sql FROM sqlite_master WHERE type = 'table' ORDER BY name") { tables.append($0.text(0)) }
        let expected = String(decoding: try fixture("sqlite-schema.sql"), as: UTF8.self).split(separator: "\n").map { String($0.dropLast()) }  // without the semicolon
        #expect(tables == expected)
    }

    @Test func queriesGiveTheCheckedInResults() async throws {
        let fixture = try JSONDecoder().decode(QueryFixture.self, from: fixture("queries.json"))
        for service in [fileService(Item.self, tempLocation()), database(Item.self, tempLocation())] {
            try await service.save(fixture.items)
            for (index, test) in fixture.cases.enumerated() {
                var query = Query<Item>()
                for condition in test.where { query = query.where(condition[0].text, comparison(condition[1].text), condition[2].value) }
                for sort in test.sort { query = query.sorted(by: sort[0], sort[1] == "desc" ? .reverse : .forward) }
                if let limit = test.limit { query = query.limit(limit, offset: test.offset ?? 0) }
                #expect(try await service.fetch(query).map(\.id) == test.ids, "case \(index)")
            }
        }
    }
}

private func rawFile(_ location: Location, _ name: String) throws -> Data {
    try Data(contentsOf: location.url().appendingPathComponent(name))
}

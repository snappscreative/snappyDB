import Foundation

// MARK: - Header

// Read first so a newer schema or version is reported before the body is decoded; version is optional only so a newer schema without it is still reported as such
private struct Header: Decodable {
    let type: String
    let schema: Int
    let version: Int?
}

// MARK: - JSONFile

// The {type, schema, version, ...} files written for collections and single values
package enum JSONFile {

    // Where the stored objects sit: an items array, or one value
    package enum Body {
        case items
        case value
    }

    // Sorted keys, so the same objects always give the same bytes
    package static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    // An object's JSON as text, the way the database and Supabase store it
    package static func text(_ value: some Encodable) throws -> String {
        String(decoding: try encode(value), as: UTF8.self)
    }

    // An object's JSON as a dictionary, the way a query reads it
    package static func dictionary(_ value: some Encodable) throws -> [String: Any] {
        (try JSONSerialization.jsonObject(with: encode(value)) as? [String: Any]) ?? [:]
    }

    // Runs the model's steps in memory when the file is older, migrated is true when they ran
    package static func decode<F: Decodable>(_ file: F.Type, from data: Data, type: String, schema: Int, model: (any Versioned.Type)?, body: Body) throws -> (file: F, migrated: Bool) {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.type == type else { throw SnappyError.corrupted }
        guard header.schema <= schema else { throw SnappyError.unsupportedSchema(header.schema) }
        guard let stored = header.version else { throw SnappyError.corrupted }
        let current = model?.version ?? 1
        guard stored <= current else { throw SnappyError.newerVersion(stored) }
        guard stored < current, let model else {
            guard let decoded = try? decoder.decode(F.self, from: data) else { throw SnappyError.corrupted }
            return (decoded, false)
        }
        let migrated = try migrate(data, from: stored, model: model, body: body)
        guard let decoded = try? decoder.decode(F.self, from: migrated) else { throw Migrator.mismatch(stored) }
        return (decoded, true)
    }

    // MARK: Private

    // Every object in the file goes through the steps; a value that isn't an object has nothing for the steps to change
    private static func migrate(_ data: Data, from stored: Int, model: any Versioned.Type, body: Body) throws -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw SnappyError.corrupted }
        switch body {
        case .items:
            guard var items = json["items"] as? [[String: Any]] else { throw SnappyError.corrupted }
            for index in items.indices { try Migrator.run(&items[index], from: stored, model: model) }
            json["items"] = items
        case .value:
            if var object = json["value"] as? [String: Any] {
                try Migrator.run(&object, from: stored, model: model, keepsID: false)
                json["value"] = object
            }
        }
        json["version"] = model.version
        return try JSONSerialization.data(withJSONObject: json)
    }
}

// MARK: - Migrator

// The one place a stored object moves up through the model's steps, for files, values, the database and Supabase rows
package enum Migrator {

    // One adjacent step at a time; any error becomes migrationFailed with its text. A step may not change the id, which keys the object everywhere
    package static func run(_ object: inout [String: Any], from stored: Int, model: any Versioned.Type, keepsID: Bool = true) throws {
        let id = keepsID ? object["id"].map(Scalar.init(json:)) : nil
        do {
            for version in stored..<model.version { try model.migrate(&object, from: version) }
        } catch {
            throw SnappyError.migrationFailed(stored, reason: error.localizedDescription)
        }
        if let id, Scalar.compare(id, Scalar(json: object["id"])) != .orderedSame {
            throw SnappyError.migrationFailed(stored, reason: "a migration step changed the id")
        }
    }

    // One object's JSON moved up to the current model and decoded
    package static func decode<T: Storable>(_ data: Data, from stored: Int, as type: T.Type) throws -> T {
        guard stored < T.version else {
            guard let object = try? JSONDecoder().decode(T.self, from: data) else { throw SnappyError.corrupted }
            return object
        }
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw SnappyError.corrupted }
        try run(&object, from: stored, model: T.self)
        guard let migrated = try? JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object)) else { throw mismatch(stored) }
        return migrated
    }

    package static func mismatch(_ stored: Int) -> SnappyError {
        SnappyError.migrationFailed(stored, reason: "the migrated data does not match the current model")
    }
}

import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Helpers

// Each test gets its own suite, removed again by the test
private func tempDefaults() -> (UserDefaults, String) {
    let suite = "SnappyDBTests.\(UUID().uuidString)"
    return (UserDefaults(suiteName: suite)!, suite)
}

private struct Flags: Codable, Equatable, Sendable, Versioned {
    var onboarded = false
    var launches = 0

    static var version: Int { 2 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["launches"] = 0 }
    }
}

// MARK: - Tests

@Suite struct UserDefaultsTests {

    @Test func firstLoadIsNil() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(try await SingleValueService<Flags>(name: "Flags", userDefaults: defaults).load() == nil)
    }

    @Test func saveRoundTripsUnderThePrefixedKey() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let value = Flags(onboarded: true, launches: 3)
        try await SingleValueService<Flags>(name: "Flags", userDefaults: defaults).save(value)
        #expect(defaults.data(forKey: "SnappyDB.Flags") != nil)
        #expect(try await SingleValueService<Flags>(name: "Flags", userDefaults: UserDefaults(suiteName: suite)!).load() == value)
    }

    @Test func deleteRemovesTheKey() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = SingleValueService<Flags>(name: "Flags", userDefaults: defaults)
        try await service.save(Flags())
        try await service.delete()
        #expect(defaults.object(forKey: "SnappyDB.Flags") == nil)
        #expect(service.storedValue == nil)
    }

    @Test func foreignValueIsCorruptedAndNotOverwritten() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("not ours", forKey: "SnappyDB.Flags")
        let service = SingleValueService<Flags>(name: "Flags", userDefaults: defaults)
        await #expect(throws: SnappyError.corrupted) { try await service.save(Flags()) }
        #expect(defaults.string(forKey: "SnappyDB.Flags") == "not ours")
        try await service.reset()
        try await service.save(Flags(launches: 1))
        #expect(try await service.load() == Flags(launches: 1))
    }

    @Test func migrationKeepsACopyUnderASecondKey() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = Data(#"{"type":"Flags","schema":1,"version":1,"value":{"onboarded":true}}"#.utf8)
        defaults.set(original, forKey: "SnappyDB.Flags")
        let service = SingleValueService<Flags>(name: "Flags", userDefaults: defaults)
        #expect(try await service.load() == Flags(onboarded: true, launches: 0))
        #expect(defaults.data(forKey: "SnappyDB.Flags.premigration") == original)
        try await service.save(Flags(onboarded: false, launches: 9))
        try await service.restoreMigrationCopy()
        #expect(try await service.load() == Flags(onboarded: true, launches: 0))
        await #expect(throws: SnappyError.backupNotFound) { try await service.restoreBackup() }
    }

    @Test func newerVersionIsNotOverwritten() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let newer = Data(#"{"type":"Flags","schema":1,"version":3,"value":{}}"#.utf8)
        defaults.set(newer, forKey: "SnappyDB.Flags")
        let service = SingleValueService<Flags>(name: "Flags", userDefaults: defaults)
        await #expect(throws: SnappyError.newerVersion(3)) { try await service.save(Flags()) }
        #expect(defaults.data(forKey: "SnappyDB.Flags") == newer)
    }

    @Test func encryptedValueIsNotPlainJSON() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeyStore()
        let value = Flags(onboarded: true, launches: 2)
        try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true, keys: keys).save(value)
        let raw = try #require(defaults.data(forKey: "SnappyDB.Flags"))
        #expect(Crypt.isEncrypted(raw))
        #expect(try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true, keys: keys).load() == value)
    }

    @Test func switchingEncryptionConvertsTheValue() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeyStore()
        let value = Flags(launches: 5)
        try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: false, keys: keys).save(value)
        #expect(try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true, keys: keys).load() == value)
        #expect(Crypt.isEncrypted(try #require(defaults.data(forKey: "SnappyDB.Flags"))))
        #expect(try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: false, keys: keys).load() == value)
        #expect(!Crypt.isEncrypted(try #require(defaults.data(forKey: "SnappyDB.Flags"))))
    }

    @Test func missingKeyKeepsTheEncryptedValue() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true).save(Flags(launches: 1))
        let raw = defaults.data(forKey: "SnappyDB.Flags")
        let service = makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true)
        await #expect(throws: SnappyError.keyNotFound) { try await service.save(Flags()) }
        #expect(defaults.data(forKey: "SnappyDB.Flags") == raw)
    }

    @Test func encryptedValueMigrates() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeyStore()
        let crypt = Crypt(isEnabled: true, keyStore: keys, wipes: WipeCounter())
        defaults.set(try crypt.encrypt(Data(#"{"type":"Flags","schema":1,"version":1,"value":{"onboarded":true}}"#.utf8)), forKey: "SnappyDB.Flags")
        #expect(try await makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: true, keys: keys).load() == Flags(onboarded: true, launches: 0))
        let raw = try #require(defaults.data(forKey: "SnappyDB.Flags"))
        #expect(Crypt.isEncrypted(raw))
        #expect(try JSONSerialization.jsonObject(with: crypt.open(raw).data) as? [String: Any] != nil)
    }

    @Test func missingValueBeforeFirstUnlockThrowsAndKeepsTheValue() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: false, protectedData: { false })
        await #expect(throws: SnappyError.deviceLocked) { try await service.load() }
        await #expect(throws: SnappyError.deviceLocked) { try await service.save(Flags()) }
        #expect(defaults.object(forKey: "SnappyDB.Flags") == nil)
    }

    @Test func storedValueLoadsWithoutTheCheck() async throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try await SingleValueService<Flags>(name: "Flags", userDefaults: defaults).save(Flags(onboarded: true))
        let service = makeValue(Flags.self, name: "Flags", userDefaults: defaults, encrypted: false, protectedData: { false })
        #expect(try await service.load()?.onboarded == true)
    }

    @Test func protectedDataIsAvailableHere() {
        #expect(DefaultsStore.probeProtectedData())
    }
}

import Foundation
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Tests

@Suite struct BackupTests {

    @Test func backupIsOffByDefault() async throws {
        let location = tempLocation()
        let service = makeService(location)
        try await service.save(Note(title: "a"))
        try await service.save(Note(title: "b"))
        #expect(!FileManager.default.fileExists(atPath: try backupURL(location).path))
    }

    @Test func firstSaveHasNothingToBackUp() async throws {
        let location = tempLocation()
        try await makeService(location, backup: true).save(Note(title: "a"))
        #expect(!FileManager.default.fileExists(atPath: try backupURL(location).path))
    }

    @Test func backupHoldsTheFileBeforeTheLastWrite() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        try await service.save(Note(title: "a"))
        let first = try rawFile(location)
        try await service.save(Note(title: "b"))
        #expect(try Data(contentsOf: backupURL(location)) == first)
    }

    @Test func restoreBackupUndoesTheLastWrite() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        let a = Note(title: "a")
        try await service.save(a)
        try await service.save(Note(title: "b"))
        try await service.restoreBackup()
        #expect((try await service.fetchAll()) == [a])
        #expect(try await makeService(location, backup: true).load() == [a])
    }

    @Test func restoreBackupRecoversACorruptedFile() async throws {
        let location = tempLocation()
        let a = Note(title: "a"), b = Note(title: "b")
        let writer = makeService(location, backup: true)
        try await writer.save(a)
        try await writer.save(b)
        try Data("not json".utf8).write(to: location.url().appendingPathComponent("Note.json"))
        let service = makeService(location, backup: true)
        await #expect(throws: SnappyError.corrupted) { try await service.load() }
        try await service.restoreBackup()
        #expect((try await service.fetchAll()) == [a])
    }

    @Test func resetKeepsTheBackup() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        let a = Note(title: "a")
        try await service.save(a)
        try await service.save(Note(title: "b"))
        try await service.reset()
        try await service.restoreBackup()
        #expect((try await service.fetchAll()) == [a])
    }

    @Test func firstWriteAfterResetRemovesTheStaleBackup() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        try await service.save(Note(title: "a"))
        try await service.save(Note(title: "b"))
        try await service.reset()
        let c = Note(title: "c")
        try await service.save(c)
        await #expect(throws: SnappyError.backupNotFound) { try await service.restoreBackup() }
        #expect(try await makeService(location, backup: true).load() == [c])
    }

    @Test func writesLeaveOnlyTheFileAndBackup() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        try await service.save(Note(title: "a"))
        try await service.save(Note(title: "b"))
        let names = try FileManager.default.contentsOfDirectory(atPath: location.url().path).sorted()
        #expect(names == ["Note.json", "Note.json.backup"])
    }

    @Test func failedWriteKeepsTheFileAndOlderBackup() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        try await service.save(Note(title: "a"))
        try await service.save(Note(title: "b"))
        let file = try rawFile(location), backup = try Data(contentsOf: backupURL(location))
        let folder = try location.url().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        await #expect(throws: (any Error).self) { try await service.save(Note(title: "c")) }
        #expect(try rawFile(location) == file)
        #expect(try Data(contentsOf: backupURL(location)) == backup)
        #expect((try await service.fetchAll()).map(\.title) == ["a", "b"])
    }

    @Test func unreadableBackupIsRejectedAndFileKept() async throws {
        let location = tempLocation()
        let service = makeService(location, backup: true)
        try await service.save(Note(title: "a"))
        let b = Note(title: "b")
        try await service.save(b)
        try Data("not json".utf8).write(to: backupURL(location))
        await #expect(throws: SnappyError.corrupted) { try await service.restoreBackup() }
        #expect((try await service.fetchAll()).map(\.title) == ["a", "b"])
        #expect(try await makeService(location, backup: true).load().map(\.title) == ["a", "b"])
    }

    @Test func restoreWithoutBackupThrows() async throws {
        let service = makeService(tempLocation(), backup: true)
        await #expect(throws: SnappyError.backupNotFound) { try await service.restoreBackup() }
    }

    @Test func encryptionSwitchEncryptsTheBackup() async throws {
        let location = tempLocation(), keys = MemoryKeyStore()
        try await makeService(location, keys: keys).save(Note(title: "a"))
        let service = makeService(location, encrypted: true, backup: true, keys: keys)
        try await service.load()
        #expect(Crypt.isEncrypted(try Data(contentsOf: backupURL(location))))
        #expect(Crypt.isEncrypted(try rawFile(location)))
        try await service.restoreBackup()
        #expect(try await service.fetchAll().map(\.title) == ["a"])
    }

    @Test func restoredPlainBackupIsEncryptedWhenEnabled() async throws {
        let location = tempLocation(), keys = MemoryKeyStore()
        let note = Note(title: "a")
        try await makeService(location, keys: keys).save(note)
        let service = makeService(location, encrypted: true, backup: true, keys: keys)
        try await service.load()
        try await service.restoreBackup()
        #expect((try await service.fetchAll()) == [note])
        #expect(Crypt.isEncrypted(try rawFile(location)))
    }
}

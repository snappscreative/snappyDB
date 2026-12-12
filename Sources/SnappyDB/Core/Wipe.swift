import Foundation
import Synchronization

// MARK: - WipeCounter

// Counts wipes, so everything cached before one is dropped
package final class WipeCounter: Sendable {

    // MARK: Public Properties
    package static let shared = WipeCounter()

    package var current: Int { value.load(ordering: .acquiring) }

    // MARK: Private Properties
    private let value = Atomic<Int>(0)
    private let gate = WriteGate()
    private let observers = Mutex<[UUID: @Sendable () -> Void]>([:])

    // MARK: init
    package init() {}

    // MARK: Counter Operations

    // Waits while a wipe runs. An operation issued before a wipe that has since finished belonged to the previous user and throws CancellationError;
    // pass issued for work that started before an await, so a wipe during the await cancels what follows. Failures are reported as a SnappyEvent
    package func guarded<R>(_ collection: String, issued: Int? = nil, operation: String = #function, _ body: () throws -> R) throws -> R {
        do {
            return try guarded(issued: issued ?? current, body)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            SnappyEvent.send("failed", collection: collection, error: error, details: ["operation": String(operation.prefix { $0 != "(" })])
            throw error
        }
    }

    // Issued at a given count, so tests can check the cancellation without racing a thread
    package func guarded<R>(issued: Int, _ body: () throws -> R) throws -> R {
        try gate.shared {
            guard current == issued else { throw CancellationError() }
            return try body()
        }
    }

    // Waits for operations in progress, then wipes with none running and counts it before letting them go
    // The count goes up inside the lock, so nothing issued before slips through; the handlers run once it's released
    package func wipe<R>(_ body: () throws -> R) rethrows -> R {
        defer { callObservers() }
        return try gate.exclusive {
            defer { value.add(1, ordering: .releasing) }
            return try body()
        }
    }

    // Counts a wipe without running one, for tests
    package func bump() {
        value.add(1, ordering: .releasing)
        callObservers()
    }

    // Outside the lock, so a handler may use the store
    private func callObservers() {
        let handlers = observers.withLock { Array($0.values) }
        for handler in handlers { handler() }
    }

    // Lets open collections tell their change streams about a wipe
    package func observe(_ id: UUID, _ handler: @escaping @Sendable () -> Void) {
        observers.withLock { $0[id] = handler }
    }

    package func stopObserving(_ id: UUID) {
        _ = observers.withLock { $0.removeValue(forKey: id) }
    }
}

// MARK: - WipeWatch

// The wipe count last seen by one cache
package struct WipeWatch {

    // MARK: Private Properties
    private let wipes: WipeCounter
    private var seen: Int

    // MARK: init
    package init(_ wipes: WipeCounter) {
        self.wipes = wipes
        self.seen = wipes.current
    }

    // MARK: Watch Operations

    // True once after each wipe, so the caller drops what it cached
    package mutating func wiped() -> Bool {
        guard seen != wipes.current else { return false }
        seen = wipes.current
        return true
    }
}

// MARK: - Wipe

package enum Wipe {

    // Files and UserDefaults first, then the Keychain keys only if those went, so a failed delete never leaves encrypted files without their key.
    // Every file step runs even when one fails, and the first error is thrown; operations wait while it runs, and it's counted only after the deletes
    package static func run(folders: [URL], userDefaults: [UserDefaults], wipes: WipeCounter, keychain: () throws -> Void) throws {
        var firstError: Error?
        func attempt(_ step: () throws -> Void) {
            do { try step() } catch { firstError = firstError ?? error }
        }
        wipes.wipe {
            Background.finish {
                for folder in folders {
                    attempt { if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) } }
                }
                for defaults in userDefaults {
                    for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) { defaults.removeObject(forKey: key) }
                }
                if firstError == nil { attempt(keychain) }
            }
        }
        SnappyEvent.send("wipe", collection: nil, error: firstError)
        if let firstError { throw firstError }
    }

    package static let prefix = "SnappyDB."
}

// MARK: - WriteGate

// Operations share it, a wipe holds it alone; unchecked because the lock lives at a fixed address it owns
final class WriteGate: @unchecked Sendable {

    // MARK: Private Properties
    private let lock: UnsafeMutablePointer<pthread_rwlock_t>

    // MARK: init
    init() {
        lock = .allocate(capacity: 1)
        pthread_rwlock_init(lock, nil)
    }

    deinit {
        pthread_rwlock_destroy(lock)
        lock.deallocate()
    }

    // MARK: Gate Operations

    func shared<R>(_ body: () throws -> R) rethrows -> R {
        pthread_rwlock_rdlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        return try body()
    }

    func exclusive<R>(_ body: () throws -> R) rethrows -> R {
        pthread_rwlock_wrlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        return try body()
    }
}

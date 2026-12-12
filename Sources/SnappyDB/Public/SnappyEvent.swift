import Foundation
import Synchronization

// MARK: - SnappyEvent

/// What SnappyDB did or what went wrong, for the app's own reporting; off until the app passes a handler.
/// Anonymized: an event name, the collection's storageName, and details such as an error kind or a version, never objects, values, messages or paths
public struct SnappyEvent: Sendable {

    // MARK: Public Properties
    /// For example "failed", "migrated", "reset", "wipe", "sync", "sync.failed", "fetch.cache"
    public let name: String
    /// The storageName, value name or blob folder, nil for wipe
    public let collection: String?
    /// For example "operation": "save", "error": "corrupted", "from": "1", "to": "2"
    public let details: [String: String]

    // MARK: Private Properties
    private static let handler = Mutex<(@Sendable (SnappyEvent) -> Void)?>(nil)

    // MARK: Reporting

    /// Every event goes to the handler, called on whichever thread the work ran; keep it quick. Nil stops reporting
    public static func report(to handler: (@Sendable (SnappyEvent) -> Void)?) {
        self.handler.withLock { $0 = handler }
    }

    // MARK: init
    package init(name: String, collection: String?, details: [String: String]) {
        self.name = name
        self.collection = collection
        self.details = details
    }

    /// Also for packages built on SnappyDB, so one handler sees everything; skipped entirely without a handler, and an error adds its kind and number, not its text
    public static func send(_ name: String, collection: String? = nil, error: (any Error)? = nil, details: [String: String] = [:]) {
        guard let handler = handler.withLock({ $0 }) else { return }
        var details = details
        if let error { details.merge(describe(error)) { _, new in new } }
        handler(SnappyEvent(name: name, collection: collection, details: details))
    }

    // MARK: Private

    private static func describe(_ error: any Error) -> [String: String] {
        guard let error = error as? SnappyError else {
            let nsError = error as NSError
            return ["error": nsError.domain, "code": String(nsError.code)]
        }
        var details = ["error": error.name]
        if let number = error.version ?? error.schema ?? error.statusCode ?? error.code.map(Int.init) ?? error.status.map(Int.init) { details["code"] = String(number) }
        return details
    }
}

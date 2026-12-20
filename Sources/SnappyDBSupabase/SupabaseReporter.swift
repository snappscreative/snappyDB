import Foundation
import SnappyDB

// MARK: - SupabaseReporter

/// Inserts each event into the `snappy_events` table from the repo's schema, as a dashboard; sent in the background with the publishable key only, so rows carry no user.
/// Events while offline are dropped.
public struct SupabaseReporter: Sendable {

    // MARK: Private Properties
    private let api: SupabaseAPI
    private let table: String
    private let app: [String: String]

    // MARK: init
    public init(connection: SupabaseConnection, table: String = "snappy_events") {
        self.api = SupabaseAPI(connection: connection)
        self.table = table
        let info = Bundle.main.infoDictionary
        self.app = ["app": Bundle.main.bundleIdentifier ?? "unknown",
                    "app_version": info?["CFBundleShortVersionString"] as? String ?? "unknown",
                    "os": ProcessInfo.processInfo.operatingSystemVersionString]
    }

    // MARK: Reporting

    /// Pass `reporter.send` to `SnappyEvent.report(to:)`.
    public func send(_ event: SnappyEvent) {
        var row: [String: Any] = app
        row["name"] = event.name
        row["collection"] = event.collection ?? NSNull()
        row["details"] = event.details
        guard let body = try? JSONSerialization.data(withJSONObject: row) else { return }
        let api = api, table = table
        Task.detached(priority: .background) { _ = try? await api.send(path: "rest/v1/\(table)", body: body, prefer: "return=minimal", signedIn: false) }
    }
}

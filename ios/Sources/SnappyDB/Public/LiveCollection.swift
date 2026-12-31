import Foundation
import Observation

// MARK: - LiveCollection

/// A `Service`'s objects, kept current on the main actor for a list to show.
/// SwiftUI views that read `items` update by themselves. So does UIKit on iOS 26 when `items` is read in `updateProperties()`,
/// in `layoutSubviews()`, or in a cell's configuration update handler.
/// It works the same for a JSON file, a database and Supabase. Give a big collection a query with a limit.
@MainActor
@Observable
public final class LiveCollection<T: Storable> {

    // MARK: Public Properties
    /// The objects now, in the query's order; empty until the first read.
    public private(set) var items: [T] = []
    /// False until the first read finishes, to tell "still loading" from "empty".
    public private(set) var isLoaded = false
    /// Why the data couldn't be read; nil again after the next successful read, such as after `reset()`.
    public private(set) var error: (any Error)?
    /// What is shown; nil shows everything. Change it with `show(_:)`.
    public private(set) var query: Query<T>?

    // MARK: Private Properties
    @ObservationIgnored private let service: any ServiceProtocol<T>
    @ObservationIgnored private var task: Task<Void, Never>?

    // MARK: init
    public init(_ service: any ServiceProtocol<T>, matching query: Query<T>? = nil) {
        self.service = service
        self.query = query
        observe()
    }

    deinit {
        task?.cancel()
    }

    // MARK: Operations

    /// Shows another query's results, for searching, sorting, or a higher limit to load the next page.
    /// The current items stay until the new ones are read.
    public func show(_ query: Query<T>?) {
        self.query = query
        observe()
    }

    // MARK: Private

    // The task never holds on to self while it waits, so letting go of the collection ends the stream
    private func observe() {
        task?.cancel()
        let source = query.map(Changes.matching) ?? .all
        task = Task { [weak self, service] in
            do {
                // The stream opens first, so no change is missed. It stays silent when a read fails, so the read is what reports why
                let stream = try await source.open(service)
                do {
                    let current = try await source.read(service)
                    if !Task.isCancelled { self?.receive(current) }
                } catch {
                    if !Task.isCancelled { self?.error = error }
                }
                for await items in stream {
                    guard !Task.isCancelled, let self else { return }
                    self.receive(items)
                }
            } catch {
                if !Task.isCancelled { self?.error = error }
            }
        }
    }

    // Views are told only about real changes
    private func receive(_ new: [T]) {
        if items != new { items = new }
        if !isLoaded { isLoaded = true }
        if error != nil { error = nil }
    }
}

// MARK: - Changes

// Everything, or one query's results
private enum Changes<T: Storable> {
    case all
    case matching(Query<T>)

    func open(_ service: any ServiceProtocol<T>) async throws -> AsyncStream<[T]> {
        switch self {
        case .all: return try await service.changes()
        case .matching(let query): return try await service.changes(matching: query)
        }
    }

    func read(_ service: any ServiceProtocol<T>) async throws -> [T] {
        switch self {
        case .all: return try await service.fetchAll()
        case .matching(let query): return try await service.fetch(query)
        }
    }
}

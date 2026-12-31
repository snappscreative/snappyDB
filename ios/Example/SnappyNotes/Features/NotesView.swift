import SnappyDB
import SwiftUI

/// Basic: a JSON file, a change stream, and a value in UserDefaults.
struct NotesView: View {

    // MARK: - Properties

    private let notes = Service<Note>()
    private let preferences = SingleValueService<Preferences>(name: "Preferences", userDefaults: .standard)

    @State private var current: [Note] = []
    @State private var launches = 0
    @State private var failure: String?

    // MARK: - Body

    var body: some View {
        NotesScreen(
            title: "Notes",
            subtitle: "Basic · Note.json · launch \(launches)",
            symbol: "note.text",
            tint: Style.Palette.accent,
            notes: current,
            onSave: { note in run { try await notes.save(note) } },
            onDelete: { note in run { try await notes.delete(note) } }
        )
        .alert("Couldn't save", isPresented: Binding { failure != nil } set: { if !$0 { failure = nil } }) {
            Button("OK") {}
        } message: {
            Text(failure ?? "")
        }
        .task { await countLaunch() }
        .task {
            do {
                for await all in try await notes.changes() { current = all }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    // MARK: - Private

    // A failed write shows why instead of disappearing
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { failure = error.localizedDescription }
        }
    }

    private func countLaunch() async {
        var value = (try? await preferences.load()) ?? Preferences()
        value.launches += 1
        try? await preferences.save(value)
        launches = value.launches
    }
}

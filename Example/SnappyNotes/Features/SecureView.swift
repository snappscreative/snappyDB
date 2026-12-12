import SnappyDBAdvanced
import SwiftUI

/// Advanced: an encrypted file with a backup of the last write.
struct SecureView: View {

    // MARK: - Properties

    private let secrets = Service<Secret>(encryptionEnabled: true, backupEnabled: true)

    @State private var current: [Secret] = []
    @State private var message: String?

    // MARK: - Body

    var body: some View {
        NotesScreen(
            title: "Secure",
            subtitle: "Advanced · Secret.json, encrypted",
            symbol: "lock.fill",
            tint: Style.Palette.orange,
            notes: current.map { Note(id: $0.id, title: $0.title, body: $0.body, createdAt: $0.createdAt) },
            onSave: { note in run { try await secrets.save(Secret(id: note.id, title: note.title, body: note.body, createdAt: note.createdAt)) } },
            onDelete: { note in run { try await secrets.delete(Secret(id: note.id, title: note.title)) } },
            footer: footer
        )
        .task {
            do {
                for await all in try await secrets.changes() { current = all }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    // MARK: - Private

    private var footer: some View {
        VStack(spacing: Style.Spacing.small) {
            Button("Undo last write", systemImage: "arrow.uturn.backward", action: undo)
                .buttonStyle(.bordered)
                .tint(Style.Palette.orange)
            if let message {
                Text(message).font(.footnote).foregroundStyle(Style.Palette.secondaryText)
            }
        }
    }

    // A failed write shows why instead of disappearing
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { message = error.localizedDescription }
        }
    }

    private func undo() {
        Task {
            do {
                try await secrets.restoreBackup()
                message = "Restored the file from before the last write."
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

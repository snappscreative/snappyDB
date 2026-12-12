import SnappyDB
import SwiftUI

/// Every file SnappyDB wrote, and a wipe as at sign-out.
struct StorageView: View {

    // MARK: - Properties

    @State private var files: [StorageFile] = []
    @State private var confirmingWipe = false

    // MARK: - Body

    var body: some View {
        ScreenView(
            title: "Storage",
            subtitle: "Application Support/SnappyDB",
            symbol: "externaldrive.fill",
            tint: Style.Palette.accent,
            trailing: { CircleButton(symbol: "trash", label: "Wipe this device", tint: Style.Palette.warning) { confirmingWipe = true } },
            content: {
                if files.isEmpty {
                    EmptyStateView(symbol: "tray", title: "No files yet", message: "Add something in another tab, then come back.", tint: Style.Palette.accent)
                } else {
                    ForEach(files) { file in
                        NavigationLink { StorageFileDetailView(file: file) } label: { row(for: file) }
                            .buttonStyle(.plain)
                    }
                }
            }
        )
        .confirmationDialog("Wipe this device?", isPresented: $confirmingWipe, titleVisibility: .visible) {
            Button("Wipe this device", role: .destructive) { Task { await wipe() } }
        } message: {
            Text("This deletes everything on this device and signs out. Tasks already on the server stay there, but this app can't get them back, because a new anonymous user starts next time.")
        }
        .onAppear { files = StorageFile.loadAll() }
        .refreshable { files = StorageFile.loadAll() }
    }

    // MARK: - Private

    private func row(for file: StorageFile) -> some View {
        HStack(spacing: Style.Spacing.medium) {
            Image(systemName: file.symbol).foregroundStyle(file.tint).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.path).font(.headline).foregroundStyle(Style.Palette.text)
                Text(file.sizeText).font(.caption).foregroundStyle(Style.Palette.secondaryText)
            }
            Spacer(minLength: 0)
            Text(file.kind.rawValue).font(.caption.weight(.semibold)).foregroundStyle(file.tint)
        }
        .card()
    }

    // Files, UserDefaults keys and Keychain keys; open Services start empty. The demo's sign-in goes too, as at sign-out
    private func wipe() async {
        try? await SnappyOperation.wipe().run()
        await AnonymousSession.shared?.clear()
        files = StorageFile.loadAll()
    }
}

// MARK: - StorageFile

struct StorageFile: Identifiable {

    // MARK: Properties

    enum Kind: String {
        case json = "JSON"
        case encrypted = "Encrypted"
        case database = "SQLite"
        case other = "File"
    }

    let path: String
    // Nil for a database, which is shown by its size and row count rather than its bytes
    let data: Data?
    let size: Int
    var id: String { path }

    var kind: Kind {
        guard let data else { return .database }
        if data.starts(with: Data("SNAPPYDB1".utf8)) { return .encrypted }
        return (try? JSONSerialization.jsonObject(with: data)) == nil ? .other : .json
    }

    var sizeText: String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }
    var tint: Color { kind == .encrypted ? Style.Palette.orange : kind == .database ? Style.Palette.green : Style.Palette.accent }
    var symbol: String { kind == .encrypted ? "lock.fill" : kind == .database ? "cylinder.fill" : "doc.text.fill" }

    var contents: String {
        guard let data else { return "" }
        switch kind {
        case .json:
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return "" }
            return String(decoding: pretty, as: UTF8.self)
        default:
            return data.prefix(96).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
    }

    // MARK: Loading

    static func loadAll() -> [StorageFile] {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("SnappyDB"),
              let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && !$0.lastPathComponent.hasSuffix("-wal") && !$0.lastPathComponent.hasSuffix("-shm") }
            .compactMap { url in
                let path = String(url.path.dropFirst(root.path.count + 1))
                // A database is read through SQLite, never as bytes, which may still be in its WAL
                guard !url.pathExtension.hasPrefix("sqlite") else {
                    let size = ["", "-wal"].compactMap { (try? FileManager.default.attributesOfItem(atPath: url.path + $0))?[.size] as? Int }.reduce(0, +)
                    return StorageFile(path: path, data: nil, size: size)
                }
                guard let data = try? Data(contentsOf: url) else { return nil }
                return StorageFile(path: path, data: data, size: data.count)
            }
            .sorted { $0.path < $1.path }
    }
}

// MARK: - StorageFileDetailView

struct StorageFileDetailView: View {

    // MARK: Properties

    let file: StorageFile
    @State private var rows: Int?

    // MARK: Body

    var body: some View {
        ScrollView {
            Text(file.kind == .database ? databaseText : file.contents)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Style.Palette.text)
                .textSelection(.enabled)
                .card()
                .padding(Style.Spacing.large)
        }
        .background(Style.Palette.background.ignoresSafeArea())
        .navigationTitle(file.path)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Entry is the one database model here with its own Service; a cache is counted by its Supabase tab
            guard file.path == "Entry.sqlite" else { return }
            rows = try? await Entry.service.count()
        }
    }

    private var databaseText: String {
        let size = "SQLite database, \(file.sizeText)"
        guard let rows else { return size }
        return size + "\n\(rows.formatted()) rows"
    }
}

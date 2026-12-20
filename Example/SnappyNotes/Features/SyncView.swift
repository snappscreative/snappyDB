import SnappyDBSupabase
import SwiftUI

/// Supabase: saves queue on the device and sync when asked; reads say where they came from.
struct SyncView: View {

    // MARK: - Properties

    @State private var account = SupabaseAccount.load()
    @State private var tasks: [TaskItem] = []
    @State private var pending = 0
    @State private var draft = ""
    @State private var status = "Not synced yet"

    // MARK: - Body

    var body: some View {
        ScreenView(
            title: "Sync",
            subtitle: "BaaS · Supabase with an offline cache",
            symbol: "icloud.fill",
            tint: Style.Palette.purple,
            trailing: { CircleButton(symbol: "arrow.triangle.2.circlepath", label: "Sync", tint: Style.Palette.purple) { Task { await sync() } } },
            content: {
                if let account {
                    HStack {
                        TextField("New task", text: $draft)
                            .field()
                            .onSubmit { Task { await add(account) } }
                        CircleButton(symbol: "plus", label: "Add task", tint: Style.Palette.purple) { Task { await add(account) } }
                    }
                    Text("\(status) · \(pending) waiting to upload")
                        .font(.footnote)
                        .foregroundStyle(Style.Palette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(tasks) { task in
                        Text(task.title).foregroundStyle(Style.Palette.text).card()
                    }
                } else {
                    EmptyStateView(symbol: "key", title: "No Supabase project", message: "Add Supabase.plist with url and key, and run supabase/schema.sql in the project.", tint: Style.Palette.purple)
                }
            }
        )
        .task {
            guard let account else { return }
            do {
                for await all in try await account.tasks.changes() {
                    tasks = all
                    pending = (try? await account.tasks.pendingCount()) ?? 0
                }
            } catch {
                status = message(for: error)
            }
        }
    }

    // MARK: - Private

    // Saved on the device at once, uploaded at the next sync
    private func add(_ account: SupabaseAccount) async {
        guard !draft.isEmpty else { return }
        do {
            try await account.tasks.save(TaskItem(title: draft), to: .queued)
            draft = ""
        } catch {
            status = message(for: error)
        }
        pending = (try? await account.tasks.pendingCount()) ?? 0
    }

    private func sync() async {
        guard let account else { return }
        do {
            try await account.tasks.sync()
            status = "Synced \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch {
            status = message(for: error)
        }
        pending = (try? await account.tasks.pendingCount()) ?? 0
    }

    private func message(for error: Error) -> String {
        switch error {
        case SnappyError.unreachable, SnappyError.timedOut: "Offline"
        case let error as SnappyError where error.needsAppUpdate: "Some tasks need a newer version of the app"
        default: error.localizedDescription
        }
    }
}

// MARK: - SupabaseAccount

/// The project from Supabase.plist, signed in anonymously; a real app passes its own sign-in's token.
struct SupabaseAccount: Sendable {

    // MARK: Properties

    let tasks: Service<TaskItem>

    // MARK: Loading

    static func load() -> SupabaseAccount? {
        guard let session = AnonymousSession.shared else { return nil }
        let connection = SupabaseConnection(url: session.url, apiKey: session.key) { try await session.token() }
        return SupabaseAccount(tasks: Service<TaskItem>(supabase: connection))
    }
}

// MARK: - AnonymousSession

/// Signs in once without an account and keeps the session, refreshing the token before it expires; one for the whole app, so a wipe clears the one in use.
actor AnonymousSession {

    // MARK: Properties

    static let shared: AnonymousSession? = {
        guard let file = Bundle.main.url(forResource: "Supabase", withExtension: "plist"),
              let plist = NSDictionary(contentsOf: file) as? [String: String],
              let text = plist["url"], let url = URL(string: text), let key = plist["key"] else { return nil }
        return AnonymousSession(url: url, key: key)
    }()

    nonisolated let url: URL
    nonisolated let key: String
    private var session: Session? = Session.saved
    // Callers that ask while a sign-in is running share it, so they never become two different users
    private var renewing: Task<String, Error>?

    private struct Session: Codable {
        var access: String
        var refresh: String
        var expiresAt: Date

        static let key = "SnappyNotes.session"

        static var saved: Session? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        }
    }

    private struct Rejected: Error {}

    // MARK: Lifecycle

    init(url: URL, key: String) {
        self.url = url
        self.key = key
    }

    // MARK: Token

    /// The saved token while it has a minute left; then a refresh, which keeps the same user and so the same cache.
    /// A new anonymous user only when there's no session or the server refused the refresh; a network failure throws.
    func token() async throws -> String? {
        if let session, session.expiresAt > .now.addingTimeInterval(60) { return session.access }
        if let renewing { return try await renewing.value }
        let task = Task { try await renew() }
        renewing = task
        defer { renewing = nil }
        return try await task.value
    }

    private func renew() async throws -> String {
        if let refresh = session?.refresh {
            do {
                return try await store(post("auth/v1/token", query: "grant_type=refresh_token", body: ["refresh_token": refresh]))
            } catch is Rejected {
                // The refresh token is no longer valid; start over as a new user below
            }
        }
        return try await store(post("auth/v1/signup", body: [:]))
    }

    /// Forgets the session at a wipe, so the next launch starts as a new anonymous user.
    func clear() {
        session = nil
        renewing = nil
        UserDefaults.standard.removeObject(forKey: Session.key)
    }

    // MARK: Private

    private func post(_ path: String, query: String? = nil, body: [String: String]) async throws -> [String: Any] {
        var components = URLComponents(url: url.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.query = query
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 400 || status == 401 { throw Rejected() }
        guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func store(_ response: [String: Any]) throws -> String {
        guard let access = response["access_token"] as? String, let refresh = response["refresh_token"] as? String else { throw URLError(.badServerResponse) }
        let lifetime = (response["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        let session = Session(access: access, refresh: refresh, expiresAt: .now.addingTimeInterval(lifetime))
        self.session = session
        UserDefaults.standard.set(try JSONEncoder().encode(session), forKey: Session.key)
        return access
    }
}

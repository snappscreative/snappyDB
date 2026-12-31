import SnappyDB
import SwiftUI

@main
struct SnappyNotesApp: App {

    // MARK: - Body

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {

    // MARK: - Body

    var body: some View {
        TabView {
            NotesView()
                .tabItem { Label("Basic", systemImage: "note.text") }
            SearchView()
                .tabItem { Label("Database", systemImage: "magnifyingglass") }
            SecureView()
                .tabItem { Label("Advanced", systemImage: "lock.fill") }
            SyncView()
                .tabItem { Label("Supabase", systemImage: "icloud.fill") }
            StorageView()
                .tabItem { Label("Storage", systemImage: "externaldrive.fill") }
        }
        .tint(Style.Palette.accent)
    }
}

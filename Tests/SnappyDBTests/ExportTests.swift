import Foundation
import Testing
import SnappyDBSupabase

// Importing only the Supabase product brings in Advanced and Basic too
@Suite struct ExportTests {

    @Test func supabaseImportIncludesEveryTier() {
        let encrypted = Service<Note>(encryptionEnabled: true, location: .directory(FileManager.default.temporaryDirectory))
        _ = encrypted
        _ = Query<Note>().limit(1)
    }
}

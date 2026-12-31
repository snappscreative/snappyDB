import SnappyDB
import SwiftUI

/// Basic: a SQLite database with queries that run in the database, for lists too big for memory.
struct SearchView: View {

    // MARK: - Properties

    private let entries = Entry.service
    private static let categories = ["Fruit", "Vegetable", "Grain", "Nut", "Herb"]
    // Lowercase, since contains is case-sensitive, as on the server
    private static let words = ["apple", "banana", "carrot", "date", "endive", "fig", "garlic", "hazelnut", "iceberg", "jalapeño", "kale", "lemon", "mango", "nutmeg", "oat", "pear", "quinoa", "rice", "sage", "thyme"]

    @State private var text = ""
    @State private var results: [Entry] = []
    @State private var total = 0
    @State private var matching = 0
    @State private var seeding = false

    // MARK: - Body

    var body: some View {
        ScreenView(
            title: "Search",
            subtitle: "Basic · Entry.sqlite · \(total.formatted()) rows",
            symbol: "magnifyingglass",
            tint: Style.Palette.green,
            trailing: {
                CircleButton(symbol: "plus", label: "Add 10,000 rows", tint: Style.Palette.green) { Task { await seed() } }
                    .disabled(seeding)
            },
            content: {
                TextField("Search titles", text: $text)
                    .field()
                    .textInputAutocapitalization(.never)
                if total == 0 {
                    EmptyStateView(symbol: "tray", title: "No rows yet", message: "Tap + to add 10,000 rows in one write.", tint: Style.Palette.green)
                } else {
                    Text("\(matching.formatted()) matches, first \(results.count) shown")
                        .font(.footnote)
                        .foregroundStyle(Style.Palette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(results) { entry in
                        HStack {
                            Text(entry.title).foregroundStyle(Style.Palette.text)
                            Spacer()
                            Text(entry.category).font(.caption).foregroundStyle(Style.Palette.green)
                        }
                        .card()
                    }
                }
            }
        )
        .task(id: text) { await search() }
    }

    // MARK: - Private

    // Ids continue from the count read now, not from what the screen last showed
    private func seed() async {
        seeding = true
        defer { seeding = false }
        let start = (try? await entries.count()) ?? total
        let rows = (1...10_000).map { index in
            let id = start + index
            return Entry(id: id, title: "\(Self.words[id % Self.words.count]) \(id)", category: Self.categories[id % Self.categories.count])
        }
        try? await entries.save(rows)
        await search()
    }

    // Filter, sort and page in SQL; only one page is ever decoded
    private func search() async {
        var query = Query<Entry>().sorted(by: "title")
        if !text.isEmpty { query = query.where("title", .contains, text) }
        total = (try? await entries.count()) ?? 0
        matching = (try? await entries.count(query)) ?? 0
        results = (try? await entries.fetch(query.limit(20))) ?? []
    }
}

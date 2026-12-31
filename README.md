# SnappyDB

Typed storage for Swift apps, in three tiers, and [for Android](android/README.md) with the same files and tables. Start with JSON files and SQLite, add encryption and iCloud when the data needs protecting, and sync with Supabase when it needs a server. Each tier uses the same `Service` calls, so moving up a tier is a one-line change.

| <img src="docs/images/basic.gif" width="240"> | <img src="docs/images/advanced.gif" width="240"> | <img src="docs/images/supabase.gif" width="240"> |
|:---:|:---:|:---:|
| **Basic**: notes, then 20,000 rows searched in SQLite | **Advanced**: an encrypted file on disk | **Supabase**: queued saves, then a sync |

## Tiers

| | 1. Basic | 2. Advanced | 3. BaaS |
|---|---|---|---|
| Import | `SnappyDB` | `SnappyDBAdvanced` | `SnappyDBSupabase` |
| Storage | JSON files, SQLite, UserDefaults, local blobs | Encryption with Keychain keys, backups, iCloud blobs, app groups | Supabase with a SQLite cache on the device |
| Tools | Query, change streams, migrations, `replace(with:)`, `verify()`, `reset()`, wipe, events | `restoreBackup()`, shared Keychain access groups | Read and write policies, `sync()`, `pendingCount()`, event reporter |
| Setup | None | App Groups or iCloud capability, only for those | A Supabase project and `supabase/schema.sql` |

**Which tier?**

1. Settings, lists and files that stay on the device: **Basic**.
2. Thousands of rows: still **Basic**, with `Service(database:)`.
3. Sensitive data, an undo for the last write, a widget, or files in iCloud: **Advanced**.
4. Accounts, or the same data on several devices: **BaaS**.

Each import includes the tiers below it. Pick the highest one you need.

## Install

In Xcode, choose **File › Add Package Dependencies**, enter `https://github.com/snappscreative/snappyDB`, and add the product for your tier. With SwiftPM:

```swift
.package(url: "https://github.com/snappscreative/snappyDB", from: "1.3.0")
```

## Quick start

```swift
import SnappyDB

struct Note: Storable {
    static let storageName = "Note"   // the file name: keep it once shipped

    var id = UUID()
    var title: String
    var done = false
}

let notes = Service<Note>()

try await notes.save(Note(title: "Groceries"))
let open = try await notes.fetch(Query().where("done", .equals, false))

for await all in try await notes.changes() {
    // every note now, then after each change
}
```

`Service` is a lightweight handle. Make one wherever you need it: every `Service` for the same type and location shares one open file, so writes are never lost and every change stream sees every change.

## Basic

**Collections.** `Service<T>()` keeps `<storageName>.json` in `Application Support/SnappyDB`. `Service<T>(database: .local)` keeps `<storageName>.sqlite` instead, and filters, sorts and pages in SQL. Both answer the same queries the same way. When you switch a type from one to the other, its data moves over once, on first use: the new file is written in full before it replaces anything, and the old file and its copies are then removed. If more than one old file is found, only the newest is used.

**Queries.** Fields are the stored JSON keys, with nested ones like `"owner.name"`. Comparisons are case-sensitive. `count` ignores `limit`.

```swift
Query<Note>().where("title", .contains, "trip").sorted(by: "title").limit(20, offset: 40)
```

**Values and blobs.**

```swift
let settings = SingleValueService<Settings>(name: "Settings")                        // values/Settings.json
let flags = SingleValueService<Flags>(name: "Flags", userDefaults: .standard)        // SnappyDB.Flags
let audio = BlobService(folder: "Recordings")                                         // blobs/Recordings/
```

**Migrations.** Give a model a `version` and a `migrate` step. The data from before the migration is kept, in UserDefaults too, and `restoreMigrationCopy()` puts it back. A step may not change an id.

```swift
struct Note: Storable {
    static let storageName = "Note"
    static var version: Int { 2 }

    static func migrate(_ object: inout [String: Any], from version: Int) throws {
        if version == 1 { object["title"] = object.removeValue(forKey: "text") }
    }
    // ...
}
```

**Live lists.** A `LiveCollection` keeps a service's objects current on the main actor, the same way for a file, a database and Supabase.

```swift
let recent = LiveCollection(notes, matching: Query().sorted(by: "title").limit(50))

List(recent.items) { Text($0.title) }                                  // SwiftUI updates by itself

override func updateProperties() {                                     // and so does UIKit, when items is read here (iOS 26; see below for 18)
    super.updateProperties()
    show(recent.items)
}

recent.show(Query().sorted(by: "title").limit(100))                    // the next page, a search, another order
```

On iOS 18, set `UIObservationTrackingEnabled` to true in Info.plist and read `items` in `viewWillLayoutSubviews()` instead.

`isLoaded` tells "still loading" from "empty", and `error` says why the data couldn't be read. Letting go of the collection ends it.

**Which storage?** One value: `SingleValueService`. A short list that is loaded whole: `Service`. A list that keeps growing: `Service(database:)`, shown with a limit. Images and recordings: `BlobService`.

**Errors.** Data that can't be read is never written over. `error.canReset` says when `reset()` is the way out. `reset(keepingCopyIn:)` copies the damaged file to a folder first. `error.needsAppUpdate` covers data written by a newer version of the app. `deviceLocked` means try again after the first unlock.

**Sign-out.** `try await SnappyOperation.wipe().run()` deletes every file, UserDefaults value and Keychain key SnappyDB made. Keys go last, only once the files are gone. Open services start empty.

## Advanced

```swift
import SnappyDBAdvanced

let journal = Service<Entry>(encryptionEnabled: true, backupEnabled: true)
try await journal.restoreBackup()                       // the file before the last write

let shared = Service<Item>(location: .appGroup("group.com.example.app"))
let flags = SingleValueService<Flags>(name: "Flags", appGroup: "group.com.example.app")
let photos = BlobService(folder: "Photos", iCloud: .visibleInFiles)
```

- **Encryption** uses AES-256-GCM, with one key per type in the Keychain, readable after first unlock. Turn it on or off whenever you like: the file is converted on the next read, and the key is deleted once nothing encrypted is left. SQLite and iCloud files are not encrypted. They rely on the device's Data Protection, and iCloud files have to open on every device.
- **App groups** share files with your widget and other extensions. Writes are coordinated between processes, and a change one process makes is read again by the other.
- **iCloud blobs** live in the app's iCloud container. To stop using iCloud, ship one release that calls `moveAll(to:)` with a local `BlobService`, then drop it.

## BaaS: Supabase

Run `supabase/schema.sql` once in your project. Then:

```swift
import SnappyDBSupabase

let connection = SupabaseConnection(url: projectURL, apiKey: publishableKey) { await auth.accessToken }
let tasks = Service<TaskItem>(supabase: connection)

try await tasks.save(task)                              // queued on the device
try await tasks.save(task, to: .remote)                 // Supabase must take it
let page = try await tasks.fetch(query, from: .remoteFirst)   // page.source says where it came from
try await tasks.sync()                                  // push the queue, pull every change
```

- The cache belongs to the user who first synced it. While another user's token is in use, every call throws `differentUser`, so run `SnappyOperation.wipe()` at sign-out. Signed out, the device's own data stays readable.
- The token closure is called on every call, so keep it cheap, and return a token that hasn't expired.
- Remote calls run one at a time, in order, so an older upload never lands after a newer one.
- Rows are pulled in the order the database committed them, so a slow transaction is never skipped. A transaction left open anywhere on the database holds pulls back until it ends.
- An older app version can't overwrite a row a newer one wrote. `save(_:to: .remote)` throws `newerVersion`. A queued change is held on the device, while the rest of the queue uploads and the pull still runs. `sync()` then throws `newerVersion`, so you can ask the user to update. After the update, the held change uploads and replaces the row.
- Local data of a type that moves to Supabase is queued for upload once.
- `schema.sql` lets the publishable key insert into `snappy_events`, for `SupabaseReporter`. Without the reporter, revoke that grant, as the comment in the file says.

### Spaces: data a league, a club or a team shares

Run `supabase/spaces.sql` after `schema.sql`. Make the space once in the SQL editor, with its join code and a rule for each collection. The comments in the file show how, and how to make the first admin.

```swift
let mine = try await Space.join(connection, code: code, name: name, details: ["mobile": mobile])
mine.me.isApproved                                      // false until an admin approves

let league = Space(connection, id: mine.spaceID)
let games = Service<Game>(space: league)                // the same calls as any Service
await games.keepSynced(every: .seconds(10))             // while a screen is open, until its task is cancelled

try await league.members()                              // for admins: approve, setRole, remove, setCode
```

- The database enforces the rules, not the app. A rule lets every member, only the owner or only admins read or write a collection. A collection without a rule is closed.
- `details`, such as a mobile number, are seen by that member and the admins only.
- `MemberKeyed` gives each member one object per parent, such as an RSVP for a night. With an `owner` write rule nobody can answer twice or for someone else.
- A queued change the server refuses is undone on the device, and the next `sync()` throws `notAllowed` once, or `refused` with the message from your own trigger as `reason`. The rest of the queue is saved.
- A removed member's device drops the space's data at its next call to Supabase, which throws `notMember`.
- A space's cache is its own file. Data the user already had on the device is never moved into it.

## Prototyping

- Seed mock data in one write with `try await notes.replace(with: Note.samples)`.
- The Storage tab in the example shows every file SnappyDB wrote, which is useful when an AI assistant is writing code against it.
- `ServiceProtocol`, `SingleValueServiceProtocol` and `BlobServiceProtocol` let you swap in mocks for previews and tests.

## Example

`ios/Example/SnappyNotes` has one tab per tier and a Storage tab with a wipe button.

**Open the app.** Clone the repo, install [XcodeGen](https://github.com/yonaskolb/XcodeGen), and run `xcodegen` in `ios/Example/` to generate `SnappyNotes.xcodeproj`.

**Supabase tab, local.** The Sync tab needs a Supabase project and anonymous sign-ins. To try it without a hosted project, run [Supabase](https://supabase.com/docs/guides/local-development) locally from the repo root (Docker required):

```bash
supabase start
supabase status   # API URL and anon key
```

Add `ios/Example/SnappyNotes/Supabase.plist` (gitignored) with `url` set to `http://127.0.0.1:54321` and `key` to the local **anon** `publishable` key from `supabase status`. The repo’s `supabase/` folder already enables anonymous sign-ins and applies `supabase/schema.sql` on start.

**Supabase tab, hosted.** Or create a project on [supabase.com](https://supabase.com), run `supabase/schema.sql` in the SQL editor, turn on **Anonymous sign-ins** under Authentication, and put the project `url` and publishable `key` in `Supabase.plist`. Supabase’s free plan only allows two active projects, so local development is a good way to experiment without using a slot.

## Requirements

iOS 18, macOS 15, tvOS 18, watchOS 11 and visionOS 2 and later, with Swift 6.2. There are no dependencies.

The file formats are checked in as golden files in `ios/Tests/SnappyDBTests/Fixtures`, so other platforms can read and write the same data.

## License

MIT

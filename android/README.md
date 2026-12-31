# SnappyDB for Android

The same storage as the Swift package: the same names, file formats, queries and Supabase tables. Kotlin, Android 8 (API 26) and later.

```kotlin
@Serializable
data class Note(override val id: String, val title: String, val done: Boolean = false) : Storable {
    companion object : Model<Note>("Note", { Note.serializer() })   // the file name: keep it once shipped
}

val notes = Service(Note)

notes.save(Note("1", "Groceries"))
val open = notes.fetch(Query().where("done", Comparison.EQUALS, false))
notes.changes().collect { all -> }                                  // every note now, then after each change
```

Nothing to start: the library's manifest does it before your `Application` runs.

| | Swift | Kotlin |
|---|---|---|
| JSON file | `Service<Note>()` | `Service(Note)` |
| SQLite | `Service<Note>(database: .local)` | `Service(Note, database = true)` |
| Encrypted, with a backup | `Service<Note>(encryptionEnabled: true, backupEnabled: true)` | `Service(Note, encryptionEnabled = true, backupEnabled = true)` |
| Synced | `Service<Note>(supabase: connection)` | `Service(Note, connection)` |
| Shared in a space | `Service<Game>(space: league)` | `Service(Game, league)` |
| Joining a space | `Space.join(connection, code: code, name: name)` | `Space.join(connection, code, name)` |
| Which answers | `fetch(query, from: .remoteFirst)` | `fetch(query, from = ReadPolicy.REMOTE_FIRST)` |
| Live list | `LiveCollection(notes)` | `LiveCollection(notes, viewModelScope)` |
| One value | `SingleValueService<Settings>(name: "Settings")` | `SingleValueService("Settings", Settings.serializer())` |
| Small value at launch | `userDefaults: .standard` | `SharedPreferencesStore(context, "SnappyDB")` |
| Files | `BlobService(folder: "Photos")` | `BlobService("Photos")` |
| Sign-out | `SnappyOperation.wipe().run()` | `SnappyOperation.wipe()` |
| Errors | `catch SnappyError.corrupted` | `error.kind == SnappyError.Kind.CORRUPTED` |

## Models shared with an iOS app

Both apps have to write the same JSON. Use the same `storageName`, `version` and keys, and for these types the serializers that write what Swift writes:

| Swift | Kotlin |
|---|---|
| `UUID` | `@Serializable(UUIDSerializer::class) UUID` |
| `Date` | `@Serializable(DateSerializer::class) Instant` |
| `Data` | `@Serializable(DataSerializer::class) ByteArray` |

## Different on purpose

- **Encryption keys** are wrapped by a key in the Android Keystore. That one never leaves the phone, so after a restore on a new phone encrypted files throw `KEY_NOT_FOUND`, where `canReset` is true. Leave `files/SnappyDB` out of Auto Backup if you encrypt.
- **SQLite** ships with the library, because older phones' own SQLite lacks JSON functions.
- **Opened files stay open** until the app ends, so opening one with other options always throws `MISCONFIGURED`. On iOS it's only while a `Service` uses it.
- **iCloud blobs, app groups and Keychain access groups** have no Android counterpart. Widgets share the app's files already.

## Build

```sh
./gradlew :snappydb:test                          # any computer, with the fixtures the Swift tests use
./gradlew :snappydb-android:connectedCheck        # a phone or an emulator
```

`snappydb` is plain Kotlin; `snappydb-android` adds the start-up, SharedPreferences and the Keystore. An app depends on the second.

## Host unit tests

An Android app's `testDebugUnitTest` runs on the host JVM, where `sqlite-bundled` resolves to its Android library and can't load `sqliteJni`. Add `snappydb-test` to the app's unit tests so SQLite-backed storage (`database = true`) works there. It brings the JVM build of `sqlite-bundled`, and it stays out of the APK and AAB.

```kotlin
testImplementation("com.snapps:snappydb-test")
```

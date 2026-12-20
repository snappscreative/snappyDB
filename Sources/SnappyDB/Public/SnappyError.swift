import Foundation
import Security

// MARK: - Struct

/// Everything SnappyDB throws. A struct, so new errors in later versions don't break an exhaustive switch; match with `catch SnappyError.corrupted`.
public struct SnappyError: Error, Hashable, Sendable {

    // MARK: Private Properties
    private let kind: Kind
    // Extra text for the description, left out of equality so `catch` matches on the kind alone
    private var detail: String?

    private enum Kind: Hashable, Sendable {
        case corrupted
        case unsupportedSchema(Int)
        case newerVersion(Int)
        case migrationFailed(Int)
        case encryptionFailed
        case decryptionFailed
        case keyNotFound
        case backupNotFound
        case invalidName
        case iCloudUnavailable
        case iCloudNotPublic
        case deviceLocked
        case keychain(OSStatus)
        case invalidQuery
        case database(Int32)
        case unreachable
        case timedOut
        case notSignedIn
        case httpStatus(Int)
        case misconfigured
        case appGroupUnavailable
        case differentUser
        case notMember
        case pendingApproval
        case notAllowed
        case refused
        case wrongCode
        case nameRequired
        case lastAdmin
        case codeTaken
        case codeTooShort
    }

    // MARK: Public Properties
    public static let corrupted = SnappyError(kind: .corrupted)
    public static let encryptionFailed = SnappyError(kind: .encryptionFailed)
    public static let decryptionFailed = SnappyError(kind: .decryptionFailed)
    public static let keyNotFound = SnappyError(kind: .keyNotFound)
    public static let backupNotFound = SnappyError(kind: .backupNotFound)
    public static let invalidName = SnappyError(kind: .invalidName)
    public static let iCloudUnavailable = SnappyError(kind: .iCloudUnavailable)
    public static let iCloudNotPublic = SnappyError(kind: .iCloudNotPublic)
    public static let deviceLocked = SnappyError(kind: .deviceLocked)
    public static let invalidQuery = SnappyError(kind: .invalidQuery)
    public static let unreachable = SnappyError(kind: .unreachable)
    public static let timedOut = SnappyError(kind: .timedOut)
    public static let notSignedIn = SnappyError(kind: .notSignedIn)
    /// The same file is already open with other options, or by another backend.
    public static let misconfigured = SnappyError(kind: .misconfigured)
    /// The app group isn't in the app's entitlements.
    public static let appGroupUnavailable = SnappyError(kind: .appGroupUnavailable)
    /// Another Supabase user is signed in than the one the cache belongs to. Every call throws it until `SnappyOperation.wipe()`; signed out, local reads still work.
    public static let differentUser = SnappyError(kind: .differentUser)
    /// The user isn't in the space, or was removed. The device's copy of its data is gone.
    public static let notMember = SnappyError(kind: .notMember)
    /// The user joined the space and waits for an admin.
    public static let pendingApproval = SnappyError(kind: .pendingApproval)
    /// The user's role, or the collection's rule, doesn't allow it. A queued change that was refused has been undone on the device.
    public static let notAllowed = SnappyError(kind: .notAllowed)
    /// The app's own database trigger refused it; `reason` is its message. A queued change that was refused has been undone on the device.
    public static let refused = SnappyError(kind: .refused)
    public static let wrongCode = SnappyError(kind: .wrongCode)
    public static let nameRequired = SnappyError(kind: .nameRequired)
    /// The space would have no admin left.
    public static let lastAdmin = SnappyError(kind: .lastAdmin)
    /// Another space uses this join code.
    public static let codeTaken = SnappyError(kind: .codeTaken)
    public static let codeTooShort = SnappyError(kind: .codeTooShort)

    public static func unsupportedSchema(_ schema: Int) -> SnappyError {
        SnappyError(kind: .unsupportedSchema(schema))
    }

    public static func newerVersion(_ version: Int) -> SnappyError {
        SnappyError(kind: .newerVersion(version))
    }

    public static func migrationFailed(_ version: Int) -> SnappyError {
        SnappyError(kind: .migrationFailed(version))
    }

    public static func keychain(_ status: OSStatus) -> SnappyError {
        SnappyError(kind: .keychain(status))
    }

    public static func database(_ code: Int32) -> SnappyError {
        SnappyError(kind: .database(code))
    }

    public static func httpStatus(_ code: Int) -> SnappyError {
        SnappyError(kind: .httpStatus(code))
    }

    /// The newer schema found, for unsupportedSchema
    public var schema: Int? {
        guard case .unsupportedSchema(let schema) = kind else { return nil }
        return schema
    }

    /// The version in the file, for newerVersion and migrationFailed
    public var version: Int? {
        switch kind {
        case .newerVersion(let version), .migrationFailed(let version): return version
        default: return nil
        }
    }

    /// What the app's own trigger said, for refused
    public var reason: String? {
        kind == .refused ? detail : nil
    }

    /// The HTTP status Supabase answered with, for httpStatus
    public var statusCode: Int? {
        guard case .httpStatus(let code) = kind else { return nil }
        return code
    }

    /// Supabase couldn't answer: no connection, too slow, or an error status; the cache may still have the data
    public var isRemote: Bool {
        switch kind {
        case .unreachable, .timedOut, .notSignedIn, .httpStatus: return true
        default: return false
        }
    }

    // A newer version wrote the data, whatever that version is
    package var isNewerVersion: Bool {
        if case .newerVersion = kind { return true }
        return false
    }

    /// The SQLite result code, for database
    public var code: Int32? {
        guard case .database(let code) = kind else { return nil }
        return code
    }

    /// The Keychain status, for keychain
    public var status: OSStatus? {
        guard case .keychain(let status) = kind else { return nil }
        return status
    }

    /// The data is unreadable or its key is gone: offer reset(), or restoreBackup() when there is one
    public var canReset: Bool {
        switch kind {
        case .corrupted, .keyNotFound, .decryptionFailed: return true
        default: return false
        }
    }

    /// A newer app version wrote the data: ask the user to update, never reset
    public var needsAppUpdate: Bool {
        switch kind {
        case .unsupportedSchema, .newerVersion: return true
        default: return false
        }
    }

    /// Lets `catch SnappyError.corrupted` match a thrown error
    public static func ~= (pattern: SnappyError, error: any Error) -> Bool {
        (error as? SnappyError) == pattern
    }

    public static func == (lhs: SnappyError, rhs: SnappyError) -> Bool {
        lhs.kind == rhs.kind
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
    }

    // MARK: init
    private init(kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    // A key or value a Query can't use, with what's wrong in the description
    package static func invalidQuery(reason: String) -> SnappyError {
        SnappyError(kind: .invalidQuery, detail: reason)
    }

    // A failed Supabase request, with what Supabase said in the description
    package static func httpStatus(_ code: Int, message: String?) -> SnappyError {
        SnappyError(kind: .httpStatus(code), detail: message)
    }

    package static func notAllowed(reason: String?) -> SnappyError {
        SnappyError(kind: .notAllowed, detail: reason)
    }

    package static func refused(reason: String?) -> SnappyError {
        SnappyError(kind: .refused, detail: reason)
    }

    // The kind alone, for reports: no paths, values or messages
    package var name: String {
        switch kind {
        case .corrupted: return "corrupted"
        case .unsupportedSchema: return "unsupportedSchema"
        case .newerVersion: return "newerVersion"
        case .migrationFailed: return "migrationFailed"
        case .encryptionFailed: return "encryptionFailed"
        case .decryptionFailed: return "decryptionFailed"
        case .keyNotFound: return "keyNotFound"
        case .backupNotFound: return "backupNotFound"
        case .invalidName: return "invalidName"
        case .iCloudUnavailable: return "iCloudUnavailable"
        case .iCloudNotPublic: return "iCloudNotPublic"
        case .deviceLocked: return "deviceLocked"
        case .keychain: return "keychain"
        case .invalidQuery: return "invalidQuery"
        case .database: return "database"
        case .unreachable: return "unreachable"
        case .timedOut: return "timedOut"
        case .notSignedIn: return "notSignedIn"
        case .httpStatus: return "httpStatus"
        case .misconfigured: return "misconfigured"
        case .appGroupUnavailable: return "appGroupUnavailable"
        case .differentUser: return "differentUser"
        case .notMember: return "notMember"
        case .pendingApproval: return "pendingApproval"
        case .notAllowed: return "notAllowed"
        case .refused: return "refused"
        case .wrongCode: return "wrongCode"
        case .nameRequired: return "nameRequired"
        case .lastAdmin: return "lastAdmin"
        case .codeTaken: return "codeTaken"
        case .codeTooShort: return "codeTooShort"
        }
    }

    // Two open services disagree about one file, with what differs in the description
    package static func misconfigured(_ reason: String) -> SnappyError {
        SnappyError(kind: .misconfigured, detail: reason)
    }

    // A SQLite failure, with SQLite's message in the description
    package static func database(_ code: Int32, message: String) -> SnappyError {
        SnappyError(kind: .database(code), detail: message)
    }

    package static func migrationFailed(_ version: Int, reason: String) -> SnappyError {
        SnappyError(kind: .migrationFailed(version), detail: reason)
    }

    // Protected files fail with EPERM before first unlock; on a Mac EPERM is a sandbox denial, so only data protection platforms map it
    package static func lockedIfProtected(_ error: any Error, dataProtection: Bool = hasDataProtection) -> any Error {
        guard dataProtection, let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission || cocoa.code == .fileWriteNoPermission else { return error }
        guard let underlying = cocoa.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EPERM) else { return error }
        return SnappyError.deviceLocked
    }

    package static var hasDataProtection: Bool {
        #if (os(iOS) && !targetEnvironment(macCatalyst)) || os(tvOS) || os(watchOS) || os(visionOS)
        return !ProcessInfo.processInfo.isiOSAppOnMac
        #else
        return false
        #endif
    }
}

// MARK: LocalizedError

extension SnappyError: LocalizedError {

    public var errorDescription: String? {
        switch kind {
        case .corrupted: return "The stored file is unreadable or was changed outside SnappyDB."
        case .newerVersion(let version): return "The stored file uses version \(version), which is newer than this version of the app supports."
        case .migrationFailed(let version): return "The stored file at version \(version) could not be migrated" + (detail.map { ": \($0)" } ?? ".")
        case .unsupportedSchema(let schema): return "The stored file uses schema \(schema), which is newer than this version of SnappyDB supports."
        case .encryptionFailed: return "The data could not be encrypted."
        case .decryptionFailed: return "The stored file could not be decrypted with the key in the Keychain, or it was damaged."
        case .keyNotFound: return "The stored file is encrypted, but its key is not in the Keychain."
        case .backupNotFound: return "There is no backup to restore."
        case .invalidName: return "The name must be a plain file name: not empty, without slashes, colons or control characters, not starting with a dot, and not ending in .backup or .premigration."
        case .iCloudUnavailable: return "iCloud is not available: the user is not signed in, iCloud Drive is off for the app, or the app lacks the iCloud Documents capability."
        case .iCloudNotPublic: return "visibleInFiles needs NSUbiquitousContainerIsDocumentScopePublic set to true for the container under NSUbiquitousContainers in the app's Info.plist."
        case .deviceLocked: return "Protected data isn't available yet: the device hasn't been unlocked since it restarted. Try again after the user unlocks it."
        case .invalidQuery: return "The query can't be run" + (detail.map { ": \($0)." } ?? ".")
        case .database(let code): return "SQLite error \(code)" + (detail.map { ": \($0)." } ?? ".")
        case .unreachable: return "Supabase can't be reached: the device is offline or the server didn't answer."
        case .timedOut: return "Supabase took too long to answer."
        case .notSignedIn: return "There's no signed-in user, or the access token was refused."
        case .httpStatus(let code): return "Supabase answered with status \(code)" + (detail.map { ": \($0)" } ?? ".")
        case .misconfigured: return "The same file is already open with other options" + (detail.map { ": \($0)." } ?? ".")
        case .appGroupUnavailable: return "The app group isn't available: add it to the App Groups capability of the app and its extensions."
        case .differentUser: return "Another Supabase user is signed in than the one this cache belongs to. Run SnappyOperation.wipe() at sign-out, then sync again."
        case .notMember: return "The user isn't in this space."
        case .pendingApproval: return "An admin hasn't approved the user for this space yet."
        case .notAllowed: return "The space doesn't allow this" + (detail.map { ": \($0)." } ?? ".")
        case .refused: return "The server refused the change" + (detail.map { ": \($0)." } ?? ".")
        case .wrongCode: return "No space has this join code."
        case .nameRequired: return "A name is required to join."
        case .lastAdmin: return "The space needs another admin first."
        case .codeTaken: return "Another space already uses this join code."
        case .codeTooShort: return "A join code needs at least 6 characters."
        case .keychain(let status): return "Keychain error \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "unknown")."
        }
    }
}

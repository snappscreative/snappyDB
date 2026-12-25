package com.snapps.snappydb

/** Everything SnappyDB throws. Check [kind]; new kinds can be added in later versions, so keep an `else`. */
class SnappyError private constructor(val kind: Kind, private val number: Int? = null, private val detail: String? = null, cause: Throwable? = null) : Exception(cause) {

    enum class Kind {
        CORRUPTED, UNSUPPORTED_SCHEMA, NEWER_VERSION, MIGRATION_FAILED, ENCRYPTION_FAILED, DECRYPTION_FAILED, KEY_NOT_FOUND, BACKUP_NOT_FOUND,
        INVALID_NAME,
        /** The phone hasn't been unlocked since it restarted. */
        DEVICE_LOCKED,
        /** The Android Keystore refused; the cause says why. */
        KEY_STORE,
        INVALID_QUERY, DATABASE, UNREACHABLE, TIMED_OUT, NOT_SIGNED_IN, HTTP_STATUS,
        /** The same file is already open with other options, or by another backend. */
        MISCONFIGURED,
        /** Another Supabase user is signed in than the one the cache belongs to. Every call throws it until [SnappyOperation.wipe]; signed out, local reads still work. */
        DIFFERENT_USER,
        /** The user isn't in the space, or was removed. The phone's copy of its data is gone. */
        NOT_MEMBER,
        /** The user joined the space and waits for an admin. */
        PENDING_APPROVAL,
        /** The user's role, or the collection's rule, doesn't allow it. A queued change that was refused has been undone on the phone. */
        NOT_ALLOWED,
        /** The app's own database trigger refused it; [reason] is its message. A queued change that was refused has been undone on the phone. */
        REFUSED,
        WRONG_CODE, NAME_REQUIRED,
        /** The space would have no admin left. */
        LAST_ADMIN,
        /** Another space uses this join code. */
        CODE_TAKEN,
        CODE_TOO_SHORT,
    }

    /** What the app's own trigger said, for REFUSED. */
    val reason get() = detail.takeIf { kind == Kind.REFUSED }

    /** The newer schema found, for UNSUPPORTED_SCHEMA. */
    val schema get() = number.takeIf { kind == Kind.UNSUPPORTED_SCHEMA }

    /** The version in the file, for NEWER_VERSION and MIGRATION_FAILED. */
    val version get() = number.takeIf { kind == Kind.NEWER_VERSION || kind == Kind.MIGRATION_FAILED }

    /** The HTTP status Supabase answered with, for HTTP_STATUS. */
    val statusCode get() = number.takeIf { kind == Kind.HTTP_STATUS }

    /** The SQLite result code, for DATABASE. */
    val code get() = number.takeIf { kind == Kind.DATABASE }

    /** Supabase couldn't answer: no connection, too slow, or an error status; the cache may still have the data. */
    val isRemote get() = kind == Kind.UNREACHABLE || kind == Kind.TIMED_OUT || kind == Kind.NOT_SIGNED_IN || kind == Kind.HTTP_STATUS

    /** The data is unreadable or its key is gone: offer `reset()`, or `restoreBackup()` when there is one. */
    val canReset get() = kind == Kind.CORRUPTED || kind == Kind.KEY_NOT_FOUND || kind == Kind.DECRYPTION_FAILED

    /** A newer app version wrote the data: ask the user to update, never reset. */
    val needsAppUpdate get() = kind == Kind.UNSUPPORTED_SCHEMA || kind == Kind.NEWER_VERSION

    // The kind and number alone, for reports: no paths, values or messages. The names are the ones iOS reports
    internal val report: Map<String, String>
        get() = buildMap {
            put("error", kind.name.lowercase().split('_').let { it[0] + it.drop(1).joinToString("") { word -> word.replaceFirstChar(Char::uppercase) } })
            number?.let { put("code", it.toString()) }
        }

    override val message: String
        get() = when (kind) {
            Kind.CORRUPTED -> "The stored file is unreadable or was changed outside SnappyDB."
            Kind.NEWER_VERSION -> "The stored file uses version $number, which is newer than this version of the app supports."
            Kind.MIGRATION_FAILED -> "The stored file at version $number could not be migrated" + because()
            Kind.UNSUPPORTED_SCHEMA -> "The stored file uses schema $number, which is newer than this version of SnappyDB supports."
            Kind.ENCRYPTION_FAILED -> "The data could not be encrypted."
            Kind.DECRYPTION_FAILED -> "The stored file could not be decrypted with its key, or it was damaged."
            Kind.KEY_NOT_FOUND -> "The stored file is encrypted, but its key is not on this phone."
            Kind.BACKUP_NOT_FOUND -> "There is no backup to restore."
            Kind.INVALID_NAME -> "The name must be a plain file name: not empty, without slashes, colons or control characters, not starting with a dot, and not ending in .backup or .premigration."
            Kind.DEVICE_LOCKED -> "Protected data isn't available yet: the phone hasn't been unlocked since it restarted. Try again after the user unlocks it."
            Kind.KEY_STORE -> "The Android Keystore refused" + because()
            Kind.INVALID_QUERY -> "The query can't be run" + because()
            Kind.DATABASE -> "SQLite error $number" + because()
            Kind.UNREACHABLE -> "Supabase can't be reached: the device is offline or the server didn't answer."
            Kind.TIMED_OUT -> "Supabase took too long to answer."
            Kind.NOT_SIGNED_IN -> "There's no signed-in user, or the access token was refused."
            Kind.HTTP_STATUS -> "Supabase answered with status $number" + because()
            Kind.MISCONFIGURED -> "The same file is already open with other options" + because()
            Kind.DIFFERENT_USER -> "Another Supabase user is signed in than the one this cache belongs to. Run SnappyOperation.wipe() at sign-out, then sync again."
            Kind.NOT_MEMBER -> "The user isn't in this space."
            Kind.PENDING_APPROVAL -> "An admin hasn't approved the user for this space yet."
            Kind.NOT_ALLOWED -> "The space doesn't allow this" + because()
            Kind.REFUSED -> "The server refused the change" + because()
            Kind.WRONG_CODE -> "No space has this join code."
            Kind.NAME_REQUIRED -> "A name is required to join."
            Kind.LAST_ADMIN -> "The space needs another admin first."
            Kind.CODE_TAKEN -> "Another space already uses this join code."
            Kind.CODE_TOO_SHORT -> "A join code needs at least 6 characters."
        }

    private fun because() = detail?.let { ": ${it.removeSuffix(".")}." } ?: "."

    // The detail is left out, so a test or a check compares what happened, not its text
    override fun equals(other: Any?) = other is SnappyError && other.kind == kind && other.number == number
    override fun hashCode() = 31 * kind.hashCode() + (number ?: 0)
    override fun toString() = "SnappyError: $message"

    internal companion object {
        fun corrupted(cause: Throwable? = null) = SnappyError(Kind.CORRUPTED, cause = cause)
        fun of(kind: Kind, cause: Throwable? = null) = SnappyError(kind, cause = cause)
        fun notAllowed(detail: String? = null) = SnappyError(Kind.NOT_ALLOWED, detail = detail)
        fun refused(message: String?) = SnappyError(Kind.REFUSED, detail = message)
        fun unsupportedSchema(schema: Int) = SnappyError(Kind.UNSUPPORTED_SCHEMA, schema)
        fun newerVersion(version: Int) = SnappyError(Kind.NEWER_VERSION, version)
        fun migrationFailed(version: Int, reason: String? = null) = SnappyError(Kind.MIGRATION_FAILED, version, reason)
        fun invalidQuery(reason: String) = SnappyError(Kind.INVALID_QUERY, detail = reason)
        fun database(code: Int, message: String?) = SnappyError(Kind.DATABASE, code, message)
        fun httpStatus(status: Int, message: String? = null) = SnappyError(Kind.HTTP_STATUS, status, message)
        fun misconfigured(reason: String) = SnappyError(Kind.MISCONFIGURED, detail = reason)
        fun keyStore(cause: Throwable) = SnappyError(Kind.KEY_STORE, detail = cause.message, cause = cause)
    }
}

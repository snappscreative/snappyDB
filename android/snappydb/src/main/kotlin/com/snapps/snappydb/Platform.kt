package com.snapps.snappydb

import java.io.File

/** Small values read at launch, SharedPreferences on Android. [id] tells two stores apart. */
interface Preferences {
    val id: String
    fun read(key: String): ByteArray?
    fun write(key: String, bytes: ByteArray)
    fun remove(key: String)
    fun keys(): Set<String>
}

/** Where one encryption key lives, the Android Keystore on a phone. */
interface KeyStore {
    fun read(): ByteArray?
    fun save(key: ByteArray)
    fun delete()
}

/** What SnappyDB needs from the phone. The snappydb-android library sets it before the app starts; only a JVM program or a test sets it itself. */
class SnappyPlatform(
    val filesDir: File,
    /** The app's own preferences. */
    val preferences: Preferences,
    /** The key store for a name such as `SnappyDB.Note`. */
    val keyStore: (name: String) -> KeyStore,
    val deleteAllKeys: () -> Unit,
    /** False before the first unlock after a restart, when an app that isn't direct boot aware has no files yet. */
    val isUnlocked: () -> Boolean = { true },
    /** Sent with [SupabaseReporter]'s events. */
    val appId: String = "unknown",
    val appVersion: String = "unknown",
    val os: String = "unknown",
) {
    companion object {
        @Volatile private var installed: SnappyPlatform? = null

        fun install(platform: SnappyPlatform) { installed = platform }

        internal val current get() = installed ?: error("SnappyDB hasn't started: add the snappydb-android library, or call SnappyPlatform.install first.")
        internal fun isLocked() = installed?.isUnlocked?.invoke() == false
    }
}

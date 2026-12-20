package com.snapps.snappydb.android

import android.content.Context
import android.util.Base64
import com.snapps.snappydb.Preferences
import java.io.IOException

/** SharedPreferences for a `SingleValueService`, each value as Base64 text. [id] is the preferences file's name. */
class SharedPreferencesStore(context: Context, override val id: String) : Preferences {
    // Opened on first use: before the first unlock there are no preferences to open
    private val preferences by lazy { context.getSharedPreferences(id, Context.MODE_PRIVATE) }

    // Anything that isn't Base64 was written by someone else; its bytes fail the header check, so it's reported as corrupted and kept
    override fun read(key: String): ByteArray? {
        val value = preferences.all[key] ?: return null
        return try { Base64.decode(value as String, Base64.NO_WRAP) } catch (_: RuntimeException) { value.toString().toByteArray() }
    }

    override fun write(key: String, bytes: ByteArray) = commit { putString(key, Base64.encodeToString(bytes, Base64.NO_WRAP)) }
    override fun remove(key: String) = commit { remove(key) }
    override fun keys(): Set<String> = preferences.all.keys.toSet()

    // commit, not apply: a save that returned is on the disk
    private inline fun commit(change: android.content.SharedPreferences.Editor.() -> Unit) {
        if (!preferences.edit().apply(change).commit()) throw IOException("the preferences could not be saved")
    }
}

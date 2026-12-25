package com.snapps.snappydb.android

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.UserManager
import com.snapps.snappydb.SnappyPlatform

/** Starts SnappyDB with the app. It provides no content. */
class SnappyProvider : ContentProvider() {
    override fun onCreate(): Boolean {
        SnappyPlatform.install(platform(context!!.applicationContext))
        return true
    }

    override fun query(uri: Uri, projection: Array<String>?, selection: String?, arguments: Array<String>?, order: String?) = null
    override fun getType(uri: Uri) = null
    override fun insert(uri: Uri, values: ContentValues?) = null
    override fun delete(uri: Uri, selection: String?, arguments: Array<String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, arguments: Array<String>?) = 0

    companion object {
        /** For an app that removes the provider from its manifest and calls [SnappyPlatform.install] itself. */
        fun platform(context: Context): SnappyPlatform {
            val keys = KeystoreKeys(context)
            return SnappyPlatform(
                filesDir = context.filesDir,
                preferences = SharedPreferencesStore(context, "SnappyDB"),
                keyStore = keys::store,
                deleteAllKeys = keys::deleteAll,
                isUnlocked = { (context.getSystemService(Context.USER_SERVICE) as UserManager).isUserUnlocked },
                appId = context.packageName,
                appVersion = context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "unknown",
                os = "Android ${Build.VERSION.RELEASE}",
            )
        }
    }
}

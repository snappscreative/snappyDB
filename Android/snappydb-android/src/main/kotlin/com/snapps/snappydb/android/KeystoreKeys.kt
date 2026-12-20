package com.snapps.snappydb.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import com.snapps.snappydb.KeyStore
import java.security.Key
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.GCMParameterSpec

// The encryption keys, each wrapped by one key that never leaves the Android Keystore. SnappyDB's own keys can't live there themselves:
// the file format needs their bytes, and a Keystore key encrypts large files slowly.
// The wrapping key doesn't move to a new phone, so a restored backup can't open encrypted files: they throw KEY_NOT_FOUND
internal class KeystoreKeys(context: Context) {
    private val wrapped = SharedPreferencesStore(context, "SnappyDB.keys")
    private val keystore by lazy { java.security.KeyStore.getInstance(PROVIDER).apply { load(null) } }

    fun store(name: String): KeyStore = object : KeyStore {
        override fun read() = this@KeystoreKeys.read(name)
        override fun save(key: ByteArray) = this@KeystoreKeys.save(name, key)
        override fun delete() = wrapped.remove(name)
    }

    fun deleteAll() = synchronized(this) {
        wrapped.keys().forEach(wrapped::remove)
        keystore.deleteEntry(ALIAS)
    }

    // Null only when the key is gone for good. Any other failure is thrown: taken for a missing key, it would be replaced and the data lost
    private fun read(name: String): ByteArray? = synchronized(this) {
        val sealed = wrapped.read(name) ?: return null
        val wrapping = wrappingKey() ?: return null
        try {
            Cipher.getInstance(AES).run {
                init(Cipher.DECRYPT_MODE, wrapping, GCMParameterSpec(128, sealed, 0, NONCE))
                doFinal(sealed, NONCE, sealed.size - NONCE)
            }
        } catch (_: AEADBadTagException) { null } catch (_: KeyPermanentlyInvalidatedException) { null }
    }

    // The Keystore picks the nonce
    private fun save(name: String, key: ByteArray) = synchronized(this) {
        val cipher = Cipher.getInstance(AES).apply { init(Cipher.ENCRYPT_MODE, wrappingKey() ?: createWrappingKey()) }
        val sealed = cipher.doFinal(key)
        wrapped.write(name, cipher.iv + sealed)
    }

    private fun wrappingKey(): Key? = keystore.getKey(ALIAS, null)

    private fun createWrappingKey(): Key = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER).run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build())
        generateKey()
    }

    private companion object {
        const val PROVIDER = "AndroidKeyStore"
        const val ALIAS = "SnappyDB"
        const val AES = "AES/GCM/NoPadding"
        const val NONCE = 12
    }
}

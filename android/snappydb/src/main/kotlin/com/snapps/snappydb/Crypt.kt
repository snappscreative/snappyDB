package com.snapps.snappydb

import java.security.GeneralSecurityException
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// AES-256-GCM: a 12-byte nonce, the ciphertext, then the 16-byte tag, as CryptoKit's combined box
internal object Aes {
    private const val NONCE = 12
    private const val TAG = 16

    fun encrypt(data: ByteArray, key: ByteArray): ByteArray = try {
        val nonce = ByteArray(NONCE).also(SecureRandom()::nextBytes)
        nonce + cipher(Cipher.ENCRYPT_MODE, key, nonce, 0).doFinal(data)
    } catch (error: GeneralSecurityException) {
        throw SnappyError.of(SnappyError.Kind.ENCRYPTION_FAILED, error)
    }

    fun decrypt(data: ByteArray, key: ByteArray, offset: Int = 0): ByteArray = try {
        if (data.size - offset < NONCE + TAG) throw SnappyError.of(SnappyError.Kind.DECRYPTION_FAILED)
        cipher(Cipher.DECRYPT_MODE, key, data, offset).doFinal(data, offset + NONCE, data.size - offset - NONCE)
    } catch (error: GeneralSecurityException) {
        throw SnappyError.of(SnappyError.Kind.DECRYPTION_FAILED, error)
    }

    private fun cipher(mode: Int, key: ByteArray, nonce: ByteArray, offset: Int) =
        Cipher.getInstance("AES/GCM/NoPadding").apply { init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG * 8, nonce, offset, NONCE)) }
}

// Encrypts when enabled, and always opens encrypted bytes, so turning encryption off converts files back.
// passesUndecryptable is for blobs: with encryption off, bytes that only look encrypted are the caller's own data
internal class Crypt(val isEnabled: Boolean, private val keyStore: KeyStore, wipes: WipeCounter, private val passesUndecryptable: Boolean = false) {
    class Opened(val data: ByteArray, val needsConversion: Boolean)

    private val watch = WipeWatch(wipes)
    private var cachedKey: ByteArray? = null

    fun encrypt(data: ByteArray): ByteArray = if (isEnabled) MARKER + Aes.encrypt(data, key()) else data

    // needsConversion when the bytes are in the other format, so the owner rewrites them
    fun open(raw: ByteArray): Opened {
        if (!isEncrypted(raw)) return Opened(raw, isEnabled)
        return try {
            Opened(Aes.decrypt(raw, existingKey() ?: throw SnappyError.of(SnappyError.Kind.KEY_NOT_FOUND), MARKER.size), !isEnabled)
        } catch (error: SnappyError) {
            if (passesUndecryptable && !isEnabled) Opened(raw, false) else throw error
        }
    }

    // After everything was rewritten as plain and no encrypted copy is left, the key has nothing to open
    @Synchronized fun deleteKey() { keyStore.delete(); cachedKey = null }

    // Creates and saves the key on first use
    @Synchronized private fun key(): ByteArray = existingKey() ?: ByteArray(32).also(SecureRandom()::nextBytes).also { keyStore.save(it); cachedKey = it }

    // A key cached before a wipe was deleted with it
    @Synchronized private fun existingKey(): ByteArray? {
        if (watch.wiped()) cachedKey = null
        return cachedKey ?: keyStore.read().also { cachedKey = it }
    }

    companion object {
        private val MARKER = "SNAPPYDB1".toByteArray()

        // Encrypted bytes start with the marker, anything else is plain
        fun isEncrypted(data: ByteArray) = data.size >= MARKER.size && MARKER.indices.all { data[it] == MARKER[it] }
    }
}

package app.quranclipper.quran_clipper

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.security.KeyStore
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.crypto.BadPaddingException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The Google client secret and sign-in tokens, behind the
 * `quran_clipper/secure_store` channel. Values are encrypted with AES-256-GCM
 * using a key that never leaves the Android Keystore; only the ciphertext is
 * stored, in private preferences that are excluded from backups.
 */
object SecureStore {
    private const val KEY_ALIAS = "quran_clipper_secrets"
    private const val PREFS = "quran_clipper_secure"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private val keyPattern = Regex("^[A-Za-z0-9_.-]{1,64}$")

    /** One at a time and in order, so a later write always wins. */
    private val executor: ExecutorService = Executors.newSingleThreadExecutor(daemonThreads("qc-secure-store"))

    fun attach(context: Context, channel: MethodChannel) {
        val app = context.applicationContext
        channel.setMethodCallHandler { call, result ->
            val reply = Reply(result)
            val method = call.method
            if (method != "read" && method != "write" && method != "delete") {
                reply.notImplemented()
                return@setMethodCallHandler
            }
            val key = call.argument<String>("key")
            val value = call.argument<String>("value")
            if (key == null || !keyPattern.matches(key) || (method == "write" && value == null)) {
                reply.error("invalid_request", "Invalid secure storage request")
                return@setMethodCallHandler
            }
            try {
                executor.execute {
                    try {
                        when (method) {
                            "read" -> reply.success(read(app, key))
                            "write" -> {
                                write(app, key, value!!)
                                reply.success(null)
                            }
                            else -> {
                                if (!prefs(app).edit().remove(key).commit()) throw IOException("Could not save")
                                reply.success(null)
                            }
                        }
                    } catch (t: Throwable) {
                        reply.error("secure_store", t.message ?: t.toString())
                    }
                }
            } catch (t: Throwable) {
                reply.error("secure_store", t.message ?: t.toString())
            }
        }
    }

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keyStore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    /** Stored as base64 of: IV length (1 byte), IV, ciphertext with tag. */
    private fun write(context: Context, key: String, value: String) {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        // Bound to its name, so one value can't be passed off as another.
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val sealed = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        val blob = ByteArray(1 + iv.size + sealed.size)
        blob[0] = iv.size.toByte()
        System.arraycopy(iv, 0, blob, 1, iv.size)
        System.arraycopy(sealed, 0, blob, 1 + iv.size, sealed.size)
        if (!prefs(context).edit().putString(key, Base64.encodeToString(blob, Base64.NO_WRAP)).commit()) {
            throw IOException("Could not save")
        }
    }

    private class Damaged : Exception("Damaged value")

    /**
     * The stored value, or null. A value that can never be decrypted again
     * (damaged, or its key was invalidated) is forgotten; other Keystore
     * errors are reported, so a passing problem never deletes a sign-in.
     */
    private fun read(context: Context, key: String): String? {
        val stored = prefs(context).getString(key, null) ?: return null
        return try {
            val blob = Base64.decode(stored, Base64.NO_WRAP)
            if (blob.isEmpty()) throw Damaged()
            val ivLength = blob[0].toInt()
            if (ivLength < 12 || blob.size <= 1 + ivLength) throw Damaged()
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, blob, 1, ivLength))
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            String(cipher.doFinal(blob, 1 + ivLength, blob.size - 1 - ivLength), Charsets.UTF_8)
        } catch (e: Exception) {
            val unrecoverable = e is Damaged || e is BadPaddingException || e is KeyPermanentlyInvalidatedException ||
                e is IllegalArgumentException
            if (!unrecoverable) throw e
            prefs(context).edit().remove(key).commit()
            null
        }
    }
}

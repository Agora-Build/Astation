package build.agora.astation_mobile

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import uniffi.atem_client_ffi.hashFields

/**
 * The custodian's checkpoint in its own Keystore-sealed slot, apart from the identity, so a write never waits on the
 * identity's lock (as iOS's RemoteRecoveryStore custody slot). It holds floors, the copies that set them, release logs
 * and the clock, never a plain key, so its key needs neither an unlocked device nor the owner's authentication.
 */
internal class MobileCustodyStore(context: Context, private val slot: String, private val alias: String = ALIAS) : MobileCustody.Store {
    private val storage = context.applicationContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    override fun read(): ByteArray? {
        val saved = Base64.decode(storage.getString(slot, null) ?: return null, Base64.NO_WRAP)
        if (saved.size < 29) throw MobileDeviceIdentityFailure("invalid_record")
        val key = key(create = false) ?: throw MobileDeviceIdentityFailure("missing_key")
        return cipher(Cipher.DECRYPT_MODE, key, saved).doFinal(saved, 12, saved.size - 12)
    }

    override fun write(state: ByteArray) {
        val cipher = cipher(Cipher.ENCRYPT_MODE, requireNotNull(key(create = true)), null)
        val saved = Base64.encodeToString(cipher.iv + cipher.doFinal(state), Base64.NO_WRAP)
        if (!storage.edit().putString(slot, saved).commit() || storage.getString(slot, null) != saved) {
            throw MobileDeviceIdentityFailure("storage")
        }
    }

    private fun cipher(mode: Int, key: SecretKey, saved: ByteArray?) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        if (saved == null) init(mode, key) else init(mode, key, GCMParameterSpec(128, saved, 0, 12))
        updateAAD(slot.toByteArray(Charsets.UTF_8))
    }

    private fun key(create: Boolean): SecretKey? = synchronized(MobileCustodyStore::class.java) {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        keyStore.getKey(alias, null) as? SecretKey ?: if (!create) null else {
            val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build()
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(spec) }.generateKey()
        }
    }

    companion object {
        const val PREFERENCES = "mobile.custody.v1"
        const val ALIAS = "build.agora.astation.custody.store.v1"

        fun slot(issuer: String, scope: MobileCustody.Scope): String =
            hashFields(listOf("astation-phone-custody-v1", issuer, scope.owner, scope.device, scope.station, scope.genesis)
                .map { it.toByteArray(Charsets.UTF_8) })

        /** K rotation v2's book, beside custody's state. */
        fun keyBookSlot(issuer: String, scope: MobileCustody.Scope): String =
            hashFields(listOf("astation-phone-key-book-v1", issuer, scope.owner, scope.device, scope.station, scope.genesis)
                .map { it.toByteArray(Charsets.UTF_8) })
    }
}

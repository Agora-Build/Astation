package build.agora.astation_mobile

import android.util.Base64
import com.google.crypto.tink.subtle.X25519
import java.nio.ByteBuffer
import java.security.SecureRandom
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.checkPublicKey
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifyCommitHostTrustGen
import uniffi.atem_client_ffi.verifyHostEncSig

/** One commit and one manager nonce, tied to the selected host and anchored list. */
internal class MobileHostVerification(rawCommit: String, val host: String, val account: String,
    val genesis: String, private val managerKey: ByteArray, private val managerEncryption: ByteArray,
    private val recoveryKey: ByteArray, private val nonce: ByteArray = ByteArray(32).also(SecureRandom()::nextBytes)) {
    private val commitment: ByteArray
    val generation: ULong

    init {
        require(rawCommit.toByteArray().size <= 65_536 && MobileDeviceEnrollment.id(host) &&
            MobileDeviceEnrollment.id(account) && MobileDeviceEnrollment.hash(genesis) && nonce.size == 32)
        // The SDK must see original numeric tokens (3.0 and 3e0 are invalid generations).
        generation = verifyCommitHostTrustGen(rawCommit)
        val data = JSONObject(canonicalJson(rawCommit)).getJSONObject("data")
        require(data.get("device_id") == host)
        commitment = readBase64(data, "commitment")
        checkPublicKey(PublicKeyData(KeyAlg.P256, managerKey))
        checkPublicKey(PublicKeyData(KeyAlg.X25519, managerEncryption))
        checkPublicKey(PublicKeyData(KeyAlg.ED25519, recoveryKey))
    }

    fun keys() = frame("verifyKeys", JSONObject().put("sign_pub", base64(managerKey))
        .put("enc_pub", base64(managerEncryption)).put("recovery_sign_pub", base64(recoveryKey))
        .put("genesis_hash", genesis).put("nonce", base64(nonce)).put("account_id", account))

    inner class Reveal internal constructor(raw: String) {
        private val device: ByteArray
        private val signing: ByteArray
        private val unlock: ByteArray
        private val channel: ByteArray
        private val binding: JSONObject
        private val hostNonce: ByteArray

        init {
            require(raw.toByteArray().size <= 65_536)
            val envelope = JSONObject(canonicalJson(raw))
            require(envelope.get("type") == "verifyReveal")
            val data = envelope.getJSONObject("data")
            require(data.namesSet() == setOf("device_pub", "device_sign_pub", "unlock_auth_pub", "host_channel_pub", "nonce", "host_enc_key"))
            device = readBase64(data, "device_pub")
            signing = readBase64(data, "device_sign_pub")
            unlock = readBase64(data, "unlock_auth_pub")
            channel = MobileDeviceEnrollment.bytes(data.get("host_channel_pub") as String, 32)
            hostNonce = readBase64(data, "nonce")
            checkPublicKey(PublicKeyData(KeyAlg.X25519, device))
            val ephemeral = X25519.generatePrivateKey()
            try { X25519.computeSharedSecret(ephemeral, device).fill(0) } finally { ephemeral.fill(0) }
            for (key in listOf(signing, unlock, channel)) checkPublicKey(PublicKeyData(KeyAlg.ED25519, key))
            require(digest("atem-verify-commit-v1", device, signing, unlock, channel, hostNonce).contentEquals(commitment))
            binding = data.getJSONObject("host_enc_key")
            val key = binding.getJSONObject("enc_key")
            require(binding.namesSet() == setOf("host_id", "host_trust_gen", "enc_key", "enc_sig") &&
                binding.get("host_id") == host && MobileDeviceEnrollment.number(binding, "host_trust_gen").toULong() == generation &&
                key.namesSet() == setOf("alg", "pub") && key.get("alg") == "x25519")
            require(verifyHostEncSig(PublicKeyData(KeyAlg.ED25519, channel), account, genesis, host, generation,
                PublicKeyData(KeyAlg.X25519, MobileDeviceEnrollment.bytes(key.get("pub") as String, 32)), binding.get("enc_sig") as String))
        }

        fun safetyCode(): String {
            val bytes = digest("atem-safety-code-v2", device, signing, unlock, channel, managerKey, managerEncryption,
                recoveryKey, hexBytes(genesis), hostNonce, nonce)
            val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
            val code = StringBuilder()
            var bits = 0
            var buffer = 0
            for (byte in bytes) {
                buffer = (buffer shl 8) or (byte.toInt() and 255)
                bits += 8
                while (bits >= 5 && code.length < 12) {
                    bits -= 5
                    code.append(alphabet[(buffer ushr bits) and 31])
                }
                if (code.length == 12) break
            }
            return code.chunked(4).joinToString("-")
        }

        fun pin() = JSONObject().put("generation", generation.toLong()).put("device", base64(device))
            .put("signing", base64(signing)).put("unlock", base64(unlock)).put("channel", base64(channel))

        fun addHost() = JSONObject().put("action", "add_host").put("host", JSONObject().put("host_id", host)
            .put("host_trust_gen", generation.toLong()).put("host_key", JSONObject().put("alg", "ed25519")
                .put("pub", MobileDeviceEnrollment.text(channel))))

        fun requireSigner(auth: ByteArray, encryption: ByteArray) {
            require(auth.contentEquals(managerKey) && encryption.contentEquals(managerEncryption))
        }

        fun requireHostEntry(body: JSONObject, manager: String) {
            require(body.get("account_id") == account && body.get("signer") == manager && body.get("action") == "add_host" &&
                canonicalJson(body.getJSONObject("host").toString()) == canonicalJson(addHost().getJSONObject("host").toString()))
        }

        fun requirePublishedHost(entries: List<String>, manager: String) {
            fun body(index: Int) = JSONObject(signedObjectInfo(entries[index]).bodyJcs)
            var index = entries.lastIndex
            val last = body(index)
            if (last.get("action") == "host_enc_key") {
                require(last.get("signer") == manager && last.get("host_id") == host &&
                    MobileDeviceEnrollment.number(last, "host_trust_gen").toULong() == generation &&
                    last.get("enc_sig") == binding.get("enc_sig") &&
                    canonicalJson(last.getJSONObject("enc_key").toString()) == canonicalJson(binding.getJSONObject("enc_key").toString()))
                index--
            }
            requireHostEntry(body(index), manager)
        }

        fun certificate(log: MembershipLog, manager: String, epoch: Long, encryption: MobileAccountEncryption,
            reviewed: MobileAccountEncryption.Policy, sign: (ByteArray) -> ByteArray): JSONObject {
            require(epoch in 1 until Long.MAX_VALUE && log.accountId() == account && log.genesisHash() == genesis &&
                log.frozen() == null && log.recoveryKey().raw.contentEquals(recoveryKey))
            val member = requireNotNull(log.member(manager))
            require(member.kind == "native" && member.status == uniffi.atem_client_ffi.MemberStatusKind.ACTIVE && "manage" in member.roles)
            requireSigner(member.authKey.raw, requireNotNull(member.encKey).raw)
            val registered = requireNotNull(log.host(host))
            require(registered.hostTrustGen == generation && registered.hostKey.alg == KeyAlg.ED25519 &&
                registered.hostKey.raw.contentEquals(channel))
            val entries = log.entries()
            requirePublishedHost(entries, manager)
            val transcript = digest("atem-verify-transcript-v1", commitment, hostNonce, nonce)
            fun signed(vararg fields: ByteArray): JSONObject {
                val statement = encodeFields(fields.toList())
                return JSONObject().put("statement", base64(statement)).put("signature", base64(sign(statement)))
            }
            val certificate = signed("atem-device-verified-v1".toByteArray(), account.toByteArray(), number(1), host.toByteArray(),
                device, signing, unlock, transcript, number(epoch))
            val state = encryption.pairingState(reviewed, epoch + 1)
            val grants = JSONArray()
            if (reviewed.grantsKey) grants.put(encryption.grant(reviewed, host, device))
            return frame("deviceVerified", JSONObject().put("device_verified", certificate).put("account_state", state)
                .put("grants", grants).put("membership", JSONObject().put("entries", JSONArray(entries.map(::JSONObject)))))
        }
    }

    companion object {
        fun frame(type: String, data: JSONObject): JSONObject = JSONObject().put("type", type).put("data", data)
        private fun number(value: Long) = ByteBuffer.allocate(8).putLong(value).array()
        private fun hexBytes(value: String) = value.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        private fun digest(domain: String, vararg fields: ByteArray) = hexBytes(hashFields(listOf(domain.toByteArray()) + fields))
        private fun base64(value: ByteArray) = Base64.encodeToString(value, Base64.NO_WRAP)
        private fun readBase64(data: JSONObject, name: String): ByteArray {
            val encoded = data.get(name) as String
            return Base64.decode(encoded, Base64.NO_WRAP).also { require(it.size == 32 && base64(it) == encoded) }
        }
        private fun JSONObject.namesSet() = keys().asSequence().toSet()
    }
}

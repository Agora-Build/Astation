package build.agora.astation_mobile

import android.util.Base64
import com.google.crypto.tink.subtle.X25519
import java.nio.ByteBuffer
import java.security.SecureRandom
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyHost
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.checkPublicKey
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.keyGrantToJson
import uniffi.atem_client_ffi.keyStateToJson
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifyCommitHostTrustGen

/** One commit and one manager nonce, tied to the selected host and anchored list. */
internal class MobileHostVerification(rawCommit: String, val host: String, val account: String,
    val genesis: String, private val managerKey: ByteArray, private val managerEncryption: ByteArray,
    private val recoveryKey: ByteArray, private val nonce: ByteArray = ByteArray(32).also(SecureRandom()::nextBytes)) {
    private val commitment: ByteArray
    val generation: ULong

    init {
        require(rawCommit.toByteArray().size <= 65_536 && MobileDeviceEnrollment.atemId(host) &&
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
        /** Outside the commitment and the safety code; copied unchanged into the host's `add_host`. */
        private val machine: JSONObject?
        private val hostNonce: ByteArray

        init {
            require(raw.toByteArray().size <= 65_536)
            val envelope = JSONObject(canonicalJson(raw))
            require(envelope.get("type") == "verifyReveal")
            val data = envelope.getJSONObject("data")
            require(data.namesSet() - "machine" ==
                setOf("device_pub", "device_sign_pub", "unlock_auth_pub", "host_channel_pub", "nonce", "host_enc_key"))
            machine = if (data.has("machine")) machineProof(data.getJSONObject("machine")) else null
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
            require(binding.namesSet() == setOf("host_id", "host_trust_gen", "enc_key", "enc_sig"))
            val key = MobileHostMessagingKey.fields(binding)
            require(key.host == host && key.generation == generation)
            key.verify(PublicKeyData(KeyAlg.ED25519, channel), account, genesis)
        }

        fun safetyCode(): String {
            val bytes = digest("atem-safety-code-v2", device, signing, unlock, channel, managerKey, managerEncryption,
                recoveryKey, hexBytes(genesis), hostNonce, nonce)
            return base32(bytes).take(12).chunked(4).joinToString("-")
        }

        fun pin() = JSONObject().put("generation", generation.toLong()).put("device", base64(device))
            .put("signing", base64(signing)).put("unlock", base64(unlock)).put("channel", base64(channel))

        fun addHost() = JSONObject().put("action", "add_host").put("host", JSONObject().put("host_id", host)
            .put("host_trust_gen", generation.toLong()).put("host_key", JSONObject().put("alg", "ed25519")
                .put("pub", MobileDeviceEnrollment.text(channel))).putOpt("machine", machine))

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

        /** The host K rotation v2 hands grants to. */
        val keyHost: KeyHost get() = KeyHost(host, device.copyOf())

        /**
         * `deviceVerified` with K rotation v2's items for the list after the host's `add_host`: [grants], and
         * `account_state` only when there is one.
         */
        fun certificate(log: MembershipLog, manager: String, epoch: Long, state: KeySignedState?, grants: List<KeyGrantWire>,
            sign: (ByteArray) -> ByteArray): JSONObject {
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
            val data = JSONObject().put("device_verified", certificate)
            if (state != null) data.put("account_state", JSONObject(keyStateToJson(state)))
            return frame("deviceVerified", data.put("grants", JSONArray(grants.map { JSONObject(keyGrantToJson(it)) }))
                .put("membership", JSONObject().put("entries", JSONArray(entries.map(::JSONObject)))))
        }

        /**
         * What the Station keeps of this ceremony for the host's credentials, as the Mac builds it: the
         * `device_verified` of [verified] (the frame [certificate] made) with the values that bind it to the host's
         * `add_host` (`nonce_a` is the host's nonce, `nonce_s` this manager's).
         */
        fun credentialCertificate(verified: JSONObject) = MobileCredentialCertificate(generation,
            MobileCredentialSigned.parse(verified.getJSONObject("data").getJSONObject("device_verified")), channel, hostNonce, nonce)
    }

    companion object {
        /** The machine proof a host may reveal (Atem's projects.md, section 1). Only its form is checked. */
        private fun machineProof(proof: JSONObject): JSONObject {
            when (proof.get("kind")) {
                "secure_enclave", "tpm2" -> {
                    require(proof.namesSet() == setOf("kind", "key"))
                    val key = proof.getJSONObject("key")
                    require(key.namesSet() == setOf("alg", "pub") && key.get("alg") == "p256")
                    checkPublicKey(PublicKeyData(KeyAlg.P256, MobileDeviceEnrollment.bytes(key.get("pub") as String, 65)))
                }
                "fingerprint" -> require(proof.namesSet() == setOf("kind", "value") &&
                    MobileDeviceEnrollment.hash(proof.get("value") as String))
                else -> throw IllegalArgumentException("unknown machine proof")
            }
            return proof
        }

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

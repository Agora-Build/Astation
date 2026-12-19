package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.checkPublicKey
import uniffi.atem_client_ffi.encKid
import uniffi.atem_client_ffi.hostEncKeyAction
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.verifyHostEncSig

internal data class MobileHostMessagingKey(val host: String, val generation: ULong, val encoded: String, val signature: String) {
    val publicKey get() = PublicKeyData(KeyAlg.X25519, MobileDeviceEnrollment.bytes(encoded, 32))

    fun verify(channel: PublicKeyData, account: String, genesis: String) {
        require(verifyHostEncSig(channel, account, genesis, host, generation, publicKey, signature))
    }

    companion object {
        fun rotationRequest(state: JSONObject, list: MembershipLog, host: String, generation: ULong, previous: String,
            persist: () -> Unit): String {
            val requests = if (state.has("host_key_requests")) state.getJSONObject("host_key_requests") else JSONObject()
            if (requests.has(host)) {
                val saved = requests.getJSONObject(host)
                if (saved.getLong("generation").toULong() == generation && saved.getString("previous") == previous)
                    return saved.getString("id").also { require(MobileHostPairing.uuid(it) && UUID.fromString(it).version() == 4) }
            }
            val id = UUID.randomUUID().toString()
            requests.keys().asSequence().toList().filter { list.host(it) == null }.forEach { requests.remove(it) }
            requests.put(host, JSONObject().put("generation", generation.toLong()).put("previous", previous).put("id", id))
            state.put("host_key_requests", requests)
            persist()
            return id
        }

        fun fields(value: JSONObject): MobileHostMessagingKey {
            val host = value.get("host_id") as String
            val generation = MobileTokenValidator.integer(value, "host_trust_gen")
            val key = value.getJSONObject("enc_key")
            require(MobileDeviceEnrollment.atemId(host) && generation in 1..9_007_199_254_740_991L &&
                key.keys().asSequence().toSet() == setOf("alg", "pub") && key.get("alg") == "x25519")
            return MobileHostMessagingKey(host, generation.toULong(), key.get("pub") as String, value.get("enc_sig") as String).also {
                checkPublicKey(it.publicKey)
                MobileDeviceEnrollment.bytes(it.signature, 64)
            }
        }

        fun reply(json: String, request: String, rotationId: String? = null): MobileHostMessagingKey? {
            require(json.toByteArray().size <= 65_536)
            val root = JSONObject(canonicalJson(json))
            val data = root.getJSONObject("data")
            if (data.opt("re") != request) return null
            if (rotationId != null) require(data.remove("request_id") == rotationId && data.remove("state") == "pending")
            require(root.get("type") == "session" && data.get("op") == "host_enc_key" &&
                MobileTokenValidator.integer(data, "v") == 1L && data.get("id") is String &&
                data.keys().asSequence().toSet() == setOf("v", "op", "re", "id", "host_id", "host_trust_gen", "enc_key", "enc_sig"))
            return fields(data)
        }
    }
}

internal class MobileHostKeyReview(override val genesis: String, override val head: String, val key: MobileHostMessagingKey,
    val replacing: String? = null, val retirePrevious: Boolean = false, val rotationId: String? = null) : MobileDeviceReview {
    override val device = key.host
    override val purpose = SigningPurpose.HOST_ENC_KEY
    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "host_enc_key" &&
        (if (retirePrevious) fields.opt("retire_previous") == true else !fields.has("retire_previous")) && MobileHostMessagingKey.fields(fields) == key

    fun action(stamp: ULong) = hostEncKeyAction(device, key.generation, key.publicKey, key.signature, retirePrevious, stamp)

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        val host = requireNotNull(list.host(device))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            host.hostTrustGen == key.generation)
        val installed = list.hostEncKey(device)?.current
        require(installed?.encKid == replacing && (installed == null || installed.hostTrustGen == key.generation) &&
            (replacing != null || !retirePrevious) && replacing != encKid(key.publicKey))
        key.verify(host.hostKey, list.accountId(), genesis)
        val action = action(stamp)
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it)?.action == "host_enc_key") }
    }
}

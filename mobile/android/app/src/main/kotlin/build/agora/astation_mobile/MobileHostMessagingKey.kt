package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.checkPublicKey
import uniffi.atem_client_ffi.hostEncKeyAction
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.verifyHostEncSig

internal data class MobileHostMessagingKey(val host: String, val generation: ULong, val encoded: String, val signature: String) {
    val publicKey get() = PublicKeyData(KeyAlg.X25519, MobileDeviceEnrollment.bytes(encoded, 32))

    fun verify(channel: PublicKeyData, account: String, genesis: String) {
        require(verifyHostEncSig(channel, account, genesis, host, generation, publicKey, signature))
    }

    companion object {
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

        /** The host's answer to the `host_enc_key_get` with id [request]; null for another request's. */
        fun reply(json: String, request: String): MobileHostMessagingKey? {
            require(json.toByteArray().size <= 65_536)
            val root = JSONObject(canonicalJson(json))
            val data = root.getJSONObject("data")
            if (data.opt("re") != request) return null
            require(root.get("type") == "session" && data.get("op") == "host_enc_key" &&
                MobileTokenValidator.integer(data, "v") == 1L && data.get("id") is String &&
                data.keys().asSequence().toSet() == setOf("v", "op", "re", "id", "host_id", "host_trust_gen", "enc_key", "enc_sig"))
            return fields(data)
        }
    }
}

/** A host's first `host_enc_key`: the key it gave over its verified channel, for a host with none on the list. */
internal data class MobileHostKeyReview(override val genesis: String, override val head: String,
    val key: MobileHostMessagingKey) : MobileMemberReview {
    override val purpose = SigningPurpose.HOST_ENC_KEY

    override fun at(head: String) = copy(head = head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "host_enc_key" &&
        !fields.has("retire_previous") && MobileHostMessagingKey.fields(fields) == key

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        val host = requireNotNull(list.host(key.host))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            host.hostTrustGen == key.generation && list.hostEncKey(key.host) == null)
        key.verify(host.hostKey, list.accountId(), genesis)
        val action = hostEncKeyAction(key.host, key.generation, key.publicKey, key.signature, false, stamp)
        require(list.checkChange(action, stamp) == null)
        // Atem's device check doesn't wait for a host's key.
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it) == null) }
    }
}

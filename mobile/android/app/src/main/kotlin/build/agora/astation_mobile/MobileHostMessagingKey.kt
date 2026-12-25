package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.checkPublicKey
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
    }
}

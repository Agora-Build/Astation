package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MembershipLog

/** The keys this phone verified for each paired host, checked against the current signed list. */
internal object MobileHostPins {
    fun verifiedPin(host: String, state: JSONObject, log: MembershipLog): JSONObject? {
        val pin = state.record("host_pins")?.record(host) ?: return null
        val registered = log.host(host) ?: return null
        return pin.takeIf { state.get("account") == log.accountId() && log.frozen() == null &&
            registered.hostTrustGen == pin.getLong("generation").toULong() && registered.hostKey.alg == KeyAlg.ED25519 &&
            registered.hostKey.raw.contentEquals(bytes(pin, "channel", 32)) }
    }

    private fun JSONObject.record(name: String): JSONObject? = if (isNull(name)) null else getJSONObject(name)

    fun bytes(body: JSONObject, name: String, length: Int? = null): ByteArray {
        val value = body.get(name) as String
        require(value.length <= 10_924)
        return Base64.decode(value, Base64.NO_WRAP).also {
            require(it.size <= 8192 && (length == null || it.size == length) && Base64.encodeToString(it, Base64.NO_WRAP) == value)
        }
    }
}

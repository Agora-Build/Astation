package build.agora.astation_mobile

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.displayNameCheck

/** What Station says of one of the account's devices. To show only: nothing may key on it or check it. */
internal data class MobileStationDevice(val name: String?, val online: Boolean, val lastSeen: Long?)

internal object MobileManagerStation {
    // Host notifications can arrive while Station is registering this phone.
    // Discard them before the bounded queue so an occupied room can reconnect.
    internal fun controlFrame(text: String): JSONObject? {
        require(text.length <= 262_144 && text.toByteArray(Charsets.UTF_8).size <= 262_144)
        val fields = JSONObject(text)
        if (fields.opt("atem_id") is String && fields.opt("connection_id") is String && fields.length() == 3) {
            if (fields.has("payload") || fields.opt("relay_event") in setOf("connected", "disconnected")) return null
        }
        require(!fields.has("atem_id") && !fields.has("connection_id"))
        return JSONObject(canonicalJson(text))
    }

    /** Station's word on the account's devices, by device ID. */
    internal fun accountDevices(devices: JSONArray,
        check: (String) -> String? = { displayNameCheck(it).displayName }): Map<String, MobileStationDevice> =
        (0 until minOf(devices.length(), 256)).mapNotNull { index ->
            val device = devices.optJSONObject(index) ?: return@mapNotNull null
            val id = device.opt("astation_id") as? String ?: return@mapNotNull null
            id to MobileStationDevice((device.opt("label") as? String)?.let { check(it.trim()) },
                device.opt("online") == true, (device.opt("last_seen_at") as? Number)?.toLong())
        }.toMap()

    suspend fun register(station: String, identity: MobileDeviceIdentity, label: String, current: () -> Boolean,
        token: suspend () -> String, requireInitialEncryptionOff: Boolean): String = MobileStationRoom(station, identity.deviceId).use { room ->
        authenticate(room, identity, label, current, token, requireInitialEncryptionOff)
    }

    suspend fun authenticate(room: MobileStationRoom, identity: MobileDeviceIdentity, label: String,
        current: () -> Boolean, token: suspend () -> String, requireInitialEncryptionOff: Boolean = false,
        devices: (Map<String, MobileStationDevice>) -> Unit = {}): String = withTimeout(30_000) {
        suspend fun check() {
            currentCoroutineContext().ensureActive()
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
        }
        suspend fun frame(type: String): JSONObject {
            while (true) {
                val body = requireNotNull(controlFrame(room.receive()))
                check()
                val received = body.getString("type")
                // Room authentication announces encryption before the account registration acknowledgment.
                if (type == "relayAck" && received == "relayEncryptionState") continue
                require(received == type)
                return body
            }
        }
        val challenge = frame("relayAuthChallenge")
        require(challenge.getString("protocol") == "relay-auth-1")
        val signature = identity.stationRoomProof(challenge.getString("challenge"))
        room.send(JSONObject().put("type", "relayAuth").put("astation_id", identity.deviceId)
            .put("public_key", identity.authPublicKey.joinToString("") { "%02x".format(it) }).put("signature", signature))
        require(frame("relayAuthResult").getString("status") in setOf("verified", "registered"))
        val access = token()
        check()
        require(access.length in 1..16_384 && access.all { it.code in 0x21..0x7e })
        require(label.isNotBlank() && label.toByteArray(Charsets.UTF_8).size <= 128)
        room.send(JSONObject().put("type", "relayRegisterAccount").put("sso_access_token", access)
            .put("label", label))
        val ack = frame("relayAck")
        require(ack.getString("for") == "relayRegisterAccount" && ack.get("ok") == true)
        val listed = frame("relayAccountState").getJSONArray("devices")
        val own = (0 until listed.length()).map(listed::getJSONObject).single { it.getString("astation_id") == identity.deviceId }
        val account = own.getString("data_account")
        require(MobileDeviceEnrollment.id(account))
        if (requireInitialEncryptionOff) {
            room.send(JSONObject().put("type", "relayEncryptionGet"))
            val encryption = frame("relayEncryptionState")
            require(encryption.get("data_account") == account && encryption.get("mode") == "off" &&
                encryption.get("kid") == JSONObject.NULL)
        }
        devices(accountDevices(listed))
        account
    }
}

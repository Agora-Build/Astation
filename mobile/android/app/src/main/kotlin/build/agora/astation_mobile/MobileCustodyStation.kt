package build.agora.astation_mobile

import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.UnlockDeniedCode
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.custodyReadLabel
import uniffi.atem_client_ffi.encodeFields
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI

/** The Station's custodian routes (designs/custody-station.md). */
internal interface MobileCustodyStationApi {
    suspend fun challenge(genesis: String, device: String): String
    /** This device's copy of `host`, as the Station's bytes; null when it holds none. */
    suspend fun copy(genesis: String, host: String, device: String, challenge: String, signature: ByteArray): String?
    suspend fun unlockHints(genesis: String, device: String): List<String>
    /** The `astation_message` hints addressed to this device: one per message, until it is stale. */
    suspend fun messageHints(genesis: String, device: String): List<String>
    /** K rotation v2's `key_needed` hints for this custodian. */
    suspend fun keyHints(genesis: String, device: String): List<String>
}

internal class MobileCustodyStationFailure(val status: Int, val code: String) : IOException("The Station refused ($status${
    if (code.isEmpty()) "" else ", $code"}).")

internal class MobileCustodyStation(private val station: String, private val token: suspend () -> String) : MobileCustodyStationApi,
    MobileKeyStation {
    private fun url(genesis: String, vararg parts: String): String {
        require(MobileDeviceEnrollment.hash(genesis) && parts.all { MobileDeviceEnrollment.id(it) && it != "." && it != ".." })
        return station.trimEnd('/') + "/api/remote/v1/logs/$genesis/" + parts.joinToString("/")
    }

    override suspend fun challenge(genesis: String, device: String): String {
        val reply = JSONObject(call(url(genesis, "custody", "challenges"), "POST",
            JSONObject().put("device_id", device).toString(), limit = 4096))
        val challenge = reply.opt("challenge") as? String
        val expires = reply.opt("expires_at")
        if (reply.length() != 2 || challenge == null || !Regex("[A-Za-z0-9_-]{43}").matches(challenge) ||
            (expires !is Int && expires !is Long)) throw IOException("The Station's custody challenge is invalid.")
        return challenge
    }

    override suspend fun copy(genesis: String, host: String, device: String, challenge: String, signature: ByteArray): String? {
        require(signature.size == 64)
        return try {
            call(url(genesis, "hosts", host, "custody", device), "GET", null, MAXIMUM_COPY, mapOf(
                "Astation-Custody-Challenge" to challenge,
                "Astation-Custody-Signature" to Base64.encodeToString(signature, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)))
        } catch (refused: MobileCustodyStationFailure) {
            if (refused.status == 404 && refused.code == "custody_not_found") null else throw refused
        }
    }

    override suspend fun unlockHints(genesis: String, device: String) = hints(url(genesis, "custody", "unlocks", device))

    override suspend fun messageHints(genesis: String, device: String) = hints(url(genesis, "message-hints", device))

    override suspend fun keyHints(genesis: String, device: String) = hints(url(genesis, "key-hints", device))

    override suspend fun keyStates(genesis: String, signer: String): List<KeySignedState> = try {
        MobileKeyStateWire.parseKept(call(url(genesis, "account-states", signer), "GET", null, 8192))
    } catch (refused: MobileCustodyStationFailure) {
        if (refused.status == 404 && refused.code == "account_state_not_found") emptyList() else throw refused
    }

    /** A state's PUT. The Station takes no query there but exactly `leave_obsolete=true`. */
    fun stateUrl(genesis: String, signer: String, leaveObsolete: Boolean) =
        url(genesis, "account-states", signer) + if (leaveObsolete) "?leave_obsolete=true" else ""

    override suspend fun storeKeyState(state: KeySignedState, genesis: String, signer: String, leaveObsolete: Boolean):
        MobileKeyStateStore = try {
        val kept = MobileKeyStateWire.parseKept(call(stateUrl(genesis, signer, leaveObsolete), "PUT", MobileKeyStateWire.json(state), 8192))
        if (kept.none { MobileKeyStateWire.same(it, state) }) throw IOException("The Station's account state is invalid.")
        MobileKeyStateStore.Stored
    } catch (refused: MobileCustodyStationFailure) {
        (if (refused.status == 409) MobileKeyStateWire.refusal(refused.code) else null) ?: throw refused
    }

    private suspend fun hints(url: String): List<String> {
        val reply = JSONObject(call(url, "GET", null, MAXIMUM_HINTS))
        val hints = reply.optJSONArray("hints")
        if (reply.length() != 1 || hints == null || hints.length() > 512) throw IOException("The Station's hints are invalid.")
        return (0 until hints.length()).map { index ->
            (hints.get(index) as? String)?.takeIf { it.toByteArray().size <= 16_384 } ?: throw IOException("The Station's hints are invalid.")
        }
    }

    private suspend fun call(url: String, method: String, body: String?, limit: Int, headers: Map<String, String> = emptyMap()): String {
        val access = token()
        require(access.isNotEmpty() && access.all { it.code in 0x21..0x7e })
        return withContext(Dispatchers.IO) {
            val connection = URI(url).toURL().openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 10_000
                connection.readTimeout = 20_000
                connection.useCaches = false
                connection.requestMethod = method
                connection.setRequestProperty("Accept", "application/json")
                connection.setRequestProperty("Authorization", "Bearer $access")
                headers.forEach(connection::setRequestProperty)
                if (body != null) {
                    connection.doOutput = true
                    connection.setRequestProperty("Content-Type", "application/json")
                    connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                }
                val status = connection.responseCode
                val bytes = (if (status in 200..299) connection.inputStream else connection.errorStream)?.use { stream ->
                    val output = ByteArrayOutputStream()
                    val buffer = ByteArray(4096)
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        if (output.size() + count > limit) throw IOException("The Station's reply is too large.")
                        output.write(buffer, 0, count)
                    }
                    output.toByteArray()
                } ?: ByteArray(0)
                val text = MobileTokenValidator.utf8(bytes)
                if (status != 200) {
                    val code = runCatching { JSONObject(text).optJSONObject("error")?.optString("code").orEmpty() }.getOrDefault("")
                        .filter { it == '_' || it.isLetterOrDigit() && it.code < 128 }.take(64)
                    throw MobileCustodyStationFailure(status, code)
                }
                text
            } finally { connection.disconnect() }
        }
    }

    companion object {
        const val MAXIMUM_COPY = 65_536
        const val MAXIMUM_HINTS = 1 shl 20
    }
}

internal object MobileCustodyRead {
    /** `enc(["astation-custody-read-v1", jcs({challenge, device_id, genesis_hash, host_id})])`. */
    fun input(challenge: String, device: String, genesis: String, host: String): ByteArray {
        val body = JSONObject().put("challenge", challenge).put("device_id", device).put("genesis_hash", genesis).put("host_id", host)
        return encodeFields(listOf(custodyReadLabel().toByteArray(Charsets.UTF_8), canonicalJson(body.toString()).toByteArray(Charsets.UTF_8)))
    }

    /** Reads `device`'s copy of `host` with a fresh challenge. `sign` is the routine `auth_key` signature, raw low S. */
    suspend fun copy(station: MobileCustodyStationApi, genesis: String, host: String, device: String,
        sign: suspend (ByteArray) -> ByteArray): String? {
        val challenge = station.challenge(genesis, device)
        val signature = sign(input(challenge, device, genesis, host))
        return station.copy(genesis, host, device, challenge, signature)
    }
}

/** The custody messages on a host's home link (Atem `websocket_client.rs`): a request names its `unlock_id`,
 * and every answer echoes it. */
internal object MobileCustodyLink {
    class Request(val statement: ByteArray, val signature: ByteArray, val unlockId: String)

    /** A request under `unlock_id`; fields that don't read reach the custodian empty, to be refused `bad_request`. */
    fun request(data: JSONObject): Request? {
        val id = data.opt("unlock_id") as? String ?: return null
        fun bytes(key: String): ByteArray? {
            val text = data.opt(key) as? String ?: return null
            val value = try { Base64.decode(text, Base64.NO_WRAP) } catch (_: IllegalArgumentException) { return null }
            return value.takeIf { Base64.encodeToString(it, Base64.NO_WRAP) == text }
        }
        val statement = bytes("request")
        val signature = bytes("signature")
        if (statement == null || signature == null) return Request(ByteArray(0), ByteArray(0), id)
        return Request(statement, signature, id)
    }

    fun code(code: UnlockDeniedCode) = when (code) {
        UnlockDeniedCode.NOT_A_CUSTODIAN -> "not_a_custodian"
        UnlockDeniedCode.BAD_REQUEST -> "bad_request"
        UnlockDeniedCode.NO_CUSTODY -> "no_custody"
        UnlockDeniedCode.STORAGE_KID_NOT_CURRENT -> "storage_kid_not_current"
        UnlockDeniedCode.TIME -> "time"
        UnlockDeniedCode.COPY_TOO_OLD -> "copy_too_old"
        UnlockDeniedCode.OWNER_DENIED -> "owner_denied"
    }

    /** `unlockGrant` or `unlockDenied`, with the request's `unlock_id`. */
    fun answer(body: UnlockAnswerBody, unlockId: String): JSONObject {
        fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
        val data = JSONObject().put("unlock_id", unlockId)
        val type = when (body) {
            is UnlockAnswerBody.Grant -> {
                data.put("grant", JSONObject().put("statement", b64(body.grant.statement)).put("signature", b64(body.grant.signature)))
                data.put("encapped_key", b64(body.grant.encappedKey)).put("ciphertext", b64(body.grant.ciphertext))
                "unlockGrant"
            }
            is UnlockAnswerBody.Denied -> {
                data.put("reason", body.denied.reason).put("code", code(body.denied.code))
                if (body.denied.revoked == true) data.put("revoked", true)
                body.denied.held?.let { data.put("held", JSONObject().put("storage_kid", it.storageKid).put("epoch", it.epoch.toLong())) }
                "unlockDenied"
            }
        }
        return JSONObject().put("type", type).put("data", data)
    }
}

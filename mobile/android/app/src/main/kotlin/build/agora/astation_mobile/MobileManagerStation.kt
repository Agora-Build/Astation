package build.agora.astation_mobile

import java.io.IOException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeout
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson

internal object MobileManagerStation {
    private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .retryOnConnectionFailure(false).build()

    suspend fun register(station: String, identity: MobileDeviceIdentity, label: String, current: () -> Boolean,
        token: suspend () -> String): String = withTimeout(30_000) {
        val origin = station.toHttpUrl()
        require(origin.isHttps && origin.encodedPath == "/" && origin.username.isEmpty() && origin.password.isEmpty()
            && origin.query == null && origin.fragment == null)
        val endpoint = origin.newBuilder().addPathSegment("ws").addQueryParameter("role", "astation")
            .addQueryParameter("code", identity.deviceId).build()
        val frames = Channel<String>(8)
        val socket = client.newWebSocket(Request.Builder().url(endpoint).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (text.length > 262_144 || !frames.trySend(text).isSuccess) {
                    frames.close(IOException("Invalid Station frame")); webSocket.cancel()
                }
            }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                frames.close(IOException("Invalid Station frame")); webSocket.cancel()
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { frames.close(t) }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { frames.close() }
        })
        try {
            suspend fun check() {
                currentCoroutineContext().ensureActive()
                if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            }
            suspend fun frame(type: String): JSONObject {
                val text = frames.receive()
                check()
                require(text.toByteArray(Charsets.UTF_8).size <= 262_144)
                val body = JSONObject(canonicalJson(text))
                require(body.getString("type") == type && !body.has("atem_id") && !body.has("connection_id"))
                return body
            }
            val challenge = frame("relayAuthChallenge")
            require(challenge.getString("protocol") == "relay-auth-1")
            val signature = identity.stationRoomProof(challenge.getString("challenge"))
            require(socket.send(JSONObject().put("type", "relayAuth").put("astation_id", identity.deviceId)
                .put("public_key", identity.authPublicKey.joinToString("") { "%02x".format(it) }).put("signature", signature).toString()))
            require(frame("relayAuthResult").getString("status") in setOf("verified", "registered"))
            val access = token()
            check()
            require(access.length in 1..16_384 && access.all { it.code in 0x21..0x7e })
            require(label.isNotBlank() && label.toByteArray(Charsets.UTF_8).size <= 128)
            require(socket.send(JSONObject().put("type", "relayRegisterAccount").put("sso_access_token", access)
                .put("label", label).toString()))
            val ack = frame("relayAck")
            require(ack.getString("for") == "relayRegisterAccount" && ack.get("ok") == true)
            val devices = frame("relayAccountState").getJSONArray("devices")
            val own = (0 until devices.length()).map(devices::getJSONObject).single { it.getString("astation_id") == identity.deviceId }
            own.getString("data_account").also { require(MobileDeviceEnrollment.id(it)) }
        } finally { socket.cancel(); frames.cancel() }
    }
}

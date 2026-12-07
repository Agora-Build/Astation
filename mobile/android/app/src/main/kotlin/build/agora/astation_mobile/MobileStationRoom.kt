package build.agora.astation_mobile

import java.io.Closeable
import java.io.IOException
import kotlinx.coroutines.channels.Channel
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson

internal class MobileStationRoom(station: String, code: String, private val introduction: Boolean = false) : Closeable {
    private val frames = Channel<String>(32)
    @Volatile var host: String? = null
    private val socket: WebSocket

    init {
        val origin = station.toHttpUrl()
        require(origin.isHttps && origin.encodedPath == "/" && origin.username.isEmpty() && origin.password.isEmpty() &&
            origin.query == null && origin.fragment == null && MobileDeviceEnrollment.id(code))
        val endpoint = origin.newBuilder().addPathSegment("ws").addQueryParameter("role", "astation").addQueryParameter("code", code).build()
        socket = client.newWebSocket(Request.Builder().url(endpoint).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                try {
                    val limit = if (introduction) 4096 else 262_144
                    require(text.length <= limit && text.toByteArray().size <= limit)
                    // An occupied identity room carries other hosts' events during registration.
                    if (!introduction) {
                        val route = JSONObject(canonicalJson(text))
                        if (route.has("atem_id") && route.opt("atem_id") != host) return
                    }
                    require(frames.trySend(text).isSuccess)
                } catch (_: Exception) { frames.close(IOException("Invalid Station frame")); webSocket.cancel() }
            }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                frames.close(IOException("Invalid Station frame")); webSocket.cancel()
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { frames.close(t) }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                frames.close(); webSocket.close(code, null)
            }
        })
    }

    suspend fun receive(): String = frames.receive()
    fun send(frame: JSONObject) {
        val text = frame.toString()
        if (text.toByteArray().size > 262_144 || !socket.send(text)) throw IOException("Station connection closed")
    }

    override fun close() {
        // OkHttp places the close after queued data, including the final verification certificate.
        socket.close(1000, null)
        frames.cancel()
    }

    companion object {
        private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false).build()
    }
}

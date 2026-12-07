package build.agora.astation_mobile

import com.squareup.moshi.JsonReader
import java.io.Closeable
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.Buffer
import okio.ByteString

/** A member socket carries one independently authenticated SDK channel to the selected host. */
internal class MobileMemberRelay(station: String, genesis: String, host: String, token: String) : Closeable {
    private val handle = "native_" + UUID.randomUUID().toString().replace("-", "")
    private val incoming = Channel<ByteArray>(8)
    private val socket: WebSocket

    init {
        val origin = station.toHttpUrl()
        require(origin.isHttps && origin.username.isEmpty() && origin.password.isEmpty() && origin.encodedPath == "/" &&
            origin.query == null && origin.fragment == null && MobileDeviceEnrollment.hash(genesis) &&
            host.toByteArray().size in 1..128 && token.isNotBlank())
        val url = origin.newBuilder().addPathSegments("api/remote/v1/channels")
            .addQueryParameter("genesis", genesis).addQueryParameter("host", host).build()
        socket = client.newWebSocket(Request.Builder().url(url).header("Authorization", "Bearer " + token).build(),
            object : WebSocketListener() {
                private fun receive(ws: WebSocket, bytes: ByteString) {
                    try {
                        val frame = readFrame(bytes, handle) ?: return
                        check(incoming.trySend(frame).isSuccess)
                    } catch (_: Exception) { incoming.close(IOException("Station channel closed")); ws.cancel() }
                }
                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (text.length > maximumBytes) { incoming.close(IOException("Frame too large")); webSocket.cancel(); return }
                    receive(webSocket, Buffer().writeUtf8(text).readByteString())
                }
                override fun onMessage(webSocket: WebSocket, bytes: ByteString) = receive(webSocket, bytes)
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    incoming.close(); webSocket.close(code, null)
                }
                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { incoming.close(t) }
            })
    }

    fun open() = send("{\"type\":\"channel\",\"event\":\"open\",\"channel\":\"" + handle + "\",\"transport\":\"relay\"}")
    fun frame(bytes: ByteArray) = send("{\"type\":\"channel\",\"event\":\"frame\",\"channel\":\"" + handle +
        "\",\"frame\":" + MobileTokenValidator.utf8(bytes) + "}")
    private fun send(text: String) {
        val size = text.toByteArray().size
        if (size > maximumBytes || socket.queueSize() + size > 2L * maximumBytes || !socket.send(text)) throw IOException("Station channel unavailable")
    }
    suspend fun receive(): ByteArray = incoming.receive()
    override fun close() { incoming.cancel(); socket.cancel() }

    companion object {
        private const val maximumBytes = 2_097_152
        private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false).build()

        // Preserve the original signed frame bytes. The SDK owns inner decoding and channel authentication.
        internal fun readFrame(bytes: ByteString, expected: String): ByteArray? {
            require(bytes.size in 1..maximumBytes)
            val fields = mutableSetOf<String>()
            var type: String? = null
            var channel: String? = null
            var event: String? = null
            var frame: ByteArray? = null
            JsonReader.of(Buffer().write(bytes)).use { reader ->
                reader.beginObject()
                while (reader.hasNext()) {
                    val key = reader.nextName()
                    require(fields.add(key))
                    when (key) {
                        "type", "channel", "event", "reason" -> {
                            require(reader.peek() == JsonReader.Token.STRING)
                            val value = reader.nextString()
                            when (key) {
                                "type" -> type = value
                                "channel" -> channel = value
                                "event" -> event = value
                                else -> require(value.matches(Regex("[a-z_]{1,32}")))
                            }
                        }
                        "frame" -> {
                            require(reader.peek() == JsonReader.Token.BEGIN_OBJECT)
                            frame = reader.nextSource().use { it.readByteArray() }
                        }
                        else -> throw IOException("Unknown channel field")
                    }
                }
                reader.endObject()
                require(reader.peek() == JsonReader.Token.END_DOCUMENT)
            }
            require(type == "channel")
            if (channel != expected) return null
            if (event == "close") throw IOException("Host closed channel")
            require(event == "frame" && fields.size == 4)
            return requireNotNull(frame)
        }
    }
}

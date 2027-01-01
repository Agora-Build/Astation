package build.agora.astation_mobile

import com.squareup.moshi.JsonReader
import java.io.Closeable
import java.io.IOException
import java.text.DateFormat
import java.util.Date
import java.util.UUID
import kotlin.random.Random
import android.os.SystemClock
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.Buffer
import okio.ByteString
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NextStep
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.WelcomeInfo

/** A hello refused `busy` by a host paired during the account's recovery (Atem #304, session-v1 R9.5). */
internal object MobileHostRecoveryWait {
    fun message(error: Throwable): String? {
        val next = (error as? AtemException.Refused)?.next as? NextStep.HostWaitsForRecovery ?: return null
        return message(next.effectiveAt.toLong())
    }

    /** `effective_at` is the host's clock; an approval ends the wait earlier. */
    fun message(effectiveAt: Long, format: DateFormat = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT)) =
        "This host is waiting for the account's recovery. It can be used from ${format.format(Date(effectiveAt))}, " +
            "or sooner once a trusted manager approves the recovery."
}

/** A host that answered `busy` before its welcome, with nothing to wait for: it takes one new channel a second, and this
 * account's devices often open theirs together. The app opens the channel again by itself. */
internal object MobileHostBusy {
    /** Refusals in a row, the last of which is a failure. */
    const val LIMIT = 5

    fun refused(error: Throwable) = when (error) {
        is AtemException.Channel -> error.code == "busy"
        is AtemException.Refused -> error.code == "busy" && error.next == NextStep.RetryLater
        else -> false
    }

    /** Runs [open] until the host isn't busy. Once [welcomed], a failure is its own. The pause is random, so that the
     * devices don't meet again. */
    suspend fun retrying(welcomed: () -> Boolean, pause: suspend () -> Unit = { delay(Random.nextLong(1_000, 3_001)) },
        open: suspend () -> Unit) {
        repeat(LIMIT - 1) {
            try { return open() } catch (error: AtemException) { if (welcomed() || !refused(error)) throw error }
            pause()
        }
        open()
    }
}

/**
 * What arrived, in order. When the app falls behind, the socket's thread waits for it: a chat's history comes as one
 * burst of up to 50 frames, and refusing a frame would end the connection.
 */
internal class MobileFrameInbox : Closeable {
    private val frames = Channel<ByteArray>(8)
    fun put(frame: ByteArray) = check(frames.trySendBlocking(frame).isSuccess)
    suspend fun take(): ByteArray = frames.receive()
    /** What already arrived is still read. */
    fun end(cause: Throwable? = null) { frames.close(cause) }
    override fun close() = frames.cancel()
}

/** A member socket carries one independently authenticated SDK channel to the selected host. */
internal class MobileMemberRelay(station: String, genesis: String, host: String, token: String) : Closeable {
    private val handle = "native_" + UUID.randomUUID().toString().replace("-", "")
    private val incoming = MobileFrameInbox()
    private val socket: WebSocket
    @Volatile var ended = false
        private set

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
                        incoming.put(frame)
                    } catch (_: Exception) { ended = true; incoming.end(IOException("Station channel closed")); ws.cancel() }
                }
                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (text.length > maximumBytes) { ended = true; incoming.end(IOException("Frame too large")); webSocket.cancel(); return }
                    receive(webSocket, Buffer().writeUtf8(text).readByteString())
                }
                override fun onMessage(webSocket: WebSocket, bytes: ByteString) = receive(webSocket, bytes)
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    ended = true; incoming.end(); webSocket.close(code, null)
                }
                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { ended = true; incoming.end(t) }
            })
    }

    fun open() = send("{\"type\":\"channel\",\"event\":\"open\",\"channel\":\"" + handle + "\",\"transport\":\"relay\"}")
    fun frame(bytes: ByteArray) = send("{\"type\":\"channel\",\"event\":\"frame\",\"channel\":\"" + handle +
        "\",\"frame\":" + MobileTokenValidator.utf8(bytes) + "}")
    private fun send(text: String) {
        val size = text.toByteArray().size
        if (size > maximumBytes || socket.queueSize() + size > 2L * maximumBytes || !socket.send(text)) throw IOException("Station channel unavailable")
    }
    suspend fun receive(): ByteArray = incoming.take()
    override fun close() { ended = true; incoming.close(); socket.cancel() }

    data class Welcome(val info: WelcomeInfo, val receivedAt: Long)

    /** [welcomed] gets every verified welcome: the device check remembers what the host said about its verifier. */
    suspend fun authenticate(client: ClientConnection, log: MembershipLog, device: String, host: String, trust: ULong,
        current: () -> Boolean, welcomed: (WelcomeInfo) -> Unit, sign: suspend (SignRequest) -> ByteArray): Welcome {
        fun now() = SystemClock.elapsedRealtime()
        check(current() && !ended)
        open()
        frame(client.start(log, now().toULong()))
        val accept = withTimeout((requireNotNull(client.acceptDeadlineMs()).toLong() - now()).coerceAtLeast(1)) { receive() }
        check(current())
        // Read first, here and below: a host that refuses says why, and closes the channel at once.
        val request = client.onAcceptDeferred(accept, log, now().toULong())
        check(!ended)
        val signature = withTimeout(10_000) { sign(request) }
        check(current() && !ended)
        frame(client.finishWithSignature(signature, now().toULong()))
        val response = withTimeout(10_000) { receive() }
        check(current())
        val receivedAt = now()
        val info = client.onWelcome(response, log, receivedAt.toULong())
        check(!ended)
        require(info.clientKind == "native" && info.principal == "member:$device" && info.accountId == log.accountId() &&
            info.atemDeviceId == host && info.hostTrustGen == trust && info.head == log.head() &&
            info.authorizationMsLeft in 1uL..9_007_199_254_740_991uL)
        // The channel stands whether or not the answer could be saved.
        try { welcomed(info) } catch (_: Exception) {}
        return Welcome(info, receivedAt)
    }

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

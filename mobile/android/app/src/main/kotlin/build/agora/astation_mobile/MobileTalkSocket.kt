package build.agora.astation_mobile

import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject

/** A real-time discussion's line to the Station. It comes back after a drop, for as long as the Station waits; what
 * the app says meanwhile goes along then. The twin of `RemoteTalkSocket`. All operations run on [scope]'s one thread. */
internal class MobileTalkSocket(private val scope: CoroutineScope, private val lost: Long = 30_000, private val retry: Long = 1_000,
    private val connect: suspend (WebSocketListener) -> WebSocket) : MobileTalkLink {
    /** Nothing comes after `ended`, nor after an `error` before `started`. The app's own codes there: `lost` for a
     * line that didn't come back, `unreachable` for one that never was there. */
    override var heard: (MobileTalkReply) -> Unit = {}
    private var run: Job? = null
    private var deadline: Job? = null
    private var socket: WebSocket? = null
    private var talk: String? = null
    /** The Station listens: it has answered `started` or `resumed`. */
    private var open = false
    private val waiting = mutableListOf<MobileTalkRequest>()
    /** The newest room the Station hasn't answered. It is said again after a drop. */
    private var room: MobileTalkRequest.Room? = null

    /** Again after `ended`, into a room. */
    override fun start(about: String, agent: String, chat: String, language: String, names: List<String>, canvas: Boolean,
        room: MobileTalkRequest.Room?) {
        talk = null
        waitForStation()
        // Known before it runs: on the main thread that is right away, and it may be over at once.
        val run = scope.launch(start = CoroutineStart.LAZY) {
            var first: MobileTalkRequest = MobileTalkRequest.Start(about, agent, chat, language, names, canvas, room)
            while (true) {
                try { listen(first) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) { if (talk == null) return@launch finish(MobileTalkReply.Error(code(error))) }
                first = MobileTalkRequest.Resume(talk ?: return@launch)
                away()
                delay(retry)
            }
        }
        this.run = run
        run.start()
    }

    override fun send(request: MobileTalkRequest) {
        if (run == null) return
        if (request is MobileTalkRequest.Room) room = request
        val socket = socket
        if (open && socket != null) write(request, socket) else if (request !is MobileTalkRequest.Room) waiting += request
    }

    override fun stop() {
        if (run == null) return
        socket?.let {
            write(MobileTalkRequest.Stop, it)
            // Once the word is out.
            it.close(1000, null)
        }
        socket = null
        close()
    }

    /** Until the line drops, which throws. */
    private suspend fun listen(first: MobileTalkRequest) {
        val incoming = Channel<String>(Channel.UNLIMITED)
        val socket = connect(object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) { incoming.trySend(text) }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.cancel(); incoming.close() }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { incoming.close() }
        })
        this.socket = socket
        write(first, socket)
        for (text in incoming) {
            when (val reply = MobileTalkReply.read(text) ?: continue) {
                is MobileTalkReply.Started -> {
                    talk = reply.talk
                    listening(socket)
                    if (room == null) room = (first as? MobileTalkRequest.Start)?.room
                    heard(reply)
                }
                MobileTalkReply.Resumed -> listening(socket)
                is MobileTalkReply.Ended -> finish(reply)
                // It closes the socket after this one. A refused `resume` is tried again.
                is MobileTalkReply.Error -> if (open) {
                    if (reply.code == "agora_refused") room = null
                    heard(reply)
                } else if (talk == null) finish(reply)
                is MobileTalkReply.Room -> {
                    // It may be the answer to the one before.
                    if (reply.channel == room?.channel && reply.hears == room?.hears) room = null
                    heard(reply)
                }
                is MobileTalkReply.Call, is MobileTalkReply.Draw -> heard(reply)
            }
            currentCoroutineContext().ensureActive()
        }
        throw IOException("The Station's line closed")
    }

    private fun listening(socket: WebSocket) {
        deadline?.cancel()
        deadline = null
        open = true
        // The voice AI starts in the room with the newest context.
        (waiting + listOfNotNull(room)).forEach { write(it, socket) }
        waiting.clear()
    }

    private fun away() {
        open = false
        socket?.cancel()
        socket = null
        waitForStation()
    }

    private fun waitForStation() {
        if (deadline != null) return
        deadline = scope.launch {
            delay(lost)
            finish(if (talk == null) MobileTalkReply.Error("unreachable") else MobileTalkReply.Ended("lost"))
        }
    }

    private fun finish(last: MobileTalkReply) {
        if (run == null) return
        socket?.cancel()
        socket = null
        close()
        heard(last)
    }

    private fun close() {
        run?.cancel()
        deadline?.cancel()
        run = null
        deadline = null
        open = false
        waiting.clear()
        room = null
    }

    // Its receiving says when the line is gone.
    private fun write(request: MobileTalkRequest, socket: WebSocket) { socket.send(request.json.toString()) }

    companion object {
        /** Why there is no line, in the Station's codes. */
        fun code(error: Exception) = if ((error as? MobileLoginFailure)?.code == "sign_in_required") "sign_in_required" else "unreachable"

        /** Whether a Station with these capabilities has the voice AI. */
        fun offered(capabilities: JSONObject) = capabilities.opt("api") == "atem-remote" && capabilities.opt("talk") == true

        // A quiet line and a dead one look the same without the pings.
        private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).pingInterval(10, TimeUnit.SECONDS).build()

        fun open(station: String, token: String, listener: WebSocketListener, client: OkHttpClient = this.client): WebSocket {
            val url = station.toHttpUrl().newBuilder().addPathSegments("api/remote/v1/talk").build()
            return client.newWebSocket(Request.Builder().url(url).header("Authorization", "Bearer $token").build(), listener)
        }
    }
}

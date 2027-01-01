package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Room
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

private const val STARTED = """{"op":"started","talk":"talk-1","app_id":"app","channel":"talk-1","uid":1,"token":"007x","agent_uid":2,"minutes":30}"""

/** The Station's side of discussions, on loopback. It answers each message with what [answer] says; null hangs up. */
private class TalkStation : AutoCloseable {
    private val server = ServerSocket(0, 5, InetAddress.getLoopbackAddress())
    val origin = "http://127.0.0.1:${server.localPort}"
    val messages: MutableList<JSONObject> = CopyOnWriteArrayList()
    val tokens: MutableList<String> = CopyOnWriteArrayList()
    private val lines: MutableList<Socket> = CopyOnWriteArrayList()
    @Volatile var answer: (JSONObject) -> List<String?> = { emptyList() }
    /** Doesn't answer pings. */
    @Volatile var isDead = false
    val ops get() = messages.map { it.getString("op") }

    init {
        thread(isDaemon = true) {
            while (!server.isClosed) try {
                val line = server.accept()
                thread(isDaemon = true) { try { line.use(::serve) } catch (_: IOException) {} }
            } catch (_: IOException) {}
        }
    }

    private fun serve(line: Socket) {
        val input = DataInputStream(line.getInputStream())
        @Suppress("DEPRECATION")
        val asked = generateSequence { input.readLine()?.takeIf(String::isNotEmpty) }.toList()
        assertEquals("GET /api/remote/v1/talk HTTP/1.1", asked.first())
        val headers = asked.drop(1).associate { it.substringBefore(':').lowercase() to it.substringAfter(':').trim() }
        tokens += headers["authorization"].orEmpty()
        val accepted = MessageDigest.getInstance("SHA-1")
            .digest((headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray())
        line.getOutputStream().write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: ${Base64.getEncoder().encodeToString(accepted)}\r\n\r\n").toByteArray())
        lines += line
        while (true) {
            val op = input.readUnsignedByte() and 15
            val size = when (val short = input.readUnsignedByte() and 127) {
                126 -> input.readUnsignedShort()
                127 -> input.readLong().toInt()
                else -> short
            }
            val mask = ByteArray(4).also(input::readFully)
            val data = ByteArray(size).also(input::readFully)
            for (i in data.indices) data[i] = (data[i].toInt() xor mask[i % 4].toInt()).toByte()
            when (op) {
                1 -> {
                    val message = JSONObject(data.decodeToString())
                    messages += message
                    for (reply in answer(message)) if (reply == null) { frame(line, 8, ByteArray(0)); return } else frame(line, 1, reply.toByteArray())
                }
                8 -> return
                9 -> if (!isDead) frame(line, 10, data)
            }
        }
    }

    private fun frame(line: Socket, op: Int, data: ByteArray) = synchronized(line) {
        val size = if (data.size < 126) byteArrayOf(data.size.toByte()) else byteArrayOf(126, (data.size shr 8).toByte(), data.size.toByte())
        line.getOutputStream().write(byteArrayOf((0x80 or op).toByte()) + size + data)
    }

    fun send(text: String) = frame(lines.last(), 1, text.toByteArray())
    fun hangUp() = lines.toList().forEach { it.close() }
    override fun close() { server.close(); hangUp() }
}

/** The twin of `RemoteTalkSocketTests`. */
class MobileTalkSocketTest {
    private var station = TalkStation()
    private lateinit var socket: MobileTalkSocket
    private val heard = CopyOnWriteArrayList<MobileTalkReply>()
    private var token: () -> String = { "account-token" }

    @After fun close() = station.close()

    private fun test(ping: Long = 10_000, lost: Long = 30_000, body: suspend CoroutineScope.() -> Unit) = runBlocking {
        val client = OkHttpClient.Builder().pingInterval(ping, TimeUnit.MILLISECONDS).build()
        station.answer = { message ->
            when (message.getString("op")) { "start" -> listOf(STARTED); "resume" -> listOf("""{"op":"resumed"}"""); else -> emptyList() }
        }
        coroutineScope {
            socket = MobileTalkSocket(this, lost, retry = 50) { MobileTalkSocket.open(station.origin, token(), it, client) }
            socket.heard = { heard += it }
            try { body() } finally { socket.stop() }
        }
        client.dispatcher.executorService.shutdown()
    }

    private fun start() = socket.start("Agent: Claude", "Claude\n" + "x".repeat(200), "Portal", "zh-Hans-CN", listOf("Atem\n"))

    private suspend fun until(what: String, met: () -> Boolean) {
        repeat(400) { if (!met()) delay(10) }
        assertTrue(what, met())
    }

    private suspend fun started() {
        start()
        until("started") { heard.size == 1 }
    }

    @Test fun startsWithTheAccountsTokenAndCarriesBothWays() = test {
        started()
        assertEquals(listOf(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x")), heard)
        assertEquals(listOf("Bearer account-token"), station.tokens)
        val first = station.messages[0]
        assertEquals("Agent: Claude", first.getString("about"))
        assertEquals("the Station takes 100 plain characters", "Claude" + "x".repeat(94), first.getString("agent"))
        assertEquals("zh-Hans-CN", first.getString("language"))
        assertEquals("""["Atem"]""", first.getJSONArray("names").toString())

        station.send("""{"op":"call","call":"r1_a","tool":"show_message","arguments":{"text":"Run the tests"}}""")
        station.send("""{"op":"call","call":"r1_b","tool":"send_message","arguments":{}}""")
        station.send("""{"op":"call","call":"r1_c","tool":"ask_agent","arguments":{"question":"Is it tested?"}}""")
        station.send("""{"op":"call","call":"r1_d","tool":"approve","arguments":{}}""")
        station.send("""{"op":"call","call":"r1_e","tool":"see_canvas","arguments":{}}""")
        station.send("""{"op":"draw","call":"r1_f","changes":[{"x":10.5},null]}""")
        station.send("""{"op":"draw","call":"r1_f","changes":"none"}""")
        station.send("""{"op":"call","call":"r1_f","tool":"draw","arguments":{}}""")
        station.send("""{"op":"call","call":"r1_g","tool":"show_message","arguments":{"text":"Add this","canvas":true}}""")
        station.send("""{"op":"call","call":"r1_h","tool":"switch_chat","arguments":{"chat":"Atem"}}""")
        station.send("""{"op":"call","call":"r1_i","tool":"switch_chat","arguments":{}}""")
        station.send("""{"op":"call","call":"r1_j","tool":"hang_up","arguments":{}}""")
        station.send("""{"op":"something new"}""")
        station.send("""{"op":"error","code":"ai_unavailable"}""")
        // An error after `started` isn't the end.
        until("calls") { heard.size == 13 }
        assertEquals(listOf(MobileTalkReply.Call("r1_a", Tool.ShowMessage("Run the tests")), MobileTalkReply.Call("r1_b", Tool.SendMessage),
            MobileTalkReply.Call("r1_c", Tool.AskAgent("Is it tested?")), MobileTalkReply.Call("r1_d", Tool.Unknown),
            MobileTalkReply.Call("r1_e", Tool.SeeCanvas), MobileTalkReply.Draw("r1_f", """[{"x":10.5},null]"""),
            MobileTalkReply.Call("r1_f", Tool.Draw), MobileTalkReply.Call("r1_g", Tool.ShowMessage("Add this", canvas = true)),
            MobileTalkReply.Call("r1_h", Tool.SwitchChat("Atem")), MobileTalkReply.Call("r1_i", Tool.Unknown),
            MobileTalkReply.Call("r1_j", Tool.HangUp), MobileTalkReply.Error("ai_unavailable")), heard.drop(1))

        socket.send(MobileTalkRequest.Result("r1_a", Outcome.Shown))
        socket.send(MobileTalkRequest.Result("r1_b", Outcome.Error("not confirmed")))
        socket.send(MobileTalkRequest.Tell("[Claude finished] Done."))
        socket.send(MobileTalkRequest.Context("Agent: Claude\nNew"))
        socket.send(MobileTalkRequest.Context("Agent: Claude\nNew", canvas = true))
        socket.send(MobileTalkRequest.Result("r1_e", Outcome.Canvas("""{"canvas":"Wide","things":[{"x":10}],"picture":"iVBO/w=="}""")))
        socket.send(MobileTalkRequest.Result("r1_f", Outcome.Drew(6, 1)))
        socket.send(MobileTalkRequest.Result("r1_f", Outcome.Drew(6, 0)))
        socket.send(MobileTalkRequest.Result("r1_h", Outcome.Switched("Atem", "Agent: Codex")))
        socket.send(MobileTalkRequest.Result("r1_j", Outcome.Leaving))
        until("said") { station.messages.size == 11 }
        assertEquals(listOf("start", "result", "result", "tell", "context", "context") + List(5) { "result" }, station.ops)
        val (switched, leaving) = station.messages.takeLast(2).map { it.getJSONObject("result") }
        assertEquals("Atem" to "Agent: Codex", switched.getString("switched") to switched.getString("context"))
        assertTrue(leaving.getBoolean("leaving"))
        assertEquals(listOf(false, true), station.messages.slice(4..5).map { it.optBoolean("canvas") })
        val seen = station.messages[6].getJSONObject("result")
        assertEquals("Wide" to "iVBO/w==", seen.getString("canvas") to seen.getString("picture"))
        assertEquals(10, seen.getJSONArray("things").getJSONObject(0).getInt("x"))
        assertEquals(listOf(6 to 1, 6 to null), station.messages.slice(7..8).map { it.getJSONObject("result") }.map { it.getInt("drawn") to it.opt("left_out") })
        assertTrue(station.messages[1].getJSONObject("result").getBoolean("shown"))
        assertEquals("not confirmed", station.messages[2].getJSONObject("result").getString("error"))

        socket.stop()
        until("stop") { station.ops.last() == "stop" }
        assertEquals(13, heard.size)
    }

    @Test fun resumesAfterADropAndSaysThenWhatWaited() = test {
        started()
        station.hangUp()
        until("resume") { "resume" in station.ops }
        assertEquals("talk-1", station.messages[1].getString("talk"))
        socket.send(MobileTalkRequest.Tell("[Claude finished] Done."))
        until("told") { station.ops == listOf("start", "resume", "tell") }
        assertEquals(2, station.tokens.size)
        assertEquals("nobody needs to know", 1, heard.size)
    }

    @Test fun whatIsSaidWhileTheLineIsGoneWaits() = test {
        var refused = 0
        station.answer = { message ->
            when (message.getString("op")) {
                "start" -> listOf(STARTED)
                // The Station's store is away: it says so and hangs up, and the app tries again.
                "resume" -> if (++refused < 3) listOf("""{"op":"error","code":"ai_unavailable"}""", null) else listOf("""{"op":"resumed"}""")
                else -> emptyList()
            }
        }
        started()
        station.hangUp()
        until("a refused resume") { refused > 0 }
        socket.send(MobileTalkRequest.Tell("[Claude answered] Not yet."))
        until("told") { station.ops.last() == "tell" }
        assertEquals(listOf("start", "resume", "resume", "resume", "tell"), station.ops)
        assertEquals(1, heard.size)
    }

    @Test fun aRoomIsSaidAgainAfterADropUntilItIsAnswered() = test {
        started()
        fun room(hears: Long) = MobileTalkRequest.Room("room-app", "r-1", Room.Voice(1203, "007v"), hears,
            listOf(Room.Person(1201, "Lee", true), Room.Person(1301, "Tom", false)))
        socket.send(room(1201))
        until("said") { station.ops == listOf("start", "room") }
        assertEquals(mapOf("op" to "room", "app_id" to "room-app", "channel" to "r-1",
            "voice" to mapOf("uid" to 1203L, "token" to "007v"), "hears" to 1201L, "people" to listOf(
                mapOf("uid" to 1201L, "name" to "Lee", "owner" to true), mapOf("uid" to 1301L, "name" to "Tom", "owner" to false))), plain(station.messages[1]))
        station.hangUp()
        until("again") { station.ops == listOf("start", "room", "resume", "room") }
        station.send("""{"op":"room","channel":"r-1","hears":1201}""")
        station.send("""{"op":"call","call":"r1_a","tool":"show_message","arguments":{"text":"Run the tests"},"asked_by":"Tom"}""")
        until("answered") { heard.size == 3 }
        assertEquals(listOf(MobileTalkReply.Room("r-1", 1201), MobileTalkReply.Call("r1_a", Tool.ShowMessage("Run the tests"), "Tom")),
            heard.drop(1))
        station.hangUp()
        until("resumed") { station.ops.size == 5 }
        delay(100)
        assertEquals(listOf("start", "room", "resume", "room", "resume"), station.ops)

        // The answer to the one before is none to this one.
        until("listening") { socket.send(room(1301)); "room" in station.ops.drop(5) }
        station.send("""{"op":"room","channel":"r-1","hears":null}""")
        until("heard") { heard.size == 4 }
        assertEquals(MobileTalkReply.Room("r-1", null), heard.last())
        station.hangUp()
        until("once more") { station.ops.takeLast(2) == listOf("resume", "room") }
    }

    @Test fun aRoomComesAfterTheContextThatWaitedWithIt() = test {
        start()
        socket.send(MobileTalkRequest.Context("Agent: Claude"))
        socket.send(MobileTalkRequest.Room("room-app", "r-1", Room.Voice(1203, "007v"), 1201, emptyList()))
        until("said") { station.ops == listOf("start", "context", "room") }
    }

    @Test fun itStartsAgainIntoARoom() = test {
        started()
        station.send("""{"op":"ended","reason":"time_limit"}""")
        until("ended") { heard.size == 2 }
        // The app has its own channel, uid and token from the Portal.
        station.answer = {
            if (it.getString("op") != "start") emptyList()
            else listOf("""{"op":"started","talk":"talk-2","minutes":30}""", """{"op":"room","channel":"r-1","hears":1201}""")
        }
        socket.start("Agent: Claude", "Claude", "Portal", "en", listOf("Atem"), canvas = true,
            room = MobileTalkRequest.Room("room-app", "r-1", Room.Voice(1203, "007v"), 1201, emptyList()))
        until("back") { heard.size == 4 }
        assertEquals(listOf(MobileTalkReply.Started("talk-2", "", "", 0, ""), MobileTalkReply.Room("r-1", 1201)), heard.drop(2))
        val first = station.messages.last()
        assertEquals("start", first.getString("op"))
        assertEquals(listOf(listOf("Atem"), true), listOf(plain(first["names"]), first["canvas"]))
        assertEquals(mapOf("app_id" to "room-app", "channel" to "r-1", "voice" to mapOf("uid" to 1203L, "token" to "007v"), "hears" to 1201L, "people" to emptyList<Any>()), plain(first["room"]))
    }

    @Test fun aDeadLineIsNoticed() = test(ping = 80) {
        started()
        delay(400)
        assertEquals("answered pings keep the line", listOf("start"), station.ops)
        station.isDead = true
        until("resume") { "resume" in station.ops }
        station.isDead = false
    }

    @Test fun nothingToResumeEndsIt() = test {
        station.answer = { if (it.getString("op") == "start") listOf(STARTED) else listOf("""{"op":"ended","reason":"lost"}""", null) }
        started()
        station.hangUp()
        until("ended") { heard.size == 2 }
        assertEquals(MobileTalkReply.Ended("lost"), heard.last())
        delay(200)
        assertEquals(listOf("start", "resume"), station.ops)
    }

    @Test fun aLineThatStaysAwayEndsIt() = test(lost = 300) {
        started()
        station.close()
        until("ended") { heard.size == 2 }
        assertEquals(MobileTalkReply.Ended("lost"), heard.last())
    }

    @Test fun theStationsEndIsTheLastWord() = test {
        started()
        station.send("""{"op":"ended","reason":"time_limit"}""")
        until("ended") { heard.size == 2 }
        assertEquals(MobileTalkReply.Ended("time_limit"), heard.last())
        station.hangUp()
        delay(200)
        assertEquals(listOf("start"), station.ops)
    }

    @Test fun aRefusedStart() = test {
        station.answer = { listOf("""{"op":"error","code":"talk_not_set_up"}""", null) }
        start()
        until("refused") { heard.size == 1 }
        delay(200)
        assertEquals(listOf(MobileTalkReply.Error("talk_not_set_up")), heard)
        assertEquals("not tried again", listOf("start"), station.ops)
    }

    @Test fun noStation() = test {
        station.close()
        start()
        until("unreachable") { heard.size == 1 }
        assertEquals(listOf(MobileTalkReply.Error("unreachable")), heard)
    }

    @Test fun noSignIn() = test {
        token = { throw MobileLoginFailure("sign_in_required") }
        start()
        until("signed out") { heard.size == 1 }
        assertEquals(listOf(MobileTalkReply.Error("sign_in_required")), heard)
        assertEquals(emptyList<String>(), station.tokens)
    }

    @Test fun aStationThatNeverAnswersIsGivenUp() = test(lost = 200) {
        station.answer = { emptyList() }
        start()
        until("given up") { heard.size == 1 }
        assertEquals(listOf(MobileTalkReply.Error("unreachable")), heard)
    }

    @Test fun whetherTheStationHasIt() {
        for ((body, expected) in listOf("""{"api":"atem-remote","talk":true}""" to true, """{"api":"atem-remote","talk":false}""" to false,
            """{"api":"atem-remote"}""" to false, """{"api":"atem-remote","talk":1}""" to false, """{"api":"other","talk":true}""" to false))
            assertEquals(body, expected, MobileTalkSocket.offered(JSONObject(body)))
    }

    /** As on the main thread, where a launch runs right away. */
    @Test fun anEndRightAwayIsHeard() = runBlocking {
        val now = CoroutineScope(coroutineContext + kotlinx.coroutines.Dispatchers.Unconfined)
        val socket = MobileTalkSocket(now) { throw MobileLoginFailure("sign_in_required") }
        socket.heard = { heard += it }
        socket.start("", "", "", "en", emptyList())
        assertEquals(listOf(MobileTalkReply.Error("sign_in_required")), heard)
    }
}

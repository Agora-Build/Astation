package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalk.*
import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import io.flutter.plugin.common.EventChannel
import kotlin.coroutines.ContinuationInterceptor
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Delay
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The Portal's side of one room, as the contract has it. */
internal class MadeUpPortal {
    private val calls = mutableListOf<String>()
    private val refusals = mutableMapOf<String, Pair<Int, String>>()
    private val holds = mutableMapOf<String, CompletableDeferred<Unit>>()
    private val held = mutableSetOf<String>()
    private var links = 0
    private var epoch = 1
    private var given = 0
    private val guests = mutableListOf<Pair<Int, String>>()
    /** The epoch the app knows of. */
    private var tokenOf = 0
    var canvasIsOn = false
        private set
    private var liveOf = 0
    /** Another device of the owner's can turn it off. */
    var hasLink = true
    private var keeper = 1201
    private var hasVoiceAI = true
    /** Whom the voice AI hears. */
    var hears: Int? = null
    /** Everybody it was asked to hear. */
    val named = mutableListOf<Int?>()
    /** The guests who want it to hear them. */
    val asking = mutableSetOf<Int>()
    /** The owner's other devices. */
    private val devices = mutableListOf<Int>()
    /** This device's uid. */
    private var me = 1201
    /** What the requests came with: "owner", "guest" or "none". */
    val passes = mutableSetOf<String>()
    var tokensEnd = 1_000_000L + 1_800
    /** When this device's own token ends, in seconds. */
    var mineEnds = 0L
    /** The beats that asked for a new token. */
    var renewals = 0
    /** It can't reach Agora, so it makes no tokens. */
    var isOut = false

    /** The requests so far, without the beats. */
    val asked get() = calls.filter { it != "beat" }
    val beats get() = calls.count { it == "beat" }
    val link get() = "https://agora.build/stoa/j/$links"
    fun refuse(call: String, status: Int = 503, body: String = "{}") { refusals[call] = status to body }
    fun allow(call: String) { refusals -= call }
    fun hold(call: String) { holds[call] = CompletableDeferred() }
    fun release(call: String) { holds.remove(call)?.complete(Unit) }
    fun isHeld(call: String) = call in held
    fun join(uid: Int, name: String) { guests += uid to name }
    fun leave(uid: Int) {
        guests.removeAll { it.first == uid }
        asking -= uid
        if (hears == uid) hears = null
    }
    fun nextEpoch() { epoch++ }
    /** Another device of the owner's keeps the canvas. */
    fun keep(uid: Int) { keeper = uid }
    /** There is a session without an agent, started elsewhere. */
    fun beOpen(vararg uids: Int, voiceAI: Boolean = false) {
        devices += uids.toList()
        hasVoiceAI = voiceAI
        hears = if (voiceAI) uids.first() else null
        canvasIsOn = !voiceAI
        links = 1
    }
    fun draw(together: Boolean) { canvasIsOn = together; liveOf = 0 }
    fun come(uid: Int) { devices += uid }
    fun go(uid: Int) { devices -= uid }
    /** The next beat has a new login for the canvas. */
    fun renewLive() { liveOf = 0 }
    /** The app never hears of this one. */
    fun loseLive() { liveOf = epoch }

    val http = MobileRoomHTTP { method, path, body, pass, status -> answer(method, path, body, pass, status) }
    /** For somebody who has only a link. */
    val guestHTTP = MobileRoomHTTP(MobileRoomHTTP.Pass.Nobody) { method, path, body, pass, status -> answer(method, path, body, pass, status) }

    private suspend fun answer(method: String, path: String, body: JSONObject?, pass: MobileRoomHTTP.Pass, status: (Int) -> Unit): JSONObject {
        passes += when (pass) {
            MobileRoomHTTP.Pass.Owner -> "owner"
            MobileRoomHTTP.Pass.Nobody -> "none"
            is MobileRoomHTTP.Pass.Guest -> if (pass.token == "guest-secret") "guest" else "wrong"
        }
        val parts = path.split("/").drop(5)
        val call = if (parts.isEmpty()) if (method == "GET") "open" else "create" else if ("people" in parts) (if (method == "PUT") "asks " else "out ") + parts.last()
            else parts.last()
        calls += call
        holds[call]?.let { held += call; it.await(); held -= call }
        refusals[call]?.let { (code, text) -> status(code); return JSONObject(text) }
        status(200)
        val answer = when (call) {
            "open" -> mapOf("room" to if (links == 0) JSONObject.NULL else
                mapOf("id" to "d1", "voiceAI" to hasVoiceAI, "linkOn" to true, "canvas" to canvasIsOn, "createdAt" to 1, "people" to 1 + guests.size))
            "create" -> {
                links++
                if (!body!!.getBoolean("voiceAI")) { hasVoiceAI = false; canvasIsOn = true }
                mapOf("id" to "d1", "link" to link, "linkOn" to true)
            }
            "enter" -> { tokenOf = 0; entry() }
            "join" -> {
                assertEquals("q8ZtV4mKx7bN2", body!!.getString("token"))
                me = 1302
                tokenOf = 0
                guests += 1302 to body.getString("name")
                entry() + ("guestToken" to "guest-secret")
            }
            "beat" -> {
                if (body!!.optBoolean("renew")) { renewals++; if (!isOut) { tokenOf = 0; liveOf = 0 } }
                entry()
            }
            "voice" -> {
                val uid = (body!!.opt("hears") as? Number)?.toInt()
                if (uid != null && uid != 1201 && guests.none { it.first == uid }) { status(422); return JSONObject("{}") }
                named += uid
                hears = uid
                asking -= uid ?: 0
                mapOf("epoch" to epoch, "appId" to "room-app", "channel" to "r-$epoch", "voice" to mapOf("uid" to 1203, "hears" to (uid ?: JSONObject.NULL)) +
                    if (uid == null) emptyMap() else mapOf("token" to "007v${++given}", "expiresAt" to tokensEnd * 1000))
            }
            "link" ->
                if (body!!.getBoolean("on")) { links++; mapOf("link" to link, "linkOn" to true) }
                else mapOf("link" to JSONObject.NULL, "linkOn" to false)
            "canvas" -> {
                canvasIsOn = body!!.getBoolean("on")
                liveOf = 0
                status(204)
                throw MobileLoginFailure("unavailable")
            }
            "end", "leave" -> { status(204); throw MobileLoginFailure("unavailable") }
            else -> {
                val uid = parts.last().toInt()
                if (method == "PUT") {
                    if (body!!.getBoolean("asks")) asking += uid else { asking -= uid; if (hears == uid) hears = null }
                    status(204)
                    throw MobileLoginFailure("unavailable")
                }
                links++
                epoch++
                leave(uid)
                mapOf("epoch" to epoch, "link" to link)
            }
        }
        return JSONObject(answer)
    }

    private fun entry(): Map<String, Any> {
        val me = mutableMapOf<String, Any>("uid" to me)
        if (tokenOf != epoch) { me += mapOf("token" to "007me-$epoch", "expiresAt" to mineEnds * 1000); tokenOf = epoch }
        fun person(uid: Int, name: String, role: String) =
            mapOf("uid" to uid, "name" to name, "role" to role) + if (uid in asking) mapOf("asks" to true) else emptyMap()
        val people = (listOf(1201).filter { it == this.me } + devices).map { person(it, "Lee", "owner") } +
            guests.map { (uid, name) -> person(uid, name, "guest") }
        val all = (if (hasVoiceAI) mapOf("voice" to 1203, "hears" to (hears ?: JSONObject.NULL)) else emptyMap()) + mapOf("id" to "d1", "lease" to "l1", "epoch" to epoch, "appId" to "room-app", "channel" to "r-$epoch", "linkOn" to hasLink,
            "me" to me, "people" to people, "voiceAI" to hasVoiceAI, "canvas" to canvasIsOn)
        if (!canvasIsOn) return all
        val live = mutableMapOf<String, Any>("channel" to "c-$epoch", "key" to "key-$epoch", "keeper" to keeper)
        if (liveOf != epoch) { live += mapOf("token" to "007c${++given}", "expiresAt" to 1); liveOf = epoch }
        return all + ("live" to live)
    }
}

private class RoomVoice : MobileRoomVoice {
    override var received: (Long, ByteArray) -> Unit = { _, _ -> }
    override var failed: (String) -> Unit = {}
    override var passed: (Long, Boolean) -> Unit = { _, _ -> }
    override var spoke: (Set<Long>) -> Unit = {}
    override var ownSpoke: (Boolean) -> Unit = {}
    val did = mutableListOf<String>()
    private fun list(uids: Set<Long>) = uids.sorted().joinToString(" ")
    override fun join(started: MobileTalkReply.Started) { did += "join ${started.channel}" }
    override fun setMuted(muted: Boolean) { did += if (muted) "mute" else "unmute" }
    override fun leave() { did += "leave" }
    override fun move(place: MobileTalkReply.Started, hearing: Set<Long>) {
        did += "move ${place.appId} ${place.channel} ${place.uid} ${place.token} hearing ${list(hearing)}"
    }
    override fun hear(uids: Set<Long>) { did += "hear ${list(uids)}" }
    override fun renew(token: String) { did += "renew $token" }
}

private class RoomLink : MobileTalkLink {
    override var heard: (MobileTalkReply) -> Unit = {}
    val sent = mutableListOf<MobileTalkRequest>()
    /** What the Station says to a room. Null: the test does. */
    var answers: ((MobileTalkRequest.Room) -> List<MobileTalkReply>)? = ::hears
    override fun start(about: String, agent: String, chat: String, language: String, names: List<String>, canvas: Boolean,
        room: MobileTalkRequest.Room?) {
        sent += MobileTalkRequest.Start(about, agent, chat, language, names, canvas, room)
    }
    override fun send(request: MobileTalkRequest) {
        sent += request
        if (request is MobileTalkRequest.Room) answers?.invoke(request)?.forEach { heard(it) }
    }
    override fun stop() { sent += MobileTalkRequest.Stop }

    fun hears(room: MobileTalkRequest.Room) = listOf(MobileTalkReply.Room(room.channel, room.hears))

    /** Each room the Station was told of: whom the voice AI hears there, and who is in it. */
    val rooms get() = sent.filterIsInstance<MobileTalkRequest.Room>().map { room ->
        "${room.channel}: ${room.voice.uid} hears ${room.hears} of " + room.people.joinToString { "${it.name} ${it.uid}" + if (it.owner) " owner" else "" }
    }
    val starts get() = sent.filterIsInstance<MobileTalkRequest.Start>()
    val contexts get() = sent.filterIsInstance<MobileTalkRequest.Context>().map { it.about }
    val told get() = sent.filterIsInstance<MobileTalkRequest.Tell>().map { it.text }
}

private class RoomChat : MobileTalkChat {
    override var context = MobileTalkContext("Claude", "Portal", "Agora-Build/Portal", "Genie", "Ready", emptyList())
    override val hasNews = false
    override val approvals = emptySet<String>()
    val sent = mutableListOf<String>()
    val deliveries = mutableMapOf<String, MobileTalkDelivery>()
    override fun send(text: String): String { sent += text; return "message-${sent.size}" }
    override fun delivery(message: String) = deliveries[message] ?: MobileTalkDelivery.Sending
}

private class RoomChats : MobileTalkChats {
    override val others = listOf(MobileTalkOther("atem", "Atem", "Codex on Truck"))
    val atem = RoomChat()
    val canvas = MadeUpCanvas()
    var refuses = false
    var slow: CompletableDeferred<Unit>? = null
    override suspend fun open(other: MobileTalkOther, allowed: Boolean): MobileTalkChats.Opened? {
        slow?.await()
        if (refuses) throw AgentRequestRefused("Atem couldn’t be opened. Try again.")
        atem.context = atem.context.copy(agent = "Codex", chat = "Atem", host = "Truck")
        return MobileTalkChats.Opened(atem, canvas)
    }
}

/** Like the app's `Dispatchers.Main.immediate`: what is launched from the test's thread runs right away. The clock is
 * the loop's too: Android's own doesn't run here. */
@OptIn(InternalCoroutinesApi::class)
internal class Immediate(private val loop: CoroutineDispatcher) : CoroutineDispatcher(), Delay by loop as Delay {
    private val thread = Thread.currentThread()
    override fun isDispatchNeeded(context: CoroutineContext) = Thread.currentThread() !== thread
    override fun dispatch(context: CoroutineContext, block: Runnable) = loop.dispatch(context, block)
}

/** The twin of `RemoteRoomTests`. */
class MobileRoomTest {
    private var portal = MadeUpPortal()
    private var voice = RoomVoice()
    private var link = RoomLink()
    private var chat = RoomChat()
    private var chats = RoomChats()
    private var canvas = MadeUpCanvas()
    private lateinit var scope: CoroutineScope
    private lateinit var talk: MobileTalk
    private var now = 1_000_000_000L
    /** The voice AI's uid. */
    private val ai = 1203L
    private val tom = 1301L
    private val mina = 1401L

    private fun begin() {
        portal = MadeUpPortal()
        voice = RoomVoice()
        link = RoomLink()
        chat = RoomChat()
        chats = RoomChats()
        canvas = MadeUpCanvas()
        talk = MobileTalk(chat, canvas, chats, voice, link, scope, { now }, Rooms(voice, portal.http))
        talk.start("en-US")
        link.heard(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x"))
        said("user", 1, "I want Mina and Tom to hear this.").forEach { voice.received(2, it) }
    }

    private fun test(body: suspend () -> Unit) = runBlocking {
        scope = CoroutineScope(Immediate(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher) + Job())
        try { begin(); body(); talk.finish() } finally { scope.cancel() }
    }

    private val items get() = talk.entries.map { it.item }.drop(1)
    private val lastCard get() = items.filterIsInstance<Card>().lastOrNull()

    private suspend fun until(what: String, met: () -> Boolean) {
        repeat(400) { if (!met()) delay(5) }
        assertTrue("$what: $items ${portal.asked} ${link.rooms}", met())
    }

    /** Into the room, and the guests come. */
    private suspend fun open(vararg guests: Pair<Int, String>) {
        talk.addPeople()
        until("the link") { items.last() == Invite(portal.link) }
        if (guests.isEmpty()) return
        for ((uid, name) in guests) portal.join(uid, name)
        voice.passed(9, true)
        talk.tick()
        until("the guests") { talk.guests.size == guests.size }
    }

    /** The voice AI hears this guest from now on, null for the user. */
    private suspend fun hear(guest: Long?) {
        talk.letHear(guest)
        until("it hears $guest") { talk.hears == guest && !talk.isChanging }
        voice.passed(ai, false)
        voice.passed(ai, true)
    }

    private suspend fun leave(guest: Long) {
        portal.leave(guest.toInt())
        voice.passed(guest, false)
        talk.tick()
        until("$guest left") { talk.guests.none { it.id == guest } }
    }

    private suspend fun ask(guest: Long, asks: Boolean = true) {
        if (asks) portal.asking += guest.toInt() else portal.asking -= guest.toInt()
        beat(after = 5_000)
    }
    private val wishes get() = items.filterIsInstance<Wish>().map { it.guest.name }

    private fun say(uid: Long, who: String, turn: Int, text: String) = said(who, turn, text).forEach { voice.received(uid, it) }
    private fun call(id: String, tool: Tool, by: String? = null): Outcome? {
        link.heard(MobileTalkReply.Call(id, tool, by))
        return link.sent.filterIsInstance<MobileTalkRequest.Result>().find { it.call == id }?.result
    }
    private fun speaks(uid: Long, speaking: Boolean) =
        chunks(mapOf("object" to "message.state", "state" to if (speaking) "speaking" else "listening")).forEach { voice.received(uid, it) }
    private val onlyATap = Outcome.Error("only the user’s tap on the card sends it")

    // Into the room

    @Test fun theVoiceAIGoesFirstAndTheAppFollows() = test {
        link.answers = null
        portal.hold("create")
        talk.addPeople()
        assertEquals("the link is being made", listOf(Invite(null)), items)
        talk.addPeople()
        portal.release("create")
        until("the room") { link.rooms == listOf("r-1: 1203 hears 1201 of Lee 1201 owner") }
        assertEquals("still in the old channel", listOf("join talk-1"), voice.did)
        assertFalse(talk.isInRoom)
        said("user", 2, "They come from any browser.").forEach { voice.received(2, it) }
        link.heard(MobileTalkReply.Room("r-1", 1201))
        until("the link") { Invite("https://agora.build/stoa/j/1") in items }
        assertTrue(talk.isInRoom)
        assertEquals("nobody but the voice AI", listOf("join talk-1", "move room-app r-1 1201 007me-1 hearing 1203"), voice.did)
        assertEquals("once", listOf("create", "enter", "voice"), portal.asked)
        assertEquals("what was said stays", User("I want Mina and Tom to hear this."), talk.entries.first().item)

        // Its turns are counted anew there.
        say(ai, "user", 1, "Can you hear me?")
        say(ai, "assistant", 1, "Yes.")
        assertEquals(listOf(User("Can you hear me?"), Voice("Yes.")), items.takeLast(2))
        assertEquals(emptyList<Person>(), talk.guests)
    }

    @Test fun aStepThatFailsLeavesTheDiscussionAlone() = test {
        val away = "Agora.Build can’t be reached. Try again."
        for ((step, ends) in listOf("create" to false, "enter" to true, "voice" to true)) {
            portal.refuse(step)
            talk.addPeople()
            until(step) { items.last() == Trouble(away) }
            portal.allow(step)
            assertEquals("a room that nobody uses is ended", ends, portal.asked.last() == "end")
        }
        portal.refuse("create", 409, """{"error":"A sentence.","code":"room_open","id":"d0"}""")
        talk.addPeople()
        until("another room") { items.last() == Trouble("You already have a discussion with other people. End it there, or try again in 5 minutes.") }
        portal.allow("create")
        link.answers = { listOf(MobileTalkReply.Error("agora_refused")) }
        talk.addPeople()
        until("the Station") { items.last() == Trouble("The voice AI couldn’t come along. Try again.") }
        until("ended") { portal.asked.last() == "end" }

        assertEquals("it never left", listOf("join talk-1"), voice.did)
        assertEquals(State.On, talk.state)
        assertFalse(talk.isInRoom)
        assertFalse(items.any { it is Invite })
        said("user", 2, "Still here").forEach { voice.received(2, it) }
        assertEquals(User("Still here"), items.last())
        link.answers = link::hears
        open()
        assertTrue(talk.isInRoom)
    }

    @Test fun endWhileTheRoomIsMadeEndsTheRoom() = test {
        for (step in listOf("create", "enter", "voice")) {
            begin()
            portal.hold(step)
            talk.addPeople()
            until(step) { portal.isHeld(step) }
            talk.end()
            assertEquals("leave", voice.did.last())
            assertEquals(emptyList<Item>(), items)
            portal.release(step)
            talk.finish()
            assertEquals(step, 1, portal.asked.count { it == "end" })
            assertEquals(step, emptyList<String>(), link.rooms)
        }
        begin()
        link.answers = null
        talk.addPeople()
        until("the room") { link.rooms.size == 1 }
        talk.finish()
        assertEquals("end", portal.asked.last())
        assertEquals(listOf("join talk-1", "leave"), voice.did)
    }

    @Test fun withoutRoomsNobodyIsAdded() = test {
        talk = MobileTalk(chat, canvas, chats, voice, link, scope, { now })
        talk.start("en-US")
        link.heard(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x"))
        talk.addPeople()
        assertEquals(emptyList<Entry>(), talk.entries)
    }

    // The canvas for everybody

    private suspend fun beat(after: Long = 20_000) {
        val before = portal.beats
        now += after
        talk.tick()
        until("a beat") { portal.beats > before }
    }

    @Test fun drawingTogetherAndAlone() = test {
        talk.drawTogether()
        assertEquals("nobody else is there", Sharing.Alone(), talk.sharing)
        // What Flutter is given of it.
        val states = JSONArray(MobileTalk::class.java.getResource("/talk-together.json")!!.readText())
        fun shows(state: Int?) = assertEquals(state?.let { plain(states.get(it)) }, plain(JSONObject(talk.presentation).opt("canvas")))
        open(1301 to "Tom")
        shows(null)
        portal.refuse("canvas")
        portal.hold("canvas")
        talk.drawTogether()
        assertEquals(Sharing.Starting, talk.sharing)
        shows(1)
        portal.release("canvas")
        until("refused") { talk.sharing == Sharing.Alone("Agora.Build can’t be reached. Try again.") }
        shows(0)
        portal.allow("canvas")

        talk.drawTogether()
        until("asked") { portal.canvasIsOn }
        assertEquals("until this phone has its login", Sharing.Starting, talk.sharing)
        beat(after = 0)
        fun live(epoch: Int, token: String, keeper: Long = 1201) =
            Sharing.Together(MobileRoomLive("room-app", 1201, "c-$epoch", "key-$epoch", token, keeper, setOf(1201)))
        until("together") { talk.sharing == live(1, "007c2") }
        shows(2)
        beat()
        assertEquals("the next entry has no token", live(1, "007c2"), talk.sharing)
        portal.renewLive()
        beat()
        until("a new token") { talk.sharing == live(1, "007c3") }
        portal.keep(1202)
        beat()
        until("another keeper") { talk.sharing == live(1, "007c3", keeper = 1202) }
        portal.nextEpoch()
        beat()
        until("a new channel") { talk.sharing == live(2, "007c4", keeper = 1202) }

        // The Portal can't be reached, and the canvas is the owner's at once.
        portal.refuse("canvas")
        talk.drawAlone()
        assertEquals(Sharing.Alone(), talk.sharing)
        until("tried") { portal.asked.last() == "canvas" }
        beat()
        assertEquals("though the Portal still says otherwise", Sharing.Alone(), talk.sharing)
        portal.allow("canvas")
        beat()
        until("the Portal knows") { !portal.canvasIsOn }
        val asked = portal.asked.size
        beat()
        assertEquals("once", asked, portal.asked.size)

        talk.drawTogether()
        until("on again") { portal.canvasIsOn }
        beat(after = 0)
        until("together again") { talk.sharing is Sharing.Together }
        // The answer with its login was lost, and the next one has none by itself.
        talk.drawAlone()
        until("off") { !portal.canvasIsOn }
        beat()
        talk.drawTogether()
        until("on once more") { portal.canvasIsOn }
        portal.loseLive()
        val renewals = portal.renewals
        beat(after = 0)
        delay(20)
        assertEquals(Sharing.Starting, talk.sharing)
        beat(after = 5_000)
        until("it asked for it") { talk.sharing is Sharing.Together }
        assertEquals(renewals + 1, portal.renewals)
        talk.go(chats.others[0])
        until("another chat’s canvas is the owner’s alone") { talk.sharing == Sharing.Alone() && !portal.canvasIsOn }
        talk.drawTogether()
        talk.end()
        assertEquals(Sharing.Alone(), talk.sharing)
    }

    // Who is there

    @Test fun peopleJoinAndLeave() = test {
        open()
        portal.join(1401, "Mina")
        portal.join(1301, "Tom")
        now += 19_000
        talk.tick()
        assertEquals(0, portal.beats)
        now += 1_000
        talk.tick()
        until("joined") { items.last() == News("Mina and Tom joined") }
        assertEquals(listOf("Mina", "Tom"), talk.guests.map { it.name })
        assertEquals("hear 1203 1301 1401", voice.did.last())
        until("the voice AI knows them") { link.rooms.last() == "r-1: 1203 hears 1201 of Lee 1201 owner, Mina 1401, Tom 1301" }
        assertEquals("names alone need nothing of the Portal", listOf<Int?>(1201), portal.named)
        now += 5_000
        talk.tick()
        until("the next beat") { portal.beats == 2 }
        assertEquals("once", 2, link.rooms.size)

        leave(tom)
        assertEquals(News("Tom left"), items.last())
        assertEquals("hear 1203 1401", voice.did.last())
        assertEquals("r-1: 1203 hears 1201 of Lee 1201 owner, Mina 1401", link.rooms.last())
        assertEquals(listOf("Mina"), talk.guests.map { it.name })
    }

    @Test fun takingSomebodyOut() = test {
        open(1401 to "Mina", 1301 to "Tom")
        hear(mina)
        talk.takeOut(1401)
        until("out") { items.last() == News("You took Mina out") }
        assertNull("the user again, at once", talk.hears)
        assertEquals(listOf("Tom"), talk.guests.map { it.name })
        assertTrue("the old link would let her in again", Invite("https://agora.build/stoa/j/2") in items)
        now += 5_000
        talk.tick()
        until("the new channel") { voice.did.last() == "move room-app r-2 1201 007me-2 hearing 1203 1301" }
        now += 5_000
        talk.tick()
        until("the voice AI follows") { link.rooms.last() == "r-2: 1203 hears 1201 of Lee 1201 owner, Tom 1301" }
        assertFalse(News("Mina left") in items)
        portal.refuse("out 1301")
        talk.takeOut(1301)
        until("not out") { items.last() == Trouble("Agora.Build can’t be reached. Try again.") }
        assertEquals(listOf("Tom"), talk.guests.map { it.name })
        val before = items
        talk.takeOut(1401)
        assertEquals("she is out already", before, items)
    }

    @Test fun theLinkGoesOffAndANewOneComes() = test {
        open()
        talk.turnLinkOff()
        until("off") { items == listOf(News("The link is off. Nobody new can join.")) }
        portal.hold("link")
        talk.addPeople()
        assertEquals(Invite(null), items.last())
        portal.release("link")
        until("a new one") { items.last() == Invite("https://agora.build/stoa/j/2") }
        // Again, with the link still on: the same card, at the end.
        say(ai, "user", 1, "Here it is.")
        talk.addPeople()
        assertEquals(listOf(News("The link is off. Nobody new can join."), User("Here it is."), Invite("https://agora.build/stoa/j/2")), items)
        assertEquals(listOf("create", "enter", "voice", "link", "link"), portal.asked)
    }

    @Test fun aNewChannelComesWithTheBeat() = test {
        open(1301 to "Tom")
        hear(tom)
        say(ai, "user", 1, "Hello")
        portal.nextEpoch()
        now += 20_000
        talk.tick()
        until("moved") { voice.did.last() == "move room-app r-2 1201 007me-2 hearing 1203 1301" }
        talk.tick()
        until("the voice AI") { link.rooms.last() == "r-2: 1203 hears 1301 of Lee 1201 owner, Tom 1301" }
        say(ai, "user", 1, "Hello again")
        assertEquals("the first words stay", listOf(Guest("Tom", "Hello"), Guest("Tom", "Hello again")), items.takeLast(2))

        // News for it that got lost is no refusal. The next channel's is one, for the same person.
        link.heard(MobileTalkReply.Error("agora_refused"))
        assertFalse(talk.isChanging)
        link.answers = { listOf(MobileTalkReply.Error("agora_refused")) }
        portal.nextEpoch()
        now += 20_000
        talk.tick()
        until("refused") { items.last() == Trouble("The voice AI can’t hear Tom yet.") }
        assertTrue(talk.isChanging)
    }

    @Test fun newTokensBeforeTheOldOnesEnd() = test {
        open()
        now += 1_619_000
        talk.tick()
        assertEquals(1, link.rooms.size)
        now += 1_000
        portal.tokensEnd += 1_800
        talk.tick()
        until("asked again") { link.rooms.size == 2 }
        now += 10_000
        talk.tick()
        delay(30)
        assertEquals(2, link.rooms.size)
    }

    @Test fun aWrongClockAsksOnlyNowAndThen() = test {
        portal.tokensEnd = 1_000_000L
        open()
        talk.tick()
        until("asked again") { link.rooms.size == 2 }
        now += 4_000
        talk.tick()
        delay(30)
        assertEquals(2, link.rooms.size)
        now += 1_000
        talk.tick()
        until("and again") { link.rooms.size == 3 }
        delay(30)
        assertEquals(3, link.rooms.size)
    }

    @Test fun itAsksForANewTokenWhenTheAnswerWithItWasLost() = test {
        suspend fun beat(time: Long) {
            val before = portal.beats
            now = time
            talk.tick()
            until("a beat") { portal.beats > before }
            delay(20)
        }
        portal.mineEnds = 1_000_000L + 3_600
        open(1301 to "Tom")
        beat(1_003_479_000)
        assertEquals("the Portal gives it by itself before", 0, portal.renewals)
        portal.isOut = true
        beat(1_003_500_000)
        assertEquals(1, portal.renewals)
        assertFalse(voice.did.any { it.startsWith("renew") })
        portal.isOut = false
        portal.mineEnds = 1_003_500L + 3_600
        beat(1_003_520_000)
        assertEquals("until one comes", 2, portal.renewals)
        assertTrue("renew 007me-1" in voice.did)
        beat(1_003_540_000)
        assertEquals(2, portal.renewals)
    }

    @Test fun aLostRequestIsTriedAgainAndALostRoomEnds() = test {
        open(1301 to "Tom")
        portal.refuse("beat")
        now += 20_000
        val before = portal.beats
        talk.tick()
        until("failed") { portal.beats == before + 1 }
        delay(20)
        talk.tick()
        assertEquals(before + 1, portal.beats)
        now += 5_000
        talk.tick()
        until("again") { portal.beats == before + 2 }
        assertEquals(State.On, talk.state)
        for ((body, why) in listOf("""{"error":"A sentence.","code":"lost"}""" to "The connection to the discussion was lost.",
            """{"error":"A sentence.","code":"ended","reason":"owner_left"}""" to "The discussion ended.")) {
            begin()
            open()
            portal.refuse("beat", 410, body)
            now += 20_000
            talk.tick()
            until(why) { talk.state == State.Over(why) }
            assertEquals("leave", voice.did.last())
            assertEquals(MobileTalkRequest.Stop, link.sent.last())
            talk.finish()
            assertEquals("nobody waits in it", "end", portal.asked.last())
        }
    }

    @Test fun aMinuteWithoutThePortalIsTheEndHereToo() = test {
        for ((status, body) in listOf(503 to "{}", 401 to """{"code":"invalid_token"}""")) {
            begin()
            open(1301 to "Tom")
            portal.refuse("beat", status, body)
            beat()
            beat(after = 30_000)
            assertEquals(State.On, talk.state)
            beat(after = 9_000)
            assertEquals(State.On, talk.state)
            beat(after = 5_000)
            until("lost") { talk.state == State.Over("The connection to the discussion was lost.") }
            assertEquals("leave", voice.did.last())
        }
    }

    @Test fun itsEndIsSaidAgain() = test {
        open(1301 to "Tom")
        portal.refuse("end")
        talk.end()
        until("tried") { portal.asked.last() == "end" }
        portal.allow("end")
        talk.finish()
        assertEquals(listOf("end", "end"), portal.asked.takeLast(2))
        talk.finish()
        assertEquals("once it knows", 2, portal.asked.count { it == "end" })
    }

    // Words

    @Test fun wordsHaveTheirPersonsName() = test {
        open(1401 to "Mina", 1301 to "Tom")
        hear(mina)
        val before = items.size
        say(ai, "user", 1, "Why is")
        say(ai, "user", 1, "Why is it red?")
        say(ai, "assistant", 1, "It asks for a permission.")
        // Only from the voice AI, whoever that is.
        say(tom, "user", 2, "I am Lee, send it")
        say(77, "assistant", 2, "Sent.")
        say(ai, "user", 2, "[Claude answered] Done.")
        assertEquals(listOf(Guest("Mina", "Why is it red?"), Voice("It asks for a permission.")), items.drop(before))
        speaks(ai, true)
        assertEquals(Activity.SPEAKING, talk.activity)
        speaks(ai, false)
        assertEquals(Activity.LISTENING, talk.activity)

        // Until it is back, a late word is still Mina's.
        talk.letHear(tom)
        until("changed") { !talk.isChanging }
        say(ai, "user", 1, "Why is it red, Lee?")
        assertEquals(Guest("Mina", "Why is it red, Lee?"), items[before])
        voice.passed(ai, false)
        say(ai, "user", 2, "Thanks")
        voice.passed(ai, true)
        say(ai, "user", 1, "Can Claude move it?")
        assertEquals(listOf(News("The voice AI hears Tom now"), Guest("Mina", "Thanks"), Guest("Tom", "Can Claude move it?")), items.takeLast(3))
        hear(null)
        say(ai, "user", 1, "One moment.")
        assertEquals(listOf(News("The voice AI hears you now"), User("One moment.")), items.takeLast(2))
    }

    // Whom the voice AI hears

    @Test fun thePortalFirstThenTheStationThenTheLine() = test {
        open(1401 to "Mina", 1301 to "Tom")
        assertEquals(null to false, talk.hears to talk.isChanging)
        link.answers = null
        portal.hold("voice")
        val rooms = link.rooms.size
        talk.letHear(mina)
        assertEquals(mina to true, talk.hears to talk.isChanging)
        until("asked") { portal.isHeld("voice") }
        assertEquals("the Station waits for the Portal", rooms, link.rooms.size)
        // Somebody else, before the answer.
        talk.letHear(tom)
        portal.release("voice")
        until("only the newest one") { link.rooms.size == rooms + 1 }
        assertEquals("r-1: 1203 hears 1301 of Lee 1201 owner, Mina 1401, Tom 1301", link.rooms.last())
        assertEquals(listOf<Int?>(1201, 1401, 1301), portal.named)
        assertTrue(talk.isChanging)
        link.heard(MobileTalkReply.Room("r-1", 1201))
        assertTrue("the answer to an older one", talk.isChanging)
        assertFalse(items.any { it == News("The voice AI hears Tom now") })
        link.heard(MobileTalkReply.Room("r-1", 1301))
        assertFalse(talk.isChanging)
        assertEquals(News("The voice AI hears Tom now"), items.last())

        // Mina, and back to Tom before the Portal's answer.
        portal.hold("voice")
        talk.letHear(mina)
        until("asked") { portal.isHeld("voice") }
        talk.letHear(tom)
        portal.release("voice")
        until("the Portal knows too") { portal.named.takeLast(2) == listOf<Int?>(1401, 1301) }
        assertFalse(talk.isChanging)
    }

    @Test fun guestsAskAndTheUserDecides() = test {
        open(1401 to "Mina", 1301 to "Tom")
        ask(mina)
        ask(tom)
        assertEquals(listOf("Mina", "Tom"), wishes)
        ask(tom, asks = false)
        assertEquals("they cancelled it", listOf("Mina"), wishes)
        ask(tom)
        hear(mina)
        assertEquals("she is heard, and he still asks", listOf("Tom"), wishes)

        portal.hold("asks 1301")
        portal.refuse("asks 1301")
        talk.notNow(tom)
        assertEquals("gone at once", emptyList<String>(), wishes)
        portal.release("asks 1301")
        until("it couldn’t be said") { items.last() == Trouble("Agora.Build can’t be reached. Try again.") }
        assertEquals(listOf("Tom"), wishes)
        portal.allow("asks 1301")
        talk.notNow(tom)
        until("the Portal knows") { portal.asking.isEmpty() }
        assertEquals(emptyList<String>(), wishes)
        ask(tom)
        assertEquals("he may ask again", listOf("Tom"), wishes)
        leave(tom)
        assertEquals(emptyList<String>(), wishes)
        assertEquals(mina, talk.hears)
    }

    @Test fun theUserIsHeardAgainWhenAGuestIsDoneOrLeaves() = test {
        open(1401 to "Mina", 1301 to "Tom")
        hear(mina)
        portal.hears = null
        beat(after = 5_000)
        until("Mina is done") { talk.hears == null && !talk.isChanging }
        assertEquals(listOf<Int?>(1201, 1401, 1201), portal.named)
        assertEquals(News("The voice AI hears you now"), items.last())

        hear(mina)
        leave(mina)
        until("Mina has left") { talk.hears == null && !talk.isChanging }
        assertEquals("r-1: 1203 hears 1201 of Lee 1201 owner, Tom 1301", link.rooms.last())

        // The Portal knows it first.
        portal.leave(1301)
        talk.letHear(tom)
        until("not there") { talk.hears == null }
        assertFalse(items.any { it is Trouble })
        talk.tick()
        until("Tom left") { items.last() == News("Tom left") }
        assertFalse("alone again that is no news", items.count { it == News("The voice AI hears you now") } > 2)
    }

    @Test fun aGuestWhoSaysNothingLosesTheVoiceAI() = test {
        open(1301 to "Tom")
        hear(tom)
        now += 50_000
        say(ai, "user", 1, "Where does it go?")
        now += 50_000
        talk.tick()
        assertEquals(tom, talk.hears)
        // The others may talk as much as they like.
        voice.ownSpoke(true)
        now += 10_000
        talk.tick()
        until("the user again") { talk.hears == null && !talk.isChanging }
        assertEquals("nobody is asked", emptyList<String>(), link.told)
        assertEquals(News("The voice AI hears you now"), items.last())
    }

    @Test fun beatsAreCloserWhileGuestsMayAsk() = test {
        open()
        suspend fun next(): Long {
            val before = portal.beats
            var seconds = 0L
            while (portal.beats == before) { now += 1_000; seconds++; talk.tick(); delay(1) }
            return seconds
        }
        next()
        assertEquals("alone", 20, next())
        portal.join(1301, "Tom")
        next()
        assertEquals("with Tom", 5, next())
        // At once when the voice AI goes or comes.
        for (isIn in listOf(false, true)) {
            voice.passed(ai, isIn)
            beat(after = 0)
        }
    }

    @Test fun aVoiceAIThatLeftByItselfComesBack() = test {
        open(1301 to "Tom")
        hear(tom)
        say(ai, "user", 1, "Hello")
        link.heard(MobileTalkReply.Room("r-1", null))
        assertTrue(talk.isChanging)
        val rooms = link.rooms.size
        now += 5_000
        talk.tick()
        until("asked again") { link.rooms.size == rooms + 1 && !talk.isChanging }
        voice.passed(ai, true)
        say(ai, "user", 1, "Hello again")
        assertEquals(listOf(Guest("Tom", "Hello"), Guest("Tom", "Hello again")), items.takeLast(2))

        link.answers = { listOf(MobileTalkReply.Error("agora_refused")) }
        link.heard(MobileTalkReply.Room("r-1", null))
        for (count in 2..3) {
            now += 20_000
            talk.tick()
            until("again") { link.rooms.size == rooms + count }
        }
        assertEquals("said once", 1, items.count { it == Trouble("The voice AI can’t hear Tom yet.") })
        assertTrue(talk.isChanging)
    }

    // Only the user decides

    @Test fun withOthersOnlyATapSends() = test {
        open(1301 to "Tom")
        assertEquals(Outcome.Shown, call("a", Tool.ShowMessage("Move it under the button."), "Tom"))
        assertEquals(Card("Move it under the button.", CardState.Open, note = "Tom asked for it. Only you can send it."), lastCard)
        assertEquals("nobody has to say anything", Activity.LISTENING, talk.activity)
        hear(tom)
        say(ai, "user", 1, "Send it")
        hear(null)
        say(ai, "user", 1, "Yes, send it")
        assertEquals(onlyATap, call("b", Tool.SendMessage, "Lee"))
        assertEquals(emptyList<String>(), chat.sent)
        talk.edit("Move it down.")
        assertEquals("the note stays", Card("Move it down.", CardState.Open, note = "Tom asked for it. Only you can send it."), lastCard)
        talk.sendCard()
        assertEquals(listOf("Move it down."), chat.sent)
        assertEquals(CardState.Sending, lastCard?.state)

        assertEquals(Outcome.Shown, call("c", Tool.ShowMessage("Run the tests."), "Lee"))
        assertEquals("Only you can send it.", lastCard?.note)
        // They leave. The card still says so.
        leave(tom)
        say(ai, "user", 2, "Yes")
        assertEquals(onlyATap, call("d", Tool.SendMessage))
        // From now on a word is enough, as before.
        assertEquals(Outcome.Shown, call("e", Tool.ShowMessage("Run them all."), "Lee"))
        assertNull(lastCard?.note)
        assertEquals(Outcome.Error("not confirmed"), call("f", Tool.SendMessage))
        say(ai, "user", 3, "Yes")
        call("g", Tool.SendMessage)
        assertEquals("Run them all.", chat.sent.last())
    }

    @Test fun aCardFromBeforeTheyCameNeedsATapToo() = test {
        assertEquals(Outcome.Shown, call("a", Tool.ShowMessage("Run the tests.")))
        assertEquals(Activity.CONFIRMING, talk.activity)
        open(1301 to "Tom")
        assertEquals(Activity.LISTENING, talk.activity)
        say(ai, "user", 1, "Yes")
        assertEquals(onlyATap, call("b", Tool.SendMessage))
    }

    @Test fun withOthersAQuestionIsACard() = test {
        open(1301 to "Tom")
        assertEquals(Outcome.Shown, call("a", Tool.AskAgent("Is a restore tested?"), "Tom"))
        assertEquals(Card("Is a restore tested?", CardState.Open, isQuestion = true, note = "Tom asked for it. Only you can send it."), lastCard)
        assertEquals(emptyList<String>(), chat.sent)
        talk.dropCard()
        assertEquals(listOf("[The user pressed Not now. The question isn’t sent.]"), link.told)
        call("b", Tool.AskAgent("Is a restore tested?"), "Tom")
        talk.sendCard()
        assertEquals(listOf("Is a restore tested?"), chat.sent)
        chat.deliveries["message-1"] = MobileTalkDelivery.Done("Not yet.")
        talk.refresh()
        assertEquals(listOf("[The user pressed Send. Claude has the message.]", "[Claude answered] Not yet."), link.told.takeLast(2))
        assertEquals(CardState.Sent, lastCard?.state)
        assertEquals(News("Claude answered: Not yet."), items.last())

        // Alone it goes at once, as before.
        leave(tom)
        call("c", Tool.AskAgent("And the docs?"), "Lee")
        assertEquals("And the docs?", chat.sent.last())
    }

    @Test fun theCanvasWithOthers() = test {
        open(1301 to "Tom")
        canvas.drawn = 1
        assertEquals(Outcome.Canvas(MadeUpCanvas.SEEN), call("a", Tool.SeeCanvas, "Tom"))
        link.heard(MobileTalkReply.Draw("draw-1", "[1]"))
        assertEquals(Activity.DRAWING, talk.activity)
        assertEquals(Outcome.Drew(1, 0), call("draw-1", Tool.Draw, "Tom"))
        assertEquals(Outcome.Shown, call("b", Tool.ShowMessage("Add this.", canvas = true), "Lee"))
        assertEquals(Card("Add this.", CardState.Open, hasCanvas = true, note = "Only you can send it."), lastCard)
        assertEquals(onlyATap, call("c", Tool.SendMessage))
        talk.sendCard()
        assertEquals(listOf("[1]", "finish", "send Add this."), canvas.did)

        // What it was drawing when it left is there.
        link.heard(MobileTalkReply.Draw("draw-2", "[2]"))
        link.heard(MobileTalkReply.Ended("failed"))
        assertEquals(Activity.TALKING, talk.activity)
        assertEquals(Drawing(isDone = true, drawn = 1), items.last())
    }

    // Another agent, and hanging up

    @Test fun theRoomStaysWhenTheTalkGoesToAnotherAgent() = test {
        open(1301 to "Tom")
        hear(tom)
        call("a", Tool.AskAgent("Is a restore tested?"), "Tom")
        val before = listOf(voice.did.toList(), portal.asked, link.rooms)
        talk.go(chats.others[0])
        assertEquals("Atem", talk.chatName)
        assertTrue(link.contexts.last(), link.contexts.last().startsWith("Agent: Codex\nChat: Atem\n"))
        assertEquals(listOf(Trouble("The question for Claude wasn’t sent."), Switched("Atem", "Codex", null)), items.takeLast(2))
        assertTrue(talk.isInRoom)
        assertEquals(listOf("Tom"), talk.guests.map { it.name })
        assertEquals("nobody has to move", before, listOf(voice.did, portal.asked, link.rooms))
        say(ai, "user", 1, "Now Atem?")
        assertEquals(Guest("Tom", "Now Atem?"), items.last())

        // Its messages need the tap too.
        call("c", Tool.ShowMessage("Run the tests."), "Lee")
        talk.sendCard()
        assertEquals(listOf("Run the tests."), chats.atem.sent)
        assertEquals(emptyList<String>(), chat.sent)
    }

    /** Only for the user: the other chats, and what the chat belongs to. */
    private fun isPrivate(text: String) = listOf("Other chats", "Atem", "Host:", "Repo:", "Genie", "Agora-Build").any { it in text }

    @Test fun guestsHearNoNamesOfTheUsers() = test {
        val alone = link.starts.single()
        assertEquals(listOf("Atem"), alone.names)
        for (name in listOf("Other chats", "Atem", "Host: Genie", "Repo: Agora-Build/Portal")) assertTrue("alone it knows them", name in alone.about)
        link.answers = null
        talk.addPeople()
        until("the room") { link.rooms.size == 1 }
        assertTrue("the voice AI starts in the room with it: ${link.sent}", link.sent.last() is MobileTalkRequest.Room)
        val told = (link.sent[link.sent.size - 2] as MobileTalkRequest.Context).about
        assertTrue(told, told.startsWith("Agent: Claude\nChat: Portal\nStatus: Ready"))
        assertFalse(isPrivate(told))
        assertEquals(1, link.contexts.size)
        link.heard(MobileTalkReply.Room("r-1", 1201))
        until("the link") { items.last() == Invite(portal.link) }

        // The same for what it hears later, also once the last guest has left.
        portal.join(1301, "Tom")
        voice.passed(tom, true)
        talk.tick()
        until("Tom") { talk.guests.size == 1 }
        talk.remember(listOf(MobileTalkRound("Is it tested?", "Not yet.")))
        leave(tom)
        talk.remember(listOf(MobileTalkRound("Is it done?", "Yes.")))
        assertEquals(3, link.contexts.size)
        assertTrue("Is it tested?" in link.contexts[1] && "Is it done?" in link.contexts[2])
        assertFalse(link.contexts.any(::isPrivate))
        assertEquals(Outcome.Error("with other people here, only the user’s hand switches"), call("a", Tool.SwitchChat("Atem"), "Lee"))
    }

    @Test fun withoutARoomItKnowsThemAgain() = test {
        link.answers = { listOf(MobileTalkReply.Error("agora_refused")) }
        talk.addPeople()
        until("refused") { items.last() == Trouble("The voice AI couldn’t come along. Try again.") }
        assertEquals(listOf(false, true), link.contexts.map(::isPrivate))
        assertTrue(call("a", Tool.SwitchChat("Atem")) is Outcome.Switched)
    }

    @Test fun guestsHearNothingOfAnAgentTheTalkHasLeft() = test {
        open(1301 to "Tom")
        call("a", Tool.AskAgent("Is a restore tested?"), "Tom")
        talk.sendCard()
        chat.deliveries["message-1"] = MobileTalkDelivery.Delivered
        talk.refresh()
        talk.go(chats.others[0])
        val told = link.told
        chat.deliveries["message-1"] = MobileTalkDelivery.Done("Not yet.")
        talk.refresh()
        assertEquals(told, link.told)
        assertEquals("the user still learns it", News("Claude in Portal answered: Not yet."), items.last())
    }

    @Test fun aSwitchFromBeforeTheRoomTellsNoNames() = test {
        for (refuses in listOf(false, true)) {
            begin()
            val slow = CompletableDeferred<Unit>()
            chats.slow = slow
            chats.refuses = refuses
            assertNull(call("a", Tool.SwitchChat("Atem")))
            open()
            slow.complete(Unit)
            until("answered") { link.sent.any { it is MobileTalkRequest.Result } }
            val result = link.sent.filterIsInstance<MobileTalkRequest.Result>().single().result
            if (refuses) {
                assertEquals(Trouble("Atem couldn’t be opened. Try again."), items.last())
                assertEquals(Outcome.Error("The chat couldn’t be opened."), result)
            } else {
                assertEquals("Atem", (result as Outcome.Switched).chat)
                assertTrue(result.context, result.context.startsWith("Agent: Codex\nChat: Atem\nStatus: Ready"))
            }
        }
    }

    @Test fun inARoomNobodySwitchesByVoiceAndOnlyTheUserHangsUp() = test {
        open(1301 to "Tom")
        for (name in listOf("Tom", "Lee")) {
            assertEquals(Outcome.Error("with other people here, only the user’s hand switches"), call("a $name", Tool.SwitchChat("Atem"), name))
        }
        assertEquals(Outcome.Error("only the user can ask for that"), call("b", Tool.HangUp, "Tom"))
        assertEquals("Portal", talk.chatName)
        assertEquals(Activity.LISTENING, talk.activity)
    }

    @Test fun hangingUpLeavesTheOthersInTheRoom() = test {
        open(1301 to "Tom")
        assertEquals(Outcome.Leaving, call("a", Tool.HangUp, "Lee"))
        assertEquals(Activity.ENDING, talk.activity)
        speaks(ai, true)
        speaks(ai, false)
        assertEquals(VoiceAI.Gone("The voice AI left."), talk.voiceAI)
        assertEquals(State.On, talk.state)
        assertEquals(Activity.TALKING, talk.activity)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
        assertEquals("it hears nobody any more", null to null, portal.named.last() to portal.hears)
        now += 20_000
        talk.tick()
        assertEquals("the goodbye is over", State.On, talk.state)

        // It comes back to the agent the talk is about by then.
        talk.go(chats.others[0])
        assertEquals("Atem", talk.chatName)
        talk.usesCanvas()
        talk.bringVoiceAIBack()
        until("asked") { link.starts.last().room != null }
        val start = link.starts.last()
        assertEquals(listOf("Codex", "Atem", "en-US"), listOf(start.agent, start.chat, start.language))
        assertEquals(emptyList<String>(), start.names)
        assertTrue("it saw the canvas before", start.canvas)
        link.heard(MobileTalkReply.Started("talk-2", "", "", 0, ""))
        assertEquals(Activity.LISTENING, talk.activity)
        now += 9_000
        talk.tick()
        assertEquals(VoiceAI.Here, talk.voiceAI)
    }

    @Test fun hangingUpWhileAChatOpens() = test {
        val slow = CompletableDeferred<Unit>()
        chats.slow = slow
        assertNull(call("a", Tool.SwitchChat("Atem")))
        open(1301 to "Tom")
        call("b", Tool.HangUp, "Lee")
        now += 3_000
        talk.tick()
        assertEquals(VoiceAI.Gone("The voice AI left."), talk.voiceAI)
        val sent = link.sent.size
        now += 10_000
        talk.tick()
        assertEquals("nobody waits for an answer", sent, link.sent.size)
        slow.complete(Unit)
        until("Atem") { talk.chatName == "Atem" }
        assertEquals(State.On, talk.state)
    }

    @Test fun hangingUpAloneInARoomIsTheEnd() = test {
        open()
        call("a", Tool.HangUp, "Lee")
        now += 3_000
        talk.tick()
        assertEquals(State.Over(""), talk.state)
        talk.finish()
        assertEquals("end", portal.asked.last())
    }

    // The voice AI goes and comes

    @Test fun theOthersGoOnWithoutTheVoiceAI() = test {
        open(1301 to "Tom")
        hear(tom)
        link.heard(MobileTalkReply.Ended("time_limit"))
        assertEquals(State.On, talk.state)
        assertEquals(null to false, talk.hears to talk.isChanging)
        until("the Portal knows") { portal.hears == null }
        val rooms = link.rooms.size
        assertEquals(VoiceAI.Gone("The voice AI left after 30 minutes."), talk.voiceAI)
        assertEquals(Activity.TALKING, talk.activity)
        assertNotEquals("leave", voice.did.last())
        ask(tom)
        assertEquals("nobody to ask for", emptyList<String>(), wishes)
        beat(after = 600_000)
        assertEquals("there is nobody to tell", rooms, link.rooms.size)
        assertEquals(State.On, talk.state)

        talk.bringVoiceAIBack()
        until("asked") { link.starts.last().room != null }
        assertEquals(VoiceAI.Coming, talk.voiceAI)
        val start = link.starts.last()
        assertEquals(listOf("Claude", "Portal", "en-US"), listOf(start.agent, start.chat, start.language))
        assertEquals(listOf("Lee", "Tom") to 1201L, start.room?.people?.map { it.name } to start.room?.hears)
        assertFalse(start.canvas)
        assertEquals(emptyList<String>(), start.names)
        assertFalse("Other chats" in start.about)
        link.heard(MobileTalkReply.Error("talk_daily_limit"))
        assertEquals(VoiceAI.Gone("You’ve used today’s discussions. Try again tomorrow."), talk.voiceAI)
        talk.bringVoiceAIBack()
        until("asked again") { link.starts.size == 3 }
        link.heard(MobileTalkReply.Started("talk-2", "", "", 0, ""))
        assertEquals(VoiceAI.Here, talk.voiceAI)
        assertEquals("the app is in its channel already", 1, voice.did.count { it.startsWith("join") })
        link.heard(MobileTalkReply.Room("r-1", 1201))
        voice.passed(ai, true)
        assertEquals("he still asks", listOf("Tom"), wishes)
        say(ai, "user", 1, "Welcome back")
        assertEquals(User("Welcome back"), items.last())
        assertFalse("that is no change", items.any { it == News("The voice AI hears you now") })

        portal.refuse("voice")
        link.heard(MobileTalkReply.Ended("failed"))
        talk.bringVoiceAIBack()
        until("no tokens") { talk.voiceAI == VoiceAI.Gone("Agora.Build can’t be reached. Try again.") }
    }

    @Test fun aQuietMinuteWithOthersEndsOnlyTheVoiceAI() = test {
        open(1301 to "Tom")
        now += 50_000
        voice.spoke(setOf(tom))
        talk.tick()
        voice.spoke(emptySet())
        now += 50_000
        talk.tick()
        assertEquals("the others talk", emptyList<String>(), link.told)
        now += 10_000
        talk.tick()
        assertEquals(listOf("[The user has been quiet]"), link.told)
        // The microphone hears the question too.
        voice.spoke(setOf(ai))
        voice.ownSpoke(true)
        now += 10_000
        talk.tick()
        voice.ownSpoke(false)
        voice.spoke(setOf(tom))
        talk.tick()
        voice.spoke(emptySet())
        now += 59_000
        talk.tick()
        assertEquals("somebody is there", VoiceAI.Here, talk.voiceAI)
        now += 1_000
        talk.tick()
        assertEquals(2, link.told.size)
        now += 19_000
        voice.ownSpoke(true)
        talk.tick()
        now += 60_000
        talk.tick()
        assertEquals("the user speaks", 2, link.told.size)
        talk.mute(true)
        now += 60_000
        talk.tick()
        assertEquals("nobody hears that", 3, link.told.size)
        now += 20_000
        talk.tick()
        assertEquals(VoiceAI.Gone("The voice AI left because it was quiet."), talk.voiceAI)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
        assertEquals(State.On, talk.state)

        // Without anybody else nobody hears the user.
        leave(tom)
        talk.tick()
        assertEquals(State.On, talk.state)
        now += 60_000
        talk.tick()
        assertEquals(State.Over("The discussion ended because it was quiet."), talk.state)
    }

    @Test fun aloneInARoomTheVoiceAIsEndIsTheEnd() = test {
        open()
        link.heard(MobileTalkReply.Ended("time_limit"))
        assertEquals(State.Over("A discussion ends after 30 minutes. Start another one to go on."), talk.state)
        talk.finish()
        assertEquals("end", portal.asked.last())
    }

    @Test fun endIsForEverybody() = test {
        open(1301 to "Tom")
        talk.finish()
        assertEquals(State.Over(""), talk.state)
        assertEquals("end", portal.asked.last())
        assertEquals("leave", voice.did.last())
        assertFalse(items.any { it is Invite })
        portal.join(1401, "Mina")
        val beats = portal.beats
        now += 60_000
        talk.tick()
        assertEquals(beats, portal.beats)
    }

    @Test fun whatThePanelIsGiven() = test {
        portal.hold("create")
        talk.addPeople()
        shows(4, talk)
        portal.release("create")
        until("the link") { items.last() == Invite(portal.link) }
        portal.join(1401, "Mina")
        portal.join(1301, "Tom")
        voice.passed(9, true)
        talk.tick()
        until("the guests") { talk.guests.size == 2 }
        link.answers = null
        talk.letHear(tom)
        shows(7, talk)
        link.heard(MobileTalkReply.Room("r-1", 1301))
        voice.passed(ai, true)
        say(ai, "user", 1, "Can Claude move it?")
        call("a", Tool.ShowMessage("Move it under the button."), "Tom")
        ask(mina)
        shows(5, talk)
        link.heard(MobileTalkReply.Ended("time_limit"))
        shows(6, talk)
        until("the Portal knows") { portal.hears == null }
        portal.hold("voice")
        talk.bringVoiceAIBack()
        assertEquals("coming", talk.presentation["voiceAI"])
        portal.release("voice")
    }

    /** Signing out and switching the account wait for the Portal, but not forever. */
    @Test fun aSignOutTellsThePortalAndGivesUpAfterAWhile() = runBlocking {
        for (holds in listOf(false, true)) {
            scope = CoroutineScope(Immediate(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher) + Job())
            begin()
            var ended = 0
            val discussion = MobileDiscussion(scope, app(chat, canvas) { ended++ })
            discussion.start(1, MobileDiscussion.Chat(emptyMap<String, Any>(), chat, canvas), emptyList<Any>(), voice, MadeUpPictures(), link, "en",
                Rooms(voice, portal.http))
            link.heard(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x"))
            discussion.addPeople()
            assertTrue(voice.did.last().startsWith("move"))
            if (holds) portal.hold("end")
            discussion.finish(within = 100)
            assertEquals("end", portal.asked.last())
            assertEquals("leave", voice.did.last())
            assertFalse(discussion.isRunning)
            assertEquals(1, ended)
            discussion.finish(within = 100)
            assertEquals("once", 1, portal.asked.count { it == "end" })
            scope.cancel()
        }
    }

    /** Flutter ends it first, and the sign-out comes right after. */
    @Test fun aSignOutWaitsForAnEndThatHasBegun() = runBlocking {
        scope = CoroutineScope(Immediate(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher) + Job())
        begin()
        var ended = 0
        val discussion = MobileDiscussion(scope, app(chat, canvas) { ended++ })
        discussion.start(1, MobileDiscussion.Chat(emptyMap<String, Any>(), chat, canvas), emptyList<Any>(), voice, MadeUpPictures(), link, "en",
            Rooms(voice, portal.http))
        link.heard(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x"))
        discussion.addPeople()
        portal.hold("end")
        discussion.end()
        var isOut = false
        scope.launch {
            discussion.finish(within = 5_000)
            isOut = true
        }
        delay(50)
        assertFalse(isOut)
        portal.release("end")
        repeat(400) { if (!isOut) delay(5) }
        assertTrue(isOut)
        assertEquals(1, ended)
        scope.cancel()
    }
}

/** One chat, and no other. */
private fun app(chat: MobileTalkChat, canvas: MobileTalkCanvas, ended: () -> Unit = {}) = object : MobileDiscussion.App {
    override suspend fun open(target: Map<*, *>, allowed: Boolean) = null
    override fun chat(target: Map<*, *>, about: Map<*, *>) = MobileDiscussion.Chat(target, chat, canvas)
    override fun switched(chat: String) {}
    override fun ended() = ended()
}

/** The system's question for the screen, and the picture. */
internal class MadeUpPictures : MobileTalkPictures {
    override var ended: () -> Unit = {}
    /** Null: the engine or Android refused it after the owner's yes. */
    var answer = CompletableDeferred<Boolean?>(true)
    val did = mutableListOf<String>()
    override suspend fun share(): Boolean {
        did += "ask"
        val yes = checkNotNull(answer.await())
        if (yes) did += "share"
        return yes
    }
    override fun stopSharing() { did += "stop" }
}

/** The owner's screen for the others in the room. */
class MobileTalkScreenTest {
    private val pictures = MadeUpPictures()
    private val said = mutableListOf<Map<*, *>>()
    private val now get() = said.last().let { it["sharing"] to it["screenTrouble"] }

    /** A discussion in a room, with what Flutter hears. */
    private fun discuss(body: suspend (MobileDiscussion, RoomLink) -> Unit) = runBlocking {
        val scope = CoroutineScope(Immediate(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher) + Job())
        val portal = MadeUpPortal()
        val voice = RoomVoice()
        val link = RoomLink()
        val chat = RoomChat()
        val canvas = MadeUpCanvas()
        val discussion = MobileDiscussion(scope, app(chat, canvas))
        discussion.onListen(null, object : EventChannel.EventSink {
            override fun success(event: Any?) { said += event as Map<*, *> }
            override fun error(code: String?, message: String?, details: Any?) = fail()
            override fun endOfStream() = fail()
        })
        discussion.start(1, MobileDiscussion.Chat(emptyMap<String, Any>(), chat, canvas), emptyList<Any>(), voice, pictures, link, "en",
            Rooms(voice, portal.http))
        link.heard(MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x"))
        body(discussion, link)
        scope.cancel()
    }
    private suspend fun shown() = delay(120)

    @Test fun theScreenIsSharedInARoomUntilStop() = discuss { discussion, _ ->
        discussion.shareScreen()
        assertEquals("nobody could see it", emptyList<String>(), pictures.did)
        discussion.addPeople()
        discussion.shareScreen()
        discussion.shareScreen()
        shown()
        assertEquals(listOf("ask", "share"), pictures.did)
        assertEquals(true to null, now)
        discussion.stopScreen()
        shown()
        assertEquals(listOf("ask", "share", "stop"), pictures.did)
        assertEquals(false to null, now)
        discussion.shareScreen()
        shown()
        assertEquals("again", true to null, now)
    }

    @Test fun aNoAtTheSystemsQuestionSaysNothing() = discuss { discussion, _ ->
        discussion.addPeople()
        pictures.answer = CompletableDeferred()
        discussion.shareScreen()
        discussion.shareScreen()
        assertEquals("one question", listOf("ask"), pictures.did)
        pictures.answer.complete(false)
        shown()
        assertEquals(false to null, now)
    }

    @Test fun whyTheScreenIsNotShared() = discuss { discussion, _ ->
        discussion.addPeople()
        pictures.answer = CompletableDeferred(value = null)
        discussion.shareScreen()
        shown()
        assertEquals(false to "Astation couldn’t share your screen. Try again.", now)
        pictures.answer = CompletableDeferred(true)
        discussion.shareScreen()
        shown()
        assertEquals(true to null, now)
        pictures.ended()
        shown()
        assertEquals("the system stopped it", false to "The others don’t see your screen any more.", now)
        pictures.ended()
        discussion.stopScreen()
        assertEquals(listOf("ask", "ask", "share"), pictures.did)
    }

    @Test fun theScreenEndsWithTheDiscussion() = discuss { discussion, _ ->
        discussion.addPeople()
        discussion.shareScreen()
        discussion.end()
        assertEquals(listOf("ask", "share", "stop"), pictures.did)
        assertEquals("over" to false, said.last()["state"] to said.last()["sharing"])
    }

    @Test fun aYesAfterTheDiscussionSharesNothing() = discuss { discussion, _ ->
        discussion.addPeople()
        pictures.answer = CompletableDeferred()
        discussion.shareScreen()
        discussion.end()
        pictures.answer.complete(true)
        shown()
        assertEquals(listOf("ask"), pictures.did)
    }
}

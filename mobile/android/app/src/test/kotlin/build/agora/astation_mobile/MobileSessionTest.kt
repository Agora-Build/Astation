package build.agora.astation_mobile

import build.agora.astation_mobile.MobileSession.*
import kotlin.coroutines.ContinuationInterceptor
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private class SessionVoice : MobileSessionVoice {
    override var received: (Long, ByteArray) -> Unit = { _, _ -> }
    override var failed: (String) -> Unit = {}
    override var passed: (Long, Boolean) -> Unit = { _, _ -> }
    override var spoke: (Set<Long>) -> Unit = {}
    override var ownSpoke: (Boolean) -> Unit = {}
    override var showed: (Long, Boolean) -> Unit = { _, _ -> }
    override var lostMicrophone: ((String) -> Unit)? = null
    override var hearsVoiceAI = true
    val did = mutableListOf<String>()
    private fun list(uids: Set<Long>) = uids.sorted().joinToString(" ")
    override fun join(started: MobileTalkReply.Started) { did += "join" }
    override fun setMuted(muted: Boolean) { did += if (muted) "mute" else "unmute" }
    override fun leave() { did += "leave" }
    override fun move(place: MobileTalkReply.Started, hearing: Set<Long>) {
        did += "move ${place.channel} ${place.uid} ${place.token} hearing ${list(hearing)}" + if (hearsVoiceAI) " with AI" else ""
    }
    override fun hear(uids: Set<Long>) { did += "hear ${list(uids)}" }
    override fun renew(token: String) { did += "renew $token" }
    override fun watch(uids: Set<Long>) { did += "watch ${list(uids)}" }
}

/** A session without an agent, with a made-up Portal and voice. The twin of `RemoteSessionTests`. */
class MobileSessionTest {
    private var portal = MadeUpPortal()
    private var voice = SessionVoice()
    private lateinit var scope: CoroutineScope
    private lateinit var session: MobileSession
    private var now = 1_000_000_000L
    private val link = Door.Link("q8ZtV4mKx7bN2", "Mina")

    private fun make(guest: Boolean = false) = MobileSession(if (guest) portal.guestHTTP else portal.http, voice, scope, { now })

    private fun fresh() { portal = MadeUpPortal(); voice = SessionVoice() }

    private fun test(body: suspend () -> Unit) = runBlocking {
        scope = CoroutineScope(Immediate(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher) + Job())
        try { session = make(); body(); session.finish() } finally { scope.cancel() }
    }

    private suspend fun until(what: String, met: () -> Boolean) {
        repeat(400) { if (!met()) delay(5) }
        assertTrue("$what: ${portal.asked} ${voice.did}", met())
    }

    private suspend fun beat(after: Long = 20_000) {
        val before = portal.beats
        now += after
        session.tick()
        until("a beat") { portal.beats > before }
        delay(20)
    }

    @Test fun aNewOne() = test {
        portal.hold("create")
        session.start(Door.New)
        assertEquals(State.Starting, session.state)
        portal.release("create")
        until("in") { session.state == State.On }
        assertEquals("nothing for a voice AI", listOf("create", "enter"), portal.asked)
        assertEquals(listOf("watch ", "move r-1 1201 007me-1 hearing ", "watch "), voice.did)
        assertEquals("the canvas is on from the start", MobileRoomLive("room-app", 1201, "c-1", "key-1", "007c1", 1201, setOf(1201)), session.live)
        assertEquals(listOf("d1", "https://agora.build/stoa/j/1"), listOf(session.id, session.link))

        portal.join(1301, "Tom")
        beat()
        assertEquals(listOf(Person(1301, "Tom", isOwner = false, place = 0)), session.others)
        assertEquals(listOf("hear 1301", "watch "), voice.did.takeLast(2))
        // The owner's Mac comes along, and shows its screen.
        portal.come(1202)
        beat()
        assertEquals(listOf(1202L, 1301L), session.others.map { it.id })
        assertEquals(setOf(1201L, 1202L), session.live?.owners)
        assertEquals("watch 1202", voice.did.last())
        voice.showed(1202, true)
        assertEquals(1202L, session.screen)

        voice.spoke(setOf(1301, 9))
        assertEquals("only who is there", setOf(1301L), session.speaking)
        voice.ownSpoke(true)
        voice.spoke(setOf(1202))
        assertEquals(setOf(1201L, 1202L), session.speaking)
        session.setMuted(true)
        voice.ownSpoke(true)
        assertEquals(setOf(1202L), session.speaking)
        voice.lostMicrophone?.invoke("No microphone.")
        assertEquals("No microphone.", session.trouble)
        session.setMuted(false)
        assertNull(session.trouble)
        voice.lostMicrophone?.invoke("No microphone.")
        assertTrue("the session goes on", session.isMuted)
        assertEquals(State.On, session.state)

        portal.go(1202)
        beat()
        assertNull(session.screen)
        session.end()
        assertEquals(State.Over(""), session.state)
        assertEquals("leave", voice.did.last())
        until("for everybody") { portal.asked.last() == "end" }
        assertNull(session.live)
    }

    @Test fun theLink() = test {
        session.start(Door.New)
        until("in") { session.state == State.On }
        session.addPeople()
        session.turnLinkOff()
        until("off") { session.link == null }
        session.addPeople()
        until("a new one") { session.link == "https://agora.build/stoa/j/2" }
        portal.join(1301, "Tom")
        beat()
        session.takeOut(session.others[0])
        until("out") { session.others.isEmpty() && session.link == "https://agora.build/stoa/j/3" }
        assertEquals(listOf("link", "link", "out 1301"), portal.asked.takeLast(3))
        beat(after = 0)
        until("the next channel") { session.live?.channel == "c-2" }
        assertTrue("move r-2 1201 007me-2 hearing " in voice.did)

        portal.refuse("link")
        session.turnLinkOff()
        until("refused") { session.trouble != null }
        assertEquals("Agora.Build can’t be reached. Try again.", session.trouble)
        assertNotNull(session.link)
    }

    @Test fun oneThatWasStartedElsewhere() = test {
        portal.beOpen(1202)
        portal.keep(1202)
        portal.join(1301, "Tom")
        session.start(Door.Open("d1"))
        until("in") { session.state == State.On }
        assertEquals(listOf("enter"), portal.asked)
        assertEquals(listOf("Lee", "Tom"), session.others.map { it.name })
        assertEquals(1202L, session.live?.keeper)
        assertNull(session.link)
        session.addPeople()
        until("a link of its own") { session.link != null }
        portal.keep(1201)
        beat()
        assertEquals(1201L, session.live?.keeper)
        assertEquals("the one from before", "007c1", session.live?.token)
        assertNull("that is this user", session.owner)
        // Turned off on the other device.
        portal.hasLink = false
        beat()
        assertNull(session.link)
        session.finish()
        assertEquals("it goes on, on the other device", "leave", portal.asked.last())
        assertEquals(State.Over(""), session.state)

        session = make()
        session.start(Door.Open("d1"))
        until("in") { session.state == State.On }
        voice.failed("No sound here.")
        assertEquals(State.Over("No sound here."), session.state)
        session.finish()
        assertEquals("only this phone", listOf("enter", "leave"), portal.asked.takeLast(2))
    }

    private fun say(who: String, turn: Int, text: String, from: Long) = said(who, turn, text).forEach { voice.received(from, it) }

    /** The voice AI goes and comes back, and hears this person. */
    private suspend fun hear(uid: Int) {
        portal.hears = uid
        portal.asking -= uid
        voice.passed(1203, false)
        voice.passed(1203, true)
        beat(after = 0)
    }

    /** What Flutter is given of it. */
    private fun shows(state: Int) = assertEquals(
        plain(JSONArray(javaClass.getResource("/session-state.json")!!.readText()).getJSONObject(state)), plain(JSONObject(session.presentation)))

    /** Mina is in Lee's discussion, with its voice AI. */
    @Test fun aGuest() = test {
        portal.beOpen(1201, voiceAI = true)
        portal.join(1301, "Tom")
        session = make(guest = true)
        portal.hold("join")
        session.start(link, muted = true)
        shows(0)
        portal.release("join")
        until("in") { session.state == State.On }
        assertEquals(listOf("join"), portal.asked)
        assertEquals("muted before anything else",
            listOf("mute", "watch 1201", "move r-1 1302 007me-1 hearing 1201 1203 1301 with AI"), voice.did)
        assertEquals(1, session.place)
        assertNull("Lee draws alone", session.live)
        voice.showed(1201, true)

        // Lee doesn't let her, then does.
        portal.hold("asks 1302")
        session.ask(true)
        assertTrue("at once", session.asks)
        portal.release("asks 1302")
        until("asked") { portal.asking == setOf(1302) }
        shows(4)
        portal.asking.clear()
        beat(after = 5_000)
        shows(5)
        session.ask(true)
        assertFalse(session.wasRefused)
        say("user", 1, "Where does", from = 1203)
        say("user", 1, "Where does it go?", from = 1203)
        hear(1302)
        say("user", 1, "Under the button.", from = 1203)
        say("assistant", 1, "I wrote it down.", from = 1203)
        say("user", 2, "[Claude finished]", from = 1203)
        say("user", 1, "Not from the voice AI", from = 1301)
        voice.spoke(setOf(1203, 1201))
        shows(1)

        // Done, and then Tom.
        session.ask(false)
        until("done") { portal.hears == null && session.hears == null }
        hear(1301)
        assertFalse("nobody refused her", session.wasRefused)
        say("user", 1, "And then?", from = 1203)
        assertEquals(By.Person("Tom"), session.words.last().by)
        assertEquals(listOf("Where does it go?", "Under the button.", "I wrote it down.", "And then?"), session.words.map { it.text })
        voice.spoke(emptySet())
        assertFalse(session.hearsAnswer)

        // Lee lets them draw. Tom goes, and who comes next gets his place.
        portal.draw(together = true)
        portal.leave(1301)
        portal.join(1303, "Sam")
        beat()
        assertEquals(setOf(1201L) to 1302L, session.live?.owners to session.live?.uid)
        assertEquals(listOf(0, 0), session.others.map { it.place })
        assertEquals(1, session.place)
        assertEquals("never with the account", setOf("none", "guest"), portal.passes)

        session.end()
        until("left") { portal.asked.last() == "leave" }
        assertFalse("end" in portal.asked)
    }

    @Test fun aQuestionThatDoesntArrive() = test {
        portal.beOpen(1201, voiceAI = true)
        session = make(guest = true)
        session.start(link)
        until("in") { session.state == State.On }
        portal.refuse("asks 1302")
        session.ask(true)
        until("not asked") { session.trouble == "Agora.Build can’t be reached. Try again." }
        assertFalse(session.asks)
        portal.allow("asks 1302")
        session.ask(true)
        session.ask(false)
        until("cancelled") { portal.asked.count { it == "asks 1302" } == 3 }
        assertEquals(false to false, session.asks to session.wasRefused)
        // Without a voice AI there is nothing to ask for.
        session = make()
        session.start(Door.New)
        until("in") { session.state == State.On }
        session.ask(true)
        assertFalse(session.asks)
    }

    @Test fun whatFlutterIsGivenOfTheOwners() = test {
        for (state in listOf(2, 3)) {
            fresh()
            session = make()
            session.start(Door.New)
            until("in") { session.state == State.On }
            if (state == 2) voice.lostMicrophone?.invoke("No microphone.") else {
                portal.refuse("beat", 410, """{"code":"lost"}""")
                beat()
            }
            shows(state)
        }
    }

    @Test fun whatEndsItForAGuest() = test {
        for ((refusal, why) in listOf(
            Triple("join", 404, """{"code":"link_off"}""") to "This link doesn’t work any more. Ask for a new one.",
            Triple("join", 410, """{"code":"ended"}""") to "The session ended.",
            Triple("join", 409, """{"code":"ended"}""") to "The session ended.",
            Triple("join", 409, """{"code":"full"}""") to "The session is full. Up to 8 people can be in it.",
            Triple("join", 400, """{"code":"name"}""") to "Choose another name.",
            Triple("join", 429, """{"code":"too_many_tries"}""") to "Too many tries. Wait a minute, then try again.",
            Triple("join", 401, "{}") to "Agora.Build can’t be reached. Try again.",
            Triple("beat", 410, """{"code":"taken_out"}""") to "You were taken out of the session.",
            Triple("beat", 410, """{"code":"ended","reason":"owner_left"}""") to "The session ended.",
            Triple("beat", 401, """{"code":"invalid_token"}""") to "The connection to the session was lost.")) {
            fresh()
            portal.beOpen(1201)
            portal.refuse(refusal.first, refusal.second, refusal.third)
            session = make(guest = true)
            session.start(link)
            if (refusal.first == "beat") {
                until("in") { session.state == State.On }
                beat()
            }
            until(why) { session.state == State.Over(why) }
            assertEquals(why, "connection" in why, session.isLost)
            assertEquals("nothing more to say", listOf("join"), portal.asked)
        }
        // Closed while it asks.
        portal.allow("beat")
        portal.hold("join")
        session = make(guest = true)
        session.start(link)
        until("asked") { portal.isHeld("join") }
        session.end()
        portal.release("join")
        session.finish()
        assertEquals("leave", portal.asked.last())
    }

    @Test fun itsEndAndWhatFails() = test {
        for ((body, why) in listOf("""{"code":"ended","reason":"owner_left"}""" to "The session ended.",
            """{"code":"ended","reason":"time_limit"}""" to "The session ended after 60 minutes.",
            """{"code":"lost"}""" to "The connection to the session was lost.")) {
            session = make()
            session.start(Door.New)
            until("in") { session.state == State.On }
            portal.refuse("beat", 410, body)
            beat()
            assertEquals(State.Over(why), session.state)
            assertEquals("connection" in why, session.isLost)
            assertEquals("it says nothing to the Portal", "enter", portal.asked.last())
            portal.allow("beat")
        }
        val did = voice.did.toList()
        for ((refusal, why) in listOf(
            Triple("create", 409, """{"code":"room_open","id":"d0"}""") to
                "You already have a session or a discussion with other people. End it there, or try again in 5 minutes.",
            Triple("create", 429, """{"code":"daily_limit"}""") to "You’ve used today’s sessions. Try again tomorrow.",
            Triple("create", 403, """{"code":"insufficient_scope"}""") to "Sign in to Agora.Build again. Sessions need one more permission.",
            Triple("enter", 503, "{}") to "Agora.Build can’t be reached. Try again.")) {
            session = make()
            portal.refuse(refusal.first, refusal.second, refusal.third)
            session.start(Door.New)
            until(why) { session.state == State.Over(why) }
            until("nothing is left") { portal.asked.last() == if (refusal.first == "create") "create" else "end" }
            portal.allow(refusal.first)
        }
        assertEquals("no sound", did, voice.did)
    }

    @Test fun theOwnerClosesItWhileItStarts() = test {
        portal.hold("create")
        session.start(Door.New)
        until("asked") { portal.isHeld("create") }
        session.end()
        portal.release("create")
        session.finish()
        assertEquals(listOf("create", "end"), portal.asked)

        // One that others are in goes on.
        fresh()
        portal.beOpen(1202)
        session = make()
        portal.hold("enter")
        session.start(Door.Open("d1"))
        until("asked") { portal.isHeld("enter") }
        session.end()
        portal.release("enter")
        session.finish()
        assertEquals(listOf("enter", "leave"), portal.asked)
        assertEquals(State.Over(""), session.state)
    }

    @Test fun theWayIn() {
        assertEquals(Door.New, Door.of(mapOf("new" to "")))
        assertEquals(Door.Open("d1"), Door.of(mapOf("open" to "d1")))
        assertEquals(link, Door.of(mapOf("link" to "q8ZtV4mKx7bN2", "name" to "Mina")))
        assertNull(Door.of(mapOf("link" to "q8ZtV4mKx7bN2")))
    }
}

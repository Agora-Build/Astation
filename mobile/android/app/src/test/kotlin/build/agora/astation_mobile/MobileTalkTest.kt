package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalk.Activity
import build.agora.astation_mobile.MobileTalk.CardState
import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import java.util.concurrent.ConcurrentLinkedQueue
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

internal class MadeUpVoice : MobileTalkVoice {
    override var received: (Long, ByteArray) -> Unit = { _, _ -> }
    override var failed: (String) -> Unit = {}
    val did = mutableListOf<String>()
    override fun join(started: MobileTalkReply.Started) { did += "join ${started.channel}" }
    override fun setMuted(muted: Boolean) { did += if (muted) "mute" else "unmute" }
    override fun leave() { did += "leave" }
}

internal class MadeUpLink : MobileTalkLink {
    override var heard: (MobileTalkReply) -> Unit = {}
    val sent = mutableListOf<MobileTalkRequest>()
    override fun start(about: String, agent: String, chat: String, language: String, names: List<String>, canvas: Boolean,
        room: MobileTalkRequest.Room?) {
        sent += MobileTalkRequest.Start(about, agent, chat, language, names, canvas, room)
    }
    override fun send(request: MobileTalkRequest) { sent += request }
    override fun stop() { sent += MobileTalkRequest.Stop }

    val told get() = sent.filterIsInstance<MobileTalkRequest.Tell>().map { it.text }
    val results get() = sent.filterIsInstance<MobileTalkRequest.Result>().map { it.result }

    companion object { val started = MobileTalkReply.Started("talk-1", "app", "talk-1", 1, "007x") }
}

internal class MadeUpCanvas : MobileTalkCanvas {
    val did = mutableListOf<String>()
    var drawn = 0
    var leftOut = 0
    var refuses = false
    /** Flutter answers a moment later. */
    var waiting: MutableList<() -> Unit>? = null
    private fun answer(then: () -> Unit) { waiting?.add(then) ?: then() }
    override fun see(then: (String?) -> Unit) = answer { then(if (refuses) null else SEEN) }
    override fun draw(changes: String) { did += changes }
    override fun finish(then: (Int, Int) -> Unit) {
        did += "finish"
        answer { then(drawn, leftOut) }
    }
    override suspend fun send(text: String): String {
        if (refuses) throw AgentRequestRefused("Genie is offline.")
        did += "send $text"
        return "message-9"
    }
    companion object { const val SEEN = """{"canvas":"It is 1000 wide.","things":[{"id":"1","x":100.5}]}""" }
}

/** No other agent runs. */
internal val alone = object : MobileTalkChats {
    override val others = emptyList<MobileTalkOther>()
    override suspend fun open(other: MobileTalkOther, allowed: Boolean) = null
}

/** Another chat than the discussion's first. */
internal class MadeUpChats : MobileTalkChats {
    override var others = listOf(MobileTalkOther("atem", "Atem", "Codex on Truck"), MobileTalkOther("vox", "Vox", "Claude on Genie"),
        MobileTalkOther("vox2", "Vox", "Claude on Genie"))
    val allowed = mutableSetOf("atem")
    val opened = mutableListOf<String>()
    var slow: CompletableDeferred<Unit>? = null
    val atem = MadeUpChat()
    val canvas = MadeUpCanvas()
    override suspend fun open(other: MobileTalkOther, allowed: Boolean): MobileTalkChats.Opened? {
        if (allowed) this.allowed += other.id
        slow?.await()
        if (other.id !in this.allowed) return null
        opened += other.id
        if (atem.refuses) throw AgentRequestRefused("Genie is offline.")
        atem.context = atem.context.copy(agent = "Codex", chat = other.chat, host = "Truck")
        return MobileTalkChats.Opened(atem, canvas)
    }
}

/** Runs what is launched when a test says so. */
internal class Later : CoroutineDispatcher() {
    private val waiting = ConcurrentLinkedQueue<Runnable>()
    override fun dispatch(context: CoroutineContext, block: Runnable) { waiting += block }
    fun settle() { while (true) (waiting.poll() ?: return).run() }
}

/** A clock that doesn't run: the tests call `tick`. */
internal val noClock = CoroutineScope(object : CoroutineDispatcher() {
    override fun dispatch(context: CoroutineContext, block: Runnable) {}
})

internal class MadeUpChat : MobileTalkChat {
    override var context = MobileTalkContext("Claude", "Portal", null, "Genie", "Ready",
        listOf(MobileTalkContext.Message(true, 60_000, "The checks passed.")))
    override var hasNews = true
    override var approvals = emptySet<String>()
    var refuses = false
    val sent = mutableListOf<String>()
    val deliveries = mutableMapOf<String, MobileTalkDelivery>()
    override fun send(text: String): String {
        if (refuses) throw AgentRequestRefused("Genie is offline.")
        sent += text
        return "message-${sent.size}"
    }
    override fun delivery(message: String) = deliveries[message] ?: MobileTalkDelivery.Sending
    fun add(message: MobileTalkContext.Message) { context = context.copy(messages = context.messages + message) }
}

/** JSON that can be compared. */
internal fun plain(value: Any?): Any? = when (value) {
    is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
    is JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
    is Number -> value.toLong()
    else -> value
}

/** The panel gets what the shared fixture's [state] has. */
internal fun shows(state: Int, talk: MobileTalk) {
    val states = JSONArray(MobileTalk::class.java.getResource("/talk-state.json")!!.readText())
    assertEquals(plain(states.get(state)), plain(JSONObject(talk.presentation)))
}

/** The twin of `RemoteTalkTests`. */
class MobileTalkTest {
    private var now = 1_000_000_000L
    private val voice = MadeUpVoice()
    private val link = MadeUpLink()
    private var chat = MadeUpChat()
    private var canvas = MadeUpCanvas()
    private var talk = talk()
    private var calls = 0

    private fun talk(voice: MobileTalkVoice = this.voice, link: MobileTalkLink = this.link, scope: CoroutineScope = noClock,
        chats: MobileTalkChats = alone) = MobileTalk(chat, canvas, chats, voice, link, scope, { now })

    @Before fun start() {
        talk.start("en-US")
        link.heard(MadeUpLink.started)
        link.sent.clear()
    }
    @After fun end() = talk.end()

    private fun user(turn: Int, text: String) = said("user", turn, text).forEach { voice.received(2, it) }
    private fun ai(turn: Int, text: String) = said("assistant", turn, text).forEach { voice.received(2, it) }

    /** The call's result, or null while the host hasn't answered. */
    private fun call(tool: Tool): Outcome? {
        link.heard(MobileTalkReply.Call("call-${++calls}", tool))
        return result(calls)
    }
    private fun result(call: Int) = link.sent.filterIsInstance<MobileTalkRequest.Result>().find { it.call == "call-$call" }?.result
    private val told get() = link.told
    private val items get() = talk.entries.map { it.item }
    private fun deliver(message: Int, delivery: MobileTalkDelivery) {
        chat.deliveries["message-$message"] = delivery
        talk.refresh()
    }
    private fun card(text: String, state: CardState = CardState.Open) = MobileTalk.Card(text, state)

    // The talk

    @Test fun startsWithTheChatAndJoinsTheChannel() {
        val link = MadeUpLink()
        val voice = MadeUpVoice()
        val talk = talk(voice, link)
        talk.start("en-US")
        assertEquals(listOf(MobileTalkRequest.Start(chat.context.about(), "Claude", "Portal", "en-US")), link.sent)
        assertEquals(Activity.STARTING, talk.activity)
        assertEquals("the microphone waits for the Station", emptyList<String>(), voice.did)
        link.heard(MadeUpLink.started)
        assertEquals(listOf("join talk-1"), voice.did)
        assertEquals(Activity.LISTENING, talk.activity)
        assertEquals(60_000L, talk.knownUpTo)
        talk.end()
        assertEquals(listOf("join talk-1", "leave"), voice.did)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
        assertEquals(MobileTalk.State.Over(""), talk.state)
    }

    @Test fun bothSidesWords() {
        ai(0, "What do you want to talk about?")
        user(1, "Is it")
        user(1, "Is it tested?")
        ai(1, "Not")
        user(2, "Then")
        ai(1, "Not yet.")
        assertEquals(listOf(MobileTalk.Voice("What do you want to talk about?"), MobileTalk.User("Is it tested?"),
            MobileTalk.Voice("Not yet."), MobileTalk.User("Then")), items)
    }

    @Test fun whatItDoesNow() {
        assertEquals(Activity.LISTENING, talk.activity)
        chunks(mapOf("object" to "message.state", "state" to "speaking")).forEach { voice.received(2, it) }
        assertEquals(Activity.SPEAKING, talk.activity)
        talk.mute(true)
        assertEquals(Activity.MUTED, talk.activity)
        talk.mute(false)
        assertEquals(Activity.SPEAKING, talk.activity)
        chunks(mapOf("object" to "message.state", "state" to "listening")).forEach { voice.received(2, it) }
        call(Tool.AskAgent("Is it tested?"))
        assertEquals(Activity.ASKING, talk.activity)
        call(Tool.ShowMessage("Test it"))
        assertEquals(Activity.CONFIRMING, talk.activity)
        assertEquals(listOf("join talk-1", "mute", "unmute"), voice.did)
    }

    @Test fun asksAfterAQuietMinuteAndEndsWithoutAnAnswer() {
        now += 59_000
        talk.tick()
        ai(1, "It is tested.")
        now += 40_000
        ai(1, "It is tested.")
        now += 19_000
        talk.tick()
        assertEquals(emptyList<String>(), told)
        now += 1_000
        talk.tick()
        talk.tick()
        assertEquals("words said again don't count, and it asks once", listOf("[The user has been quiet]"), told)
        now += 3_000
        ai(2, "Are you still there?")
        now += 19_000
        talk.tick()
        assertEquals(MobileTalk.State.On, talk.state)
        now += 1_000
        talk.tick()
        assertEquals(MobileTalk.State.Over("The discussion ended because it was quiet."), talk.state)
        assertEquals("leave", voice.did.last())
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
    }

    @Test fun aWordOrATouchIsAnAnswer() {
        call(Tool.ShowMessage("Test it"))
        for (here in listOf({ user(3, "Yes.") }, { talk.mute(true) }, { talk.edit("Test it all") }, { talk.dropCard() })) {
            now += 60_000
            talk.tick()
            assertEquals("[The user has been quiet]", told.last())
            now += 19_000
            here()
            now += 59_000
            talk.tick()
            assertEquals(MobileTalk.State.On, talk.state)
        }
        assertEquals(4, told.count { it == "[The user has been quiet]" })
    }

    @Test fun aYesToBeingThereIsNotAYesToTheCard() {
        call(Tool.ShowMessage("Test it"))
        now += 60_000
        talk.tick()
        user(4, "Yes")
        user(4, "Yes, I am.")
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        assertEquals(emptyList<String>(), chat.sent)
        user(5, "Send it.")
        assertNull(call(Tool.SendMessage))
        assertEquals(listOf("Test it"), chat.sent)
    }

    @Test fun endsByTheStationAndTheVoice() {
        val replaced = MobileTalk.State.Over("Another discussion started on your account, so this one ended.")
        link.heard(MobileTalkReply.Ended("replaced"))
        assertEquals(replaced, talk.state)
        assertEquals("leave", voice.did.last())
        link.heard(MobileTalkReply.Call("late", Tool.ShowMessage("Test it")))
        assertEquals(emptyList<MobileTalk.Item>(), items)
        voice.failed("No network")
        assertEquals("the first end is the one that counts", replaced, talk.state)
    }

    @Test fun aRefusedStart() {
        val link = MadeUpLink()
        val voice = MadeUpVoice()
        val talk = talk(voice, link)
        talk.start("en-US")
        link.heard(MobileTalkReply.Error("talk_not_set_up"))
        assertEquals(MobileTalk.State.Over("Voice isn’t set up on your Station yet."), talk.state)
        assertFalse(voice.did.any { it.startsWith("join") })
    }

    @Test fun anErrorLaterIsOnlyALine() {
        link.heard(MobileTalkReply.Error("ai_unavailable"))
        link.heard(MobileTalkReply.Error("bad_request"))
        assertEquals(listOf(MobileTalk.Trouble("The voice AI couldn’t answer.")), items)
        assertEquals(MobileTalk.State.On, talk.state)
    }

    // The card

    @Test fun theCardWaitsForTheUsersYes() {
        assertEquals(Outcome.Error("no card"), call(Tool.SendMessage))
        user(1, "Let Claude test it")
        assertEquals(Outcome.Shown, call(Tool.ShowMessage(" Test a restore. ")))
        assertEquals(card("Test a restore."), talk.openCard)
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        // The turn that asked for it may still get its last words, and the AI's own aren't the user's.
        user(1, "Let Claude test it.")
        ai(1, "Shall I send it?")
        user(2, "[Claude answered] yes, send it")
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        assertEquals(emptyList<String>(), chat.sent)

        user(3, "Yes")
        assertNull("the host's answer comes first", call(Tool.SendMessage))
        assertEquals(listOf("Test a restore."), chat.sent)
        assertEquals(card("Test a restore.", CardState.Sending), items.last { it is MobileTalk.Card })
        deliver(1, MobileTalkDelivery.Delivered)
        assertEquals(Outcome.Sent, result(calls))
        assertNull(talk.openCard)
        assertEquals("not twice", Outcome.Error("no card"), call(Tool.SendMessage))
        assertEquals("the result said it", emptyList<String>(), told)
    }

    @Test fun anotherCardTakesItsPlace() {
        call(Tool.ShowMessage("Test a restore."))
        user(1, "Yes, and on staging")
        call(Tool.ShowMessage("Test a restore on staging."))
        assertEquals(listOf(MobileTalk.User("Yes, and on staging"), card("Test a restore on staging.")), items)
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        user(2, "Send it")
        // The same card again takes nothing back.
        call(Tool.ShowMessage("Test a restore on staging."))
        assertNull(call(Tool.SendMessage))
        assertEquals(listOf("Test a restore on staging."), chat.sent)
    }

    @Test fun anEditedCardNeedsANewYes() {
        call(Tool.ShowMessage("Test a restore."))
        user(1, "Yes")
        talk.edit("Test a restore. Not on production.")
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        user(2, "Now send it")
        assertNull(call(Tool.SendMessage))
        assertEquals(listOf("Test a restore. Not on production."), chat.sent)

        // Edit was pressed, but nothing typed yet.
        call(Tool.ShowMessage("Run the tests."))
        user(3, "Yes")
        talk.edit()
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
    }

    @Test fun sendAndNotNowByHand() {
        call(Tool.ShowMessage("Test a restore."))
        talk.sendCard()
        assertEquals(listOf("Test a restore."), chat.sent)
        assertEquals(emptyList<String>(), told)
        deliver(1, MobileTalkDelivery.Delivered)
        assertEquals(listOf("[The user pressed Send. Claude has the message.]"), told)
        assertEquals(listOf(card("Test a restore.", CardState.Sent)), items)

        call(Tool.ShowMessage("And another."))
        talk.dropCard()
        assertEquals("[The user pressed Not now. The message isn’t sent.]", told.last())
        assertEquals(1, items.size)
        assertEquals(Outcome.Error("no card"), call(Tool.SendMessage))
    }

    @Test fun commandsAreRefused() {
        for (text in listOf("/clear", "  !rm -rf build", "", " \n")) {
            assertTrue(text, call(Tool.ShowMessage(text)) is Outcome.Error)
            assertTrue(text, call(Tool.AskAgent(text)) is Outcome.Error)
        }
        assertNull(talk.openCard)
        // Nor can it become one on the card.
        call(Tool.ShowMessage("Test a restore."))
        talk.edit("/clear")
        user(1, "Send it")
        assertEquals(Outcome.Error("A message can’t start with / or !"), call(Tool.SendMessage))
        talk.sendCard()
        assertEquals(emptyList<String>(), chat.sent)
        assertEquals(Outcome.Error("unknown tool"), call(Tool.Unknown))
    }

    @Test fun theHostsReasonForNotTakingIt() {
        call(Tool.ShowMessage("Test a restore."))
        user(1, "Yes")
        call(Tool.SendMessage)
        deliver(1, MobileTalkDelivery.Failed("Another device controls this agent."))
        assertEquals(Outcome.Error("Another device controls this agent."), result(calls))
        assertEquals(card("Test a restore.", CardState.Failed("Another device controls this agent.")), items.first())
        assertEquals(emptyList<String>(), told)
        // Try Again in the chat.
        deliver(1, MobileTalkDelivery.Sending)
        deliver(1, MobileTalkDelivery.Delivered)
        assertEquals(card("Test a restore.", CardState.Sent), items.first())
        assertEquals(listOf("[Claude has the message now.]"), told)

        chat.refuses = true
        call(Tool.ShowMessage("And another."))
        talk.sendCard()
        assertEquals("[The message couldn’t be sent to Claude.] Genie is offline.", told.last())
        assertEquals(MobileTalk.Trouble("Genie is offline."), items.last())
        assertEquals("it can be sent again", "And another.", talk.openCard?.text)
        assertEquals(Outcome.Error("Genie is offline."), call(Tool.AskAgent("Why?")))
    }

    @Test fun aSlowHostDoesNotHoldTheCall() {
        call(Tool.AskAgent("Is it tested?"))
        now += 9_000
        talk.tick()
        assertNull(result(1))
        now += 1_000
        talk.tick()
        assertEquals(Outcome.Error("Claude’s host hasn’t taken it yet. You’ll get news when it has."), result(1))
        deliver(1, MobileTalkDelivery.Delivered)
        assertEquals(listOf("[Claude has the message now.]"), told)
    }

    @Test fun cancelledInTheChat() {
        call(Tool.AskAgent("Is it tested?"))
        deliver(1, MobileTalkDelivery.Withdrawn)
        assertEquals(Outcome.Error("The user cancelled it."), result(1))
        assertEquals(emptyList<MobileTalk.Item>(), items)
        assertNull(call(Tool.AskAgent("Is it tested on staging?")))
    }

    // Questions and news

    @Test fun oneQuestionAtATime() {
        assertNull(call(Tool.AskAgent("Is it tested?")))
        assertEquals(listOf("Is it tested?"), chat.sent)
        assertEquals(listOf(MobileTalk.Asked("Asked Claude: “Is it tested?”")), items)
        deliver(1, MobileTalkDelivery.Delivered)
        assertEquals(Outcome.Asked, result(1))
        assertEquals(Outcome.Error("still waiting for the first answer"), call(Tool.AskAgent("And the phones?")))

        chat.add(MobileTalkContext.Message(true, now, "Not yet.\nI can test it."))
        deliver(1, MobileTalkDelivery.Done("Not yet.\nI can test it."))
        assertEquals(MobileTalk.News("Claude answered: Not yet."), items.last())
        assertEquals("it knows the chat before it hears the news", listOf(MobileTalkRequest.Context(chat.context.about()),
            MobileTalkRequest.Tell("[Claude answered] Not yet.\nI can test it.")), link.sent.takeLast(2))
        assertEquals(now, talk.knownUpTo)
        assertNull(call(Tool.AskAgent("And the phones?")))
    }

    @Test fun theTurnsEndIsToldOnce() {
        call(Tool.ShowMessage("Test a restore."))
        user(1, "Yes")
        call(Tool.SendMessage)
        // Taken and done between two looks.
        deliver(1, MobileTalkDelivery.Done("x".repeat(5_000)))
        assertEquals(Outcome.Sent, result(calls))
        assertEquals(listOf("[Claude finished] " + "x".repeat(4_000)), told)
        assertEquals(MobileTalk.News("Claude finished"), items.last())
        talk.refresh()
        assertEquals(1, told.size)
    }

    @Test fun anApprovalIsNews() {
        // One from before the talk stands in the context.
        chat.approvals = setOf("approval-0")
        talk = talk()
        talk.start("en-US")
        link.heard(MadeUpLink.started)
        talk.refresh()
        assertEquals(emptyList<String>(), told)
        chat.approvals = setOf("approval-0", "approval-1")
        talk.refresh()
        talk.refresh()
        assertEquals(listOf("[Claude waits for an approval on the card.]"), told)
        chat.approvals = emptySet()
        talk.refresh()
        chat.approvals = setOf("approval-2")
        talk.refresh()
        assertEquals(2, told.size)
    }

    @Test fun newsInTheChatIsKnownOnceNoTurnRuns() {
        chat.hasNews = false
        chat.add(MobileTalkContext.Message(false, now, "Typed by the user"))
        talk.tick()
        assertEquals(emptyList<MobileTalkRequest>(), link.sent)
        chat.hasNews = true
        talk.tick()
        talk.tick()
        assertEquals(listOf(MobileTalkRequest.Context(chat.context.about())), link.sent)
    }

    // The canvas

    private val box = """[{"do":"add","x":100}]"""
    private fun draw(call: String, changes: String = box) = link.heard(MobileTalkReply.Draw(call, changes))
    private fun drawn(call: String) = link.heard(MobileTalkReply.Call(call, Tool.Draw))
    private val drawings get() = items.filterIsInstance<MobileTalk.Drawing>()

    @Test fun itSeesTheCanvasOnceTheOwnerOpensItOrItAsks() {
        val known = MobileTalkRequest.Context(chat.context.about(), canvas = true)
        assertEquals(Outcome.Canvas(MadeUpCanvas.SEEN), call(Tool.SeeCanvas))
        assertEquals(known, link.sent.first())
        talk.usesCanvas()
        call(Tool.SeeCanvas)
        assertEquals("said once", 1, link.sent.count { it == known })
        chat.add(MobileTalkContext.Message(true, now, "New."))
        talk.tick()
        assertEquals(MobileTalkRequest.Context(chat.context.about(), canvas = true), link.sent.last())

        val link = MadeUpLink()
        val talk = talk(MadeUpVoice(), link)
        talk.start("en-US")
        talk.usesCanvas()
        assertEquals(MobileTalkRequest.Context(chat.context.about(), canvas = true), link.sent.last())
        talk.end()
        talk.usesCanvas()
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
        canvas.refuses = true
        assertEquals(Outcome.Error("The canvas can’t be read."), call(Tool.SeeCanvas))
    }

    @Test fun drawingIsASignOfLife() {
        now += 59_000
        talk.tick()
        talk.usesCanvas()
        now += 59_000
        talk.tick()
        assertEquals(emptyList<String>(), told)
    }

    @Test fun aDrawingComesInPiecesAndHasAnEnd() {
        ai(0, "Look.")
        draw("draw-1")
        assertEquals(listOf(MobileTalk.Voice("Look."), MobileTalk.Drawing()), items)
        assertEquals(Activity.DRAWING, talk.activity)
        user(1, "Good.")
        draw("draw-1", "[null,[]]")
        canvas.drawn = 6
        canvas.leftOut = 1
        drawn("draw-1")
        assertEquals(listOf(Outcome.Drew(6, 1)), link.results)
        assertEquals(listOf(MobileTalk.Voice("Look."), MobileTalk.Drawing(true, 6, 1), MobileTalk.User("Good.")), items)
        assertEquals(Activity.LISTENING, talk.activity)
        assertEquals(listOf(box, "[null,[]]", "finish"), canvas.did)
        assertEquals("nothing was drawn for this one", Outcome.Drew(0, 0), call(Tool.Draw))

        // The next one starts before the end of the last.
        draw("draw-2")
        draw("draw-3")
        assertEquals(listOf(MobileTalk.Drawing(true, 6, 1), MobileTalk.Drawing(true, 6, 1), MobileTalk.Drawing()), drawings)
    }

    @Test fun anInterruptedDrawingEndsByItself() {
        canvas.drawn = 2
        draw("draw-1")
        now += 4_000
        talk.tick()
        draw("draw-1")
        now += 4_000
        talk.tick()
        assertEquals(listOf(MobileTalk.Drawing()), items)
        now += 1_000
        talk.tick()
        talk.tick()
        assertEquals(listOf(MobileTalk.Drawing(true, 2)), items)
        assertEquals(1, canvas.did.count { it == "finish" })
        assertEquals(emptyList<MobileTalkRequest>(), link.sent)
        // It was only slow.
        draw("draw-1")
        assertEquals(listOf(MobileTalk.Drawing(false, 2)), items)
        drawn("draw-1")
        assertEquals(listOf(Outcome.Drew(4, 0)), link.results)

        draw("draw-2")
        talk.end()
        assertEquals(MobileTalk.Drawing(true, 2), items.last())
        val did = canvas.did.size
        draw("draw-2")
        drawn("draw-2")
        call(Tool.SeeCanvas)
        assertEquals("it is over", did, canvas.did.size)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
    }

    /** The Station waits for them. */
    @Test fun aDrawingsLateLastCallGetsItsCounts() {
        canvas.drawn = 2
        canvas.leftOut = 1
        draw("draw-1")
        now += 6_000
        talk.tick()
        assertEquals(listOf(MobileTalk.Drawing(true, 2, 1)), items)
        drawn("draw-1")
        assertEquals(listOf(Outcome.Drew(2, 1)), link.results)
        assertEquals(1, canvas.did.count { it == "finish" })
    }

    @Test fun flutterAnswersAMomentLater() {
        val waiting = mutableListOf<() -> Unit>()
        canvas.waiting = waiting
        canvas.drawn = 3
        draw("draw-1")
        now += 6_000
        repeat(2) { talk.tick() }
        assertEquals(1, canvas.did.count { it == "finish" })
        draw("draw-2")
        drawn("draw-2")
        assertNull(call(Tool.SeeCanvas))
        waiting.forEach { it() }
        assertEquals(listOf(Outcome.Drew(3, 0), Outcome.Canvas(MadeUpCanvas.SEEN)), link.results)
        assertEquals(listOf(MobileTalk.Drawing(true, 3), MobileTalk.Drawing(true, 3)), items)
        // Or once it is over.
        waiting.clear()
        call(Tool.SeeCanvas)
        talk.end()
        waiting.forEach { it() }
        assertEquals(2, link.results.size)
    }

    @Test fun theCardTakesTheCanvasAlong() {
        talk = talk(scope = CoroutineScope(Dispatchers.Unconfined))
        talk.start("en-US")
        link.heard(MadeUpLink.started)
        call(Tool.ShowMessage("Add this drawing.", canvas = true))
        assertEquals(true, talk.openCard?.hasCanvas)
        user(1, "Yes")
        call(Tool.ShowMessage("Add this drawing.", canvas = true))
        assertNull(call(Tool.SendMessage))
        assertEquals(MobileTalk.Card("Add this drawing.", CardState.Sending, hasCanvas = true), items.first())
        deliver(9, MobileTalkDelivery.Delivered)
        assertEquals(Outcome.Sent, result(calls))
        assertEquals(listOf("send Add this drawing."), canvas.did)
        assertEquals(emptyList<String>(), chat.sent)

        // Left out, it is an ordinary message that needs a new yes.
        call(Tool.ShowMessage("Another.", canvas = true))
        user(2, "Yes")
        talk.leaveOutCanvas()
        assertEquals(Outcome.Error("not confirmed"), call(Tool.SendMessage))
        user(3, "Send it")
        call(Tool.SendMessage)
        assertEquals(listOf("Another."), chat.sent)

        canvas.refuses = true
        call(Tool.ShowMessage("A third.", canvas = true))
        talk.edit("A third one.")
        talk.sendCard()
        assertEquals("it can be tried again", MobileTalk.Card("A third one.", CardState.Open, hasCanvas = true), talk.openCard)
        assertEquals(MobileTalk.Trouble("Genie is offline."), items.last())
        assertEquals("[The message couldn’t be sent to Claude.] Genie is offline.", told.last())
    }

    // Earlier discussions

    @Test fun theUserLoadsEarlierRounds() {
        val rounds = (1..20).map { MobileTalkRound("Question $it", "Answer $it") }
        talk.remember(rounds.takeLast(10))
        assertEquals(10, talk.remembered.size)
        assertEquals(10, talk.presentation["remembers"])
        talk.remember(rounds)
        assertEquals(2, link.sent.size)
        val (about, canvas) = link.sent[1] as MobileTalkRequest.Context
        assertFalse(canvas)
        assertTrue(about, "- The user: Question 1\n  You: Answer 1\n" in about && "Question 20" in about)

        // They stay known when the chat goes on.
        chat.add(MobileTalkContext.Message(true, now, "New."))
        talk.tick()
        val later = (link.sent[2] as MobileTalkRequest.Context).about
        assertTrue(later, "Question 20" in later && later.endsWith("New."))
        talk.end()
        talk.remember(emptyList())
        assertEquals(20, talk.remembered.size)
    }

    // Another chat

    private val later = Later()
    private val chats = MadeUpChats()

    private fun startWithOthers() {
        talk.end()
        chat = MadeUpChat()
        talk = talk(scope = CoroutineScope(later), chats = chats)
        link.sent.clear()
        talk.start("en-US")
        link.heard(MadeUpLink.started)
    }
    private fun speaks(speaking: Boolean) =
        chunks(mapOf("object" to "message.state", "state" to if (speaking) "speaking" else "listening")).forEach { voice.received(2, it) }

    @Test fun itKnowsTheOtherChats() {
        startWithOthers()
        val start = link.sent[0] as MobileTalkRequest.Start
        assertEquals(listOf("Atem", "Vox", "Vox"), start.names)
        assertTrue(start.about, start.about.contains("\n\nOther chats the user can switch to:\n- Atem, Codex on Truck\n- Vox, Claude on Genie" +
            "\n- Vox, Claude on Genie (2)\n\n["))
        assertEquals(Outcome.Error("No other chat has this name. There are: Atem, Codex on Truck; Vox, Claude on Genie; " +
            "Vox, Claude on Genie (2)"), call(Tool.SwitchChat("Portal")))
        assertEquals(Outcome.Error("More than one chat has this name. Ask which one, and use its line."), call(Tool.SwitchChat("ｖox")))
        assertEquals(emptyList<String>(), chats.opened)
    }

    @Test fun switchingByVoice() {
        startWithOthers()
        call(Tool.AskAgent("Is it tested?"))
        deliver(1, MobileTalkDelivery.Delivered)
        call(Tool.ShowMessage("Run the tests."))
        draw("draw-1")
        link.sent.clear()
        assertNull(call(Tool.SwitchChat(" atem ")))
        later.settle()
        assertEquals(listOf("atem"), chats.opened)
        assertEquals("Codex", talk.agent)
        assertEquals("Atem", talk.chatName)
        assertEquals("Claude", talk.presentation["firstAgent"])
        val context = link.sent[0] as MobileTalkRequest.Context
        assertEquals(Outcome.Switched("Atem", context.about), (link.sent[1] as MobileTalkRequest.Result).result)
        assertTrue(context.about.startsWith("Agent: Codex\nChat: Atem\n"))
        assertFalse(context.canvas)
        assertEquals(listOf(MobileTalk.Drawing(true), MobileTalk.Trouble("The message for Claude wasn’t sent."),
            MobileTalk.Switched("Atem", "Codex", 60_000)), items.takeLast(3))
        assertNull(talk.openCard)
        assertEquals("the first chat's drawing ends there", listOf(box, "finish"), canvas.did)
        assertEquals(emptyList<String>(), chats.canvas.did)

        // The next one goes to Codex, and Claude's answer still comes.
        assertNull("Claude's answer doesn't hold it up", call(Tool.AskAgent("What waits?")))
        assertEquals(listOf("What waits?"), chats.atem.sent)
        assertEquals(listOf("Is it tested?"), chat.sent)
        link.sent.clear()
        deliver(1, MobileTalkDelivery.Done("Not yet."))
        assertEquals(listOf(MobileTalkRequest.Tell("[Claude in Portal answered] Not yet.")), link.sent)
        assertEquals(MobileTalk.News("Claude in Portal answered: Not yet."), items.last())

        // What is new there is known, and what the first chat knew stays as it was.
        chats.atem.add(MobileTalkContext.Message(true, now, "New."))
        talk.tick()
        assertTrue(MobileTalk.Switched("Atem", "Codex", now) in items)
        assertEquals(60_000L, talk.knownUpTo)
    }

    @Test fun theOwnerAllowsEachRepoOnce() {
        startWithOthers()
        link.sent.clear()
        assertNull(call(Tool.SwitchChat("Vox, Claude on Genie (2)")))
        later.settle()
        assertEquals(Outcome.Error("The user has to press Allow for Vox first. News tells you when they did."), result(calls))
        assertEquals(listOf(MobileTalk.Allow("Vox")), items)
        assertEquals("Portal", talk.chatName)
        talk.allowChat(false)
        assertEquals(emptyList<MobileTalk.Item>(), items)
        assertEquals(listOf("[The user pressed Not now. This is still about Portal.]"), told)
        talk.allowChat(true)
        later.settle()
        assertEquals("nothing waits for a yes", emptyList<String>(), chats.opened)

        link.sent.clear()
        call(Tool.SwitchChat("Vox, Claude on Genie (2)"))
        call(Tool.SwitchChat("Vox, Claude on Genie"))
        assertEquals(1, link.sent.size)
        assertEquals(Outcome.Error("Another switch came after this one."), result(calls - 1))
        later.settle()
        assertEquals("only the newest", listOf(MobileTalk.Allow("Vox")), items)
        talk.allowChat(true)
        later.settle()
        assertEquals(listOf("vox"), chats.opened)
        assertEquals(listOf(MobileTalk.Switched("Vox", "Codex", 60_000)), items)
        assertTrue(link.sent[link.sent.size - 2] is MobileTalkRequest.Context)
        assertEquals("it knows the chat before it hears the news", "[This is about Vox now.]", told.last())
    }

    /** Also when its page is open and gets new messages. */
    @Test fun nothingOfAChatIsSaidBeforeTheYes() {
        startWithOthers()
        chats.atem.context = chats.atem.context.copy(messages = listOf(MobileTalkContext.Message(true, now, "A secret of Vox.")))
        call(Tool.SwitchChat("Vox, Claude on Genie"))
        later.settle()
        repeat(3) {
            now += 1_000
            chats.atem.add(MobileTalkContext.Message(true, now, "Another secret of Vox."))
            talk.refresh()
            talk.tick()
        }
        talk.allowChat(false)
        talk.tick()
        assertFalse(link.sent.any { "secret" in it.json.toString() })
    }

    @Test fun aChatThatOpensSlowlyIsNews() {
        startWithOthers()
        var slow = CompletableDeferred<Unit>().also { chats.slow = it }
        link.sent.clear()
        call(Tool.SwitchChat("Atem"))
        later.settle()
        now += 9_000
        talk.tick()
        assertEquals(emptyList<MobileTalkRequest>(), link.sent)
        now += 1_000
        talk.tick()
        assertEquals(Outcome.Error("Atem isn’t open yet. You’ll get news when it is."), result(calls))
        slow.complete(Unit)
        later.settle()
        assertEquals("Atem", talk.chatName)
        assertEquals(listOf("[This is about Atem now.]"), told)

        slow = CompletableDeferred<Unit>().also { chats.slow = it }
        chats.atem.refuses = true
        call(Tool.SwitchChat("Atem"))
        later.settle()
        now += 10_000
        talk.tick()
        slow.complete(Unit)
        later.settle()
        assertEquals("[Atem couldn’t be opened. This is still about Atem.] Genie is offline.", told.last())
    }

    @Test fun switchingByHandIsSilent() {
        startWithOthers()
        call(Tool.ShowMessage("Run the tests."))
        talk.sendCard()
        deliver(1, MobileTalkDelivery.Delivered)
        link.sent.clear()
        talk.go(chats.others[0])
        later.settle()
        assertEquals(1, link.sent.size)
        assertTrue(link.sent[0] is MobileTalkRequest.Context)
        assertEquals(MobileTalk.Card("Run the tests.", CardState.Sent, agent = "Claude"), items.first())

        talk.go(chats.others[1])
        later.settle()
        assertEquals(MobileTalk.Allow("Vox"), items.last())
        talk.allowChat(false)
        assertEquals(emptyList<String>(), told)

        chats.atem.refuses = true
        talk.go(chats.others[0])
        later.settle()
        assertEquals(MobileTalk.Trouble("Genie is offline."), items.last())
        talk.end()
        talk.go(chats.others[0])
        later.settle()
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
    }

    @Test fun aSwitchThatTheEndOvertakes() {
        startWithOthers()
        val slow = CompletableDeferred<Unit>().also { chats.slow = it }
        call(Tool.SwitchChat("Atem"))
        later.settle()
        talk.end()
        slow.complete(Unit)
        later.settle()
        assertEquals("Portal", talk.chatName)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
    }

    @Test fun theRestOfADrawingIsNotForTheNextChat() {
        startWithOthers()
        canvas.drawn = 2
        draw("draw-1")
        talk.go(chats.others[0])
        later.settle()
        draw("draw-1")
        assertEquals("one change and the end", listOf(box, "finish"), canvas.did)
        assertEquals(emptyList<String>(), chats.canvas.did)
        assertEquals(listOf(MobileTalk.Drawing(true, 2)), drawings)
        drawn("draw-1")
        assertEquals(Outcome.Drew(2, 0), link.results.last())

        draw("draw-2")
        assertEquals(listOf(box), chats.canvas.did)
        assertEquals(MobileTalk.Drawing(), drawings.last())
    }

    @Test fun aFailedCanvasMessageDoesNotGoToTheNextChat() {
        startWithOthers()
        canvas.refuses = true
        call(Tool.ShowMessage("Add this.", canvas = true))
        talk.sendCard()
        talk.go(chats.others[0])
        later.settle()
        assertNull(talk.openCard)
        assertFalse(items.any { it is MobileTalk.Card })
        assertEquals(emptyList<String>(), chats.atem.sent)
    }

    // Hanging up

    @Test fun itHangsUpAfterTheGoodbye() {
        talk.mute(true)
        call(Tool.ShowMessage("Run the tests."))
        assertEquals(Outcome.Leaving, call(Tool.HangUp))
        assertEquals("also muted, and with an open card", Activity.ENDING, talk.activity)
        speaks(false)
        assertFalse("the goodbye is still to come", talk.isOver)
        now += 1_000
        talk.tick()
        speaks(true)
        now += 6_000
        talk.tick()
        assertFalse(talk.isOver)
        speaks(false)
        assertEquals("as with End", MobileTalk.State.Over(""), talk.state)
        assertEquals(MobileTalkRequest.Stop, link.sent.last())
        assertEquals("leave", voice.did.last())
    }

    @Test fun itHangsUpWithoutAGoodbyeAndWithOneThatNeverEnds() {
        call(Tool.HangUp)
        now += 2_000
        talk.tick()
        assertFalse(talk.isOver)
        now += 1_000
        talk.tick()
        assertTrue(talk.isOver)

        startWithOthers()
        speaks(true)
        call(Tool.HangUp)
        now += 5_000
        talk.tick()
        call(Tool.HangUp)
        now += 4_000
        talk.tick()
        assertFalse(talk.isOver)
        now += 1_000
        talk.tick()
        assertTrue(talk.isOver)
    }

    // For the phones' panel

    @Test fun whatThePanelIsGivenOfASwitch() {
        startWithOthers()
        call(Tool.ShowMessage("Run the tests."))
        talk.sendCard()
        deliver(1, MobileTalkDelivery.Delivered)
        talk.go(chats.others[0])
        later.settle()
        call(Tool.SwitchChat("Vox, Claude on Genie"))
        later.settle()
        call(Tool.HangUp)
        assertEquals(plain(JSONObject(javaClass.getResource("/talk-switch.json")!!.readText())), plain(JSONObject(talk.presentation)))
    }

    @Test fun whatThePanelIsGivenOfACanvas() {
        canvas.drawn = 6
        canvas.leftOut = 1
        draw("draw-1")
        drawn("draw-1")
        call(Tool.ShowMessage("Add this drawing.", canvas = true))
        draw("draw-2")
        assertEquals(plain(JSONObject(javaClass.getResource("/talk-canvas.json")!!.readText())), plain(JSONObject(talk.presentation)))
    }

    @Test fun whatThePanelIsGiven() {
        val starting = talk(MadeUpVoice(), MadeUpLink())
        starting.start("en-US")
        shows(0, starting)
        starting.end()

        ai(0, "What do you want to talk about?")
        user(1, "Is it tested?")
        call(Tool.AskAgent("Is it tested?"))
        deliver(1, MobileTalkDelivery.Done("Not yet."))
        link.heard(MobileTalkReply.Error("ai_unavailable"))
        call(Tool.ShowMessage("Run the tests."))
        talk.sendCard()
        call(Tool.ShowMessage("Test a restore."))
        shows(1, talk)
        talk.edit("/clear")
        assertEquals("A message can’t start with / or !", ((talk.presentation["entries"] as List<*>).last() as Map<*, *>)["problem"])
        talk.edit("Test a restore.")
        talk.sendCard()
        deliver(2, MobileTalkDelivery.Delivered)
        deliver(3, MobileTalkDelivery.Failed("Another device controls this agent."))
        talk.mute(true)
        shows(2, talk)

        val quiet = talk()
        quiet.start("en-US")
        link.heard(MadeUpLink.started)
        repeat(2) { now += 60_000; quiet.tick() }
        shows(3, quiet)
    }

    @Test fun thePanelHearsOfEachChange() {
        var changes = 0
        val link = MadeUpLink()
        val voice = MadeUpVoice()
        val talk = MobileTalk(chat, canvas, alone, voice, link, noClock, { now }) { changes++ }
        talk.start("en-US")
        fun changed(what: () -> Unit) = changes.let { before -> what(); changes > before }
        assertTrue(changed { link.heard(MadeUpLink.started) })
        assertTrue(changed { said("user", 1, "Is it tested?").forEach { voice.received(2, it) } })
        assertFalse("the same words again", changed { said("user", 1, "Is it tested?").forEach { voice.received(2, it) } })
        assertTrue(changed { talk.mute(true) })
        assertTrue(changed { talk.end() })
    }
}

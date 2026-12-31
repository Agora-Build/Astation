package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalk.Activity
import build.agora.astation_mobile.MobileTalk.CardState
import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import kotlin.coroutines.CoroutineContext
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
    override var received: (ByteArray) -> Unit = {}
    override var failed: (String) -> Unit = {}
    val did = mutableListOf<String>()
    override fun join(started: MobileTalkReply.Started) { did += "join ${started.channel}" }
    override fun setMuted(muted: Boolean) { did += if (muted) "mute" else "unmute" }
    override fun leave() { did += "leave" }
}

internal class MadeUpLink : MobileTalkLink {
    override var heard: (MobileTalkReply) -> Unit = {}
    val sent = mutableListOf<MobileTalkRequest>()
    override fun start(about: String, agent: String, chat: String, language: String) {
        sent += MobileTalkRequest.Start(about, agent, chat, language)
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

/** A clock that doesn't run: the tests call `tick`. */
internal val noClock = CoroutineScope(object : CoroutineDispatcher() {
    override fun dispatch(context: CoroutineContext, block: Runnable) {}
})

/** The twin of `RemoteTalkTests`. */
class MobileTalkTest {
    private class MadeUpChat : MobileTalkChat {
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

    private var now = 1_000_000_000L
    private val voice = MadeUpVoice()
    private val link = MadeUpLink()
    private val chat = MadeUpChat()
    private var canvas = MadeUpCanvas()
    private var talk = talk()
    private var calls = 0

    private fun talk(voice: MobileTalkVoice = this.voice, link: MobileTalkLink = this.link, scope: CoroutineScope = noClock) =
        MobileTalk(chat, canvas, voice, link, scope, { now })

    @Before fun start() {
        talk.start("en-US")
        link.heard(MadeUpLink.started)
        link.sent.clear()
    }
    @After fun end() = talk.end()

    private fun user(turn: Int, text: String) = said("user", turn, text).forEach(voice.received)
    private fun ai(turn: Int, text: String) = said("assistant", turn, text).forEach(voice.received)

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
        chunks(mapOf("object" to "message.state", "state" to "speaking")).forEach(voice.received)
        assertEquals(Activity.SPEAKING, talk.activity)
        talk.mute(true)
        assertEquals(Activity.MUTED, talk.activity)
        talk.mute(false)
        assertEquals(Activity.SPEAKING, talk.activity)
        chunks(mapOf("object" to "message.state", "state" to "listening")).forEach(voice.received)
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

    // For the phones' panel

    private fun plain(value: Any?): Any? = when (value) {
        is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
        is JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
        is Number -> value.toLong()
        else -> value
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
        val states = JSONArray(javaClass.getResource("/talk-state.json")!!.readText())
        fun shows(state: Int, talk: MobileTalk) = assertEquals(plain(states.get(state)), plain(JSONObject(talk.presentation)))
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
        val talk = MobileTalk(chat, canvas, voice, link, noClock, { now }) { changes++ }
        talk.start("en-US")
        fun changed(what: () -> Unit) = changes.let { before -> what(); changes > before }
        assertTrue(changed { link.heard(MadeUpLink.started) })
        assertTrue(changed { said("user", 1, "Is it tested?").forEach(voice.received) })
        assertFalse("the same words again", changed { said("user", 1, "Is it tested?").forEach(voice.received) })
        assertTrue(changed { talk.mute(true) })
        assertTrue(changed { talk.end() })
    }
}

package build.agora.astation_mobile

import kotlin.properties.Delegates
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What carries both voices: Agora's channel, with the microphone. */
internal interface MobileTalkVoice {
    /** The channel's data stream. */
    var received: (ByteArray) -> Unit
    /** It can't go on, and why. */
    var failed: (String) -> Unit
    fun join(started: MobileTalkReply.Started)
    fun setMuted(muted: Boolean)
    fun leave()
}

/** The agent's chat, as this phone has it. */
internal interface MobileTalkChat {
    val context: MobileTalkContext
    /** No turn runs, and the chat has something that [context] didn't have when it was read last. */
    val hasNews: Boolean
    /** The approvals that wait on their cards. */
    val approvals: Set<String>
    /** Sends it like a message of the user's, who can try it again or cancel it there. Answers its ID. */
    fun send(text: String): String
    fun delivery(message: String): MobileTalkDelivery
}

/** The chat's canvas, which Flutter has. What is drawn on it stays there after the discussion. */
internal interface MobileTalkCanvas {
    /** What the voice AI sees of it: the JSON object that answers its call. Null when Flutter doesn't say. */
    fun see(then: (String?) -> Unit)
    /** Draws the voice AI's changes at once, a JSON array. */
    fun draw(changes: String)
    /** All of a drawing has come. How many changes were drawn since the last time, and how many didn't fit. */
    fun finish(then: (drawn: Int, leftOut: Int) -> Unit)
    /** Sends the text with the canvas, as [MobileTalkChat.send] does without. */
    suspend fun send(text: String): String
}

internal sealed interface MobileTalkDelivery {
    data object Sending : MobileTalkDelivery
    data class Failed(val reason: String) : MobileTalkDelivery
    data object Delivered : MobileTalkDelivery
    /** The agent's turn has ended, with its last message. */
    data class Done(val last: String) : MobileTalkDelivery
    /** Cancelled in the chat. */
    data object Withdrawn : MobileTalkDelivery
}

internal interface MobileTalkLink {
    var heard: (MobileTalkReply) -> Unit
    fun start(about: String, agent: String, chat: String, language: String, names: List<String>)
    fun send(request: MobileTalkRequest)
    fun stop()
}

/** A real-time discussion about one agent's work. The voice AI talks only with the user. What it wants to tell the
 * agent goes through here, and the user's yes is checked here. The twin of the Mac's and the iPhone's `RemoteTalk`. */
internal class MobileTalk(private var chat: MobileTalkChat, private var canvas: MobileTalkCanvas, private val chats: MobileTalkChats,
    private val voice: MobileTalkVoice, private val link: MobileTalkLink,
    private val scope: CoroutineScope, private val now: () -> Long = System::currentTimeMillis,
    /** Something that shows did. */
    private val changed: () -> Unit = {}) {
    sealed interface State {
        data object Starting : State
        data object On : State
        data class Over(val why: String) : State
    }
    enum class Activity { STARTING, LISTENING, SPEAKING, DRAWING, ASKING, CONFIRMING, MUTED, ENDING }

    sealed interface Item
    data class User(val text: String) : Item
    data class Voice(val text: String) : Item
    /** [hasCanvas]: the canvas goes along. [agent]: who it was for, once the discussion is about another chat. */
    data class Card(val text: String, val state: CardState, val hasCanvas: Boolean = false, val agent: String? = null) : Item
    /** Something the voice AI draws on the canvas. */
    data class Drawing(val isDone: Boolean = false, val drawn: Int = 0, val leftOut: Int = 0) : Item
    /** Lines. */
    data class Asked(val text: String) : Item
    data class News(val text: String) : Item
    data class Trouble(val text: String) : Item
    /** The user's yes is needed before the voice AI reads this chat. */
    data class Allow(val chat: String) : Item
    /** It is about this chat from here on, which the voice AI knows up to then. */
    data class Switched(val chat: String, val agent: String, val upTo: Long?) : Item

    sealed interface CardState {
        data object Open : CardState
        data object Sending : CardState
        data object Sent : CardState
        /** It stands in the chat, with Try Again. */
        data class Failed(val problem: String) : CardState
    }
    data class Entry(val id: Int, val item: Item)

    /** Something of the discussion's that went to the agent. */
    private data class Sent(val chat: MobileTalkChat,
        /** Claude in Portal: its name once the discussion is about another chat. */
        val agent: String, val message: String, val entry: Int, val isQuestion: Boolean,
        /** The tool call that waits for the host's answer, and until when. */
        val call: Pair<String, Long>?, val byHand: Boolean = false, val delivery: MobileTalkDelivery = MobileTalkDelivery.Sending)

    var state: State by shown(State.Starting)
        private set
    var entries: List<Entry> by shown(emptyList())
        private set
    var isMuted by shown(false)
        private set
    /** When the newest message is from that the voice AI knows of. */
    var knownUpTo: Long? by shown(null)
        private set
    var startedAt: Long? by shown(null)
        private set
    /** What it knows of earlier discussions, oldest first. */
    var remembered: List<MobileTalkRound> by shown(emptyList())
        private set
    private var isSpeaking by shown(false)
    private var sent: List<Sent> by shown(emptyList())

    var agent by shown(chat.context.agent)
        private set
    /** Atem. The chat's name. */
    var chatName by shown(chat.context.chat)
        private set
    private val firstAgent = agent
    private val words = MobileTalkWords()
    private val turns = mutableMapOf<Int, Int>()
    private val answers = mutableMapOf<Int, Int>()
    private var next = 0
    private var newestTurn = -1
    /** The user's turns up to here were before the card's words, so they aren't a yes to them. */
    private var beforeCard = -1
    private var lastWords = 0L
    /** The voice has asked whether the user is still there. */
    private var wasAsked = false
    private var known = ""
    private var approvals = emptySet<String>()
    /** The voice AI may see the canvas: the user opened it, or it asked for it. */
    private var sees = false
    /** The newest drawing's call, its entry, and when its last change came. */
    private var drawing: Triple<String, Int, Long>? = null
    /** The call of a drawing that was under way at a switch. The rest of it isn't for the next chat's canvas. */
    private var cutOff: String? = null
    /** The chat that waits for the user's yes, and whether the voice AI asked for it. */
    private var asksFor: Pair<MobileTalkOther, Boolean>? = null
    /** Only the newest switch counts. */
    private var switches = 0
    /** Its tool call, its chat, and until when the answer waits. */
    private var opening: Triple<String, String, Long>? = null
    /** Since when the voice says goodbye. */
    private var leaving: Long? by shown(null)
    private var clock: Job? = null

    private fun <T> shown(first: T) = Delegates.observable(first) { _, before, after -> if (before != after) changed() }

    val isOver get() = state is State.Over
    val activity get() = when {
        state == State.Starting -> Activity.STARTING
        leaving != null -> Activity.ENDING
        isMuted -> Activity.MUTED
        isDrawing -> Activity.DRAWING
        isSpeaking -> Activity.SPEAKING
        openCard != null -> Activity.CONFIRMING
        isAsking -> Activity.ASKING
        else -> Activity.LISTENING
    }

    // Its beginning and end

    fun start(language: String) {
        val context = context
        known = context.about()
        knownUpTo = context.latest
        approvals = chat.approvals
        link.heard = ::heard
        voice.received = ::received
        voice.failed = ::end
        link.start(known, agent, context.chat, language, chats.others.map { it.chat })
    }

    /** [why] is for an end the user didn't ask for. */
    fun end(why: String = "") {
        if (isOver) return
        endDrawing()
        state = State.Over(why)
        isSpeaking = false
        clock?.cancel()
        link.stop()
        voice.leave()
    }

    fun mute(muted: Boolean) {
        if (state != State.On) return
        isMuted = muted
        voice.setMuted(muted)
        isHere()
    }

    /** The user loaded these rounds of earlier discussions, oldest first, with those loaded before. The newest that fit count. */
    fun remember(rounds: List<MobileTalkRound>) {
        if (state != State.On) return
        isHere()
        remembered = MobileTalkRound.fitting(rounds)
        known = context.about()
        link.send(MobileTalkRequest.Context(known, sees))
    }

    private fun heard(reply: MobileTalkReply) {
        if (isOver) return
        when (reply) {
            is MobileTalkReply.Started -> {
                state = State.On
                startedAt = now()
                lastWords = now()
                clock = scope.launch { while (true) { delay(1_000); tick() } }
                // It may fail at once, which ends this and the clock.
                voice.join(reply)
            }
            MobileTalkReply.Resumed -> Unit
            is MobileTalkReply.Call -> carryOut(reply.tool, reply.id)
            is MobileTalkReply.Draw -> draw(reply.changes, reply.call)
            is MobileTalkReply.Ended -> end(ending(reply.reason))
            is MobileTalkReply.Error ->
                if (state == State.Starting) end(problem(reply.code))
                else if (reply.code == "ai_unavailable") add(Trouble("The voice AI couldn’t answer."))
        }
    }

    fun tick() {
        if (state != State.On) return
        leaving?.let { if (now() - it >= if (isSpeaking) GOODBYE else GOODBYE_START) return end() }
        for (item in sent) {
            val (call, until) = item.call ?: continue
            if (until > now()) continue
            replace(item.copy(call = null))
            answer(call, MobileTalkRequest.Outcome.Error("${name(item)}’s host hasn’t taken it yet. You’ll get news when it has."))
        }
        opening?.let { (_, chat, until) -> if (until <= now()) settle("$chat isn’t open yet. You’ll get news when it is.") }
        drawing?.let { (_, _, last) -> if (now() - last >= DRAWING_TIME) endDrawing() }
        refresh()
        share()
        val silence = now() - lastWords
        if (wasAsked) {
            if (silence >= QUIET_AFTER_ASKING) end(ending("quiet"))
        } else if (silence >= QUIET) {
            wasAsked = true
            lastWords = now()
            tell("[The user has been quiet]")
        }
    }

    /** The user's hand counts like a word. */
    private fun isHere() {
        wasAsked = false
        lastWords = now()
    }

    // Words

    private fun received(data: ByteArray) {
        if (state != State.On) return
        when (val event = words.add(data)) {
            is MobileTalkWords.Speaking -> {
                // It has said goodbye.
                if (leaving != null && isSpeaking && !event.speaking) return end()
                isSpeaking = event.speaking
            }
            is MobileTalkWords.Words ->
                if (event.byUser) {
                    newestTurn = maxOf(newestTurn, event.turn)
                    // "Yes, I'm here" isn't a yes to the card.
                    if (wasAsked) { wasAsked = false; beforeCard = newestTurn }
                    say(User(event.text), event.turn, turns)
                } else say(Voice(event.text), event.turn, answers)
            null -> Unit
        }
    }

    private fun say(item: Item, turn: Int, said: MutableMap<Int, Int>) {
        val there = said[turn]
        if (there == null) said[turn] = add(item)
        // The voice says its last words again every second.
        else if (entries.none { it.id == there && it.item != item }) return
        else put(there, item)
        lastWords = now()
    }

    private fun add(item: Item): Int {
        entries = entries + Entry(next, item)
        return next++
    }

    private fun put(entry: Int, item: Item) { entries = entries.map { if (it.id == entry) Entry(entry, item) else it } }

    private fun remove(entry: Int) { entries = entries.filter { it.id != entry } }

    // The card

    private val openEntry get() = entries.lastOrNull { (it.item as? Card)?.state == CardState.Open }
    val openCard get() = openEntry?.item as? Card

    /** The user's own words for the card, who then says yes to those. */
    fun edit(text: String? = null) {
        val entry = openEntry ?: return
        isHere()
        beforeCard = newestTurn
        if (text != null) put(entry.id, (entry.item as Card).copy(text = text))
    }

    /** The card's message goes without the canvas. */
    fun leaveOutCanvas() {
        val entry = openEntry ?: return
        isHere()
        beforeCard = newestTurn
        put(entry.id, (entry.item as Card).copy(hasCanvas = false))
    }

    fun sendCard() {
        val entry = openEntry ?: return
        if (state != State.On) return
        isHere()
        send(entry, null)?.let { tell("$failure $it") }
    }

    fun dropCard() {
        remove((openEntry ?: return).id)
        isHere()
        tell("[The user pressed Not now. The message isn’t sent.]")
    }

    /** Why it wasn't sent. */
    private fun send(entry: Entry, call: String?): String? {
        val card = entry.item as Card
        val text = card.text.trim()
        problemWith(text)?.let { return it }
        val sending = card.copy(text = text, state = CardState.Sending)
        val chat = chat
        val agent = "$agent in $chatName"
        fun went(message: String, call: Pair<String, Long>?) {
            sent = sent + Sent(chat, agent, message, entry.id, isQuestion = false, call = call, byHand = call == null)
            refresh()
        }
        fun refused(error: Exception) = reason(error).also { add(Trouble(it)) }
        if (!card.hasCanvas) {
            val message = try { chat.send(text) } catch (error: Exception) { return refused(error) }
            put(entry.id, sending)
            went(message, waiting(call))
            return null
        }
        put(entry.id, sending)
        val waiting = waiting(call)
        val canvas = canvas
        scope.launch {
            val message = try { canvas.send(text) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                // An open card goes to the chat the discussion is about now.
                if (chat === this@MobileTalk.chat) put(entry.id, sending.copy(state = CardState.Open)) else remove(entry.id)
                val reason = refused(error)
                return@launch if (call != null) fail(call, reason) else tell("$failure $reason")
            }
            went(message, waiting)
        }
        return null
    }

    private fun reason(error: Exception) = error.message ?: "This chat can’t be sent to right now."

    // Tools

    private val isAsking get() = sent.any { it.isQuestion && it.chat === chat &&
        (it.delivery == MobileTalkDelivery.Sending || it.delivery == MobileTalkDelivery.Delivered) }

    private fun carryOut(tool: MobileTalkReply.Tool, call: String) {
        when (tool) {
            is MobileTalkReply.Tool.ShowMessage -> {
                problemWith(tool.text)?.let { return fail(call, it) }
                show(tool.text.trim(), tool.canvas)
                answer(call, MobileTalkRequest.Outcome.Shown)
            }
            MobileTalkReply.Tool.SendMessage -> {
                val entry = openEntry ?: return fail(call, "no card")
                if (newestTurn <= beforeCard) return fail(call, "not confirmed")
                send(entry, call)?.let { fail(call, it) }
            }
            is MobileTalkReply.Tool.AskAgent -> {
                val question = tool.question.trim()
                if (isAsking) return fail(call, "still waiting for the first answer")
                problemWith(question)?.let { return fail(call, it) }
                val message = try { chat.send(question) } catch (error: Exception) { return fail(call, reason(error)) }
                sent = sent + Sent(chat, "$agent in $chatName", message, add(Asked("Asked $agent: “$question”")), isQuestion = true, call = waiting(call))
                refresh()
            }
            MobileTalkReply.Tool.SeeCanvas -> {
                letSee()
                canvas.see { seen ->
                    if (!isOver) if (seen != null) answer(call, MobileTalkRequest.Outcome.Canvas(seen)) else fail(call, "The canvas can’t be read.")
                }
            }
            MobileTalkReply.Tool.Draw ->
                if (drawing?.first == call) endDrawing { if (!isOver) answer(call, MobileTalkRequest.Outcome.Drew(it.drawn, it.leftOut)) }
                else answer(call, MobileTalkRequest.Outcome.Drew(0, 0))
            is MobileTalkReply.Tool.SwitchChat -> {
                val others = chats.others
                val fitting = others.named(tool.chat)
                when (fitting.size) {
                    1 -> go(fitting[0], call = call, byVoice = true)
                    0 -> fail(call, "No other chat has this name. There are: ${others.lines.joinToString("; ")}")
                    else -> fail(call, "More than one chat has this name. Ask which one, and use its line.")
                }
            }
            MobileTalkReply.Tool.HangUp -> {
                answer(call, MobileTalkRequest.Outcome.Leaving)
                if (leaving == null) leaving = now()
            }
            MobileTalkReply.Tool.Unknown -> fail(call, "unknown tool")
        }
    }

    private fun show(text: String, hasCanvas: Boolean) {
        // The same words again are still what the user said yes to.
        if (openCard?.text == text && openCard?.hasCanvas == hasCanvas) return
        openEntry?.let { remove(it.id) }
        beforeCard = newestTurn
        add(Card(text, CardState.Open, hasCanvas))
    }

    // Another chat

    /** The user picked it. */
    fun go(to: MobileTalkOther) {
        if (state != State.On) return
        isHere()
        go(to, call = null, byVoice = false)
    }

    /** The user's answer to the question whether the voice AI may read the chat. */
    fun allowChat(allowed: Boolean) {
        val (other, byVoice) = asksFor ?: return
        if (state != State.On) return
        isHere()
        dropQuestion()
        if (allowed) go(other, allowed = true, call = null, byVoice = byVoice)
        else if (byVoice) tell("[The user pressed Not now. This is still about $chatName.]")
    }

    private fun dropQuestion() {
        asksFor = null
        entries = entries.filter { it.item !is Allow }
    }

    private fun go(other: MobileTalkOther, allowed: Boolean = false, call: String?, byVoice: Boolean) {
        dropQuestion()
        settle("Another switch came after this one.")
        opening = call?.let { Triple(it, other.chat, now() + ANSWER_TIME) }
        val switch = ++switches
        scope.launch {
            val opened = try { chats.open(other, allowed) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                if (state != State.On || switches != switch) return@launch
                val reason = (error as? AgentRequestRefused)?.message ?: "${other.chat} couldn’t be opened. Try again."
                add(Trouble(reason))
                if (!settle(reason) && byVoice) tell("[${other.chat} couldn’t be opened. This is still about $chatName.] $reason")
                return@launch
            }
            if (state != State.On || switches != switch) return@launch
            if (opened != null) return@launch use(opened.chat, opened.canvas, byVoice)
            asksFor = other to byVoice
            add(Allow(other.chat))
            settle("The user has to press Allow for ${other.chat} first. News tells you when they did.")
        }
    }

    /** Answers the switch's call, if it still waits. */
    private fun settle(problem: String): Boolean {
        val (call) = opening ?: return false
        opening = null
        fail(call, problem)
        return true
    }

    private fun use(chat: MobileTalkChat, canvas: MobileTalkCanvas, byVoice: Boolean) {
        openEntry?.let {
            remove(it.id)
            add(Trouble("The message for $agent wasn’t sent."))
        }
        entries = entries.map { (id, item) -> Entry(id, if (item is Card) item.copy(agent = item.agent ?: agent) else item) }
        endDrawing()
        this.chat = chat
        this.canvas = canvas
        cutOff = drawing?.first
        // Its canvas isn't open yet.
        sees = false
        approvals = chat.approvals
        beforeCard = newestTurn
        val context = context
        agent = context.agent
        chatName = context.chat
        known = context.about()
        add(Switched(chatName, agent, context.latest))
        // Agora has it from the next answer on, the result is for this one.
        link.send(MobileTalkRequest.Context(known, sees))
        val call = opening?.first
        opening = null
        if (call != null) answer(call, MobileTalkRequest.Outcome.Switched(chatName, context.about(MOST_SWITCHED)))
        else if (byVoice) tell("[This is about $chatName now.]")
    }

    /** Of an agent the discussion may have left. */
    private fun name(item: Sent) = if (item.chat === chat) agent else item.agent

    // The canvas

    /** The user opened the canvas, or drew on it. */
    fun usesCanvas() {
        if (isOver) return
        isHere()
        letSee()
    }

    private fun letSee() {
        if (sees) return
        sees = true
        link.send(MobileTalkRequest.Context(known, canvas = true))
    }

    private fun drawingAt(entry: Int) = entries.find { it.id == entry }?.item as? Drawing
    private val isDrawing get() = drawing?.let { drawingAt(it.second) }?.isDone == false

    private fun draw(changes: String, call: String) {
        if (state != State.On || call == cutOff) return
        var entry = drawing?.takeIf { it.first == call }?.second
        if (entry == null) {
            endDrawing()
            entry = add(Drawing())
        }
        drawing = Triple(call, entry, now())
        // It goes on after a pause that looked like its end.
        drawingAt(entry)?.let { put(entry, it.copy(isDone = false)) }
        canvas.draw(changes)
    }

    private fun endDrawing(then: (Drawing) -> Unit = {}) {
        val entry = drawing?.second ?: return
        val item = drawingAt(entry) ?: return
        if (item.isDone) return then(item)
        put(entry, item.copy(isDone = true))
        canvas.finish { drawn, leftOut ->
            val now = drawingAt(entry) ?: return@finish
            val done = now.copy(drawn = now.drawn + drawn, leftOut = now.leftOut + leftOut)
            put(entry, done)
            then(done)
        }
    }

    private fun waiting(call: String?) = call?.let { it to now() + ANSWER_TIME }

    private fun answer(call: String, result: MobileTalkRequest.Outcome) = link.send(MobileTalkRequest.Result(call, result))

    private fun fail(call: String, reason: String) = answer(call, MobileTalkRequest.Outcome.Error(reason))

    private fun tell(text: String) = link.send(MobileTalkRequest.Tell(text))

    private val failure get() = "[The message couldn’t be sent to $agent.]"

    // News from the chat

    /** The app calls it when something of the chat has changed, so that the voice AI doesn't wait for the next second. */
    fun refresh() {
        if (state != State.On) return
        // By the agent's name: from the chat it is about, whether a question was answered, and the last message.
        val ended = linkedMapOf<String, Triple<Boolean, Boolean, String>>()
        for (item in sent) {
            val delivery = item.chat.delivery(item.message)
            val agent = name(item)
            if (delivery == item.delivery) continue
            var call = item.call
            when (delivery) {
                MobileTalkDelivery.Sending -> mark(item, CardState.Sending)
                is MobileTalkDelivery.Failed -> {
                    mark(item, CardState.Failed(delivery.reason))
                    if (call != null) fail(call.first, delivery.reason) else tell("[The message couldn’t be sent to $agent.] ${delivery.reason}")
                    call = null
                }
                MobileTalkDelivery.Withdrawn -> {
                    remove(item.entry)
                    if (call != null) fail(call.first, "The user cancelled it.") else tell("[The user cancelled the message to $agent.]")
                }
                MobileTalkDelivery.Delivered, is MobileTalkDelivery.Done -> {
                    if (item.delivery != MobileTalkDelivery.Delivered) {
                        mark(item, CardState.Sent)
                        if (call != null) answer(call.first, if (item.isQuestion) MobileTalkRequest.Outcome.Asked else MobileTalkRequest.Outcome.Sent)
                        else tell(if (item.byHand && item.delivery == MobileTalkDelivery.Sending) "[The user pressed Send. $agent has the message.]"
                            else "[$agent has the message now.]")
                        call = null
                    }
                    if (delivery is MobileTalkDelivery.Done) {
                        val earlier = ended.remove(agent)
                        ended[agent] = Triple(item.chat === chat, item.isQuestion || earlier?.second == true, delivery.last)
                        val line = MobileTalkContext.line(delivery.last, 160)
                        add(News(when {
                            !item.isQuestion -> "$agent finished"
                            line.isEmpty() -> "$agent answered"
                            else -> "$agent answered: $line"
                        }))
                    }
                }
            }
            if (delivery == MobileTalkDelivery.Withdrawn || delivery is MobileTalkDelivery.Done) sent = sent.filter { it.entry != item.entry }
            else replace(item.copy(call = call, delivery = delivery))
        }
        for ((agent, end) in ended) {
            val (isCurrent, question, last) = end
            if (isCurrent) share()
            tell("[$agent ${if (question) "answered" else "finished"}] ${last.first(MOST_TOLD)}")
        }
        val waiting = chat.approvals
        if (!approvals.containsAll(waiting)) tell("[$agent waits for an approval on the card.]")
        approvals = waiting
    }

    private fun replace(item: Sent) { sent = sent.map { if (it.entry == item.entry) item else it } }

    /** What happened to the card. */
    private fun mark(item: Sent, state: CardState) {
        val card = entries.find { it.id == item.entry }?.item as? Card ?: return
        put(item.entry, card.copy(state = state))
    }

    /** What the voice AI knows, again, once the chat has something new and no turn runs. */
    private fun share() {
        if (!chat.hasNews) return
        val context = context
        val about = context.about()
        if (about == known) return
        known = about
        val switched = entries.lastOrNull { it.item is Switched }
        if (switched != null) put(switched.id, Switched(chatName, agent, context.latest)) else knownUpTo = context.latest
        link.send(MobileTalkRequest.Context(about, sees))
    }

    /** The chat as it is now, with those the user can switch to. */
    private val context get() = chat.context.copy(others = chats.others.lines, earlier = remembered)

    /** What the panel shows of it, as `talk-state.json`, `talk-canvas.json` and `talk-switch.json` in the shared tests
     * have it. */
    val presentation: Map<String, Any> get() = buildMap {
        put("agent", agent)
        put("firstAgent", firstAgent)
        put("state", when (state) { State.Starting -> "starting"; State.On -> "on"; is State.Over -> "over" })
        (state as? State.Over)?.let { put("why", it.why) }
        put("activity", activity.name.lowercase())
        put("muted", isMuted)
        startedAt?.let { put("startedAt", it) }
        knownUpTo?.let { put("knownUpTo", it) }
        if (remembered.isNotEmpty()) put("remembers", remembered.size)
        put("entries", this@MobileTalk.entries.map { (id, item) ->
            when (item) {
                is User -> mapOf("id" to id, "kind" to "user", "text" to item.text)
                is Voice -> mapOf("id" to id, "kind" to "voice", "text" to item.text)
                is Asked -> mapOf("id" to id, "kind" to "asked", "text" to item.text)
                is News -> mapOf("id" to id, "kind" to "news", "text" to item.text)
                is Trouble -> mapOf("id" to id, "kind" to "trouble", "text" to item.text)
                is Drawing -> mapOf("id" to id, "kind" to "drawing", "state" to if (item.isDone) "done" else "drawing", "drawn" to item.drawn,
                    "leftOut" to item.leftOut)
                is Allow -> mapOf("id" to id, "kind" to "allow", "chat" to item.chat)
                is Switched -> mapOf("id" to id, "kind" to "switched", "chat" to item.chat, "agent" to item.agent) +
                    (item.upTo?.let { mapOf("knownUpTo" to it) } ?: emptyMap())
                is Card -> mapOf("id" to id, "kind" to "card", "text" to item.text) +
                    (item.agent?.let { mapOf("agent" to it) } ?: emptyMap()) +
                    (if (item.hasCanvas) mapOf("canvas" to true) else emptyMap()) + when (val state = item.state) {
                    CardState.Open -> mapOf("state" to "open") + (problemWith(item.text)?.let { mapOf("problem" to it) } ?: emptyMap())
                    CardState.Sending -> mapOf("state" to "sending")
                    CardState.Sent -> mapOf("state" to "sent")
                    is CardState.Failed -> mapOf("state" to "failed", "problem" to state.problem)
                }
            }
        })
    }

    companion object {
        /** So long without a word, and the voice asks whether the user is still there. */
        private const val QUIET = 60_000L
        /** So long without an answer to that, and the discussion ends. */
        private const val QUIET_AFTER_ASKING = 20_000L
        /** The Station waits 15 seconds for a call's result. */
        private const val ANSWER_TIME = 10_000L
        private const val MOST_TOLD = 4_000
        /** An interrupted drawing has no end. So long without a change, and it counts as done. */
        private const val DRAWING_TIME = 5_000L
        /** So long the voice has to begin its goodbye, and to finish it. */
        private const val GOODBYE_START = 3_000L
        private const val GOODBYE = 10_000L
        /** Of a new chat in a call's result, where JSON makes it longer. */
        private const val MOST_SWITCHED = 24 * 1024

        /** Why this can't go to the agent as a message. */
        fun problemWith(text: String): String? = when {
            text.isBlank() -> "The message is empty."
            // Those are commands for the agent, some of them for a shell.
            text.trimStart().first() in setOf('/', '!') -> "A message can’t start with / or !"
            text.trim().toByteArray().size > 32_768 -> "The message is too long."
            else -> null
        }

        // Its words for an end

        fun ending(reason: String) = when (reason) {
            "stopped" -> ""
            "quiet" -> "The discussion ended because it was quiet."
            "time_limit" -> "A discussion ends after 30 minutes. Start another one to go on."
            "replaced" -> "Another discussion started on your account, so this one ended."
            "lost" -> "The connection to your Station was lost."
            else -> "The voice AI left the discussion."
        }

        fun problem(code: String) = when (code) {
            "talk_not_set_up" -> "Voice isn’t set up on your Station yet."
            "talk_daily_limit" -> "You’ve used today’s discussions. Try again tomorrow."
            "sign_in_required" -> "Sign in to Agora.Build again."
            "agora_refused" -> "Agora’s live voice didn’t start. Try again."
            "unreachable" -> "Your Station can’t be reached. Try again."
            else -> "The discussion couldn’t start. Try again."
        }
    }
}

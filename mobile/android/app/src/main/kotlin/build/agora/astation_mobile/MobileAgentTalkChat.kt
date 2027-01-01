package build.agora.astation_mobile

/** What a discussion needs of the connection to its agent's host. */
internal interface MobileTalkHost : MobileChatFileHost {
    fun canSend(target: MobileChatTarget): Boolean
    /** What the agent does, while it runs. */
    fun activity(target: MobileChatTarget): String?
    fun chat(target: MobileChatTarget): MobileAgentChat?
    /** The IDs of the approvals that wait. */
    fun approvals(target: MobileChatTarget): Set<String>
}

/** The open agent's chat, as a discussion about it reads it and sends to it. The twin of `AgentTalkChat`. [about] has the
 * names; [connection] is another one after a lost connection. */
internal class MobileAgentTalkChat(private val target: MobileChatTarget, private val about: MobileTalkContext,
    private val sender: MobileChatFileSender, private val now: () -> Long = System::currentTimeMillis,
    private val connection: () -> MobileTalkHost?) : MobileTalkChat {
    private data class Look(val conversation: String, val sequence: Long)
    private var seen: Pair<Look, Long>? = null
    private var read: Look? = null
    private val sent = mutableSetOf<String>()

    private val chat get() = connection()?.chat(target)
    private val MobileAgentChat.look get() = Look(conversation, sequence)

    override val context: MobileTalkContext get() {
        val chat = chat
        read = chat?.look
        return about.copy(messages = chat?.said?.mapNotNull(::discussed).orEmpty(), status = when {
            approvals.isNotEmpty() -> "Waiting for an approval"
            else -> connection()?.activity(target)?.replaceFirstChar(Char::uppercase) ?: "Stopped"
        })
    }

    override val approvals get() = connection()?.approvals(target).orEmpty()

    override val hasNews get() = settled() != null && seen?.first != read

    override fun send(text: String) = send(text, emptyList())

    /** With the chat's canvas. */
    fun send(text: String, files: List<MobileChatFile>): String {
        val host = connection()?.takeIf { it.canSend(target) } ?: throw AgentRequestRefused(REFUSED)
        return sender.send(text, files, target, host, discussed = true).also(sent::add)
    }

    override fun delivery(message: String): MobileTalkDelivery {
        sender.messages.find { it.id == message }?.let {
            return when (val state = it.state) {
                MobileChatFileSender.State.Sending -> MobileTalkDelivery.Sending
                MobileChatFileSender.State.Held -> MobileTalkDelivery.Failed("Another device controls this agent.")
                MobileChatFileSender.State.Menu -> MobileTalkDelivery.Failed("The agent has a menu open.")
                is MobileChatFileSender.State.Failed -> MobileTalkDelivery.Failed(state.reason)
                is MobileChatFileSender.State.Back -> state.why?.let(MobileTalkDelivery::Failed) ?: MobileTalkDelivery.Withdrawn
                MobileChatFileSender.State.Sent, MobileChatFileSender.State.Queued -> MobileTalkDelivery.Delivered
            }
        }
        val request = sender.discussed[message]?.takeIf { message in sent } ?: return MobileTalkDelivery.Withdrawn
        val messages = settled()?.said ?: return MobileTalkDelivery.Delivered
        val asked = messages.indexOfLast { it.request == request }
        if (asked < 0) return MobileTalkDelivery.Delivered
        // One sent into a running turn can have no turn of its own, and shares that turn's answer. A later prompt's isn't for it.
        val (said, prompts) = messages.drop(asked + 1).partition { it.fromAgent }
        val answers = said.filter { it.written.isNotEmpty() }
        val later = prompts.map { it.turn }
        val answer = answers.lastOrNull { it.turn == messages[asked].turn } ?: answers.lastOrNull { it.turn !in later }
        if (answer != null) return MobileTalkDelivery.Done(answer.written)
        // Stopped before it said anything.
        return if (stillFor(10_000)) MobileTalkDelivery.Done("") else MobileTalkDelivery.Delivered
    }

    /** The chat, once no turn runs and nothing has come for a second: the turn's end can be known before its last message. */
    private fun settled(): MobileAgentChat? {
        val chat = chat?.takeIf { it.isWhole && connection()?.activity(target) == "ready" }
        if (chat == null) { seen = null; return null }
        if (seen?.first != chat.look) seen = chat.look to now()
        return chat.takeIf { stillFor(1_000) }
    }

    private fun stillFor(time: Long) = seen?.let { now() - it.second >= time } == true

    /** Without what approvals ask, and without what was run in the agent's terminal and printed there. */
    private fun discussed(message: MobileAgentChat.Said) =
        MobileTalkContext.Message(message.fromAgent, message.at, message.written, message.tools, message.files.map { it.name })
            .takeIf { it.text.isNotEmpty() || it.tools.isNotEmpty() || it.files.isNotEmpty() }

    companion object { const val REFUSED = "This chat can’t be sent to right now." }
}

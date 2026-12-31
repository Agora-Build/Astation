package build.agora.astation_mobile

/** The chats of a host that this phone follows: the open one, and those a running discussion is or was about, whose answers
 * it waits for. */
internal class MobileFollowedChats(private val isDiscussed: (MobileAgentChat) -> Boolean) {
    var open: MobileAgentChat? = null
        private set
    private var left = emptyList<MobileAgentChat>()
    val all get() = listOfNotNull(open) + left

    fun open(chat: MobileAgentChat) {
        // Opened again, it is read afresh.
        val again = open?.session == chat.session
        leave()
        // The host has each session's chat open once.
        val kept = left.find { it.session == chat.session }
        if (kept != null) left -= kept
        if (kept != null && !again && kept.process == chat.process && kept.isWhole) { open = kept; return }
        kept?.close()
        open = chat
        chat.open()
    }

    /** A discussion's, which another one hides or whose connection is a new one. */
    fun follow(chat: MobileAgentChat) {
        left += chat
        chat.open()
    }

    fun leave() {
        val chat = open ?: return
        open = null
        if (isDiscussed(chat)) left += chat else chat.close()
    }

    /** The discussion is over. */
    fun forgetDiscussed() {
        // A connection that can't send it is ending.
        for (chat in left) runCatching { chat.close() }
        left = emptyList()
    }

    /** Only those that still [run] stay. Whether the open one went. */
    fun keep(run: (MobileAgentChat) -> Boolean): Boolean {
        left = left.filter(run)
        val went = open?.let(run) == false
        if (went) open = null
        return went
    }

    /** The connection is gone, or begins anew. */
    fun clear() { open = null; left = emptyList() }

    fun find(target: MobileChatTarget) = all.find { it.session == target.session && it.process == target.process }
}

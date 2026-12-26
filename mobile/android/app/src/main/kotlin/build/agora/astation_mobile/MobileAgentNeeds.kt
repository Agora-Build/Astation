package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.WelcomeInfo

/** A whole `message_publish` for this host. */
internal fun WelcomeInfo.messagePublish(id: String, message: JSONObject): String = JSONObject().put("type", "session").put("data",
    JSONObject().put("v", 1).put("op", "message_publish").put("id", id).put("host", JSONObject().put("account_id", accountId)
        .put("atem_device_id", atemDeviceId).put("host_trust_gen", hostTrustGen.toLong())).put("message", message)).toString()

/**
 * What a host's agents wrote to the people in Astation, for something that has no name yet (Atem messages-and-tasks.md
 * §4.3): from its activity list, with the text that a manager's `message_query` gives, or, with no channel open, from the
 * Station's hint, with the start of the text. A message waits until a person's message goes to its session after it, a day
 * passed or its session ended. Kept across the host's channels.
 */
internal class MobileAgentNeeds(private val now: () -> Long = System::currentTimeMillis) {
    data class Need(val id: String, val session: String, val project: String?, val createdAt: Long, val text: String)

    private class Message(val session: String, val project: String?, val createdAt: Long)

    private val messages = mutableMapOf<String, Message>()
    private val texts = mutableMapOf<String, String>()
    /** How a hinted message starts, until its text is read. */
    private val starts = mutableMapOf<String, String>()
    /** When the latest message from a person to each session was made. An entry's `seq` moves with its status, so it says
     * nothing about that. */
    private val answered = mutableMapOf<String, Long>()

    fun take(entry: ActivityEntry) {
        if (entry.kind != ItemKind.MESSAGE) return
        when (val to = entry.to) {
            ActivityTo.Astation -> entry.from.session?.let {
                if (entry.status == ItemStatus.CANCELLED) messages.remove(entry.id)
                else messages[entry.id] = Message(it, entry.projectId, entry.createdAt.toLong())
            }
            is ActivityTo.Host -> if (entry.from.sender.startsWith("member:"))
                for (session in to.sessions) answered(session, entry.createdAt.toLong())
        }
    }

    /** The Station may give the same hint again. One from the owner's terminal asks nothing. */
    fun hinted(message: MobileAstationMessage) {
        val session = message.fromSession ?: return
        messages.getOrPut(message.messageId) { Message(session, null, message.createdAt.toLong()) }
        if (message.text.isNotBlank()) starts[message.messageId] = message.text
    }

    private fun answered(session: String, at: Long) { answered[session] = maxOf(answered[session] ?: 0, at) }

    /** Those whose text isn't read yet. */
    fun unread(): List<String> = waiting().keys.filter { it !in texts }

    fun read(id: String, text: String) { texts[id] = text }

    /** This phone's reply went. */
    fun replied(id: String) { messages.remove(id)?.let { answered(it.session, it.createdAt + 1) } }

    /** Only [sessions] still run. */
    fun keep(sessions: Set<String>) { messages.values.retainAll { it.session in sessions } }

    /** Oldest first. */
    fun open(): List<Need> = waiting().mapNotNull { (id, message) ->
        (texts[id] ?: starts[id])?.let { Need(id, message.session, message.project, message.createdAt, it) }
    }.sortedBy { it.createdAt }

    private fun waiting() = messages.filterValues {
        now() - it.createdAt < DAY_MS && (answered[it.session] ?: 0) <= it.createdAt
    }

    companion object { const val DAY_MS = 86_400_000L }
}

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
 * §4.3): from its activity list, with the text that a manager's `message_query` gives. A message waits until a person's
 * message goes to its session after it, or a day passed. It lasts as long as its channel.
 */
internal class MobileAgentNeeds(private val now: () -> Long) {
    data class Need(val id: String, val session: String, val project: String?, val createdAt: Long, val text: String)

    private val entries = mutableMapOf<String, ActivityEntry>()
    private val texts = mutableMapOf<String, String>()
    /** When the latest message from a person to each session was made. An entry's `seq` moves with its status, so it says
     * nothing about that. */
    private val answered = mutableMapOf<String, ULong>()

    fun take(entry: ActivityEntry) {
        if (entry.kind != ItemKind.MESSAGE) return
        when (val to = entry.to) {
            ActivityTo.Astation -> if (entry.from.session != null) entries[entry.id] = entry
            is ActivityTo.Host -> if (entry.from.sender.startsWith("member:"))
                for (session in to.sessions) answered[session] = maxOf(answered[session] ?: 0uL, entry.createdAt)
        }
    }

    /** Those whose text isn't read yet. */
    fun unread(): List<String> = waiting().filter { it.id !in texts }.map { it.id }

    fun read(id: String, text: String) { texts[id] = text }

    /** This phone's reply went. */
    fun replied(id: String) { entries.remove(id) }

    /** Oldest first. */
    fun open(): List<Need> = waiting().mapNotNull { entry ->
        texts[entry.id]?.let { Need(entry.id, requireNotNull(entry.from.session), entry.projectId, entry.createdAt.toLong(), it) }
    }.sortedBy { it.createdAt }

    private fun waiting() = entries.values.filter { entry ->
        entry.status != ItemStatus.CANCELLED && now() - entry.createdAt.toLong() < DAY_MS &&
            (answered[entry.from.session] ?: 0uL) <= entry.createdAt
    }

    companion object { const val DAY_MS = 86_400_000L }
}

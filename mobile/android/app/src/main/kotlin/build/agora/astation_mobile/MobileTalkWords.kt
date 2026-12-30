package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import org.json.JSONException
import org.json.JSONObject

/** What Agora's voice sends the app over the channel's data stream: the words of both, and what the voice does. A
 * message comes in parts, `id|part|total|base64`, of JSON. The twin of `RemoteTalkWords`. */
internal class MobileTalkWords {
    sealed interface Event
    /** All of a turn's words so far, in place of the ones before. */
    data class Words(val byUser: Boolean, val turn: Int, val text: String) : Event
    data class Speaking(val speaking: Boolean) : Event

    /** The parts by the message's ID, the oldest first. */
    private val waiting = linkedMapOf<String, MutableMap<Int, String>>()
    /** When the newest words of each turn were sent. */
    private val newest = mutableMapOf<Pair<Boolean, Int>, Long>()

    fun add(data: ByteArray): Event? {
        val said = try { JSONObject(Base64.decode(whole(data) ?: return null, Base64.NO_WRAP).decodeToString()) }
            catch (_: IllegalArgumentException) { return null } catch (_: JSONException) { return null }
        val byUser = when (said.opt("object")) {
            "user.transcription" -> true
            "assistant.transcription" -> false
            "message.state" -> return (said.opt("state") as? String)?.let { Speaking(it == "speaking") }
            else -> return null
        }
        // Until something is recognised, a turn's words are empty.
        val turn = (said.opt("turn_id") as? Number)?.toInt() ?: return null
        val text = (said.opt("text") as? String)?.trim()?.ifEmpty { null } ?: return null
        // Agora takes the app's own news as something the user said. It isn't, nor is it a yes.
        if (byUser && text.startsWith("[")) return null
        val last = newest[byUser to turn] ?: 0
        val sent = (said.opt("send_ts") as? Number)?.toLong() ?: last
        if (sent < last) return null
        newest[byUser to turn] = sent
        return Words(byUser, turn, text)
    }

    /** The message this part completes. */
    private fun whole(data: ByteArray): String? {
        val fields = data.decodeToString().split('|', limit = 4)
        if (fields.size != 4) return null
        val part = fields[1].toIntOrNull() ?: return null
        val total = fields[2].toIntOrNull() ?: return null
        if (total !in 1..256 || part !in 1..total) return null
        val id = fields[0]
        // A message with a lost part never gets complete, so only the newest few wait.
        if (id !in waiting && waiting.size == MOST_WAITING) waiting.remove(waiting.keys.first())
        val parts = waiting.getOrPut(id) { mutableMapOf() }
        parts[part] = fields[3]
        if (parts.size != total) return null
        waiting.remove(id)
        return (1..total).joinToString("") { parts[it].orEmpty() }
    }

    private companion object { const val MOST_WAITING = 8 }
}

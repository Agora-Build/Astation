package build.agora.astation_mobile

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** What the voice AI knows of an agent: the newest part of its chat. No terminal output, no approvals and nothing of
 * the credentials, vaults and memory. The twin of the Mac's and the iPhone's `RemoteTalkContext`. */
internal data class MobileTalkContext(val agent: String, val chat: String, val repo: String?, val host: String?, val status: String,
    /** Oldest first. */
    val messages: List<Message>,
    /** The lines of the chats the user can switch to. */
    val others: List<String> = emptyList(),
    /** Of earlier discussions, oldest first. */
    val earlier: List<MobileTalkRound> = emptyList()) {
    /** [files] are their names; of what a tool is about, the first line is used. */
    data class Message(val fromAgent: Boolean, val at: Long?, val text: String, val tools: List<Tool> = emptyList(),
        val files: List<String> = emptyList())
    data class Tool(val name: String, val about: String)

    val latest get() = messages.lastOrNull()?.at

    /** The newest messages that fit, in reading order. */
    fun about(limit: Int = LIMIT, zone: TimeZone = TimeZone.getDefault()): String {
        var facts = listOf("Agent" to agent, "Chat" to chat, "Repo" to repo, "Host" to host, "Status" to status)
            .mapNotNull { (name, value) -> value?.let { "$name: ${line(it, 200)}" } }.joinToString("\n")
        if (others.isNotEmpty()) facts += "\n\nOther chats the user can switch to:" + others.take(40).joinToString("") { "\n- " + line(it, 200) }
        if (earlier.isNotEmpty()) facts += "\n\nWhat was said in earlier discussions, which the user loaded:" + earlier.joinToString("") { it.line }
        val time = SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US).apply { timeZone = zone }
        val kept = mutableListOf<String>()
        var room = limit - size(facts) - size(LEFT_OUT)
        var all = true
        for (message in messages.asReversed()) {
            val text = "\n\n" + written(message, time)
            if (size(text) > room) {
                // The newest one always comes along, if only its start.
                if (kept.isEmpty()) kept += cut(text, room - 3) + "…"
                all = false
                break
            }
            room -= size(text)
            kept += text
        }
        return cut(facts + (if (all) "" else LEFT_OUT) + kept.asReversed().joinToString(""), limit)
    }

    private fun written(message: Message, time: SimpleDateFormat): String {
        val who = (if (message.fromAgent) agent else "The user") + (message.at?.let { ", " + time.format(Date(it)) } ?: "")
        return (listOf("[$who]", message.text) + message.tools.map { "Tool ${line(it.name, 60)}: ${line(it.about, 200)}" } +
            message.files.map { "File: " + line(it, 200) }).filter { it.isNotEmpty() }.joinToString("\n")
    }

    companion object {
        /** The Station's limit, in bytes. */
        const val LIMIT = 48 * 1024
        private const val LEFT_OUT = "\n\n(Earlier messages are left out.)"

        private fun size(text: String) = text.toByteArray().size

        /** [text]'s first line with words. */
        fun line(text: String, most: Int): String {
            val line = text.lineSequence().firstOrNull { it.isNotEmpty() }.orEmpty()
            return line.first(most).let { if (it.length < line.length) "$it…" else it }
        }

        /** At most [most] bytes, whole characters. */
        private fun cut(text: String, most: Int): String {
            if (size(text) <= most) return text
            var used = 0
            var end = 0
            while (end < text.length) {
                val next = text.codePointAt(end)
                used += when { next < 0x80 -> 1; next < 0x800 -> 2; next < 0x10000 -> 3; else -> 4 }
                if (used > most) break
                end += Character.charCount(next)
            }
            return text.substring(0, end)
        }
    }
}

/** What the user said in an earlier discussion, and what the voice AI said until they spoke again. */
internal data class MobileTalkRound(val user: String, val voice: String) {
    val line get() = "\n- The user: ${flat(user)}\n  You: ${flat(voice)}"

    companion object {
        /** The newest of them that fit beside the chat. */
        fun fitting(rounds: List<MobileTalkRound>): List<MobileTalkRound> {
            var room = MobileTalkContext.LIMIT / 4
            return rounds.takeLastWhile { room -= it.line.toByteArray().size; room >= 0 }
        }

        private val newlines = Regex("[\\n\\r\\u000B\\u000C\\u0085\\u2028\\u2029]+")
        /** A character as people see it, as Swift counts them. */
        private val character = Regex("\\X")

        private fun flat(text: String): String {
            val line = text.split(newlines).filter { it.isNotEmpty() }.joinToString(" ")
            val rest = if (line.length > 600) character.findAll(line).drop(600).firstOrNull() else null
            return if (rest == null) line else line.substring(0, rest.range.first) + "…"
        }
    }
}

/** Its first [most] characters. */
internal fun String.first(most: Int) = if (codePointCount(0, length) <= most) this else substring(0, offsetByCodePoints(0, most))

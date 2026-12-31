package build.agora.astation_mobile

/** What somebody wrote in a message, without what Atem and Claude Code put around it. The twin of `AgentChatWire.written`
 * and what it uses; the phones' pages have `ChatMessage.withoutNotes`. */
internal object MobileChatText {
    private val header = Regex("""^\[atem ([0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4})] Atem task """ +
        """[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12} / workflow \S+ from [^\s,]+""")
    private val terminal = Regex("""\s*<bash-(input|stdout|stderr)>([\s\S]*?)(?:</bash-\1>|\z)""")
    private val notes = Regex(
        """^<(system-reminder|task-notification|agent-message|local-command-(?:caveat|stdout|stderr)|command-(?:name|message|args|contents))\b[^>\n]*>""" +
            // Atem may have cut a long one short.
            """([\s\S]*?)(?:</\1>|\z)""" +
            """|^\[Image: (?:original|source)[^\n]*]$|^</?pasted_content[^>\n]*>$""", RegexOption.MULTILINE)

    fun written(byUser: Boolean, text: String) = (if (byUser) task(text) ?: withoutNotes(text) else withoutCanvas(text)).trim()

    /** The words of a task that Atem framed for the agent (host-work prompt framing v1). */
    private fun task(text: String): String? {
        val lines = text.split("\n")
        val tag = "[atem ${(header.find(lines.first()) ?: return null).groupValues[1]}]"
        val begin = Regex("^" + Regex.escape(tag) + """ begin prompt \(\d+ bytes?\)$""")
        val start = lines.indexOfFirst(begin::matches)
        val end = lines.drop(start + 1).indexOf("$tag end prompt")
        if (start < 0 || end < 0) return null
        return lines.subList(start + 1, start + 1 + end).joinToString("\n", transform = ::unescape)
    }

    /** Atem puts a `|` before a line that looks like a tag. Its fold also catches look-alike letters; one this misses keeps its `|`. */
    private fun unescape(line: String): String {
        if (!line.startsWith("|")) return line
        val probe = line.trimStart('|').trimStart().lowercase()
        return if (probe.startsWith("[atem") || probe.startsWith("[atern")) line.drop(1) else line
    }

    private fun withoutNotes(text: String): String {
        var start = 0
        // What was run in the agent's terminal, and printed there.
        while (true) start = (terminal.matchAt(text, start) ?: break).range.last + 1
        return text.substring(start).replace(notes, "")
    }

    private val fence = Regex("""^\s*(`{3,}|~{3,})(.*)$""")

    /** What the agent says besides its code blocks for the canvas. The twin of `withoutCanvas` in `canvas_blocks.dart`. */
    private fun withoutCanvas(text: String): String {
        if (!text.contains("canvas")) return text
        val parts = mutableListOf(mutableListOf<String>())
        var open: String? = null
        var inCanvas = false
        for (line in text.split("\n")) {
            val (marks, after) = fence.find(line.trimEnd())?.destructured?.let { (marks, after) -> marks to after.trim() } ?: (null to "")
            val opens = open == null && marks != null && '`' !in after
            val closes = open != null && marks?.startsWith(open) == true && after.isEmpty()
            if (opens) {
                open = marks
                inCanvas = after.split(Regex("\\s")).first() == "canvas"
                if (inCanvas) parts += mutableListOf<String>()
            }
            if (!inCanvas) parts.last() += line
            if (closes) { open = null; inCanvas = false }
        }
        if (parts.size == 1) return text
        return parts.map { it.joinToString("\n").trim() }.filter { it.isNotEmpty() }.joinToString("\n\n").ifEmpty { "Drew on the canvas" }
    }
}

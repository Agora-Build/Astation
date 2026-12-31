package build.agora.astation_mobile

import java.text.Normalizer

/** Another chat a discussion can go on with: "Atem", "Claude on Genie". */
internal data class MobileTalkOther(val id: String, val chat: String, val about: String)

/** The user's other running agents. */
internal interface MobileTalkChats {
    data class Opened(val chat: MobileTalkChat, val canvas: MobileTalkCanvas)

    /** Without the one it is about. */
    val others: List<MobileTalkOther>
    /** Shows the chat on the screen too, and has read it. Null: the voice AI may not read its repo yet, and nothing was
     * opened. [allowed] is the user's yes to that, which counts from then on. The same chat is the same object again. */
    suspend fun open(other: MobileTalkOther, allowed: Boolean): Opened?
}

/** How the voice AI reads them and names them: one line each, no two the same. */
internal val List<MobileTalkOther>.lines: List<String> get() {
    val seen = mutableMapOf<String, Int>()
    return map { other ->
        val line = "${other.chat}, ${other.about}".lines().filter { it.isNotEmpty() }.joinToString(" ")
        val times = seen.merge(line, 1, Int::plus)
        if (times == 1) line else "$line ($times)"
    }
}

/** Those the voice AI may mean: the one with this line, else all chats of that name. */
internal fun List<MobileTalkOther>.named(name: String): List<MobileTalkOther> {
    // Full-width letters are the same ones.
    fun plain(text: String) = Normalizer.normalize(text, Normalizer.Form.NFKC)
    val wanted = plain(name.trim())
    fun isIt(text: String) = plain(text).equals(wanted, ignoreCase = true)
    val line = lines.indexOfFirst(::isIt)
    return if (line >= 0) listOf(this[line]) else filter { isIt(it.chat) }
}

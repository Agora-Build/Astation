package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** What a chat shows of the `!` commands in it. The same as the Mac's and the iPhone's `AgentChatWire` tests. */
class MobileShellCommandTest {
    private val sent = mutableListOf<JSONObject>()
    private val chat = MobileAgentChat("ses-aaaaaaaaaaaa", "22222222-2222-4222-8222-222222222222", JSONObject(),
        { sent += JSONObject(it).getJSONObject("data") }, { 0 }, MobileChatFileRows { null }, {})
    private var sequence = 0
    private var page: String? = null

    init {
        chat.open()
        receive("opened")
    }

    private fun receive(op: String, fields: JSONObject = JSONObject()) = chat.receive(JSONObject().put("data", fields.put("v", 1).put("op", op)
        .put("conversationId", sent.first().getString("conversationId")).put("agentId", chat.session).put("generation", chat.process)
        .put("page_id", page).put("sequence", sequence++)).toString())

    private fun text(text: String = "!ls -la") = JSONObject().put("kind", "text").put("id", "text").put("markdown", text)
    private fun output(text: Any? = "a\nb\n", code: Any? = null, id: String = "output") =
        JSONObject().put("kind", "output").put("id", id).put("text", text).put("exit_code", code)

    private fun message(vararg parts: JSONObject, id: String = "m", role: String = "user", command: Any? = true, history: Boolean = false) =
        receive("message", JSONObject().put("messageId", id).put("role", role).put("turnId", "t").put("createdAt", 1).put("command", command)
            .put("history", history).put("parts", JSONArray(parts.toList())))

    private val snapshot get() = chat.snapshot(emptyMap(), history = true) { false }
    @Suppress("UNCHECKED_CAST")
    private val messages get() = snapshot["messages"] as List<Map<String, Any?>>

    @Test fun theOutputComesWithALaterVersionOfTheMessage() {
        message(text())
        assertEquals(listOf("!ls -la", true, null), listOf("markdown", "command", "output").map(messages.single()::get))
        message(text(), output(code = 0))
        assertEquals(listOf("!ls -la", true, mapOf("text" to "a\nb\n", "exitCode" to 0)), listOf("markdown", "command", "output").map(messages.single()::get))
        assertNull(snapshot["notice"])
    }

    @Test fun whatItPrintedAndHowItEnded() {
        for ((part, output) in listOf(
            output("") to mapOf("text" to "", "exitCode" to null),
            output("no\tsuch\nfile", 1) to mapOf("text" to "no\tsuch\nfile", "exitCode" to 1),
            output("a".repeat(16_384), -1) to mapOf("text" to "a".repeat(16_384), "exitCode" to -1),
        )) {
            message(text(), part)
            assertEquals(output, messages.single()["output"])
        }
        assertNull(snapshot["notice"])
    }

    @Test fun anEarlierPageHasItToo() {
        message(text("Go on"), id = "m9", command = null)
        receive("history_end", JSONObject().put("page", JSONObject().put("selector", "newest").put("count", 0).put("end", false).put("next", "c1")))
        chat.loadEarlier()
        page = sent.last().getString("page_id")
        message(text("!make"), output("all\n", 2), id = "m1", history = true)
        receive("history_end", JSONObject().put("page", JSONObject().put("selector", "before").put("count", 1).put("end", true)))
        assertEquals(listOf("!make", "Go on"), messages.map { it["markdown"] })
        assertEquals(mapOf("text" to "all\n", "exitCode" to 2), messages.first()["output"])
    }

    private fun refused(what: String, send: MobileShellCommandTest.() -> Unit) = MobileShellCommandTest().run {
        send()
        assertEquals(what, "Could not load chat.", snapshot["notice"])
    }

    @Test fun anythingElseIsRefused() {
        refused("too long") { message(text(), output("a".repeat(16_385))) }
        refused("too long in bytes") { message(text(), output("é".repeat(8_193))) }
        refused("a control character") { message(text(), output("a\u001B[31m")) }
        refused("a carriage return") { message(text(), output("a\r\n")) }
        refused("no text") { message(text(), output(null)) }
        refused("another ID") { message(text(), output(id = "output-1")) }
        refused("two of them") { message(text(), output(), output()) }
        refused("the agent's") { message(text(), output(), role = "assistant") }
        refused("not a command") { message(text(), output(), command = null) }
        refused("command isn't true") { message(text(), output(), command = "true") }
        for (code in listOf("1", 1.5, true, JSONObject.NULL)) refused("exit code $code") { message(text(), output(code = code)) }
    }

    @Test fun itsTextCountsTowardTheMessage() {
        val rest = "a".repeat(131_072 - 16_384)
        message(text(rest), output("b".repeat(16_384)))
        assertNull(snapshot["notice"])
        refused("one byte more") { message(text("$rest!"), output("b".repeat(16_384))) }
    }

    @Test fun ordinaryMessagesAreAsTheyWere() {
        message(text("Look at !important"), command = null)
        assertEquals(listOf("Look at !important", false, null), listOf("markdown", "command", "output").map(messages.single()::get))
        message(text("<bash-input>ls</bash-input>"), command = null)
        assertEquals("<bash-input>ls</bash-input>", messages.single()["markdown"])
        assertEquals("<bash-input>ls</bash-input>", chat.said.single().written)
    }

    @Test fun aDiscussionReadsNoCommand() {
        message(text("!env"), output("TOKEN=secret"))
        message(text("/compact"), id = "m2")
        assertEquals(listOf("", "/compact"), chat.said.map { it.written })
    }
}

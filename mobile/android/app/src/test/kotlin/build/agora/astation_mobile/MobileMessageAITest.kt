package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class MobileMessageAITest {
    private fun code(status: Int, body: String): String = MobileMessageAI.code(
        assertThrows(MobileLoginFailure::class.java) { MobileMessageAI.check(status, JSONObject(body)) })

    @Test fun `the answer is the text the Station's AI wrote`() {
        val reply = JSONObject("""{"text":"Yes, open it."}""")
        MobileMessageAI.check(200, reply)
        assertEquals("Yes, open it.", MobileMessageAI.read(reply))
        assertThrows(MobileLoginFailure::class.java) { MobileMessageAI.read(JSONObject("""{"text":""}""")) }
        assertThrows(MobileLoginFailure::class.java) { MobileMessageAI.read(JSONObject("{}")) }
    }

    private fun found(reply: String): Map<String, Any> =
        runBlocking { MobileMessageAI.checkTask("Look into it", "en-US", null) { _, _ -> JSONObject(reply) } }

    @Test fun `a task is checked within 10 seconds`() {
        var sent: Pair<String, Int>? = null
        runBlocking {
            MobileMessageAI.checkTask("Look into it", "de", null) { ask, timeout ->
                sent = ask.toString() to timeout
                JSONObject("""{"verdict":"pass"}""")
            }
        }
        assertEquals(10_000, sent!!.second)
        val ask = JSONObject(sent!!.first)
        assertEquals(setOf("action", "message", "language"), ask.keys().asSequence().toSet())
        assertEquals(listOf("check", "Look into it", "de"), listOf("action", "message", "language").map(ask::getString))
    }

    @Test fun `the check of a repeated task says how often it runs`() {
        var sent: JSONObject? = null
        val found = runBlocking {
            MobileMessageAI.checkTask("Fix the login page", "en-US", 4) { ask, _ ->
                sent = ask
                JSONObject("""{"verdict":"once","question":"What should each run do?"}""")
            }
        }
        assertEquals(4, sent!!.getInt("every_hours"))
        assertEquals("once", found["verdict"])
    }

    @Test fun `Flutter gets what the check found`() {
        assertEquals(mapOf("verdict" to "result", "question" to "A report, or a fix?", "texts" to listOf("Tell me why.", "Fix it.")),
            found("""{"verdict":"result","question":"A report, or a fix?","texts":["Tell me why.","Fix it."]}"""))
        assertEquals(mapOf("verdict" to "goal", "question" to "What?", "texts" to emptyList<String>()),
            found("""{"verdict":"goal","question":"What?"}"""))
        assertEquals(mapOf("verdict" to "chat", "question" to "", "texts" to emptyList<String>()), found("""{"verdict":"chat"}"""))
        assertThrows(MobileLoginFailure::class.java) { found("{}") }
        assertThrows(MobileLoginFailure::class.java) { found("""{"verdict":"goal","texts":[1]}""") }
    }

    @Test fun `the chat gets the Station's reason`() {
        assertEquals("ai_not_set_up", code(503, """{"error":{"code":"ai_not_set_up"}}"""))
        assertEquals("ai_daily_limit", code(429, """{"error":{"code":"ai_daily_limit"}}"""))
        assertEquals("sign_in_required", code(401, """{"error":{"code":"account_login_required"}}"""))
        assertEquals("unavailable", code(500, "{}"))
        assertEquals("unavailable", MobileMessageAI.code(java.io.IOException()))
    }
}

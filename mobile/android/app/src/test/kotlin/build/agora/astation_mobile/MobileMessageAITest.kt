package build.agora.astation_mobile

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

    @Test fun `the chat gets the Station's reason`() {
        assertEquals("ai_not_set_up", code(503, """{"error":{"code":"ai_not_set_up"}}"""))
        assertEquals("ai_daily_limit", code(429, """{"error":{"code":"ai_daily_limit"}}"""))
        assertEquals("sign_in_required", code(401, """{"error":{"code":"account_login_required"}}"""))
        assertEquals("unavailable", code(500, "{}"))
        assertEquals("unavailable", MobileMessageAI.code(java.io.IOException()))
    }
}

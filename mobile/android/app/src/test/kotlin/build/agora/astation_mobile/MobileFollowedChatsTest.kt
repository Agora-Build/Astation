package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Which chats a host's connection follows, with a discussion and without one. */
class MobileFollowedChatsTest {
    private val discussed = mutableSetOf<String>()
    private val sent = mutableListOf<String>()
    private val chats = MobileFollowedChats { it.session in discussed }

    private fun chat(session: String) = MobileAgentChat(session, "process-1", JSONObject(), { json ->
        sent += JSONObject(json).getJSONObject("data").let { "${it.getString("op")} ${it.getString("agentId")}" }
    }, { 0 }, MobileChatFileRows { null }, {})
    private fun target(session: String, process: String = "process-1") = MobileChatTarget("genie", 1, session, process)

    /** Its newest page has come. */
    private fun answers(chat: MobileAgentChat) {
        fun event(op: String, sequence: Int, vararg more: Pair<String, Any>) = assertTrue(chat.receive(JSONObject()
            .put("type", "agentChat").put("data", JSONObject().put("v", 1).put("op", op).put("agentId", chat.session)
                .put("conversationId", chat.conversation).put("generation", chat.process).put("sequence", sequence)
                .apply { more.forEach { (key, value) -> put(key, value) } }).toString()))
        event("opened", 0)
        event("history_end", 1, "page" to JSONObject().put("selector", "newest").put("count", 0).put("end", true))
        assertTrue(chat.isWhole)
    }

    @Test fun oneAtATimeWithoutADiscussion() {
        chats.open(chat("a"))
        chats.open(chat("b"))
        assertEquals(listOf("open a", "close a", "open b"), sent)
        assertNull(chats.find(target("a")))
        chats.leave()
        assertEquals("close b", sent.last())
        assertEquals(emptyList<MobileAgentChat>(), chats.all)
    }

    @Test fun aDiscussionGoesOnHearingOfTheChatsItLeft() {
        discussed += setOf("a", "b")
        val first = chat("a")
        chats.open(first)
        chats.open(chat("b"))
        assertEquals(listOf("open a", "open b"), sent)
        assertSame(first, chats.find(target("a")))
        assertEquals("b", chats.open?.session)
        assertNull(chats.find(target("a", "process-2")))

        // Back to the first one, which the host has open once.
        chats.open(chat("a"))
        assertEquals(listOf("close a", "open a"), sent.drop(2))
        assertNotSame(first, chats.find(target("a")))
        assertEquals(2, chats.all.size)

        chats.leave()
        assertEquals(2, chats.all.size)
        chats.forgetDiscussed()
        assertEquals(emptyList<MobileAgentChat>(), chats.all)
        assertEquals(setOf("close a", "close b"), sent.drop(4).toSet())
    }

    @Test fun endedOnesGo() {
        discussed += "a"
        chats.open(chat("a"))
        chats.open(chat("b"))
        assertFalse(chats.keep { it.session == "b" })
        assertEquals(1, chats.all.size)
        assertTrue(chats.keep { false })
        assertEquals("nothing to close", listOf("open a", "open b"), sent)
        assertNull(chats.open)
    }

    @Test fun aDiscussionsChatThatWasReadIsThereAtOnce() {
        discussed += "a"
        val first = chat("a")
        chats.open(first)
        answers(first)
        chats.open(chat("b"))
        chats.open(chat("a"))
        assertSame(first, chats.open)
        assertEquals(listOf("open a", "open b", "close b"), sent)
        assertEquals(listOf(first), chats.all)

        // Opened again, it is read afresh.
        chats.open(chat("a"))
        assertEquals(listOf("close a", "open a"), sent.drop(3))
        assertNotSame(first, chats.open)
    }

    @Test fun aDiscussionsChatIsFollowedWithoutBeingOpen() {
        discussed += "a"
        chats.follow(chat("a"))
        assertEquals(listOf("open a"), sent)
        assertNull(chats.open)
        assertNotNull(chats.find(target("a")))
        chats.open(chat("b"))
        assertNotNull(chats.find(target("a")))
        chats.forgetDiscussed()
        assertNull(chats.find(target("a")))
        assertEquals("b", chats.open?.session)
        assertEquals(listOf("open a", "open b", "close a"), sent)
    }
}

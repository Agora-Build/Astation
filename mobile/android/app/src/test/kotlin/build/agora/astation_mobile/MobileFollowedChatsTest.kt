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
}

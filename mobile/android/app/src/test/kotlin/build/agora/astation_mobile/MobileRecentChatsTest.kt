package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

class MobileRecentChatsTest {
    private fun chat(host: String, session: String, since: Long = 1, name: String = session) =
        MobileRecentChat(MobileChatTarget(host, 1, session, "p"), name, "claude", since)

    @Test fun everyChatOfAConnectedHostIsThereAtTheNextLaunch() {
        val saved = listOf(chat("truck", "opened"), chat("truck", "ended"), chat("genie", "away"))
        val now = MobileRecentChat.current(saved, mapOf("truck" to
            listOf(chat("truck", "older", 5), chat("truck", "opened", 7, "renamed"), chat("truck", "newer", 9))))
        assertEquals(listOf("renamed", "away", "newer", "older"), now.map { it.name })
        assertEquals(7L, now.first().activitySince)
        assertEquals("the hosts are away again", now, MobileRecentChat.current(now, emptyMap()))
        assertEquals(listOf("away"), MobileRecentChat.current(saved, mapOf("truck" to emptyList())).map { it.name })
    }

    @Test fun thirtyTwoStayAndTheSavedOnesComeFirst() {
        val saved = List(30) { chat("genie", "g$it") }
        val now = MobileRecentChat.current(saved, mapOf("truck" to List(4) { chat("truck", "t$it", it.toLong()) }))
        assertEquals(saved.map { it.name } + listOf("t3", "t2"), now.map { it.name })
    }
}

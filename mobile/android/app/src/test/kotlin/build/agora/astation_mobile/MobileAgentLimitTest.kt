package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

class MobileAgentLimitTest {
    @Test fun aSixthHostClosesTheOneUsedLongestAgoButNeverOneWithTheOpenChatOrADiscussions() {
        val connected = listOf("genie-1", "truck-1", "studio-1", "lab-1", "desk-1")
        assertNull("a fifth has room", MobileAgentLimit.toClose(connected.drop(1), chats = emptyList()))
        assertEquals("genie-1", MobileAgentLimit.toClose(connected, chats = emptyList()))
        assertEquals("genie-1", MobileAgentLimit.toClose(connected, chats = listOf("lab-1")))
        assertEquals("truck-1", MobileAgentLimit.toClose(connected, chats = listOf("genie-1")))
        assertEquals("studio-1", MobileAgentLimit.toClose(connected, chats = listOf("genie-1", "truck-1")))
    }
}

package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

class MobileAgentLimitTest {
    @Test fun aSixthHostClosesTheOneUsedLongestAgoButNeverTheOneWithTheOpenChat() {
        val connected = listOf("genie-1", "truck-1", "studio-1", "lab-1", "desk-1")
        assertNull("a fifth has room", MobileAgentLimit.toClose(connected.drop(1), chat = null))
        assertEquals("genie-1", MobileAgentLimit.toClose(connected, chat = null))
        assertEquals("genie-1", MobileAgentLimit.toClose(connected, chat = "lab-1"))
        assertEquals("truck-1", MobileAgentLimit.toClose(connected, chat = "genie-1"))
    }
}

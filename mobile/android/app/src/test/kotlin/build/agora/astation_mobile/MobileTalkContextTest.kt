package build.agora.astation_mobile

import java.util.TimeZone
import org.junit.Assert.*
import org.junit.Test

/** The twin of `RemoteTalkContextTests`. A phone has no group's name at hand, so there is none here. */
class MobileTalkContextTest {
    private fun context(vararg messages: MobileTalkContext.Message) =
        MobileTalkContext("Claude", "Portal", "Agora-Build/Portal", "Genie", "Ready", messages.toList())
    private fun message(fromAgent: Boolean, text: String) = MobileTalkContext.Message(fromAgent, null, text)
    private fun size(text: String) = text.toByteArray().size

    @Test fun readsInOrderWithToolsAndFilesByName() {
        val context = context(
            MobileTalkContext.Message(false, 60_000, "Fix the sign-in page", files = listOf("error.png")),
            MobileTalkContext.Message(true, 120_000, "Fixed.\nTests pass.",
                listOf(MobileTalkContext.Tool("Bash", "npm test\nsecond line of the command"))),
            message(true, "Anything else?"))
        assertEquals("""
            Agent: Claude
            Chat: Portal
            Repo: Agora-Build/Portal
            Host: Genie
            Status: Ready

            [The user, 1970-01-01 00:01]
            Fix the sign-in page
            File: error.png

            [Claude, 1970-01-01 00:02]
            Fixed.
            Tests pass.
            Tool Bash: npm test

            [Claude]
            Anything else?
        """.trimIndent(), context.about(zone = TimeZone.getTimeZone("UTC")))
    }

    @Test fun leavesOutTheOldestMessagesOverTheLimit() {
        val about = context(*(0 until 200).map { message(it % 2 == 1, "Message $it: " + "检查".repeat(100)) }.toTypedArray()).about()
        assertTrue(size(about) in MobileTalkContext.LIMIT - 1_000..MobileTalkContext.LIMIT)
        assertTrue("(Earlier messages are left out.)" in about)
        assertFalse("Message 0:" in about)
        assertTrue(about.indexOf("Message 198:") in 0 until about.indexOf("Message 199:"))
    }

    @Test fun aVeryLongNewestMessageIsCut() {
        val about = context(message(false, "Earlier"), message(true, "检".repeat(40_000))).about()
        assertTrue(size(about) in MobileTalkContext.LIMIT - 10..MobileTalkContext.LIMIT)
        assertTrue(about.endsWith("检…"))
        assertFalse("Earlier\n" in about)
        assertTrue("whole characters", context(message(true, "👍".repeat(40_000))).about().endsWith("👍…"))
    }

    @Test fun anEmptyChatAndNames() {
        val empty = context().copy(repo = null, host = "Genie\nStatus: Ready")
        assertEquals("Agent: Claude\nChat: Portal\nHost: Genie\nStatus: Ready", empty.about())
        assertNull(empty.latest)
    }
}

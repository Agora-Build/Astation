package build.agora.astation_mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class MobileTaskHintBoardTest {
    private fun hint(task: String, created: ULong, state: String = "running", host: String = "host-a") =
        MobileTaskHint("acct", host, 3uL, task, state, "", created)

    @Test fun aTasksLaterHintWinsInEitherOrder() {
        val board = MobileTaskHintBoard()
        board.put(hint("t", 20uL, "done"))
        board.put(hint("t", 10uL, "running"))
        assertEquals("done", board.latest("acct", "host-a", 3uL, "t")?.state)
        board.put(hint("t", 30uL, "failed"))
        assertEquals("failed", board.latest("acct", "host-a", 3uL, "t")?.state)
    }

    @Test fun anotherHostOrTrustGenerationSeesNothing() {
        val board = MobileTaskHintBoard()
        board.put(hint("t", 1uL))
        assertNull(board.latest("acct", "host-b", 3uL, "t"))
        assertNull(board.latest("acct", "host-a", 4uL, "t"))
        assertNull(board.latest("other", "host-a", 3uL, "t"))
    }

    @Test fun theOldestTasksLeaveFirst() {
        val board = MobileTaskHintBoard()
        for (i in 0 until 65) board.put(hint("t$i", i.toULong()))
        assertNull(board.latest("acct", "host-a", 3uL, "t0"))
        assertNotNull(board.latest("acct", "host-a", 3uL, "t64"))
    }
}

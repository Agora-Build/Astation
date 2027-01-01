package build.agora.astation_mobile

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.NextStep

/** A host takes one new channel a second, and the account's devices often open theirs together. */
class MobileHostBusyTest {
    private val busy = AtemException.Channel("busy", "the peer said busy (advisory)")
    private var tries = 0
    private var pauses = 0
    private var welcomed = false

    private fun open(vararg answers: Throwable?) = runBlocking {
        MobileHostBusy.retrying({ welcomed }, { pauses += 1 }) { answers[tries++]?.let { throw it } }
    }

    private fun refused(vararg answers: Throwable?) = assertThrows(Throwable::class.java) { open(*answers) }

    @Test fun onlyABusyWithNothingToWaitForIsTriedAgain() {
        fun refusal(code: String, next: NextStep) = MobileHostBusy.refused(AtemException.Refused(code, null, "{}", next))
        assertTrue(MobileHostBusy.refused(busy))
        assertTrue(refusal("busy", NextStep.RetryLater))
        assertFalse(refusal("busy", NextStep.HostWaitsForRecovery("ab", 1uL)))
        assertFalse(refusal("busy", NextStep.HostNeedsUpdate(7uL, "group_archive")))
        assertFalse(refusal("unauthorized", NextStep.Stop))
        assertFalse(MobileHostBusy.refused(AtemException.Channel("stale_target", "")))
        assertFalse(MobileHostBusy.refused(IllegalStateException("busy")))
    }

    @Test fun aBusyHostIsTriedAgain() {
        open(busy, null)
        assertEquals(2 to 1, tries to pauses)
    }

    @Test fun fiveBusyAnswersInARowAreAFailure() {
        assertSame(busy, refused(busy, busy, busy, busy, busy))
        assertEquals(5 to 4, tries to pauses)
    }

    @Test fun anotherFailureOrOneAfterTheWelcomeIsntTriedAgain() {
        val closed = AtemException.Channel("closed", "")
        assertSame(closed, refused(busy, closed))
        assertEquals(2, tries)
        welcomed = true
        tries = 0
        assertSame(busy, refused(busy))
    }

    @Test fun signingOutOrAnotherHostEndsTheWait() = runBlocking {
        val waiting = CompletableDeferred<Unit>()
        val job = launch { MobileHostBusy.retrying({ false }, { waiting.complete(Unit); awaitCancellation() }) { tries += 1; throw busy } }
        waiting.await()
        job.cancelAndJoin()
        assertEquals(1, tries)
    }
}

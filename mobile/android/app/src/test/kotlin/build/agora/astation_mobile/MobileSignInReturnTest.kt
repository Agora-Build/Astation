package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class MobileSignInReturnTest {
    private var tries = 0
    private fun reached(wanted: () -> Boolean = { true }, free: () -> Boolean = { true }, restore: suspend () -> Unit) = runBlocking {
        onceReached(wanted, free, { tries++; restore() }, pause = 1)
    }

    @Test fun aSavedSignInComesBackOnceTheAccountServiceAnswers() {
        assertTrue(reached { if (tries < 3) throw MobileLoginFailure("unavailable") })
        assertEquals(3, tries)
    }

    @Test fun aRefusedOneIsNotTriedAgain() {
        val failure = assertThrows(MobileLoginFailure::class.java) { reached { throw MobileLoginFailure("sign_in_required") } }
        assertEquals("sign_in_required", failure.code)
        assertEquals(1, tries)
    }

    @Test fun itStopsOnceSomebodySignedInAndWaitsWhileTheyDo() {
        var looks = 0
        assertFalse(reached(wanted = { ++looks < 4 }, free = { false }) {})
        assertEquals(0, tries)
    }
}

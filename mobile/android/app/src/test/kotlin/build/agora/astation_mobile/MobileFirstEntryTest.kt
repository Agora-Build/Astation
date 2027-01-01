package build.agora.astation_mobile

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** The Station's answer to the first entry of the device list this phone makes. */
class MobileFirstEntryTest {
    private var kept = true

    private fun answers(failure: Exception): Exception = assertThrows(failure.javaClass) {
        runBlocking { MobileEnrollmentTransportFailure.firstEntry<Unit>({ throw failure }) { kept = false } }
    }

    @Test fun aListTheStationWillNeverTakeDropsTheSetupThatMadeIt() {
        for ((code, text) in mapOf(
            "account_has_device_list" to
                "You already use Astation on another device. Scan a setup code from it, or use your Recovery Kit.",
            "device_list_ended" to "This device list has ended. Set up this phone again.")) {
            kept = true
            val refused = answers(MobileEnrollmentTransportFailure.entries(409, code)) as MobileEnrollmentTransportFailure
            assertFalse(code, kept)
            assertEquals(text, MobileEnrollmentTransportFailure.setupText(refused.reason))
        }
    }

    @Test fun anyOtherAnswerOrNoneKeepsTheEntryToBeSentAgain() {
        for (failure in listOf(MobileEnrollmentTransportFailure.entries(409, null), MobileEnrollmentTransportFailure.entries(409, "conflict"),
            MobileEnrollmentTransportFailure.entries(500, "account_has_device_list"), MobileEnrollmentTransportFailure.entries(404, "recovery_record_not_found"),
            IOException("timeout"), MobileLoginFailure("changed"))) {
            answers(failure)
            assertTrue("$failure", kept)
        }
        assertEquals("taken", runBlocking { MobileEnrollmentTransportFailure.firstEntry({ "taken" }) { kept = false } })
        assertTrue(kept)
    }

    @Test fun onlyASilentStationKeepsTheListThatIsShown() {
        for (away in listOf(MobileLoginFailure("unavailable"), MobileEnrollmentTransportFailure.entries(503, null)))
            assertTrue("$away", MobileEnrollmentTransportFailure.stationAway(away))
        for (answer in listOf(MobileDeviceIdentityFailure("device_removed"), IllegalArgumentException("frozen"),
            MobileLoginFailure("sign_in_required"), MobileEnrollmentTransportFailure.entries(404, "recovery_record_not_found")))
            assertFalse("$answer", MobileEnrollmentTransportFailure.stationAway(answer))
    }
}

package build.agora.astation_mobile

import java.text.DateFormat
import java.util.Date
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.NextStep

class MobileHostRecoveryWaitTest {
    private val hash = "5766081f65a59528ab914a1d7f9a49bb3e23c2e86f3694b1e77a0325d0ccf1a9"

    @Test fun onlyAHostWaitingForTheRecoveryReadsAsSuch() {
        val waiting = AtemException.Refused("busy", null, "{}", NextStep.HostWaitsForRecovery(hash, 1_793_350_600_000uL))
        assertEquals(MobileHostRecoveryWait.message(1_793_350_600_000), MobileHostRecoveryWait.message(waiting))
        for (next in listOf(NextStep.RetryLater, NextStep.WaitForRecovery(hash, 1_793_350_600_000uL), NextStep.Stop)) {
            assertNull(MobileHostRecoveryWait.message(AtemException.Refused("busy", null, "{}", next)))
        }
        assertNull(MobileHostRecoveryWait.message(IllegalStateException("busy")))
    }

    @Test fun theWaitShowsWhenTheHostBecomesUsableInLocalTime() {
        val format = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT)
        assertEquals("This host is waiting for the account's recovery. It can be used from " +
            "${format.format(Date(1_793_350_600_000))}, or sooner once a trusted manager approves the recovery.",
            MobileHostRecoveryWait.message(1_793_350_600_000, format))
    }
}

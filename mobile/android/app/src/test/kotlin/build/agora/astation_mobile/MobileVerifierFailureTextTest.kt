package build.agora.astation_mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class MobileVerifierFailureTextTest {
    @Test fun stationRefusalsSayWhatTheStationDid() {
        val cases = mapOf(
            MobileStationRefusal(404, "verifier_report_not_found") to "The manager's request ended.",
            MobileStationRefusal(410, "verifier_report_closed") to "The manager's request ended.",
            MobileStationRefusal(409, "verifier_report_context_changed") to "The device list changed on the Station.",
            MobileStationRefusal(503, "delegated_host_work_not_verified") to "This Station can't run the check yet.",
            MobileStationRefusal(429, "verifier_report_limit") to "The Station is busy.",
            MobileStationRefusal(403, "insufficient_scope") to "The Station refused this sign-in.",
            MobileStationRefusal(503, "verifier_report_unavailable") to "The Station is unavailable right now.",
            MobileStationRefusal(502, "") to "The Station is unavailable right now.",
            MobileStationRefusal(400, "invalid_verifier_report_request") to "The Station refused the check (HTTP 400).",
        )
        for ((failure, text) in cases) assertEquals(failure.reason, text, verifierFailureText(failure))
    }

    @Test fun aRefusalStillReadsAsUnavailableElsewhere() {
        val refusal: MobileLoginFailure = MobileStationRefusal(500, "")
        assertEquals("unavailable", refusal.code)
        assertEquals(MobileLoginFailure("unavailable").message, refusal.message)
    }

    @Test fun signInAndConnectionFailures() {
        assertEquals("Sign in to Agora.Build again.", verifierFailureText(MobileLoginFailure("sign_in_required")))
        assertEquals("Can't reach the Station. Check the connection.", verifierFailureText(MobileLoginFailure("unavailable")))
        assertEquals("Unlock this phone to continue.", verifierFailureText(MobileLoginFailure("storage")))
        assertEquals("Unlock this phone to continue.", verifierFailureText(MobileDeviceIdentityFailure("locked")))
        assertEquals("The Station couldn't send the device list.",
            verifierFailureText(MobileEnrollmentTransportFailure("unavailable")))
    }

    @Test fun anythingElseIsAPlainFailureWithoutDetails() {
        val secret = "Bearer abc.def.ghi"
        for (failure in listOf(IllegalStateException(secret), MobileLoginFailure(secret), MobileDeviceIdentityFailure(secret))) {
            val text = verifierFailureText(failure)
            assertEquals("The check failed.", text)
            assertFalse(text.contains("Bearer"))
        }
    }
}

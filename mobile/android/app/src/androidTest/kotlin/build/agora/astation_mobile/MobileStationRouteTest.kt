package build.agora.astation_mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.canonicalJson

@RunWith(AndroidJUnit4::class)
class MobileStationRouteTest {
    private val vector = InstrumentationRegistry.getInstrumentation().context.assets.open("phone-station-route-v1.json")
        .bufferedReader().use { JSONObject(it.readText()) }
    private val token = vector.getString("test_session_token")
    private val request = vector.getJSONObject("request").toString()
    private val ack = vector.getJSONObject("accepted").toString()
    private val scope = MobileStationRoute.Scope("https://custom.example:8443", "astation-test", "atem-test", "session-test",
        "account-test", "12".repeat(32), 15, relayOnly = false)

    @Test fun verifiedCustomStationOfferAndReceiptAreSingleUse() {
        val link = MobileStationRoute()
        val offer = requireNotNull(link.offer(request, scope, token))
        assertEquals(canonicalJson(vector.getJSONObject("offer").toString()), canonicalJson(offer))
        assertNull(link.offer(request, scope, token))
        assertThrows(AtemException::class.java) { link.accept(ack, scope, "different-session-token") }
        assertEquals(MobileStationRoute.Receipt(8uL, 3, true), link.accept(ack, scope, token))
        assertNull(link.accept(ack, scope, token))
    }

    @Test fun replacementExpiryAndTrustChangesFenceTheOffer() {
        var now = 200L
        val link = MobileStationRoute { now }
        assertNull(link.offer(request, scope.copy(account = "other"), token))
        assertNull(link.offer(request, scope.copy(session = "other"), token))
        assertNull(link.offer(request, scope.copy(trust = 16), token))
        assertNotNull(link.offer(request, scope, token))
        assertNull(MobileStationRoute().accept(ack, scope, token))
        assertNull(link.accept(ack, scope.copy(station = "https://station.example"), token))
        assertNull(link.accept(ack, scope, token))
        now += 30_000
        assertNotNull(link.offer(request, scope, token))
        now += 30_000
        assertNull(link.accept(ack, scope, token))
    }

    @Test fun originalNumericSpellingReachesTheSdk() {
        val malformed = request.replace("\"policy_revision\":3", "\"policy_revision\":3.0")
        assertNotEquals(request, malformed)
        val frame = """{"atem_id":"atem-test","connection_id":"connection","payload":$malformed}"""
        assertThrows(AtemException::class.java) { canonicalJson(frame) }
        val inner = MobileHostPairing.rawPayload(frame)
        assertEquals(malformed, inner)
        assertThrows(AtemException::class.java) { MobileStationRoute().offer(inner, scope, token) }
    }
}

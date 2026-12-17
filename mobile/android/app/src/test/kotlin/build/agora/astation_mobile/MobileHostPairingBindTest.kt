package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class MobileHostPairingBindTest {
    private val genesis = "0f".repeat(32)
    private val session = "6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f"
    private fun fields(bind: JSONObject) = bind.keys().asSequence().associateWith { bind.get(it) }

    @Test
    fun aBindNamesTheSessionsHostAndDeviceList() {
        assertEquals(mapOf("type" to "relayBind", "session_id" to session, "host" to "Genie-dc1649f", "genesis" to genesis),
            fields(MobileHostPairing.relayBind(session, "Genie-dc1649f", genesis)))
    }

    @Test
    fun withoutAValidHostOrListTheBindStaysInTheOldShape() {
        for ((host, list) in listOf("精灵" to genesis, "a b" to genesis, "Genie" to genesis.uppercase(), "Genie" to null)) {
            assertEquals(mapOf("type" to "relayBind", "session_id" to session),
                fields(MobileHostPairing.relayBind(session, host, list)))
        }
    }

    @Test
    fun savedSessionsInUseAreBoundAgain() {
        val now = 1_800_000_000_000L
        val week = 7L * 24 * 60 * 60 * 1000
        val sessions = JSONObject()
            .put("Truck-1", JSONObject().put("session", session).put("token", "t").put("last_used", now - 1000))
            .put("Old-2", JSONObject().put("session", session).put("token", "t").put("last_used", now - week))
            .put("Bad-3", JSONObject().put("session", "not-a-uuid").put("token", "t").put("last_used", now))
        val state = JSONObject().put("joined", true).put("genesis", genesis).put("host_sessions", sessions)
        val binds = MobileHostPairing.savedBinds(state, now).map(::fields)
        assertEquals(listOf(mapOf("type" to "relayBind", "session_id" to session, "host" to "Truck-1", "genesis" to genesis)), binds)
        assertEquals(emptyList<JSONObject>(), MobileHostPairing.savedBinds(JSONObject(), now))
    }
}

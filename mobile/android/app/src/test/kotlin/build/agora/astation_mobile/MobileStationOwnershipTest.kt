package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class MobileStationOwnershipTest {
    private val station = MobileOAuthConfig.builtInStation(true)

    private fun missing(vararg fields: Pair<String, Any>, station: String = this.station) =
        MobileStationOwnership.missing(JSONObject(fields.toMap()), station)

    @Test fun onlyThePhoneThatStartedTheListIsAskedToFinish() {
        assertEquals(false, missing())
        assertEquals(true, missing("kit_saved" to true))
        assertEquals(false, missing("kit_saved" to true, "joined" to true))
        assertEquals(false, missing("kit_saved" to true, "restore_kit" to "kit"))
    }

    @Test fun nothingIsMissingOnceRecordedOrOnItsWay() {
        assertEquals(false, missing("kit_saved" to true, MobileStationOwnership.PROOF to "proof"))
        assertEquals(false, missing("kit_saved" to true, MobileStationOwnership.RECEIPT to "receipt"))
    }

    @Test fun anotherKindOfStationKeepsNoOwners() {
        assertEquals(false, missing("kit_saved" to true, station = "https://station.example.com"))
        assertEquals(true, MobileStationOwnership.serves(MobileOAuthConfig.builtInStation(false)))
    }
}

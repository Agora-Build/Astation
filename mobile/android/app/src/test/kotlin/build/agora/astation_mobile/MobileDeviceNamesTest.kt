package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileDeviceNamesTest {
    private val named: (String) -> String? = { name -> name.takeIf { it.isNotEmpty() && it.none(Char::isISOControl) } }

    @Test fun stationsLabelsBecomeNamesByDeviceId() {
        val devices = JSONArray()
            .put(JSONObject().put("astation_id", "astation-a").put("label", "  Truck ").put("data_account", "account-a"))
            .put(JSONObject().put("astation_id", "astation-b").put("label", "私のパソコン"))
        assertEquals(mapOf("astation-a" to "Truck", "astation-b" to "私のパソコン"), MobileManagerStation.deviceNames(devices, named))
    }

    @Test fun aLabelThatIsNotADisplayNameIsLeftOut() {
        val devices = JSONArray()
            .put(JSONObject().put("astation_id", "astation-a").put("label", "line\nbreak"))
            .put(JSONObject().put("astation_id", "astation-b").put("label", "   "))
            .put(JSONObject().put("astation_id", "astation-c").put("label", 7))
            .put(JSONObject().put("astation_id", "astation-d"))
            .put(JSONObject().put("label", "Truck"))
            .put("not a device")
            .put(JSONObject().put("astation_id", "astation-f").put("label", "Genie"))
        assertEquals(mapOf("astation-f" to "Genie"), MobileManagerStation.deviceNames(devices, named))
    }

    @Test fun aTrustedDeviceCarriesItsNameOnlyWhenThereIsOne() {
        val device = MobileTrustedDevice("1".repeat(64), "2".repeat(64), "astation-a", listOf("view"))
        assertEquals("Truck", device.presentation("Truck")["name"])
        assertEquals(device.presentation(), device.presentation(null))
        assertFalse(device.presentation().containsKey("name"))
    }
}

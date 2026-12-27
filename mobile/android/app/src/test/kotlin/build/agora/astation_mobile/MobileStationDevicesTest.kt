package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileStationDevicesTest {
    private val named: (String) -> String? = { name -> name.takeIf { it.isNotEmpty() && it.none(Char::isISOControl) } }

    @Test fun stationsWordIsKeptByDeviceId() {
        val devices = JSONArray()
            .put(JSONObject().put("astation_id", "astation-a").put("label", "  Truck ").put("data_account", "account-a")
                .put("online", true).put("last_seen_at", 1_800_000_000))
            .put(JSONObject().put("astation_id", "astation-b").put("label", "私のパソコン").put("online", false)
                .put("last_seen_at", 1_790_000_000L))
        assertEquals(mapOf("astation-a" to MobileStationDevice("Truck", true, 1_800_000_000),
            "astation-b" to MobileStationDevice("私のパソコン", false, 1_790_000_000)), MobileManagerStation.accountDevices(devices, named))
    }

    @Test fun aLabelThatIsNotADisplayNameIsLeftOut() {
        val devices = JSONArray()
            .put(JSONObject().put("astation_id", "astation-a").put("label", "line\nbreak").put("online", true))
            .put(JSONObject().put("astation_id", "astation-b").put("label", "   "))
            .put(JSONObject().put("astation_id", "astation-c").put("label", 7).put("online", "yes").put("last_seen_at", "today"))
            .put(JSONObject().put("astation_id", "astation-d"))
            .put(JSONObject().put("label", "Truck"))
            .put("not a device")
            .put(JSONObject().put("astation_id", "astation-f").put("label", "Genie"))
        val none = MobileStationDevice(null, false, null)
        assertEquals(mapOf("astation-a" to MobileStationDevice(null, true, null), "astation-b" to none, "astation-c" to none,
            "astation-d" to none, "astation-f" to MobileStationDevice("Genie", false, null)),
            MobileManagerStation.accountDevices(devices, named))
    }

    @Test fun aTrustedDeviceCarriesOnlyWhatStationSaid() {
        val device = MobileTrustedDevice("1".repeat(64), "2".repeat(64), "astation-a", listOf("view"))
        val said = device.presentation(MobileStationDevice("Truck", false, 1_800_000_000))
        assertEquals(listOf("Truck", false, 1_800_000_000L), listOf(said["name"], said["online"], said["lastSeen"]))
        assertEquals(setOf("online"), device.presentation(MobileStationDevice(null, true, null)).keys - device.presentation().keys)
        assertEquals(device.presentation(), device.presentation(null))
    }
}

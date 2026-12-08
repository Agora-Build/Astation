package build.agora.astation_mobile

import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Locale

internal object MobilePortalIntegrations {
    private val id = Regex("i-[0-9a-hjkmnp-tv-z]{26}")
    private val expiry = Regex("""([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?(Z|[+-][0-9]{2}:[0-9]{2})""")
    private val allowed = setOf("agent.view", "agent.prompt", "agent.approve", "agent.interrupt", "agent.terminal",
        "agent.launch", "agent.message", "agent.notify")

    fun expiryMillis(until: String): Long {
        val match = requireNotNull(expiry.matchEntire(until))
        val dates = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXXX", Locale.US).apply { isLenient = false }
        val seconds = requireNotNull(dates.parse(match.groupValues[1] + match.groupValues[3])).time
        return seconds + match.groupValues[2].take(3).padEnd(3, '0').toInt()
    }

    data class Overview(val selected: List<Map<String, Any>>, val pendingElsewhere: List<Map<String, String>>)

    fun owned(response: JSONObject, station: String) = overview(response, station, includeOtherStations = false).selected

    fun overview(response: JSONObject, station: String, includeOtherStations: Boolean): Overview {
        require(response.opt("stale") == false)
        val rows = response.getJSONArray("integrations")
        require(rows.length() <= 500)
        val seen = mutableSetOf<String>()
        val selected = mutableListOf<Map<String, Any>>()
        val pending = mutableListOf<Map<String, String>>()
        for (index in 0 until rows.length()) {
            val row = rows.getJSONObject(index)
            val key = row.get("id") as String
            require(seen.add(key))
            if (row.opt("role") != "owner") continue
            if (row.opt("stationOrigin") == station) {
                selected.add(record(row, key))
            } else if (includeOtherStations && row.opt("stationRemoved") == true &&
                row.opt("pendingHostRevocation") == true && row.opt("state") == "revoked" && !row.isNull("r9Svc")) {
                val origin = row.get("stationOrigin") as String
                require(MobileOAuthConfig.validOrigin(origin))
                val validated = record(row, key)
                pending.add(mapOf("name" to validated.getValue("name") as String, "station" to origin))
            }
        }
        return Overview(selected, pending)
    }

    private fun record(row: JSONObject, key: String): Map<String, Any> {
        val name = row.get("name") as String
        val state = row.get("state") as String
        val until = row.get("expiresAt") as String
        expiryMillis(until)
        val values = row.getJSONArray("scopes")
        require(id.matches(key) && name.isNotEmpty() && name.toByteArray().size <= 320 &&
            name.none(Char::isISOControl) && state.isNotEmpty() && values.length() in 1..8)
        val scopes = (0 until values.length()).map { values.get(it) as String }
        require("agent.view" in scopes && allowed.containsAll(scopes) && scopes.distinct().size == scopes.size &&
            ("agent.notify" !in scopes || scopes.containsAll(listOf("agent.prompt", "agent.message"))))
        val canReview = state == "awaiting_approval" && row.isNull("r9Svc") &&
            (row.isNull("stationRemoved") || row.get("stationRemoved") == false) &&
            (row.isNull("pendingHostRevocation") || row.get("pendingHostRevocation") == false)
        val record = mutableMapOf<String, Any>("id" to key, "name" to name, "state" to state, "scopes" to scopes,
            "expiresAt" to until, "canReview" to canReview)
        if (!row.isNull("r9Svc")) {
            val fingerprint = row.get("r9Svc") as String
            require(MobileDeviceEnrollment.hash(fingerprint))
            record["r9Svc"] = fingerprint
        }
        if (!row.isNull("stationRemoved")) record["stationRemoved"] = row.get("stationRemoved") as Boolean
        if (!row.isNull("pendingHostRevocation")) record["pendingHostRevocation"] = row.get("pendingHostRevocation") as Boolean
        return record
    }
}

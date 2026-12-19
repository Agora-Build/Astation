package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifierReportProcess

internal class MobileProcessReview(val member: String, private val manager: String, private val station: String,
    log: MembershipLog, state: JSONObject, wall: ULong) {
    val id = UUID.randomUUID().toString()
    private val genesis = log.genesisHash()
    private val head = log.head()
    private val previous = saved(state, member, station, log)?.let { canonicalJson(it.toString()) }
    private val previousLines = previous?.let { lines(JSONObject(it)) }.orEmpty()
    private val localProcess = verifierReportProcess().takeIf { manager == member }
    private val incidents = MobileMemberReportHistory.incidents(state, member)

    init { requireTarget(log, wall) }

    private fun requireTarget(log: MembershipLog, wall: ULong) {
        val target = requireNotNull(log.member(member))
        require(log.frozen() == null && target.status == MemberStatusKind.ACTIVE &&
            (target.kind == "native" || (target.kind == "service" && (target.expiresAt ?: 0uL) > wall)))
    }

    fun check(device: String, origin: String, log: MembershipLog, state: JSONObject, wall: ULong) {
        require(manager == device && station == origin && genesis == log.genesisHash() && head == log.head())
        requireTarget(log, wall)
        require(previous == saved(state, member, station, log)?.let { canonicalJson(it.toString()) })
        require(incidents == MobileMemberReportHistory.incidents(state, member))
    }

    fun presentation() = mapOf("id" to id, "member" to member, "station" to station, "revision" to head.seq.toLong(),
        "previous" to previousLines, "localProcess" to localProcess, "incidents" to incidents.toSortedMap().values.map { it.details })

    fun candidate(rows: List<String>): JSONObject {
        validate(rows)
        if (localProcess != null) require("phone $localProcess" in rows)
        val candidate = JSONObject().put("origin", station).put("member", member).put("genesis", genesis)
            .put("sequence", head.seq.toLong()).put("headHash", head.hash).put("lines", JSONArray(rows))
        if (localProcess != null) candidate.put("localReporterSlot", "phone")
        val selected = rows.map { it.substringBefore(' ') }.toSet()
        val reviewed = incidents.filterKeys { it in selected }.mapValues { it.value.marker }
        if (reviewed.isNotEmpty()) candidate.put("reviewedIncidents", JSONObject(reviewed))
        previous?.let { json ->
            val old = JSONObject(json)
            val earlier = old.optJSONArray("earlier") ?: JSONArray()
            val known = (0 until earlier.length()).map { earlier.getJSONObject(it).getString("line") }.toMutableSet()
            for (line in previousLines - rows.toSet()) if (known.add(line)) {
                earlier.put(JSONObject().put("line", line).put("sequence", old.getLong("sequence")).put("headHash", old.getString("headHash")))
            }
            if (earlier.length() > 0) candidate.put("earlier", earlier)
        }
        return candidate
    }

    companion object {
        fun lines(row: JSONObject) = MobileDeviceEnrollment.strings(row.getJSONArray("lines"))

        private fun validate(rows: List<String>) {
            require(rows.size in 1..4096)
            val names = rows.map { line ->
                val parts = line.split(' ')
                require(parts.size == 2 && MobileDeviceEnrollment.atemId(parts[0]) && parts[1].length == 22)
                MobileDeviceEnrollment.bytes(parts[1], 16)
                parts[0]
            }
            require(names == names.distinct().sorted())
        }

        fun saved(state: JSONObject, member: String, station: String, log: MembershipLog): JSONObject? {
            if (!state.has("process_rosters")) return null
            val rosters = state.getJSONObject("process_rosters")
            if (!rosters.has(member)) return null
            val row = rosters.getJSONObject(member)
            val sequence = MobileTokenValidator.integer(row, "sequence")
            val entries = log.entries()
            require(row.getString("origin") == station && row.getString("member") == member &&
                row.getString("genesis") == log.genesisHash() && sequence in 1L..entries.size.toLong() &&
                row.getString("headHash") == signedObjectInfo(entries[(sequence - 1).toInt()]).entryHash)
            validate(lines(row))
            return row
        }

        fun members(station: String, device: String, log: MembershipLog, state: JSONObject, wall: ULong) =
            log.members().filter { it.status == MemberStatusKind.ACTIVE }.sortedBy { it.deviceId }.map { member ->
                val row = saved(state, member.deviceId, station, log)
                val status = when {
                    member.kind == "service" && (member.expiresAt ?: 0uL) <= wall -> "expired"
                    row == null -> "needsReview"
                    row.getLong("sequence").toULong() != log.head().seq -> "listChanged"
                    member.deviceId == device && "phone " + verifierReportProcess() !in lines(row) -> "processChanged"
                    else -> "reviewed"
                }
                mapOf("member" to member.deviceId, "status" to status)
            }

        fun store(state: JSONObject, candidate: JSONObject) {
            val rosters = if (state.has("process_rosters")) state.getJSONObject("process_rosters") else JSONObject()
            rosters.put(candidate.getString("member"), candidate)
            val rows = rosters.keys().asSequence().map { rosters.getJSONObject(it) }.toList()
            require(rows.sumOf { it.getJSONArray("lines").length() } <= 4096 &&
                rows.sumOf { it.optJSONArray("earlier")?.length() ?: 0 } <= 4096)
            state.put("process_rosters", rosters)
        }
    }
}

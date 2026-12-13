package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifiedReport
import uniffi.atem_client_ffi.VerifierRequirement
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.parseVerifierReportChallenge
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifierReportChallenge
import uniffi.atem_client_ffi.verifyVerifierReport

/** A read of an exact reviewed process. A later read of the same nonce can reveal a second process. */
internal class MobileMemberReportRound(val member: String, val slot: String, val process: String,
    station: String, private val log: MembershipLog, private val clock: () -> HostClock) {
    private val started = clock()
    private val target = requireNotNull(log.member(member))
    private val signer = (if (target.kind == "service") "service:" else "member:") + member
    private val expires = minOf(started.wallMs + 30_000uL, target.expiresAt ?: ULong.MAX_VALUE)
    val challenge = verifierReportChallenge(signer, slot, station, 1uL, started.wallMs, expires)
    val nonce = parseVerifierReportChallenge(challenge).nonce
    private val expected = canonicalJson(JSONObject().put("seq", log.head().seq.toLong()).put("hash", log.head().hash).toString())
    private val reports = mutableMapOf<String, String>()
    private var acceptedBody: String? = null
    private var accepted: VerifiedReport? = null

    fun requireSupport(required: VerifierRequirement) {
        val now = checkedWall()
        val report = requireNotNull(accepted)
        require(now < report.expiresAt && report.inventory.version >= required.minimumVersion &&
            required.action in report.inventory.actions)
    }

    fun request() = JSONObject().put("challenge", JSONObject(challenge)).put("expected", JSONObject(expected))

    private fun checkedWall(): ULong {
        val now = clock()
        require(now.bootId == started.bootId && now.monoMs >= started.monoMs &&
            now.monoMs - started.monoMs < expires - started.wallMs && now.wallMs >= started.wallMs && now.wallMs < expires)
        return now.wallMs
    }

    fun read(reply: JSONObject, history: MobileMemberReportHistory): Boolean {
        accepted = null
        val now = checkedWall()
        require(reply.keys().asSequence().toSet() == setOf("challenge", "expected", "reports") &&
            canonicalJson(reply.getJSONObject("challenge").toString()) == challenge &&
            canonicalJson(reply.getJSONObject("expected").toString()) == expected)
        val list = reply.getJSONArray("reports")
        require(list.length() <= 4)
        var match: VerifiedReport? = null
        var body: String? = null
        var invalid: Exception? = null
        for (i in 0 until list.length()) {
            try {
                val json = canonicalJson(list.getJSONObject(i).toString())
                require(json.toByteArray().size <= 16_384)
                val proof = verifyVerifierReport(log, json, challenge, now)
                val signed = signedObjectInfo(json).bodyJcs
                val previous = reports[proof.process]
                require(previous == null || signedObjectInfo(previous).bodyJcs == signed)
                reports.putIfAbsent(proof.process, json)
                if (proof.process == process) { match = proof; body = signed }
            } catch (failure: Exception) { invalid = failure }
        }
        // Preserve an authenticated disagreement even if an invalid sibling is also present.
        if (reports.keys.any { it != process }) {
            history.incident(slot, process, challenge, reports)
            throw MobileDeviceIdentityFailure("process_conflict")
        }
        invalid?.let { throw it }
        require(acceptedBody == null || body == acceptedBody)
        val result = match ?: return false
        require(result.atHead && result.head == log.head())
        history.inventory(slot, result)
        checkedWall()
        acceptedBody = body
        accepted = result
        return true
    }
}

/** Persist downgrade floors and signed disagreements separately from short-lived report rounds. */
internal class MobileMemberReportHistory(private val member: String, state: JSONObject, private val save: (String?, JSONObject) -> Unit) {
    private var previous = snapshot(state)
    private val history = previous?.let(::JSONObject) ?: JSONObject()
    private val slots = if (history.has(member)) history.getJSONObject(member) else JSONObject()

    fun inventory(slot: String, result: VerifiedReport) {
        val row = slots.optJSONObject(slot) ?: JSONObject()
        val version = result.inventory.version.toLong()
        val actions = result.inventory.actions
        require(version > 0 && actions.size in 1..64 && actions == actions.distinct().sorted() &&
            actions.all { it.matches(Regex("[a-z][a-z0-9_]{0,31}")) })
        if (row.has("version")) {
            val old = MobileTokenValidator.integer(row, "version")
            val earlier = MobileDeviceEnrollment.strings(row.getJSONArray("actions"))
            require(version >= old && actions.containsAll(earlier) && (version != old || earlier == actions))
            if (version == old) return
        }
        persist(slot, row.put("version", version).put("actions", JSONArray(actions)))
    }

    fun incident(slot: String, expected: String, challenge: String, reports: Map<String, String>) {
        require(reports.size in 1..4)
        val row = slots.optJSONObject(slot) ?: JSONObject()
        val incidents = row.optJSONObject("incidents") ?: JSONObject()
        val nonce = parseVerifierReportChallenge(challenge).nonce
        val item = incidents.optJSONObject(nonce) ?: JSONObject().put("expected", expected)
            .put("challenge", challenge).put("reports", JSONObject())
        require(item.getString("expected") == expected && item.getString("challenge") == challenge)
        val originals = item.getJSONObject("reports")
        for ((process, report) in reports) {
            if (!originals.has(process)) originals.put(process, report)
            else require(signedObjectInfo(originals.getString(process)).bodyJcs == signedObjectInfo(report).bodyJcs)
        }
        require(originals.length() <= 4)
        persist(slot, row.put("incidents", incidents.put(nonce, item)))
    }

    private fun persist(slot: String, row: JSONObject) {
        history.put(member, slots.put(slot, row))
        require(history.keys().asSequence().sumOf { history.getJSONObject(it).length() } <= 4096 &&
            history.toString().toByteArray().size <= 4_194_304)
        save(previous, history)
        previous = canonicalJson(history.toString())
    }

    data class Incident(val marker: String, val details: String)

    companion object {
        fun snapshot(state: JSONObject): String? =
            if (state.has("process_report_history")) canonicalJson(state.getJSONObject("process_report_history").toString()) else null

        fun incidents(state: JSONObject, member: String): Map<String, Incident> {
            if (!state.has("process_report_history")) return emptyMap()
            val ledger = state.getJSONObject("process_report_history")
            if (!ledger.has(member)) return emptyMap()
            val slots = ledger.getJSONObject(member)
            return slots.keys().asSequence().mapNotNull { slot ->
                val row = slots.getJSONObject(slot)
                if (!row.has("incidents")) return@mapNotNull null
                val incidents = row.getJSONObject("incidents")
                val details = incidents.keys().asSequence().sorted().map { nonce ->
                    val entry = incidents.getJSONObject(nonce)
                    val processes = entry.getJSONObject("reports").keys().asSequence().sorted().toList()
                    "Challenge " + nonce + "\nExpected " + entry.getString("expected") + "\nReported " + processes.joinToString(", ")
                }.toList()
                require(details.isNotEmpty())
                val marker = hashFields(listOf("astation-android-verifier-review-v1", member, slot,
                    canonicalJson(incidents.toString())).map { it.toByteArray() })
                slot to Incident(marker, (listOf(slot) + details).joinToString("\n"))
            }.toMap()
        }
    }
}

package build.agora.astation_mobile

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifierRequirement
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.signedObjectInfo

/** One Station's reviewed processes, retained replica leases and service key reports. */
internal class MobileGrantStation(val station: String, selected: Boolean, private val identity: MobileDeviceIdentity,
    private val log: MembershipLog, private val required: VerifierRequirement, private val clock: () -> HostClock,
    private val current: () -> Boolean, private val post: suspend (String, JSONObject?) -> JSONObject,
    private val service: MobileIntegrationApproval?) {
    private val head = log.head()
    private val state = requireNotNull(identity.homeCheckpoint(station))
    val roster = requireNotNull(MobileStationServers.saved(state))
    private val processRoster = rosterText(state)
    private val members = log.members().filter { it.status == MemberStatusKind.ACTIVE }
    private val services = members.filter { it.kind == "service" }.map { it.deviceId }.sorted()
    val rounds: List<MobileMemberReportRound>
    private val reporter: MobileVerifierCheck?
    val waitsForProcess get() = rounds.any { it.member != identity.deviceId || it.slot != reporter?.slot }
    private var stationEvidence: MobileStationEvidence? = null
    private var retainedKeys: Set<String>? = null
    val heldKeys get() = requireNotNull(retainedKeys)

    init {
        var answersLocally = false
        rounds = members.flatMap { member ->
            val row = MobileProcessReview.saved(state, member.deviceId, station, log)
            if (row == null && (!selected || member.kind == "service")) return@flatMap emptyList()
            require(row != null && MobileTokenValidator.integer(row, "sequence").toULong() == head.seq)
            require(member.kind == "native" || (member.kind == "service" && (member.expiresAt ?: 0uL) > clock().wallMs))
            if (member.deviceId == identity.deviceId) answersLocally = row.opt("localReporterSlot") == "phone"
            val incidents = MobileMemberReportHistory.incidents(state, member.deviceId)
            MobileProcessReview.lines(row).map { line ->
                val slot = line.substringBefore(' ')
                if (row.optJSONObject("reviewedIncidents")?.opt(slot) != incidents[slot]?.marker)
                    throw MobileDeviceIdentityFailure("process_conflict")
                MobileMemberReportRound(member.deviceId, slot, line.substringAfter(' '), station, log, clock)
            }
        }
        reporter = if (answersLocally) MobileVerifierCheck(identity.deviceId, station, log) else null
    }

    private fun rosterText(checkpoint: JSONObject) =
        checkpoint.optJSONObject("process_rosters")?.let { canonicalJson(it.toString()) }

    fun checkRoster() {
        val saved = requireNotNull(identity.homeCheckpoint(station))
        val genesis = if (saved.optBoolean("joined")) saved.getString("genesis")
            else signedObjectInfo(saved.getString("entry")).entryHash
        require(genesis == log.genesisHash() && saved.getString("account") == log.accountId() &&
            roster == MobileStationServers.saved(saved) && processRoster == rosterText(saved))
    }

    private suspend fun readProcesses(issue: Boolean) {
        for (batch in rounds.chunked(8)) coroutineScope {
            batch.map { round -> async {
                val reply = if (issue) post("verifier-reports", round.request())
                    else post("verifier-reports/" + round.nonce, null)
                val saved = requireNotNull(identity.homeCheckpoint(station))
                val history = MobileMemberReportHistory(round.member, saved) { previous, ledger ->
                    check(current())
                    val latest = requireNotNull(identity.homeCheckpoint(station))
                    require(MobileMemberReportHistory.snapshot(latest) == previous)
                    identity.homeCheckpoint(station, latest.put("process_report_history", ledger))
                }
                if (!round.read(reply, history) && !issue) throw MobileDeviceIdentityFailure("process_unanswered")
            } }.awaitAll()
        }
    }

    private fun observe(reply: JSONObject, start: Long) {
        val next = MobileStationServers.snapshot(reply, station, log).evidence(roster, required, start)
        stationEvidence = stationEvidence?.including(next) ?: next
        require(clock().monoMs < requireNotNull(stationEvidence).deadline.toULong())
    }

    private suspend fun readServices(): Set<String> {
        val held = mutableSetOf<String>()
        // Each enrollment page must attest the proposed key on the same replica generations.
        val pages = if (service == null) services.chunked(64) else services.filter { it != service.service }.chunked(63)
            .ifEmpty { listOf(emptyList()) }.map { (it + service.service).sorted() }
        for (page in pages) {
            val expected = JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)
            val start = clock().monoMs.toLong()
            val reply = post("verifiers/services", JSONObject().put("member_ids", JSONArray(page)).put("expected", expected))
            val rows = reply.remove("services") as JSONArray
            require(rows.length() == page.size)
            observe(reply, start)
            for ((index, id) in page.withIndex()) {
                val row = rows.getJSONObject(index)
                require(row.get("id") == id)
                if (row.keys().asSequence().toSet() == setOf("id")) {
                    require(id != service?.service)
                    continue
                }
                require(row.keys().asSequence().toSet() == setOf("id", "auth_key"))
                val key = row.getJSONObject("auth_key")
                require(key.keys().asSequence().toSet() == setOf("alg", "pub") && key.get("alg") == "p256")
                if (service != null && id == service.service && service.choice.change == MobileIntegrationChange.approve) {
                    require(canonicalJson(key.toString()) == canonicalJson(service.subject.getJSONObject("auth_key").toString()))
                } else {
                    val signed = requireNotNull(log.member(id)).authKey
                    require(signed.alg == KeyAlg.P256 && MobileDeviceEnrollment.bytes(key.getString("pub"), 65).contentEquals(signed.raw))
                }
                held.add(id)
            }
        }
        return held
    }

    suspend fun start(check: () -> Unit) {
        readProcesses(issue = true)
        reporter?.answer(log, { check() }, { clock().wallMs },
            post = { path, body -> post(path, body) },
            sign = { challenge ->
                check()
                identity.verifierReport(log, reporter.anchor, challenge, reporter.slot, station, clock().wallMs, current)
            })
    }

    suspend fun collect() {
        readProcesses(issue = false)
        val start = clock().monoMs.toLong()
        observe(post("verifiers", null), start)
        val keys = readServices()
        require(retainedKeys == null || retainedKeys == keys)
        retainedKeys = keys
    }

    fun requireLive() {
        rounds.forEach { it.requireSupport(required) }
        require(clock().monoMs < requireNotNull(stationEvidence).deadline.toULong())
    }
}

package build.agora.astation_mobile

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.membershipRequiredVersion

/** One unsigned action, with the same host channels, process challenges and Station leases across consent. */
internal class MobileHostGrantEvidence(private val station: String, private val identity: MobileDeviceIdentity,
    private val log: MembershipLog, private val body: String,
    private val hosts: Set<String>, private val inventory: (String, MembershipLog) -> VerifierInventory?,
    private val clock: () -> HostClock, private val current: () -> Boolean,
    private val enrollment: suspend () -> Unit, private val post: suspend (String, JSONObject?) -> JSONObject) {
    private val required = requireNotNull(membershipRequiredVersion(body))
    private val genesis = log.genesisHash()
    private val head = log.head()
    private val origins = identity.verifierOrigins(genesis, station, retain = true)
    private val state = requireNotNull(identity.homeCheckpoint(station))
    private val roster = requireNotNull(MobileStationServers.saved(state))
    private val processRoster = rosterText(state)
    private val members = log.members().filter { it.status == MemberStatusKind.ACTIVE }
    private val services = members.filter { it.kind == "service" }.map { it.deviceId }.sorted()
    private val rounds: List<MobileMemberReportRound>
    private val reporter: MobileVerifierCheck?
    private var started = false
    private var stationEvidence: MobileStationEvidence? = null
    private var custody: Set<String>? = null
    private var complete = false

    init {
        // This login holds a resource-bound token for one Station.
        if (origins != setOf(station)) throw MobileDeviceIdentityFailure("station_sign_in_required")
        var answersLocally = false
        rounds = members.flatMap { member ->
            val row = MobileProcessReview.saved(state, member.deviceId, station, log)
            if (member.kind == "service" && row == null) return@flatMap emptyList()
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

    private fun checkContext(latest: MembershipLog) {
        require(current() && latest.frozen() == null && latest.head() == head &&
            latest.genesisHash() == genesis && latest.accountId() == log.accountId())
        val manager = requireNotNull(latest.member(identity.deviceId))
        require(manager.kind == "native" && manager.status == MemberStatusKind.ACTIVE && "manage" in manager.roles)
        require(identity.verifierOrigins(genesis, station) == origins)
        val saved = requireNotNull(identity.homeCheckpoint(station))
        require(roster == MobileStationServers.saved(saved) && processRoster == rosterText(saved))
        for (host in hosts) {
            val report = inventory(host, latest)
            if (report == null || report.version < required.minimumVersion || required.action !in report.actions)
                throw MobileDeviceIdentityFailure("unconfirmed_hosts")
        }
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
        for (page in services.chunked(64)) {
            val expected = JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)
            val start = clock().monoMs.toLong()
            val reply = post("verifiers/services", JSONObject().put("member_ids", JSONArray(page)).put("expected", expected))
            val rows = reply.remove("services") as JSONArray
            require(rows.length() == page.size)
            observe(reply, start)
            for ((index, id) in page.withIndex()) {
                val row = rows.getJSONObject(index)
                require(row.get("id") == id)
                if (row.keys().asSequence().toSet() == setOf("id")) continue
                require(row.keys().asSequence().toSet() == setOf("id", "auth_key"))
                val key = row.getJSONObject("auth_key")
                val signed = requireNotNull(log.member(id)).authKey
                require(key.keys().asSequence().toSet() == setOf("alg", "pub") && key.get("alg") == "p256" &&
                    signed.alg == KeyAlg.P256 && MobileDeviceEnrollment.bytes(key.getString("pub"), 65).contentEquals(signed.raw))
                held.add(id)
            }
        }
        require(services.all { it in held || rounds.any { round -> round.member == it } })
        return held
    }

    suspend fun refresh(latest: MembershipLog) {
        complete = false
        checkContext(latest)
        enrollment()
        if (!started) {
            readProcesses(issue = true)
            reporter?.answer(latest, { checkContext(latest) }, { clock().wallMs },
                post = { path, body -> post(path, body) },
                sign = { challenge ->
                    checkContext(latest)
                    identity.verifierReport(latest, reporter.anchor, challenge, reporter.slot, station, clock().wallMs, current)
                })
            if (rounds.any { it.member != identity.deviceId || it.slot != reporter?.slot }) delay(5_000)
            started = true
        }
        readProcesses(issue = false)
        val start = clock().monoMs.toLong()
        observe(post("verifiers", null), start)
        val held = readServices()
        require(custody == null || custody == held)
        custody = held
        checkParticipants(latest)
        complete = true
    }

    fun requireSupport(exact: String, latest: MembershipLog) {
        require(complete && exact == body)
        checkParticipants(latest)
    }

    private fun checkParticipants(latest: MembershipLog) {
        checkContext(latest)
        rounds.forEach { it.requireSupport(required) }
        // A lapsed service needs independent Portal proof of custody.
        if (requireNotNull(custody).any { (latest.member(it)?.expiresAt ?: 0uL) <= clock().wallMs })
            throw MobileDeviceIdentityFailure("service_custody_expired")
        require(clock().monoMs < requireNotNull(stationEvidence).deadline.toULong())
    }
}

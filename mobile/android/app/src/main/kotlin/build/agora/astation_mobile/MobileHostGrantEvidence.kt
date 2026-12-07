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
    private val enrollment: suspend () -> Unit, private val post: suspend (String, JSONObject?) -> JSONObject,
    private val service: MobileIntegrationApproval? = null, private val selectedHosts: (MembershipLog) -> Unit = {},
    private val custodyRecords: (suspend () -> List<Map<String, Any>>)? = null) {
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
    private var lapsedServices: Set<String>? = null
    private var custodyDeadline = Long.MAX_VALUE
    private var wallAtCheck = clock()

    private fun expired(): Set<String> {
        val time = clock()
        require(time.bootId == wallAtCheck.bootId && time.monoMs >= wallAtCheck.monoMs)
        val elapsed = time.monoMs - wallAtCheck.monoMs
        require(ULong.MAX_VALUE - wallAtCheck.wallMs >= elapsed)
        val wall = maxOf(time.wallMs, wallAtCheck.wallMs + elapsed)
        wallAtCheck = time.copy(wallMs = wall)
        if (service != null && wall >= service.expiresAt) throw MobileLoginFailure("integration_changed")
        return members.filter { it.kind == "service" && (it.expiresAt ?: 0uL) <= wall }.map { it.deviceId }.toSet()
    }

    init {
        if (service != null) {
            require(service.exact == body && service.station == station)
            val existing = log.member(service.service)
            if (service.choice.change == MobileIntegrationChange.approve) require(existing == null)
            else require(existing?.kind == "service" && existing.status == MemberStatusKind.ACTIVE &&
                uniffi.atem_client_ffi.serviceKeyFingerprint(existing.authKey) == service.fingerprint)
        }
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
        selectedHosts(latest)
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
        val lapsed = expired()
        require(lapsedServices == null || lapsedServices == lapsed)
        if (lapsed.isNotEmpty()) {
            val fetch = custodyRecords ?: throw MobileDeviceIdentityFailure("service_custody_expired")
            custodyDeadline = minOf(custodyDeadline, clock().monoMs.toLong() + 30_000)
            val records = fetch()
            for (id in lapsed) {
                val row = records.singleOrNull { "svc-" + it["id"] == id }
                if (row == null || row["stationRemoved"] == true || row["state"] !in listOf("expired", "ready", "waiting_for_host", "provisioning") ||
                    row["r9Svc"] != log.serviceKeyFingerprint(id)) throw MobileDeviceIdentityFailure("service_custody_expired")
            }
        }
        val held = readServices()
        require(held.containsAll(lapsed))
        lapsedServices = lapsed
        require(custody == null || custody == held)
        custody = held
        checkParticipants(latest)
        complete = true
    }

    fun requireSupport(exact: String, latest: MembershipLog) {
        require(complete && exact == body)
        checkParticipants(latest)
    }

    fun participants(): String {
        require(complete)
        return listOf("Station: " + station + " (revision " + roster.revision + ")",
            "Replicas: " + roster.replicas.joinToString(), "Hosts: " + hosts.sorted().joinToString(),
            "Station-held services: " + requireNotNull(custody).sorted().joinToString(),
            "Device and SDK processes: " + rounds.joinToString { it.member + " / " + it.slot + " / " + it.process }).joinToString("\n")
    }

    private fun checkParticipants(latest: MembershipLog) {
        checkContext(latest)
        rounds.forEach { it.requireSupport(required) }
        if (expired() != lapsedServices || clock().monoMs.toLong() >= custodyDeadline)
            throw MobileDeviceIdentityFailure("service_custody_expired")
        require(clock().monoMs < requireNotNull(stationEvidence).deadline.toULong())
    }
}

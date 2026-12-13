package build.agora.astation_mobile

import kotlinx.coroutines.delay
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.membershipRequiredVersion

/** One unsigned action, with the same host channels, process challenges and Station leases across consent. */
internal class MobileHostGrantEvidence(private val station: String, private val identity: MobileDeviceIdentity,
    private val log: MembershipLog, private val body: String,
    private val hosts: Set<String>, private val inventory: (String, MembershipLog) -> VerifierInventory?,
    private val clock: () -> HostClock, private val current: () -> Boolean,
    private val enrollment: suspend () -> Unit, private val post: suspend (String, String, JSONObject?) -> JSONObject,
    private val service: MobileIntegrationApproval? = null, private val selectedHosts: (MembershipLog) -> Unit = {},
    private val custodyOrigin: String, private val custodyRecords: (suspend () -> List<Map<String, Any>>)? = null) {
    private val required = requireNotNull(membershipRequiredVersion(body))
    private val genesis = log.genesisHash()
    private val head = log.head()
    private val origins = identity.verifierOrigins(genesis, station, retain = true)
    private val members = log.members().filter { it.status == MemberStatusKind.ACTIVE }
    private val services = members.filter { it.kind == "service" }.map { it.deviceId }.sorted()
    private val stations = origins.map { origin ->
        MobileGrantStation(origin, origin == station, identity, log, required, clock, current,
            { path, payload -> post(origin, path, payload) }, service?.takeIf { origin == it.station })
    }
    private var started = false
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
        val request = JSONObject(body)
        require(request.get("account_id") == log.accountId() && request.get("genesis_hash") == genesis &&
            request.get("signer") == identity.deviceId && request.get("prev_hash") == head.hash &&
            MobileTokenValidator.integer(request, "seq").toULong() == head.seq + 1uL)
        if (service != null) {
            require(service.exact == body && service.station == station)
            val existing = log.member(service.service)
            if (service.choice.change == MobileIntegrationChange.approve) require(existing == null)
            else require(existing?.kind == "service" && existing.status == MemberStatusKind.ACTIVE &&
                uniffi.atem_client_ffi.serviceKeyFingerprint(existing.authKey) == service.fingerprint)
        }
    }

    private fun checkContext(latest: MembershipLog) {
        require(current() && latest.frozen() == null && latest.head() == head &&
            latest.genesisHash() == genesis && latest.accountId() == log.accountId())
        val manager = requireNotNull(latest.member(identity.deviceId))
        require(manager.kind == "native" && manager.status == MemberStatusKind.ACTIVE && "manage" in manager.roles)
        require(identity.verifierOrigins(genesis, station) == origins)
        stations.forEach { it.checkRoster() }
        selectedHosts(latest)
        for (host in hosts) {
            val report = inventory(host, latest)
            if (report == null || report.version < required.minimumVersion || required.action !in report.actions)
                throw MobileDeviceIdentityFailure("unconfirmed_hosts")
        }
    }

    suspend fun refresh(latest: MembershipLog) {
        complete = false
        checkContext(latest)
        enrollment()
        if (!started) {
            for (source in stations) source.start { checkContext(latest) }
            if (stations.any { it.waitsForProcess }) delay(5_000)
            started = true
        }
        val lapsed = expired()
        require(lapsedServices == null || lapsedServices == lapsed)
        if (lapsed.isNotEmpty()) {
            if (custodyOrigin !in origins) throw MobileDeviceIdentityFailure("service_custody_expired")
            val fetch = custodyRecords ?: throw MobileDeviceIdentityFailure("service_custody_expired")
            custodyDeadline = minOf(custodyDeadline, clock().monoMs.toLong() + 30_000)
            val records = fetch()
            for (id in lapsed) {
                val row = records.singleOrNull { "svc-" + it["id"] == id }
                if (row == null || row["stationRemoved"] == true || row["state"] !in listOf("expired", "ready", "waiting_for_host", "provisioning") ||
                    row["r9Svc"] != log.serviceKeyFingerprint(id)) throw MobileDeviceIdentityFailure("service_custody_expired")
            }
        }
        for (source in stations) {
            checkContext(latest)
            source.collect()
            val heldExpired = source.heldKeys.intersect(lapsed)
            if (heldExpired != (if (source.station == custodyOrigin) lapsed else emptySet()))
                throw MobileDeviceIdentityFailure("service_custody_expired")
        }
        val covered = stations.flatMap { it.heldKeys + it.rounds.map { round -> round.member } }.toSet()
        require(covered.containsAll(services))
        lapsedServices = lapsed
        checkParticipants(latest)
        complete = true
    }

    fun requireSupport(exact: String, latest: MembershipLog) {
        require(complete && exact == body)
        checkParticipants(latest)
    }

    fun participants(): String {
        require(complete)
        return buildList {
            add("Hosts: " + hosts.sorted().joinToString())
            for (source in stations) {
                add("Station: " + source.station + " (revision " + source.roster.revision + ")")
                add("Replicas: " + source.roster.replicas.joinToString())
                add("Station-held services: " + source.heldKeys.sorted().joinToString())
                add("Device and SDK processes: " + source.rounds.joinToString { it.member + " / " + it.slot + " / " + it.process })
            }
        }.joinToString("\n")
    }

    private fun checkParticipants(latest: MembershipLog) {
        checkContext(latest)
        stations.forEach { it.requireLive() }
        if (expired() != lapsedServices || clock().monoMs.toLong() >= custodyDeadline)
            throw MobileDeviceIdentityFailure("service_custody_expired")
    }
}

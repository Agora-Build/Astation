package build.agora.astation_mobile

import android.os.SystemClock
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.VerifierRequirement

internal data class MobileStationReplica(val id: String, val generation: Long?, val inventory: VerifierInventory?, val leaseMs: Long?)

internal data class MobileStationSnapshot(val roster: MobileStationServers, val replicas: List<MobileStationReplica>) {
    fun evidence(reviewed: MobileStationServers, required: VerifierRequirement, startedAt: Long): MobileStationEvidence {
        require(roster == reviewed)
        val generations = replicas.map { replica ->
            val inventory = requireNotNull(replica.inventory)
            require(inventory.version >= required.minimumVersion && required.action in inventory.actions)
            requireNotNull(replica.generation)
        }
        return MobileStationEvidence(generations, Math.addExact(startedAt, replicas.minOf { requireNotNull(it.leaseMs) }))
    }
}

internal data class MobileStationEvidence(val generations: List<Long>, val deadline: Long) {
    fun including(next: MobileStationEvidence): MobileStationEvidence {
        require(generations == next.generations)
        return copy(deadline = minOf(deadline, next.deadline))
    }
}

internal data class MobileStationServers(val revision: Long, val replicas: List<String>) {
    init {
        require(revision in 1..9_007_199_254_740_991L && replicas.size in 1..64 &&
            replicas == replicas.distinct().sorted() && replicas.all { it.matches(Regex("[A-Za-z0-9._:-]{1,128}")) })
    }

    fun toJson() = JSONObject().put("revision", revision).put("replicas", JSONArray(replicas))

    companion object {
        fun saved(state: JSONObject): MobileStationServers? {
            if (!state.has("station_servers")) return null
            val stored = state.getJSONObject("station_servers")
            return MobileStationServers(MobileTokenValidator.integer(stored, "revision"),
                MobileDeviceEnrollment.strings(stored.getJSONArray("replicas")))
        }

        // A configured replica belongs in the review even when it has no live report.
        fun snapshot(response: JSONObject, station: String, log: MembershipLog): MobileStationSnapshot {
            require(response.keys().asSequence().toSet() == setOf("origin", "roster_generation", "account_id", "genesis_hash", "head", "replicas"))
            require(response.get("origin") == station && response.get("account_id") == log.accountId() &&
                response.get("genesis_hash") == log.genesisHash() && log.frozen() == null)
            val head = response.getJSONObject("head")
            require(head.keys().asSequence().toSet() == setOf("seq", "hash") &&
                MobileTokenValidator.integer(head, "seq").toULong() == log.head().seq && head.get("hash") == log.head().hash)
            val rows = response.getJSONArray("replicas")
            require(rows.length() in 1..64)
            val replicas = (0 until rows.length()).map { index ->
                val row = rows.getJSONObject(index)
                val keys = row.keys().asSequence().toSet()
                require(keys == setOf("id") || keys == setOf("id", "connection_generation") ||
                    keys == setOf("id", "connection_generation", "verifier", "authorization_ms_left"))
                val generation = if (row.has("connection_generation")) MobileTokenValidator.integer(row, "connection_generation").also { require(it > 0) } else null
                val lease = if (row.has("verifier")) MobileTokenValidator.integer(row, "authorization_ms_left").also { require(it in 1..30_000) } else null
                val inventory = if (lease != null) {
                    val verifier = row.getJSONObject("verifier")
                    val version = MobileTokenValidator.integer(verifier, "version")
                    require(verifier.keys().asSequence().toSet() == setOf("version", "actions") && version in 1..4_294_967_295L)
                    val actions = MobileDeviceEnrollment.strings(verifier.getJSONArray("actions"))
                    require(actions.size in 1..64 && actions == actions.distinct().sorted() &&
                        actions.all { it.matches(Regex("[a-z][a-z0-9_]{0,31}")) })
                    VerifierInventory(version.toUInt(), actions)
                } else null
                MobileStationReplica(row.get("id") as String, generation, inventory, lease)
            }
            return MobileStationSnapshot(MobileStationServers(MobileTokenValidator.integer(response, "roster_generation"), replicas.map { it.id }), replicas)
        }
    }
}

internal class MobileStationServerReview(val station: String, val member: String, log: MembershipLog,
    val previous: MobileStationServers?, val candidate: MobileStationServers, val otherStations: List<String> = emptyList()) {
    val id = UUID.randomUUID().toString()
    private val account = log.accountId()
    private val genesis = log.genesisHash()
    private val head: LogHead = log.head()
    private val openedAt = SystemClock.elapsedRealtime()

    init { require(previous == null || candidate.revision > previous.revision || candidate == previous) }

    fun check(origin: String, device: String, log: MembershipLog, state: JSONObject) {
        require(station == origin && member == device && account == log.accountId() && genesis == log.genesisHash() &&
            head == log.head() && log.frozen() == null && previous == MobileStationServers.saved(state) &&
            SystemClock.elapsedRealtime() - openedAt in 0 until 300_000)
    }

    fun presentation() = mapOf("id" to id, "station" to station, "revision" to candidate.revision,
        "servers" to candidate.replicas, "previous" to previous?.replicas, "accepted" to (candidate == previous),
        "otherStations" to otherStations)
}

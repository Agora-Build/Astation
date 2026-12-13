package build.agora.astation_mobile

import android.os.SystemClock
import org.json.JSONObject
import uniffi.atem_client_ffi.stationRouteOffer
import uniffi.atem_client_ffi.stationRouteVerifyAccepted

/** One authenticated home connection. Its replacement starts with no offers to acknowledge. */
internal class MobileStationRoute(private val clock: () -> Long = SystemClock::elapsedRealtime) {
    data class Scope(val station: String, val manager: String, val host: String, val session: String,
        val account: String, val genesis: String, val trust: Long, val relayOnly: Boolean)

    data class Receipt(val routeRevision: ULong, val policyRevision: Long, val directBlocked: Boolean)

    private data class Pending(val scope: Scope, val offer: String, val policyRevision: Long, val deadline: Long)
    private var pending: Pending? = null
    private val seen = mutableMapOf<String, Long>()

    fun offer(raw: String, scope: Scope, token: String): String? {
        if (raw.toByteArray().size > MAX_BYTES || token.isEmpty()) return null
        val request = JSONObject(raw).optJSONObject("data")?.optJSONObject("request") ?: return null
        val id = request.opt("id") as? String ?: return null
        val host = request.optJSONObject("context") ?: return null
        val now = clock()
        seen.entries.removeAll { it.value <= now }
        if (id in seen || seen.size >= 128 || host.opt("astation_id") != scope.manager ||
            host.opt("atem_id") != scope.host || host.opt("host_device_id") != scope.host ||
            host.opt("session_id") != scope.session || host.opt("account_id") != scope.account ||
            host.opt("genesis_hash") != scope.genesis || (host.opt("host_trust_gen") as? Number)?.toString() != scope.trust.toString()) return null
        // The SDK validates the original bytes, including field types and numeric spelling, before signing.
        val signed = stationRouteOffer(raw, scope.station, scope.relayOnly, token)
        if (signed.toByteArray().size > MAX_BYTES) return null
        val deadline = now + 30_000
        seen[id] = deadline
        pending = Pending(scope, signed, MobileDeviceEnrollment.number(request, "policy_revision"), deadline)
        return signed
    }

    fun accept(raw: String, scope: Scope, token: String): Receipt? {
        val attempt = pending ?: return null
        if (clock() >= attempt.deadline || attempt.scope != scope) { pending = null; return null }
        if (raw.toByteArray().size > MAX_BYTES || token.isEmpty()) return null
        val revision = stationRouteVerifyAccepted(attempt.offer, raw, token)
        pending = null
        val blocked = JSONObject(raw).getJSONObject("data").getJSONObject("accepted").get("direct_blocked") as Boolean
        return Receipt(revision, attempt.policyRevision, blocked)
    }

    companion object { const val MAX_BYTES = 4096 }
}

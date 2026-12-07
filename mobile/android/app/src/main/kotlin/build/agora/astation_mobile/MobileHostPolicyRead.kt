package build.agora.astation_mobile

import android.os.SystemClock
import org.json.JSONObject
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.LogHead

/** One manager attachment. A host's change notification invalidates its last reviewed policy. */
internal class MobileHostPolicyRead(private val head: LogHead, private val now: () -> Long = SystemClock::elapsedRealtime,
    private val send: () -> String) {
    data class Policy(val relayOnly: Boolean, val revision: ULong)
    var policy: Policy? = null
        private set
    private var request: String? = null
    private var deadline = 0L
    private var revisionFloor = 0uL
    private var refreshAfterReply = false

    fun read() {
        if (request != null) return
        policy = null
        deadline = now() + 15_000
        request = send()
    }

    fun tick() {
        if (request != null && now() >= deadline) finishRead()
    }

    private fun finishRead() {
        request = null
        if (refreshAfterReply) { refreshAfterReply = false; read() }
    }

    private fun checkHead(json: String) {
        check(MobileMembershipPages.head(JSONObject(json).getJSONObject("data")) == head) {
            "The host's policy belongs to a different device list head."
        }
    }

    fun receive(event: ClientEvent): Boolean {
        when (event) {
            is ClientEvent.HostPolicy -> {
                if (event.observed !in setOf("ready", "not_ready") || event.re != request || event.requestId != null) return false
                checkHead(event.json)
                if (now() < deadline && !refreshAfterReply && event.revision >= revisionFloor) {
                    revisionFloor = event.revision
                    policy = if (event.outcome == "current" && event.state == "durable") Policy(event.relayOnly, event.revision) else null
                }
                finishRead()
            }
            is ClientEvent.HostPolicyChanged -> {
                if (event.observed !in setOf("ready", "not_ready")) return false
                checkHead(event.json)
                if (event.revision < revisionFloor) return false
                revisionFloor = event.revision
                policy = null
                if (request != null) refreshAfterReply = true else read()
            }
            is ClientEvent.Error -> {
                if (event.re == null || event.re != request) return false
                finishRead()
            }
            else -> return false
        }
        return true
    }
}

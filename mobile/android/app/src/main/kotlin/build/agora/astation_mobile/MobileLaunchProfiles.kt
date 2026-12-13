package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkRequestValid
import uniffi.atem_client_ffi.hostWorkResultAnswers

internal fun WelcomeInfo.hostWorkRequest(op: String, exchangeId: String, requestId: String? = null,
    fields: JSONObject = JSONObject()): String {
    val host = JSONObject().put("account_id", accountId).put("atem_device_id", atemDeviceId)
        .put("host_trust_gen", hostTrustGen.toLong())
    val data = fields.put("v", 1).put("op", op).put("id", exchangeId).put("host", host).put("request_id", requestId)
    val json = JSONObject().put("type", "session").put("data", data).toString()
    require(hostWorkRequestValid(json))
    return json
}

/** Profile choices belong to the authenticated host attachment that supplied them. */
internal class MobileLaunchProfiles(private val welcome: WelcomeInfo) {
    var rows = emptyList<Map<String, Any>>()
        private set
    var notice: String? = null
        private set
    private var request: String? = null
    private var requestId: String? = null
    private var deadline = 0L
    var needsReconnect = false
        private set

    fun load(now: Long, send: (String) -> Unit) {
        if (request != null || needsReconnect) return
        rows = emptyList()
        if ("control" !in welcome.permissions) { notice = "Control access is required to launch an agent."; return }
        if ("host.launch" !in welcome.features) { notice = "Remote launch is disabled on this Atem."; return }
        val id = UUID.randomUUID().toString()
        val json = welcome.hostWorkRequest("host_profiles", id)
        request = json
        requestId = id
        deadline = now + 15_000
        notice = "Loading agent profiles..."
        send(json)
    }

    fun tick(now: Long): Boolean {
        if (request == null || now < deadline) return false
        needsReconnect = true
        return finish("Atem did not return its profiles. Reconnect to try again.")
    }

    fun refused(re: String?, code: String): Boolean {
        if (requestId == null || re != requestId) return false
        return finish("Atem refused the profile list ($code).")
    }

    fun receive(json: String): Boolean {
        val pending = request ?: return false
        val data = JSONObject(json).getJSONObject("data")
        if (data.opt("re") != requestId) return false
        require(data.opt("attachment_gen") == welcome.attachmentGen && data.opt("channel_id") == welcome.channelId &&
            hostWorkResultAnswers(pending, data.toString()))
        val profiles = data.getJSONObject("result").getJSONArray("profiles")
        val choices = (0 until profiles.length()).map { i ->
            val p = profiles.getJSONObject(i)
            mapOf("host" to welcome.atemDeviceId, "id" to p.getString("id"), "name" to p.getString("label"),
                "provider" to p.getString("provider"), "revision" to MobileDeviceEnrollment.number(p, "revision"))
        }
        if (choices.distinctBy { it["id"] }.size != choices.size)
            return finish("Atem returned duplicate agent profiles. Refresh to try again.")
        rows = choices
        return finish(if (rows.isEmpty()) "No agent profiles are approved for this phone on Atem." else null)
    }

    private fun finish(message: String?): Boolean {
        request = null
        requestId = null
        notice = message
        return true
    }
}

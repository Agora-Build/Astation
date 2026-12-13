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

internal data class MobileAgentOptions(val auth: List<String>, val model: String?, val models: List<String>) {
    fun allows(mode: String?, choice: String?) = mode != null && mode in auth && (choice == null || choice in models)
}

/** Profile choices belong to the authenticated host attachment that supplied them. */
internal class MobileLaunchProfiles(private val welcome: WelcomeInfo) {
    var rows = emptyList<Map<String, Any>>()
        private set
    var notice: String? = null
        private set
    private data class Call(val op: String, val wire: String)
    private val calls = mutableMapOf<String, Call>()
    private var profileRows: List<Map<String, Any>>? = null
    private var offered: Map<Pair<String, Long>, MobileAgentOptions>? = null
    private var deadline = 0L
    var needsReconnect = false
        private set
    /** On a host listing `host.agent_options`, a profile is offered only with its modes and models. */
    val agentOptions get() = "host.agent_options" in welcome.features

    fun options(profile: String, revision: Long) = offered?.get(profile to revision)

    fun load(now: Long, send: (String) -> Unit) {
        if (calls.isNotEmpty() || needsReconnect) return
        rows = emptyList()
        profileRows = null
        offered = null
        if ("control" !in welcome.permissions) { notice = "Control access is required to launch an agent."; return }
        if ("host.launch" !in welcome.features) { notice = "Remote launch is disabled on this Atem."; return }
        val ops = if (agentOptions) listOf("host_profiles", "host_agent_options") else listOf("host_profiles")
        for (op in ops) {
            val id = UUID.randomUUID().toString()
            calls[id] = Call(op, welcome.hostWorkRequest(op, id))
        }
        deadline = now + 15_000
        notice = "Loading agent profiles..."
        for (call in calls.values.toList()) send(call.wire)
    }

    fun tick(now: Long): Boolean {
        if (calls.isEmpty() || now < deadline) return false
        needsReconnect = true
        return finish("Atem did not return its profiles. Reconnect to try again.")
    }

    fun refused(re: String?, code: String): Boolean {
        val call = calls[re ?: return false] ?: return false
        return finish(if (call.op == "host_agent_options") "Atem did not return each profile's sign-in options. Refresh to try again."
            else "Atem refused the profile list ($code).")
    }

    fun receive(json: String): Boolean {
        val data = JSONObject(json).getJSONObject("data")
        val re = data.opt("re") as? String ?: return false
        val pending = calls[re] ?: return false
        require(data.opt("attachment_gen") == welcome.attachmentGen && data.opt("channel_id") == welcome.channelId &&
            hostWorkResultAnswers(pending.wire, data.toString()))
        calls.remove(re)
        val result = data.getJSONObject("result")
        if (pending.op == "host_agent_options") {
            val list = result.getJSONArray("options")
            offered = (0 until list.length()).associate { i ->
                val o = list.getJSONObject(i)
                fun names(key: String) = o.getJSONArray(key).let { a -> (0 until a.length()).map { a.get(it) as String } }
                (o.getString("profile_id") to MobileDeviceEnrollment.number(o, "profile_revision")) to
                    MobileAgentOptions(names("auth"), if (o.has("model")) o.getString("model") else null, names("models"))
            }
        } else {
            val profiles = result.getJSONArray("profiles")
            val choices = (0 until profiles.length()).map { i ->
                val p = profiles.getJSONObject(i)
                mapOf("host" to welcome.atemDeviceId, "id" to p.getString("id"), "name" to p.getString("label"),
                    "provider" to p.getString("provider"), "revision" to MobileDeviceEnrollment.number(p, "revision"))
            }
            if (choices.distinctBy { it["id"] }.size != choices.size)
                return finish("Atem returned duplicate agent profiles. Refresh to try again.")
            profileRows = choices
        }
        if (calls.isNotEmpty()) return true
        val choices = requireNotNull(profileRows)
        val known = offered
        if (known != null && choices.any { known[it["id"] as String to it["revision"] as Long] == null })
            return finish("Atem did not return each profile's sign-in options. Refresh to try again.")
        rows = choices.map { row ->
            val o = known?.get(row["id"] as String to row["revision"] as Long) ?: return@map row
            row + listOfNotNull<Pair<String, Any>>("auth" to o.auth, "models" to o.models, o.model?.let { "model" to it })
        }
        return finish(if (rows.isEmpty()) "No agent profiles are approved for this phone on Atem." else null)
    }

    private fun finish(message: String?): Boolean {
        calls.clear()
        notice = message
        return true
    }
}

package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultAnswers

internal data class MobileLaunchReceipt(val id: String, val status: String,
    val session: String? = null, val process: String? = null) {
    val pending get() = status == "pending" || status == "starting"

    init {
        require(uuid.matches(id))
        when (status) {
            "pending", "refused" -> require(session == null && process == null)
            "starting", "started", "failed", "outcome_unknown" ->
                require(session != null && sessionId.matches(session) && process != null && uuid.matches(process))
            else -> error("Invalid launch status")
        }
    }

    fun json() = JSONObject().put("id", id).put("status", status).put("session", session).put("process", process)

    fun presentation(owner: String, host: String, trust: Long): Map<String, Any> {
        val row = mutableMapOf<String, Any>("requestId" to id, "status" to status)
        if (session != null && process != null) row["target"] = MobileLastChat(host, trust, session, process).presentation(owner)
        return row
    }

    companion object {
        private val uuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        private val sessionId = Regex("ses-[a-z2-7]{12}")
        fun read(row: JSONObject) = MobileLaunchReceipt(row.get("id") as String, row.get("status") as String,
            if (row.has("session")) row.get("session") as String else null,
            if (row.has("process")) row.get("process") as String else null)
    }
}

/** A fresh attachment may query the saved request. A query refusal leaves the original outcome open. */
internal class MobileLaunchRecovery(private val welcome: WelcomeInfo, private val journal: MobilePromptJournal,
    private val current: () -> Boolean, private val send: (String) -> Unit) {
    private var query: String? = null
    private var exchangeId: String? = null
    private var nextAt = 0L
    var notice: String? = null
        private set
    private val authorized get() = current() && welcome.clientKind == "native" &&
        "control" in welcome.permissions && "host.launch" in welcome.features
    val last get() = journal.lastLaunch?.takeIf { authorized }

    fun check(id: String, now: Long): MobileLaunchReceipt {
        val receipt = requireNotNull(last)
        require(receipt.id == id && notice == null)
        tick(now)
        return receipt
    }

    fun tick(now: Long): Boolean {
        val receipt = last ?: return false
        if (!receipt.pending || notice != null || now < nextAt) return false
        if (query != null) {
            stop("Atem did not confirm the saved launch. Reconnect to check it again.")
            return true
        }
        val id = UUID.randomUUID().toString()
        val request = welcome.launchRequest("host_launch_query", id, receipt.id)
        exchangeId = id
        query = request
        nextAt = now + 15_000
        send(request)
        return false
    }

    fun receive(json: String, now: Long): Boolean {
        val request = query ?: return false
        val before = last ?: return false
        val data = JSONObject(json).getJSONObject("data")
        if (data.opt("re") != exchangeId) return false
        // The SDK authenticates the Family event. Check this particular query and attachment too.
        if (data.opt("attachment_gen") != welcome.attachmentGen || data.opt("channel_id") != welcome.channelId ||
            !hostWorkResultAnswers(request, data.toString())) return false
        val result = data.getJSONObject("result").getJSONObject("launch")
        val receipt = MobileLaunchReceipt(result.getString("request_id"), result.getString("state"),
            result.getString("session_id"), result.getString("process_gen"))
        if (before.id != receipt.id || !before.pending ||
            (before.session != null && (before.session != receipt.session || before.process != receipt.process))) return false
        journal.saveLaunch(receipt)
        query = null
        exchangeId = null
        nextAt = now + 5_000
        return true
    }

    fun refused(re: String?): Boolean {
        if (!authorized || exchangeId == null || exchangeId != re) return false
        stop("Atem refused the launch lookup. Reconnect to check the original request.")
        return true
    }

    private fun stop(message: String) {
        query = null
        exchangeId = null
        notice = message
    }
}

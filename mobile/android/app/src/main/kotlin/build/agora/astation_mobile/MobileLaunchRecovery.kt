package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultAnswers

internal data class MobileLaunchReceipt(val id: String, val status: String,
    val session: String? = null, val process: String? = null, val refusalCode: String? = null) {
    val pending get() = status == "pending" || status == "starting"

    init {
        require(uuid.matches(id))
        require(refusalCode == null || status == "refused")
        when (status) {
            "pending", "refused" -> require(session == null && process == null)
            "starting", "started", "failed", "outcome_unknown" ->
                require(session != null && sessionId.matches(session) && process != null && uuid.matches(process))
            else -> error("Invalid launch status")
        }
    }

    fun json() = JSONObject().put("id", id).put("status", status).put("session", session).put("process", process)
        .put("refusalCode", refusalCode)

    fun presentation(owner: String, host: String, trust: Long): Map<String, Any> {
        val row = mutableMapOf<String, Any>("requestId" to id, "status" to status)
        if (status == "refused" && refusalCode != null) row["refusalCode"] = refusalCode
        if (session != null && process != null) row["target"] = MobileChatTarget(host, trust, session, process).presentation(owner)
        return row
    }

    companion object {
        private val uuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        private val sessionId = Regex("ses-[a-z2-7]{12}")
        fun read(row: JSONObject) = MobileLaunchReceipt(row.get("id") as String, row.get("status") as String,
            if (row.has("session")) row.get("session") as String else null,
            if (row.has("process")) row.get("process") as String else null,
            if (row.has("refusalCode")) row.getString("refusalCode") else null)
    }
}

/** A fresh attachment may query the saved request. A query refusal leaves the original outcome open. */
internal class MobileLaunchRecovery(private val welcome: WelcomeInfo, private val journal: MobilePromptJournal,
    private val current: () -> Boolean, private val send: (String) -> Unit) {
    private data class Exchange(val id: String, val wire: String, val isSubmit: Boolean, val workspaceRetriesLeft: Int = 45)
    private var exchange: Exchange? = null
    private var waitingForWorkspace: Exchange? = null
    private var nextAt = 0L
    var notice: String? = null
        private set
    private val authorized get() = current() && welcome.clientKind == "native" &&
        "control" in welcome.permissions && "host.launch" in welcome.features
    val last get() = journal.lastLaunch?.takeIf { authorized }?.let { saved ->
        if (waitingForWorkspace != null) saved.copy(status = "pending", refusalCode = null) else saved
    }

    fun launch(profile: String, revision: Long, workspace: Map<*, *>, now: Long): MobileLaunchReceipt {
        require(authorized && "host.workspaces" in welcome.features && notice == null && last?.pending != true)
        require(workspace.keys == setOf("id") || workspace.keys == setOf("root", "path"))
        val selection = JSONObject()
        for ((key, value) in workspace) {
            require(key is String && value is String)
            selection.put(key, value)
        }
        val id = UUID.randomUUID().toString()
        val exchangeId = UUID.randomUUID().toString()
        val fields = JSONObject().put("profile_id", profile).put("profile_revision", revision)
            .put("workspace", selection).put("expires_at", System.currentTimeMillis() + 300_000)
        val wire = welcome.hostWorkRequest("host_launch", exchangeId, id, fields)
        val receipt = MobileLaunchReceipt(id, "pending")
        journal.saveLaunch(receipt)
        submit(Exchange(exchangeId, wire, isSubmit = true), now)
        return receipt
    }

    private fun submit(request: Exchange, now: Long) {
        exchange = request
        nextAt = now + 15_000
        try { send(request.wire) } catch (_: Exception) {
            // Delivery is uncertain. Only a lookup of the saved request can follow.
            exchange = null
            nextAt = now
        }
    }

    fun check(id: String, now: Long): MobileLaunchReceipt {
        val receipt = requireNotNull(last)
        require(receipt.id == id && notice == null)
        tick(now)
        return receipt
    }

    fun tick(now: Long): Boolean {
        val receipt = last ?: return false
        if (!receipt.pending || notice != null || now < nextAt) return false
        waitingForWorkspace?.let { previous ->
            waitingForWorkspace = null
            val fields = JSONObject(previous.wire).getJSONObject("data")
            if (System.currentTimeMillis() < fields.getLong("expires_at")) {
                val id = UUID.randomUUID().toString()
                val wire = welcome.hostWorkRequest("host_launch", id, receipt.id, fields)
                journal.retryRefusedLaunch(receipt.id)
                submit(Exchange(id, wire, isSubmit = true, workspaceRetriesLeft = previous.workspaceRetriesLeft - 1), now)
            }
            return true
        }
        if (exchange?.isSubmit == false) {
            stop("Atem did not confirm the saved launch. Reconnect to check it again.")
            return true
        }
        val id = UUID.randomUUID().toString()
        val wire = welcome.hostWorkRequest("host_launch_query", id, receipt.id)
        exchange = Exchange(id, wire, isSubmit = false)
        nextAt = now + 15_000
        send(wire)
        return false
    }

    fun receive(json: String, now: Long): Boolean {
        val pending = exchange ?: return false
        val before = last ?: return false
        val data = JSONObject(json).getJSONObject("data")
        if (data.opt("re") != pending.id) return false
        // The SDK authenticates the Family event. Check this particular query and attachment too.
        if (data.opt("attachment_gen") != welcome.attachmentGen || data.opt("channel_id") != welcome.channelId ||
            !hostWorkResultAnswers(pending.wire, data.toString())) return false
        val result = data.getJSONObject("result").getJSONObject("launch")
        val receipt = MobileLaunchReceipt(result.getString("request_id"), result.getString("state"),
            result.getString("session_id"), result.getString("process_gen"))
        if (before.id != receipt.id || !before.pending ||
            (before.session != null && (before.session != receipt.session || before.process != receipt.process))) return false
        journal.saveLaunch(receipt)
        exchange = null
        nextAt = now + 5_000
        return true
    }

    fun refused(re: String?, code: String, detail: String?, now: Long): Boolean {
        val pending = exchange ?: return false
        if (!authorized || pending.id != re) return false
        if (pending.isSubmit) {
            val receipt = requireNotNull(last)
            journal.saveLaunch(MobileLaunchReceipt(receipt.id, "refused", refusalCode = code))
            exchange = null
            // The host reserved nothing. A new attachment sees the durable refusal.
            if (code == "busy" && detail == "reading the workspace's project" && pending.workspaceRetriesLeft > 0) {
                waitingForWorkspace = pending
                nextAt = now + 1_000
            }
            return true
        }
        stop("Atem refused the launch lookup. Reconnect to check the original request.")
        return true
    }

    private fun stop(message: String) {
        exchange = null
        notice = message
    }
}

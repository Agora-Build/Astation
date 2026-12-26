package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultAnswers

internal data class MobileLaunchSignIn(val provider: String, val state: String, val expiresAt: Long,
    val kinds: List<String>? = null, val url: String? = null, val domain: String? = null,
    val code: String? = null, val userCode: String? = null) {
    fun json(): JSONObject = JSONObject().put("provider", provider).put("state", state).put("expires_at", expiresAt)
        .put("kinds", kinds?.let { JSONArray(it) }).put("url", url).put("domain", domain).put("code", code).put("user_code", userCode)

    fun presentation(): Map<String, Any> {
        val row = mutableMapOf<String, Any>("provider" to provider, "state" to state, "expiresAt" to expiresAt)
        kinds?.let { row["kinds"] = it }
        url?.let { row["url"] = it }
        domain?.let { row["domain"] = it }
        code?.let { row["code"] = it }
        userCode?.let { row["userCode"] = it }
        return row
    }
}

/** A launch's sign-in and model report, as `host_launch_report` returns it (the SDK checked the wire shape). */
internal data class MobileLaunchReport(val requestId: String, val mode: String, val check: String,
    val model: String? = null, val refusal: String? = null, val signIn: MobileLaunchSignIn? = null) {
    val settled get() = check != "pending" && check != "signing_in"

    init {
        require(mode in setOf("env", "oauth", "none", "credentials") &&
            check in setOf("pending", "key", "signed_in", "signing_in", "not_checked", "refused"))
        require((refusal != null) == (check == "refused") && (signIn != null) == (check == "signing_in"))
    }

    fun json(): JSONObject = JSONObject().put("request_id", requestId)
        .put("auth", JSONObject().put("mode", mode).put("check", check))
        .put("model", model).put("refusal", refusal).put("sign_in", signIn?.json())

    fun presentation(): Map<String, Any> {
        val row = mutableMapOf<String, Any>("mode" to mode, "check" to check)
        model?.let { row["model"] = it }
        refusal?.let { row["refusal"] = it }
        signIn?.let { row["signIn"] = it.presentation() }
        return row
    }

    companion object {
        private fun strings(row: JSONObject, key: String) = row.optJSONArray(key)?.let { list ->
            (0 until list.length()).map { list.get(it) as String }
        }
        private fun text(row: JSONObject, key: String) = if (row.has(key)) row.get(key) as String else null

        fun read(row: JSONObject): MobileLaunchReport {
            val auth = row.getJSONObject("auth")
            val signIn = row.optJSONObject("sign_in")?.let {
                MobileLaunchSignIn(it.get("provider") as String, it.get("state") as String,
                    MobileDeviceEnrollment.number(it, "expires_at"), strings(it, "kinds"), text(it, "url"),
                    text(it, "domain"), text(it, "code"), text(it, "user_code"))
            }
            return MobileLaunchReport(row.get("request_id") as String, auth.get("mode") as String,
                auth.get("check") as String, text(row, "model"), text(row, "refusal"), signIn)
        }

        fun signInCode(code: String): Boolean = code.toByteArray().size in 1..4096 &&
            code.codePoints().noneMatch { Character.isWhitespace(it) || Character.isSpaceChar(it) || Character.isISOControl(it) }
    }
}

internal data class MobileLaunchReceipt(val id: String, val status: String,
    val session: String? = null, val process: String? = null, val refusalCode: String? = null,
    val auth: String? = null, val model: String? = null, val reportable: Boolean = false,
    val report: MobileLaunchReport? = null, val detail: String? = null) {
    val pending get() = status == "pending" || status == "starting"

    init {
        require(uuid.matches(id))
        require(refusalCode == null || status == "refused")
        require(report == null || report.requestId == id)
        require(detail == null || (status == "failed" && detail.isNotBlank() && detail.toByteArray().size <= 1024))
        when (status) {
            "pending", "refused" -> require(session == null && process == null)
            "starting", "started", "failed", "outcome_unknown" ->
                require(session != null && sessionId.matches(session) && process != null && uuid.matches(process))
            else -> error("Invalid launch status")
        }
    }

    fun json(): JSONObject = JSONObject().put("id", id).put("status", status).put("session", session).put("process", process)
        .put("refusalCode", refusalCode).put("auth", auth).put("model", model)
        .put("reportable", if (reportable) true else null).put("report", report?.json()).put("detail", detail)

    fun presentation(owner: String, host: String, trust: Long): Map<String, Any> {
        val row = mutableMapOf<String, Any>("requestId" to id, "status" to status)
        if (status == "refused" && refusalCode != null) row["refusalCode"] = refusalCode
        if (session != null && process != null) row["target"] = MobileChatTarget(host, trust, session, process).presentation(owner)
        report?.let { row["report"] = it.presentation() }
        detail?.let { row["detail"] = it }
        return row
    }

    companion object {
        private val uuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        private val sessionId = Regex("ses-[a-z2-7]{12}")
        fun read(row: JSONObject) = MobileLaunchReceipt(row.get("id") as String, row.get("status") as String,
            if (row.has("session")) row.get("session") as String else null,
            if (row.has("process")) row.get("process") as String else null,
            if (row.has("refusalCode")) row.getString("refusalCode") else null,
            if (row.has("auth")) row.get("auth") as String else null,
            if (row.has("model")) row.get("model") as String else null,
            row.optBoolean("reportable", false),
            row.optJSONObject("report")?.let(MobileLaunchReport::read),
            if (row.has("detail")) row.getString("detail") else null)
    }
}

/** A fresh attachment may query the saved request. A query refusal leaves the original outcome open. */
internal class MobileLaunchRecovery(private val welcome: WelcomeInfo, private val journal: MobilePromptJournal,
    private val current: () -> Boolean, private val send: (String) -> Unit) {
    private data class Exchange(val id: String, val wire: String, val isSubmit: Boolean, val workspaceRetriesLeft: Int = 45)
    private data class ReportCall(val id: String, val wire: String, val launch: String, val sent: Long)
    private var exchange: Exchange? = null
    private var waitingForWorkspace: Exchange? = null
    private var nextAt = 0L
    private var reportCall: ReportCall? = null
    // The sign-in code lives only in this outstanding call's wire until the host answers.
    private var signInCall: ReportCall? = null
    private var nextReportAt = 0L
    private var unreportable: String? = null
    var notice: String? = null
        private set
    var signInStatus: String? = null
        private set
    val signingIn get() = signInCall != null
    private val authorized get() = current() && welcome.clientKind == "native" &&
        "control" in welcome.permissions && "host.launch" in welcome.features
    private val reports get() = "host.agent_options" in welcome.features
    val last get() = journal.lastLaunch?.takeIf { authorized }?.let { saved ->
        if (waitingForWorkspace != null) saved.copy(status = "pending", refusalCode = null) else saved
    }

    /** [project] is a project's ID: with none, the host takes the one that holds the workspace's repo. */
    fun launch(profile: String, revision: Long, workspace: Map<*, *>, auth: String?, model: String?, now: Long,
        project: String? = null): MobileLaunchReceipt {
        require(authorized && "host.workspaces" in welcome.features && notice == null && last?.pending != true)
        require(reports || (auth == null && model == null))
        require(workspace.keys == setOf("id") || workspace.keys == setOf("root", "path"))
        val selection = JSONObject()
        for ((key, value) in workspace) {
            require(key is String && value is String)
            selection.put(key, value)
        }
        val id = UUID.randomUUID().toString()
        val exchangeId = UUID.randomUUID().toString()
        // A sign-in may take the host's full ten minutes before the agent is spawned.
        val fields = JSONObject().put("profile_id", profile).put("profile_revision", revision)
            .put("workspace", selection).put("expires_at", System.currentTimeMillis() + if (auth == "oauth") 900_000 else 300_000)
            .put("auth", auth).put("model", model).put("project_id", project)
        val wire = welcome.hostWorkRequest("host_launch", exchangeId, id, fields)
        val receipt = MobileLaunchReceipt(id, "pending", auth = auth, model = model, reportable = reports)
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
        var update = false
        if (reportCall?.let { now - it.sent >= 15_000 } == true) reportCall = null
        if (signInCall?.let { now - it.sent >= 15_000 } == true) {
            signInCall = null
            signInStatus = "Atem did not confirm the sign-in step. Check the latest step and try again."
            update = true
        }
        queryReport(now)
        return tickLaunch(now) || update
    }

    private fun queryReport(now: Long) {
        val receipt = last ?: return
        if (!reports || notice != null || reportCall != null || now < nextReportAt || receipt.status == "refused" ||
            waitingForWorkspace != null || receipt.id == unreportable) return
        // Ask only after the host has answered the launch: before that it may not know the request.
        val wanted = receipt.report?.let { !it.settled } ?: (receipt.status != "pending" && (receipt.pending || receipt.reportable))
        if (!wanted) return
        val id = UUID.randomUUID().toString()
        val wire = welcome.hostWorkRequest("host_launch_report", id, receipt.id)
        reportCall = ReportCall(id, wire, receipt.id, now)
        nextReportAt = now + 2_000
        send(wire)
    }

    fun canSignIn(id: String, action: String, value: String?): Boolean {
        val receipt = last ?: return false
        val signIn = receipt.report?.signIn ?: return false
        if (!reports || notice != null || receipt.id != id || !receipt.pending || signInCall != null) return false
        return when (action) {
            "start" -> signIn.state == "choose" && value != null && signIn.kinds?.contains(value) == true
            "code" -> signIn.state == "open" && signIn.code == "required" && value != null && MobileLaunchReport.signInCode(value)
            "cancel" -> value == null
            else -> false
        }
    }

    fun signIn(id: String, action: String, value: String?, now: Long): Boolean {
        if (!canSignIn(id, action, value)) return false
        val fields = JSONObject().put("action", action)
        when (action) {
            "start" -> fields.put("kind", value)
            "code" -> fields.put("code", value)
        }
        val callId = UUID.randomUUID().toString()
        val wire = welcome.hostWorkRequest("host_launch_sign_in", callId, id, fields)
        signInCall = ReportCall(callId, wire, id, now)
        signInStatus = null
        try { send(wire) } catch (_: Exception) {
            signInCall = null
            signInStatus = "Could not send the sign-in step. Check the connection and try again."
            return false
        }
        return true
    }

    private fun receiveReport(json: String, now: Long): Boolean {
        val data = JSONObject(json).getJSONObject("data")
        val call = listOfNotNull(reportCall, signInCall).firstOrNull { it.id == data.opt("re") } ?: return false
        if (data.opt("attachment_gen") != welcome.attachmentGen || data.opt("channel_id") != welcome.channelId ||
            !hostWorkResultAnswers(call.wire, data.toString())) return false
        if (call === signInCall) { signInCall = null; signInStatus = null } else reportCall = null
        nextReportAt = now + 2_000
        val report = MobileLaunchReport.read(data.getJSONObject("result").getJSONObject("report"))
        val receipt = journal.lastLaunch
        if (report.requestId == call.launch && receipt?.id == call.launch && receipt.report != report) journal.saveLaunchReport(report)
        return true
    }

    private fun tickLaunch(now: Long): Boolean {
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
        if (receiveReport(json, now)) return true
        val pending = exchange ?: return false
        val before = last ?: return false
        val data = JSONObject(json).getJSONObject("data")
        if (data.opt("re") != pending.id) return false
        // The SDK authenticates the Family event. Check this particular query and attachment too.
        if (data.opt("attachment_gen") != welcome.attachmentGen || data.opt("channel_id") != welcome.channelId ||
            !hostWorkResultAnswers(pending.wire, data.toString())) return false
        val result = data.getJSONObject("result").getJSONObject("launch")
        val receipt = before.copy(id = result.getString("request_id"), status = result.getString("state"),
            session = result.getString("session_id"), process = result.getString("process_gen"), refusalCode = null,
            detail = if (result.has("detail")) result.getString("detail") else null)
        if (before.id != receipt.id || !before.pending ||
            (before.session != null && (before.session != receipt.session || before.process != receipt.process))) return false
        journal.saveLaunch(receipt)
        exchange = null
        nextAt = now + 5_000
        if (before.status == "pending") nextReportAt = now
        return true
    }

    fun refused(re: String?, code: String, detail: String?, now: Long): Boolean {
        if (re != null && reportCall?.id == re) {
            // A busy host is asked again; any other refusal ends the reads for this launch.
            if (code != "busy") unreportable = reportCall?.launch
            reportCall = null
            return true
        }
        if (re != null && signInCall?.id == re) {
            signInCall = null
            signInStatus = if (code == "invalid_request") "The sign-in moved on. Check the latest step and try again."
                else "Atem refused the sign-in step ($code)."
            nextReportAt = now
            return true
        }
        val pending = exchange ?: return false
        if (!authorized || pending.id != re) return false
        if (pending.isSubmit) {
            val receipt = requireNotNull(last)
            journal.saveLaunch(receipt.copy(status = "refused", session = null, process = null, refusalCode = launchRefusal(code, detail)))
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

/** A `forbidden` that names the project gets a code of its own. Atem's contract fixes the two texts. */
internal fun launchRefusal(code: String, detail: String?) = when {
    code != "forbidden" -> code
    detail == "the workspace is in several projects; name one" -> "several_projects"
    detail == "the workspace isn't in that project" -> "other_project"
    else -> code
}

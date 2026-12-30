package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ApprovalChoice
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.WelcomeInfo

/** Durable prompt identity and per-attachment request correlation. All operations run on the UI thread. */
internal class MobileAgentPrompts(private val journal: MobilePromptJournal, private val host: WelcomeInfo,
    private val core: ClientConnection, private val sendFrame: (ByteArray) -> Unit,
    private val active: () -> Boolean, private val now: () -> Long,
    private val closeTransport: () -> Unit, private val changed: () -> Unit) {
    private data class Target(val session: String, val process: String)
    private data class Call(val op: String, val target: Target, val ids: List<String>, val view: Long, val sent: Long, val epoch: Long?)
    private data class Lease(val epoch: Long, val expires: Long, val renewAt: Long)
    private var selection: Target? = null
    private var view = 0L
    private var lease: Lease? = null
    private var lastInterrupt: Pair<String, String>? = null
    private var observedEpoch = -1L
    private var revokedEpoch = -1L
    private val calls = linkedMapOf<String, Call>()
    private val changes = MutableStateFlow(0L)
    private var nextPoll = 0L
    private var pollOffset = 0
    private var closed = false

    private fun targetJSON(t: Target) = JSONObject().put("account_id", host.accountId).put("atem_device_id", host.atemDeviceId)
        .put("host_trust_gen", host.hostTrustGen.toLong()).put("session_id", t.session).put("process_gen", t.process)

    private fun binding(t: Target, epoch: Long? = null): JSONObject {
        val value = JSONObject(requireNotNull(core.bindingJson(t.session, false, now().toULong())))
        require(value.getString("attachment_gen") == host.attachmentGen && matches(value.getJSONObject("target"), t))
        return value.put("lease_epoch", epoch)
    }

    private fun matches(json: JSONObject, t: Target) = json.opt("account_id") == host.accountId &&
        json.opt("atem_device_id") == host.atemDeviceId && MobileDeviceEnrollment.number(json, "host_trust_gen") == host.hostTrustGen.toLong() &&
        json.opt("session_id") == t.session && json.opt("process_gen") == t.process

    private fun transmit(op: String, t: Target, body: JSONObject, ids: List<String> = emptyList(), epoch: Long? = null) {
        check(!closed && active() && calls.size < 64)
        val id = UUID.randomUUID().toString()
        body.put("v", 1).put("op", op).put("id", id)
        try {
            val frame = core.sendJson(JSONObject().put("type", "session").put("data", body).toString(), now().toULong())
            calls[id] = Call(op, t, ids, view, now(), epoch)
            sendFrame(frame)
        } catch (failure: Exception) {
            disconnect()
            closeTransport()
            throw failure
        }
    }

    private fun release(target: Target, epoch: Long) {
        val original = JSONObject().put("target", targetJSON(target)).put("attachment_gen", host.attachmentGen).put("lease_epoch", epoch)
        transmit("release", target, JSONObject().put("binding", original), epoch = epoch)
    }

    fun select(session: String?, process: String?) {
        val next = if (session != null && process != null) Target(session, process) else null
        if (next == selection) return
        val old = selection
        val held = lease
        selection = next
        lease = null
        observedEpoch = -1
        revokedEpoch = -1
        view++
        changes.value++
        if (old != null && held != null && now() < held.expires && active()) {
            // Use the original target even if the authenticated registry just replaced its process.
            release(old, held.epoch)
        }
    }

    fun canSend(session: String, process: String): Boolean = !closed && "control" in host.permissions &&
        ("chat.send_acquire" in host.features || (selection == Target(session, process) && (lease?.expires ?: 0) > now()))

    suspend fun submit(session: String, process: String, text: String, expected: Map<*, *>?): Map<String, Any?> {
        val target = Target(session, process)
        check(active() && selection == target && canSend(session, process) && calls.size < 64)
        require(text.isNotBlank() && text.toByteArray().size <= 32_768)
        val digest = MobilePromptJournal.digest(text)
        val held = lease?.takeIf { now() < it.expires }
        val body = JSONObject().put("binding", binding(target, held?.epoch)).put("kind", "prompt")
            .put("payload", JSONObject().put("text", text))
        if (held == null) body.put("acquire", true)
        val record = if (expected == null) {
            val old = journal.forTarget(session, process).lastOrNull { it.kind == "prompt" && it.status == "pending" && it.digest == digest }
            if (old != null) return lookup(session, process, old.id)
            journal.newRecord(session, process, digest)
        } else {
            val item = requireNotNull(journal[expected["requestId"] as? String ?: ""])
            val epoch = when (val value = expected["leaseEpoch"]) { is Long -> value; is Int -> value.toLong(); else -> null }
            require(held == null && item.kind == "prompt" && item.session == session && item.process == process && item.digest == digest &&
                item.status == "takeoverRequired" && item.epoch != null && item.epoch == epoch &&
                item.controller != null && item.controller == expected["controllerSession"])
            body.put("takeover", true).put("expected_controller", JSONObject()
                .put("controller_session", item.controller).put("lease_epoch", item.epoch))
            item.copy(status = "pending", detail = null, controller = null, epoch = null)
        }
        return submitRecorded(target, record, body, held?.epoch)
    }

    /** Sends a prompt with files the host has, without waiting for its answer: [record] has what came of it. The chat needn't
     * be open, and then [grant] gives its control back. The same request goes again only while it has no answer, or as the
     * answer asks for it. False when it can't go now. */
    fun submitFiles(session: String, process: String, id: String, text: String, files: List<String>, takeover: Boolean): Boolean {
        val target = Target(session, process)
        val held = lease?.takeIf { selection == target && now() < it.expires }
        if (closed || !active() || calls.size >= 64 || "control" !in host.permissions ||
            (held == null && "chat.send_acquire" !in host.features)) return false
        val payload = JSONObject().put("text", text).put("files", JSONArray(files))
        val digest = MobilePromptJournal.digest(payload)
        val previous = journal[id]
        if (previous != null) {
            if (previous.kind != "prompt" || previous.session != session || previous.process != process || previous.digest != digest) return false
            if (!previous.goesAgain(takeover)) return true
        }
        val binding = runCatching { binding(target, held?.epoch) }.getOrNull() ?: return false
        val body = JSONObject().put("binding", binding).put("kind", "prompt").put("payload", payload).put("request_id", id)
        if (held == null) body.put("acquire", true)
        if (held == null && previous?.status == "takeoverRequired") body.put("takeover", true).put("expected_controller",
            JSONObject().put("controller_session", previous.controller).put("lease_epoch", previous.epoch))
        try { journal.save((previous ?: journal.newRecord(session, process, digest).copy(id = id))
            .copy(status = "pending", detail = null, controller = null, epoch = null)) }
        catch (failure: Exception) { disconnect(); closeTransport(); return false }
        // Saved, so its receipt can be asked for on another connection.
        runCatching { transmit("submit", target, body, listOf(id), held?.epoch) }
        changed()
        return true
    }

    fun record(id: String) = journal[id]

    fun controlLease(row: SessionInfo): String? {
        val held = lease ?: return null
        if (closed || !active() || "control" !in host.permissions || now() >= held.expires ||
            selection != Target(row.sessionId, row.processGen) || "chat-v1" !in row.capabilities ||
            row.state != "running") return null
        return "${host.attachmentGen}/${held.epoch}"
    }

    fun requestControlAttachment(row: SessionInfo): String? {
        val target = Target(row.sessionId, row.processGen)
        if (closed || !active() || selection != target || "control" !in host.permissions ||
            row.state != "running" || "chat-v1" !in row.capabilities || controlLease(row) != null ||
            calls.values.any { it.op == "acquire" && it.view == view }) return null
        return host.attachmentGen
    }

    suspend fun requestControl(row: SessionInfo, attachment: String): Boolean {
        check(requestControlAttachment(row) == attachment && calls.size < 64)
        val target = Target(row.sessionId, row.processGen)
        val requestedView = view
        val sent = now()
        val outgoing = core.acquire(row.sessionId, false, sent.toULong())
        calls[outgoing.id] = Call("acquire", target, emptyList(), view, sent, null)
        try { sendFrame(outgoing.frame) } catch (failure: Exception) {
            disconnect()
            closeTransport()
            throw failure
        }
        try {
            withTimeoutOrNull(10_000) {
                changes.first { closed || view != requestedView || outgoing.id !in calls }
            }
            return view == requestedView && controlLease(row) != null
        } finally {
            // Keep correlation for a departed view so a late grant can be released.
            if (view == requestedView) calls.remove(outgoing.id)
            if (!closed) changed()
        }
    }

    fun releaseControl(row: SessionInfo, reviewed: String) {
        require(controlLease(row) == reviewed)
        val epoch = requireNotNull(lease).epoch
        try {
            release(Target(row.sessionId, row.processGen), epoch)
        } finally {
            // Stop renewing even if the frame could not be sent. Pending prompts keep their receipts.
            view++
            revokedEpoch = maxOf(revokedEpoch, epoch)
            lease = null
            changed()
        }
    }

    fun interruptReview(row: SessionInfo): String? {
        val held = controlLease(row) ?: return null
        if (row.activity !in setOf("working", "waiting")) return null
        val since = MobileDeviceEnrollment.number(JSONObject(row.json), "activity_since")
        return "$held/${row.activity}/$since"
    }

    suspend fun interrupt(row: SessionInfo, review: String): Map<String, Any?> {
        require(interruptReview(row) == review)
        val target = Target(row.sessionId, row.processGen)
        val previous = lastInterrupt?.takeIf { it.first == review }?.let { journal[it.second] }
        if (previous != null && previous.session == target.session && previous.process == target.process) {
            return lookup(target.session, target.process, previous.id)
        }
        return submitProcessAction(target, "interrupt", interruptReview = review)
    }

    suspend fun stopAgent(row: SessionInfo, reviewedLease: String): Map<String, Any?> {
        require(controlLease(row) == reviewedLease)
        val target = Target(row.sessionId, row.processGen)
        val previous = journal.forTarget(target.session, target.process).lastOrNull { it.kind == "stop" }
        if (previous != null && (!previous.final || previous.status == "completed")) {
            return lookup(target.session, target.process, previous.id)
        }
        return submitProcessAction(target, "stop")
    }

    /** Only while idle: the host rejects a switch during a turn or an open approval (agent-auth §5). */
    fun canSwitchModel(row: SessionInfo, model: String? = null): Boolean = !closed && active() &&
        "session.model" in host.features && "control" in host.permissions && row.state == "running" &&
        row.activity !in setOf("working", "waiting") && row.models.size > 1 && (model == null || model in row.models)

    suspend fun switchModel(row: SessionInfo, model: String): Map<String, Any?> {
        val target = Target(row.sessionId, row.processGen)
        check(calls.size < 64 && canSwitchModel(row, model) && controlLease(row) != null)
        val epoch = requireNotNull(lease).epoch
        val record = journal.newRecord(target.session, target.process,
            MobilePromptJournal.digest(JSONObject().put("model", model))).copy(kind = "model")
        val outgoing = core.submitModel(row.sessionId, record.id, model, now().toULong())
        try {
            journal.save(record)
            calls[outgoing.id] = Call("submit", target, listOf(record.id), view, now(), epoch)
            sendFrame(outgoing.frame)
        } catch (failure: Exception) {
            disconnect()
            closeTransport()
            if (journal[record.id] == null) throw failure
            return record.result()
        }
        changed()
        return firstAnswer(record.id)
    }

    private suspend fun submitProcessAction(target: Target, kind: String, interruptReview: String? = null): Map<String, Any?> {
        check(calls.size < 64)
        val epoch = requireNotNull(lease).epoch
        val payload = JSONObject()
        val body = JSONObject().put("binding", binding(target, epoch)).put("kind", kind).put("payload", payload)
        val record = journal.newRecord(target.session, target.process, MobilePromptJournal.digest(payload)).copy(kind = kind)
        if (interruptReview != null) lastInterrupt = interruptReview to record.id
        return submitRecorded(target, record, body, epoch)
    }

    private suspend fun submitRecorded(target: Target, record: MobilePromptJournal.Record, body: JSONObject, epoch: Long?): Map<String, Any?> {
        try { journal.save(record) }
        catch (failure: Exception) { disconnect(); closeTransport(); throw failure }
        changed()
        body.put("request_id", record.id)
        // Once persisted the outcome can be recovered on any new attachment without repeating the input.
        try { transmit("submit", target, body, listOf(record.id), epoch) }
        catch (failure: Exception) { return record.result() }
        return firstAnswer(record.id)
    }

    private suspend fun firstAnswer(id: String): Map<String, Any?> {
        withTimeoutOrNull(8_000) { changes.first { closed || !active() || journal[id]?.status != "pending" } }
        return requireNotNull(journal[id]).result()
    }

    fun lastDecision(session: String, process: String, kind: String, subject: String) =
        journal.forTarget(session, process).lastOrNull { it.kind == kind && it.subject == subject }

    suspend fun decide(session: String, process: String, kind: String, subject: String, payload: JSONObject,
        choice: ApprovalChoice?): Map<String, Any?> {
        check(active() && !closed && "control" in host.permissions && calls.size < 64)
        val target = Target(session, process)
        binding(target) // Recheck the SDK's current process and attachment before journaling.
        val record = journal.newRecord(session, process, MobilePromptJournal.digest(payload)).copy(kind = kind, subject = subject)
        val outgoing = if (choice != null) {
            core.submitApproval(session, record.id, subject, choice, payload.opt("rule_id") as? String,
                payload.opt("message") as? String, now().toULong())
        } else core.submitRuleRevoke(session, record.id, subject, now().toULong())
        try {
            journal.save(record)
            calls[outgoing.id] = Call("submit", target, listOf(record.id), view, now(), null)
            sendFrame(outgoing.frame)
        } catch (failure: Exception) {
            disconnect()
            closeTransport()
            if (journal[record.id] == null) throw failure
            return record.result()
        }
        changed()
        return firstAnswer(record.id)
    }

    suspend fun lookup(session: String, process: String, id: String): Map<String, Any?> {
        val record = requireNotNull(journal[id])
        require(active() && record.session == session && record.process == process)
        if (!record.final) query(Target(session, process), listOf(id))
        return firstAnswer(id)
    }

    fun recent(session: String, process: String) = journal.forTarget(session, process).takeLast(16).asReversed()
        .map { it.result() + ("kind" to it.kind) }

    private fun query(t: Target, ids: List<String>) {
        if (closed || calls.size >= 64) return
        val pending = calls.values.filter { it.op == "receipt_query" }.flatMap { it.ids }.toSet()
        val wanted = ids.filterNot { it in pending }
        if (wanted.isEmpty()) return
        val read = JSONObject().put("target", targetJSON(t)).put("attachment_gen", host.attachmentGen)
        transmit("receipt_query", t, JSONObject().put("binding", read).put("request_ids", JSONArray(wanted)), wanted)
    }

    fun tick(sessions: Set<String>) {
        if (closed || !active()) return
        val time = now()
        calls.entries.removeAll { time - it.value.sent >= 10_000 }
        val held = lease
        val selected = selection
        if (held != null && selected != null) {
            if (time >= held.expires) { lease = null; changed() }
            else if (time >= held.renewAt && calls.size < 64 && calls.values.none { it.op == "renew" && it.view == view }) {
                transmit("renew", selected, JSONObject().put("binding", binding(selected, held.epoch)), epoch = held.epoch)
            }
        }
        if (time < nextPoll) return
        nextPoll = time + 5_000
        // Receipts can outlive the process. Query against the saved target while its session exists.
        val batches = journal.unresolved().filter { it.session in sessions && calls.values.none { c -> c.op == "submit" && it.id in c.ids } }
            .groupBy { Target(it.session, it.process) }.flatMap { (target, rows) -> rows.map { it.id }.chunked(64).map { target to it } }
        if (batches.isEmpty()) return
        val count = minOf(4, batches.size)
        repeat(count) { i -> val (target, ids) = batches[(pollOffset + i) % batches.size]; query(target, ids) }
        pollOffset = (pollOffset + count) % batches.size
    }

    fun receive(op: String, re: String?, json: String): Boolean {
        if (closed || op !in setOf("error", "receipt", "receipts", "lease", "lease_released", "lease_changed")) return false
        val data = JSONObject(json).getJSONObject("data")
        val call = re?.let(calls::get)
        if (re != null && call == null) return false
        when (op) {
            "error" -> {
                if (call == null) return false
                val code = data.getString("code")
                if (call.op == "submit") {
                    val record = requireNotNull(journal[call.ids.single()])
                    if (record.status == "pending") {
                        val holder = data.optJSONObject("controller")?.takeIf { record.kind == "prompt" && code == "lease_held" }
                        val controller = holder?.getString("controller_session")
                        require(controller == null || MobileHostPairing.uuid(controller))
                        journal.save(record.copy(status = if (holder == null) "refused" else "takeoverRequired",
                            detail = code.take(128), controller = controller, epoch = holder?.let { MobileDeviceEnrollment.number(it, "lease_epoch") }))
                    }
                }
                val approvalCall = call.ids.isNotEmpty() && call.ids.all { journal[it]?.kind in setOf("approval", "approval_rule_revoke") }
                if (!approvalCall && call.target == selection && call.view == view &&
                    (call.op == "renew" || code in setOf("stale_lease", "forbidden", "unknown_session", "session_closed", "stale_target"))) lease = null
            }
            "receipt" -> {
                val id = data.getString("request_id")
                if (call != null && (call.op != "submit" || call.ids.single() != id)) return false
                val record = journal[id] ?: return false
                if (call != null && call.target != Target(record.session, record.process)) return false
                accept(record, data)
                if (record.kind == "prompt" && call != null && call.epoch == null && "chat.send_acquire" in host.features &&
                    data.opt("state") == "accepted") data.optJSONObject("lease")?.let {
                    grant(call, MobileDeviceEnrollment.number(it, "lease_epoch"), MobileDeviceEnrollment.number(it, "ms_left"))
                }
            }
            "receipts" -> {
                if (call?.op != "receipt_query") return false
                val rows = data.getJSONArray("receipts")
                require(rows.length() <= call.ids.size)
                for (i in 0 until rows.length()) {
                    val row = rows.getJSONObject(i)
                    val id = row.getString("request_id")
                    require(id in call.ids && matches(row.getJSONObject("target"), call.target))
                    journal[id]?.let { accept(it, row) }
                }
            }
            "lease_changed" -> {
                val t = selection ?: return false
                if (data.opt("session_id") != t.session || data.opt("process_gen") != t.process) return false
                val epoch = MobileDeviceEnrollment.number(data, "lease_epoch")
                if (epoch < observedEpoch) return false
                observedEpoch = epoch
                if (data.optJSONObject("controller")?.opt("controller_session") != host.controllerSession) revokedEpoch = epoch
                if ((lease?.epoch ?: -1) < epoch || revokedEpoch == epoch) lease = null
            }
            "lease" -> {
                if (call == null || (call.op != "renew" && call.op != "acquire")) return false
                val bound = data.getJSONObject("binding")
                require(bound.opt("attachment_gen") == host.attachmentGen && matches(bound.getJSONObject("target"), call.target))
                val epoch = MobileDeviceEnrollment.number(bound, "lease_epoch")
                if (call.op == "acquire") {
                    val accepted = core.bindingJson(call.target.session, true, now().toULong())?.let(::JSONObject)
                    if (accepted != null && accepted.opt("attachment_gen") == host.attachmentGen &&
                        matches(accepted.getJSONObject("target"), call.target) &&
                        MobileDeviceEnrollment.number(accepted, "lease_epoch") == epoch) {
                        grant(call, epoch, MobileDeviceEnrollment.number(data, "ms_left"))
                    }
                } else if (lease?.epoch == epoch && call.epoch == epoch && now() < (lease?.expires ?: 0)) {
                    grant(call, epoch, MobileDeviceEnrollment.number(data, "ms_left"))
                }
            }
            "lease_released" -> if (call?.op != "release") return false
        }
        if (re != null) calls.remove(re)
        changes.value++
        return true
    }

    private fun grant(call: Call, epoch: Long, left: Long) {
        require(left in 0..15_000)
        if (call.view != view || selection != call.target) {
            if (selection != call.target && now() < call.sent + left && active()) release(call.target, epoch)
            return
        }
        if (epoch < observedEpoch || epoch <= revokedEpoch) return
        val previous = lease
        var expires = call.sent + left
        if (call.op != "renew" && previous?.epoch == epoch) expires = minOf(expires, previous.expires)
        if (now() >= expires) return
        observedEpoch = epoch
        lease = Lease(epoch, expires, call.sent + 5_000)
    }

    private fun accept(record: MobilePromptJournal.Record, data: JSONObject) {
        require(data.opt("kind") == record.kind && matches(data.getJSONObject("target"), Target(record.session, record.process)))
        val stamp = MobileDeviceEnrollment.number(data, "updated_at")
        val state = data.getString("state")
        require(state in listOf("accepted", "executing", "completed", "rejected", "outcome_unknown"))
        val detail = data.opt("detail") as? String
        require(detail == null || detail.toByteArray().size <= 512)
        if (record.updatedAt != null) {
            if (stamp < record.updatedAt) return
            require(!record.final || (record.status == state && record.detail == detail && record.updatedAt == stamp))
            require(record.status != "executing" || state != "accepted")
        }
        journal.save(record.copy(status = state, detail = detail, updatedAt = stamp, controller = null, epoch = null))
    }

    fun disconnect() { closed = true; lease = null; calls.clear(); changes.value++ }
}

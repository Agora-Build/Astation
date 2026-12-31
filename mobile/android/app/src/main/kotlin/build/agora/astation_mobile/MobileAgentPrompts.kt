package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.WelcomeInfo

/** Keeps and sends what is decided about an approval or a rule. */
internal interface MobileDecisions {
    fun lastDecision(session: String, process: String, kind: String, subject: String): MobilePromptJournal.Record?

    /** [submit] makes the message for the client; [payload] is what it has to say. */
    suspend fun decide(session: String, process: String, kind: String, subject: String, payload: JSONObject,
        submit: ClientConnection.(request: String, at: ULong) -> Outgoing): Map<String, Any?>
}

/** Durable prompt identity and per-attachment request correlation. All operations run on the UI thread. */
internal class MobileAgentPrompts(private val journal: MobilePromptJournal, private val host: WelcomeInfo,
    private val core: ClientConnection, private val sendFrame: (ByteArray) -> Unit,
    private val active: () -> Boolean, private val now: () -> Long,
    private val closeTransport: () -> Unit, private val changed: () -> Unit,
    /** The host knows nothing any more of what this session was sent. */
    private val forgotten: (session: String, process: String) -> Unit = { _, _ -> }) : MobileDecisions {
    companion object {
        /** The host keeps a message while the agent can't take it. A command goes at once or not at all. */
        fun delivery(features: List<String>, text: String) =
            "queue".takeIf { "chat.queue" in features && !text.startsWith("/") && !MobileSessionCommands.isInChat(text) }

        fun payload(text: String, files: List<String> = emptyList()): JSONObject =
            JSONObject().put("text", text).apply { if (files.isNotEmpty()) put("files", JSONArray(files)) }

        /** With a `!` command go what was confirmed and its signature. Neither is ever saved. */
        fun payload(text: String, command: CredSigned): JSONObject = payload(text).put("command", JSONObject()
            .put("statement", Base64.encodeToString(command.statement, Base64.NO_WRAP)).put("signature", Base64.encodeToString(command.signature, Base64.NO_WRAP)))
    }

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

    /** Sends a prompt, with files the host has, without waiting for its answer: [record] has what came of it. The chat needn't
     * be open, and then [grant] gives its control back. The same request goes again only while it has no answer, or as the
     * answer asks for it. False when it can't go now. */
    fun submit(session: String, process: String, id: String, text: String, files: List<String>, takeover: Boolean) =
        submit(Target(session, process), id, text, payload(text, files), MobilePromptJournal.digest(payload(text, files)), takeover)

    /** Sends a `!` command that its owner confirmed, once. [takeover]: the device whose control of the agent it takes over. */
    fun run(session: String, process: String, id: String, text: String, command: CredSigned, takeover: MobileController?) =
        submit(Target(session, process), id, text, payload(text, command), MobilePromptJournal.digest(payload(text)),
            takeover = false, once = true, holder = takeover)

    private fun submit(target: Target, id: String, text: String, payload: JSONObject, digest: String, takeover: Boolean,
        once: Boolean = false, holder: MobileController? = journal[id]?.holder): Boolean {
        val held = lease?.takeIf { selection == target && now() < it.expires }
        if (closed || !active() || calls.size >= 64 || "control" !in host.permissions ||
            (held == null && "chat.send_acquire" !in host.features)) return false
        val previous = journal[id]
        if (previous != null) {
            if (previous.kind != "prompt" || previous.session != target.session || previous.process != target.process || previous.digest != digest) return false
            if (!previous.goesAgain(takeover)) return true
        }
        val binding = runCatching { binding(target, held?.epoch) }.getOrNull() ?: return false
        val body = JSONObject().put("binding", binding).put("kind", "prompt").put("payload", payload).put("request_id", id)
        delivery(host.features, text)?.let { body.put("deliver", it) }
        if (held == null) body.put("acquire", true)
        if (held == null && holder != null) body.put("takeover", true).put("expected_controller",
            JSONObject().put("controller_session", holder.session).put("lease_epoch", holder.epoch))
        try { journal.save((previous ?: journal.newRecord(target.session, target.process, digest).copy(id = id, once = once))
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
        val requestedView = view
        val asked = acquire(row, takeover = false)
        try {
            withTimeoutOrNull(10_000) {
                changes.first { closed || view != requestedView || asked !in calls }
            }
            return view == requestedView && controlLease(row) != null
        } finally {
            // Keep correlation for a departed view so a late grant can be released.
            if (view == requestedView) calls.remove(asked)
            if (!closed) changed()
        }
    }

    private fun acquire(row: SessionInfo, takeover: Boolean): String {
        val sent = now()
        val outgoing = core.acquire(row.sessionId, takeover, sent.toULong())
        calls[outgoing.id] = Call("acquire", Target(row.sessionId, row.processGen), emptyList(), view, sent, null)
        try { sendFrame(outgoing.frame) } catch (failure: Exception) {
            disconnect()
            closeTransport()
            throw failure
        }
        return outgoing.id
    }

    /** Asks for control of the open agent, which comes later. */
    fun takeControl(row: SessionInfo, takeover: Boolean) {
        if (requestControlAttachment(row) != null && calls.size < 64) runCatching { acquire(row, takeover) }
    }

    /** Closes the agent's menu, without waiting for the answer: [record] has what came of it. */
    fun closeMenu(row: SessionInfo): String? =
        if (controlLease(row) == null || calls.size >= 64) null
        else runCatching { submitProcessAction(Target(row.sessionId, row.processGen), "interrupt") }.getOrNull()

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
        return firstAnswer(submitProcessAction(target, "interrupt", interruptReview = review))
    }

    suspend fun stopAgent(row: SessionInfo, reviewedLease: String): Map<String, Any?> {
        require(controlLease(row) == reviewedLease)
        val target = Target(row.sessionId, row.processGen)
        val previous = journal.forTarget(target.session, target.process).lastOrNull { it.kind == "stop" }
        if (previous != null && (!previous.final || previous.status == "completed")) {
            return lookup(target.session, target.process, previous.id)
        }
        return firstAnswer(submitProcessAction(target, "stop"))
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

    private fun submitProcessAction(target: Target, kind: String, interruptReview: String? = null): String {
        check(calls.size < 64)
        val epoch = requireNotNull(lease).epoch
        val payload = JSONObject()
        val body = JSONObject().put("binding", binding(target, epoch)).put("kind", kind).put("payload", payload)
        val record = journal.newRecord(target.session, target.process, MobilePromptJournal.digest(payload)).copy(kind = kind)
        if (interruptReview != null) lastInterrupt = interruptReview to record.id
        try { journal.save(record) }
        catch (failure: Exception) { disconnect(); closeTransport(); throw failure }
        changed()
        body.put("request_id", record.id)
        // Once persisted the outcome can be recovered on any new attachment without repeating the input.
        runCatching { transmit("submit", target, body, listOf(record.id), epoch) }
        return record.id
    }

    private suspend fun firstAnswer(id: String): Map<String, Any?> {
        withTimeoutOrNull(8_000) { changes.first { closed || !active() || journal[id]?.status != "pending" } }
        return requireNotNull(journal[id]).result()
    }

    override fun lastDecision(session: String, process: String, kind: String, subject: String) =
        journal.forTarget(session, process).lastOrNull { it.kind == kind && it.subject == subject }

    override suspend fun decide(session: String, process: String, kind: String, subject: String, payload: JSONObject,
        submit: ClientConnection.(request: String, at: ULong) -> Outgoing): Map<String, Any?> {
        check(active() && !closed && "control" in host.permissions && calls.size < 64)
        val target = Target(session, process)
        binding(target) // Recheck the SDK's current process and attachment before journaling.
        val record = journal.newRecord(session, process, MobilePromptJournal.digest(payload)).copy(kind = kind, subject = subject)
        val outgoing = core.submit(record.id, now().toULong())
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

    /** Asks for the receipts at the next [tick]. */
    fun askSoon() { nextPoll = 0 }

    /** [waiting]: the requests of messages that this phone still has. */
    fun tick(sessions: Set<String>, waiting: Set<String> = emptySet()) {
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
        // Receipts outlive the process, and for 7 days the session: a message that waited may not have gone.
        val batches = journal.unresolved().filter { (it.session in sessions || it.id in waiting) && calls.values.none { c -> c.op == "submit" && it.id in c.ids } }
            .groupBy { Target(it.session, it.process) }.flatMap { (target, rows) -> rows.map { it.id }.chunked(64).map { target to it } }
        if (batches.isEmpty()) return
        val count = minOf(4, batches.size)
        repeat(count) { i -> val (target, ids) = batches[(pollOffset + i) % batches.size]; query(target, ids) }
        pollOffset = (pollOffset + count) % batches.size
    }

    /** The host's words for why it doesn't take a prompt, else the code. Files that aren't there yet are sent again by the code. */
    private fun refusal(record: MobilePromptJournal.Record, code: String, data: JSONObject) =
        (data.opt("detail") as? String)?.takeIf {
            it.toByteArray().size <= 512 && if (record.kind == "approval") code == "invalid_request" else record.kind == "prompt" && code != "files_not_ready"
        } ?: code.take(128)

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
                            detail = refusal(record, code, data), controller = controller, epoch = holder?.let { MobileDeviceEnrollment.number(it, "lease_epoch") }))
                    }
                }
                if (call.op == "receipt_query" && code in setOf("unknown_session", "session_closed", "stale_target")) forgotten(call.target.session, call.target.process)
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
                val known = (0 until rows.length()).map { i ->
                    val row = rows.getJSONObject(i)
                    val id = row.getString("request_id")
                    require(id in call.ids && matches(row.getJSONObject("target"), call.target))
                    journal[id]?.let { accept(it, row) }
                    id
                }
                journal.neverArrived(call.ids - known.toSet())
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

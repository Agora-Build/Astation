package build.agora.astation_mobile

import android.os.SystemClock
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.ClientIdentity
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.PrincipalKind
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultAnswers
import uniffi.atem_client_ffi.itemTargetSession
import java.util.UUID

internal class HostWorkRefused(val reason: String) : Exception()
/** A refusal whose message is shown to the user as is. */
internal class AgentRequestRefused(message: String) : Exception(message)

internal data class MobileChatTarget(val host: String, val trust: Long, val session: String, val process: String) {
    fun presentation(owner: String) = mapOf("account" to owner, "host" to host, "trustGeneration" to trust,
        "session" to session, "processGeneration" to process)
    fun json() = JSONObject().put("host", host).put("trust", trust).put("session", session).put("process", process)
    companion object {
        fun read(row: JSONObject): MobileChatTarget {
            val saved = MobileChatTarget(row.get("host") as String, MobileDeviceEnrollment.number(row, "trust"),
                row.get("session") as String, row.get("process") as String)
            require(saved.host.length in 1..255 && Regex("ses-[a-z2-7]{12}").matches(saved.session) && MobileHostPairing.uuid(saved.process))
            return saved
        }
    }
}

internal data class MobileRecentChat(val target: MobileChatTarget, val name: String, val provider: String, val activitySince: Long) {
    fun presentation(owner: String): Map<String, Any> = mapOf("target" to target.presentation(owner),
        "name" to name, "provider" to provider, "activitySince" to activitySince)
    fun json() = target.json().put("name", name).put("provider", provider).put("activitySince", activitySince)

    companion object {
        const val limit = 32
        fun read(row: JSONObject): MobileRecentChat {
            val name = row.get("name") as String
            val provider = row.get("provider") as String
            require(name.isNotEmpty() && name.toByteArray().size <= 256 && provider.toByteArray().size <= 128)
            return MobileRecentChat(MobileChatTarget.read(row), name, provider, MobileDeviceEnrollment.number(row, "activitySince"))
        }
    }
}

/** Main-thread presentation for one verified host, isolated from the home manager's pairing room. [tasks] outlive it. */
internal class MobileAgentWorkspace(val owner: String, val host: String, val trust: Long, private val tasks: MobileHostTasks,
    private val current: () -> Boolean, private val listener: Listener) : MobileCredChannel {
    /** What the rest of the app hears of this host. */
    interface Listener {
        fun changed()
        /** Its lock's state, and its answers to [MobileCredChannel]'s requests. */
        fun creds(event: MobileCustody.ChannelEvent)
        /** What its agents need from a person changed. */
        fun needsChanged()
        /** Its sessions were listed, or one of them went. */
        fun sessionsEnded()
    }

    var head: String? = null
        private set
    var notice: String? = "Connecting to host..."
        private set
    /** The attempt failed or its session ended with an error; not when the owner didn't confirm or this app closed it. */
    var failed = false
        private set
    private var core: ClientConnection? = null
    private var socket: MobileMemberRelay? = null
    private var welcome: WelcomeInfo? = null
    private var sessions = emptyMap<String, SessionInfo>()
    /** Every session the host still has, running or not. */
    private var kept = emptySet<String>()
    private var device = ""
    private var listRequest: String? = null
    private var listDeadline = 0L
    private var authorizedUntil = 0L
    private var ready = false
    private var finished = false
    private var chat: MobileAgentChat? = null
    private var prompts: MobileAgentPrompts? = null
    private var reviews: MobileAgentApprovals? = null
    private var launchProfiles: MobileLaunchProfiles? = null
    private var launches: MobileLaunchRecovery? = null
    private var items: MobileHostItems? = null
    /** How many changed messages and tasks the host has told of on this connection. */
    var activityChanges = 0
        private set
    private data class PendingExchange(val wire: String, val answer: CompletableDeferred<String>)
    private val hostExchanges = mutableMapOf<String, PendingExchange>()
    val supportsWorkspaces get() = online && !profileReconnectRequired && access == "control" &&
        welcome?.features?.containsAll(listOf("host.workspaces", "host.launch")) == true
    val lastLaunch get() = launches?.last?.presentation(owner, host, trust)
    val profiles get() = if (online) launchProfiles?.rows.orEmpty() else emptyList()
    val profileNotice get() = if (online) launches?.notice ?: launchProfiles?.notice else null
    val profileReconnectRequired get() = launchProfiles?.needsReconnect == true || launches?.notice != null
    val online get() = current() && ready && !finished && now() < authorizedUntil
    val attachment get() = welcome?.attachmentGen?.takeIf { online }
    val hostName get() = welcome?.displayName
    val welcomed get() = welcome != null
    val connecting get() = !finished && !ready
    val access get() = welcome?.let { if ("control" in it.permissions) "control" else "view" }
    private fun now() = SystemClock.elapsedRealtime()
    private fun changed() = listener.changed()

    suspend fun serve(relay: MobileMemberRelay, log: MembershipLog, device: String, journal: MobilePromptJournal,
        welcomed: (WelcomeInfo) -> Unit, sign: suspend (SignRequest) -> ByteArray) {
        require(current() && !finished && log.host(host)?.hostTrustGen == trust.toULong())
        head = log.head().hash
        socket = relay
        val client = ClientConnection(host, ClientIdentity(PrincipalKind.NATIVE, device, device, null), null)
        client.use {
            core = client
            try {
                val (info, receivedAt) = relay.authenticate(client, log, device, host, trust.toULong(), current, welcomed, sign)
                require("view" in info.permissions)
                authorizedUntil = receivedAt + info.authorizationMsLeft.toLong()
                welcome = info
                this.device = device
                listener.creds(MobileCustody.ChannelEvent.Ready(info.displayName, info.features, info.cred))
                prompts = MobileAgentPrompts(journal, info, client, relay::frame, { online }, ::now, relay::close, ::changed)
                reviews = MobileAgentApprovals(info, requireNotNull(prompts))
                requestList()
                launchProfiles = MobileLaunchProfiles(info).also { profiles ->
                    profiles.load(now()) { relay.frame(client.sendJson(it, now().toULong())) }
                }
                launches = MobileLaunchRecovery(info, journal, { online }) { json ->
                    relay.frame(client.sendJson(json, now().toULong()))
                }
                tasks.opened(device)
                val lists = "manage" in log.member(device)?.roles.orEmpty() && "host.activity" in info.features
                val items = MobileHostItems({ request ->
                    val time = now().toULong()
                    when (request) {
                        is MobileHostItems.Request.Activity -> client.sendActivityList(request.project, request.after.toULong(), time)
                        is MobileHostItems.Request.Resume -> client.sendWorkResume(request.task, request.request, time)
                        is MobileHostItems.Request.Done -> client.sendWorkDone(request.task, request.request, time)
                        is MobileHostItems.Request.Cancel -> client.sendWorkCancel(request.item, time)
                        is MobileHostItems.Request.Query -> client.sendWorkQuery(request.task, time)
                        // The core has no typed `work_enqueue`: it goes as a host-work message.
                        is MobileHostItems.Request.Enqueue -> UUID.randomUUID().toString().let { id ->
                            Outgoing(id, client.sendJson(info.hostWorkRequest("work_enqueue", id,
                                fields = JSONObject().put("task", request.task)), time))
                        }
                        is MobileHostItems.Request.Read -> client.sendMessageQuery(request.message, time)
                        is MobileHostItems.Request.Publish -> UUID.randomUUID().toString().let { id ->
                            Outgoing(id, client.sendJson(info.messagePublish(id, request.message), time))
                        }
                    }
                }, relay::frame, tasks, lists, ::changed, listener::needsChanged)
                this.items = items
                changed()
                coroutineScope {
                    launch { items.follow() }
                    launch {
                        while (true) {
                            delay(250)
                            check(current() && now() < authorizedUntil && (listRequest == null || now() < listDeadline))
                            prompts?.tick(sessions.keys)
                            if (launchProfiles?.tick(now()) == true) changed()
                            if (launches?.tick(now()) == true) changed()
                            if (chat?.tick() == true) changed()
                        }
                    }
                    while (true) {
                        val frame = relay.receive()
                        check(current() && now() < authorizedUntil)
                        val events = client.onFrame(frame, now().toULong())
                        check(events.none { it is ClientEvent.Fenced || (it is ClientEvent.MembershipHead && it.head != info.head) })
                        if (apply(events, client)) changed()
                    }
                }
            } finally {
                ready = false
                // A waiting exchange may resume in place and take itself out of the map.
                val waiting = hostExchanges.values.toList()
                hostExchanges.clear()
                for (read in waiting) read.answer.completeExceptionally(HostWorkRefused("disconnected"))
                prompts?.disconnect()
                prompts = null
                reviews = null
                launchProfiles = null
                launches = null
                items?.disconnect()
                items = null
                listener.creds(MobileCustody.ChannelEvent.Closed)
                listener.needsChanged()
                core = null
                socket = null
                client.disconnect()
            }
        }
    }

    fun disconnected(description: String, failed: Boolean) {
        finished = true; ready = false; welcome = null; chat = null; sessions = emptyMap(); notice = description
        this.failed = failed
    }

    fun refreshHostDetails() {
        if (!online) return
        try {
            launchProfiles?.load(now()) { json ->
                requireNotNull(socket).frame(requireNotNull(core).sendJson(json, now().toULong()))
            }
        } catch (_: Exception) { socket?.close() }
    }

    // The session list may still be on its way: these don't wait for it.
    private fun sendCreds(operation: (ClientConnection) -> Outgoing): String? {
        val client = core ?: return null
        val relay = socket ?: return null
        if (!current() || finished || now() >= authorizedUntil) return null
        return try { operation(client).let { relay.frame(it.frame); it.id } } catch (_: Exception) { null }
    }

    override fun sendCredRequests() = sendCreds { it.sendCredRequests(now().toULong()) }

    override fun sendCredAnswer(requestId: String, answer: CredAnswer) = sendCreds { it.sendCredAnswer(requestId, answer, now().toULong()) }

    override fun sendHostLock(lock: CredSigned) = sendCreds { it.sendHostLock(lock, now().toULong()) } != null

    /** Every session the host still has, running or not. Null while this channel can't say. */
    fun keptSessions(): Set<String>? = kept.takeIf { online }

    /** A running session as the pages name it. */
    fun sessionName(id: String): MobileSessionName? = sessions[id]?.takeIf { online }?.let {
        MobileSessionName(MobileAgentRequests.agent(it.provider), it.cwdLabel.ifEmpty { it.sessionId }, it.projectId)
    }

    /** What the running agents need from a person. */
    fun needs(): List<MobileAgentNeeds.Need> = if (online) items?.needs.orEmpty().filter { it.session in sessions } else emptyList()

    /** A message to the session that said what it needs. */
    suspend fun reply(need: String, session: String, text: String) {
        check(online)
        val row = sessions[session] ?: throw AgentRequestRefused("The agent’s session has ended.")
        val info = requireNotNull(welcome)
        val target = itemTargetSession(info.accountId, info.atemDeviceId, info.hostTrustGen, row.sessionId, row.processGen)
        requireNotNull(items).reply(need, "member:$device", JSONObject(target), text)
    }

    fun checkLaunch(id: String): Map<String, Any> =
        requireNotNull(launches).check(id, now()).presentation(owner, host, trust)

    suspend fun readWorkspaces(folder: Pair<String, String>?): String {
        check(supportsWorkspaces && profiles.isNotEmpty())
        val fields = JSONObject()
        if (folder != null) fields.put("root", folder.first).put("path", folder.second)
        return exchange(if (folder == null) "workspace_list" else "workspace_browse", fields).toString()
    }

    private suspend fun exchange(op: String, fields: JSONObject): JSONObject {
        check(online && hostExchanges.size < 4)
        val id = UUID.randomUUID().toString()
        val wire = requireNotNull(welcome).hostWorkRequest(op, id, fields = fields)
        val read = PendingExchange(wire, CompletableDeferred())
        hostExchanges[id] = read
        try {
            requireNotNull(socket).frame(requireNotNull(core).sendJson(wire, now().toULong()))
            val result = withTimeout(15_000) { read.answer.await() }
            check(online)
            return JSONObject(result)
        } finally { hostExchanges.remove(id) }
    }

    /** One page of the host's activity list for `project`, as the gateway hands it over. */
    suspend fun activity(project: String, after: Long): Map<String, Any> {
        check(online)
        return requireNotNull(items).activity(project, after)
    }

    /** The owner's `cancel`, `resume` or `done` on the item `id`. */
    suspend fun decide(id: String, request: String) {
        check(online)
        requireNotNull(items).decide(id, request)
    }

    private val canSendTask get() = access == "control" && welcome?.features?.contains("host.work") == true

    /** Sends `text` to the selected agent as a task to start within `deadline` ms. Its ID, once the host took it. */
    suspend fun sendTask(input: Map<*, *>, text: String, deadline: Long): String {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen && canSendTask && text.isNotBlank() &&
            deadline in 1_000L..86_400_000L)
        val info = requireNotNull(welcome)
        val target = JSONObject().put("account_id", info.accountId).put("atem_device_id", info.atemDeviceId)
            .put("host_trust_gen", info.hostTrustGen.toLong()).put("session_id", row.sessionId).put("process_gen", row.processGen)
        return requireNotNull(items).send(target, text, deadline)
    }

    /** This phone stops showing a finished task. */
    fun removeTask(input: Map<*, *>, task: String) {
        checkTarget(input)
        tasks.remove(task)
        changed()
    }

    /** A verified hint about one of this device's tasks. */
    fun taskHinted(task: String) { items?.ask(task) }

    private fun receiveHostWork(json: String): Boolean {
        if (hostExchanges.isEmpty()) return false
        val data = JSONObject(json).getJSONObject("data")
        val read = hostExchanges[data.opt("re")] ?: return false
        if (data.opt("attachment_gen") == attachment && data.opt("channel_id") == welcome?.channelId &&
            hostWorkResultAnswers(read.wire, data.toString())) read.answer.complete(data.getJSONObject("result").toString())
        else read.answer.completeExceptionally(HostWorkRefused("changed"))
        return true
    }

    fun launch(profile: String, revision: Long, workspace: Map<*, *>, auth: String?, model: String?, project: String?): Map<String, Any> {
        val choices = requireNotNull(launchProfiles)
        require(online && !profileReconnectRequired &&
            profiles.any { it["id"] == profile && it["revision"] == revision })
        require(if (choices.agentOptions) choices.options(profile, revision)?.allows(auth, model) == true
            else auth == null && model == null)
        val receipt = requireNotNull(launches).launch(profile, revision, workspace, auth, model, now(), project)
        changed()
        return receipt.presentation(owner, host, trust)
    }

    /** Sends one sign-in step and waits briefly for the host's report; the pasted code is never kept. */
    suspend fun signIn(id: String, action: String, value: String?): Map<String, Any> {
        val recovery = requireNotNull(launches)
        check(online)
        if (!recovery.signIn(id, action, value, now()))
            throw AgentRequestRefused(recovery.signInStatus ?: "The sign-in moved on. Check the latest step and try again.")
        changed()
        for (attempt in 0 until 80) {
            if (!recovery.signingIn) break
            delay(100)
            check(online && launches === recovery)
        }
        recovery.signInStatus?.let { throw AgentRequestRefused(it) }
        return checkLaunch(id)
    }

    /** Switching needs the lease: without it the phone asks for control first, never taking it over. */
    suspend fun setModel(input: Map<*, *>, model: String): Map<String, Any?> {
        val row = checkTarget(input)
        val requests = requireNotNull(prompts)
        require(chat?.session == row.sessionId && chat?.process == row.processGen && requests.canSwitchModel(row, model))
        if (requests.controlLease(row) == null) {
            val attachment = requests.requestControlAttachment(row)
            if (attachment == null || !requests.requestControl(row, attachment))
                throw AgentRequestRefused("Another device controls this agent. Release control there, then switch models.")
        }
        return requests.switchModel(checkTarget(input), model)
    }

    private fun requestList() {
        prompts?.select(null, null)
        ready = false; sessions = emptyMap(); chat = null; notice = "Loading agents..."
        reviews?.sync(sessions)
        sendList()
    }

    private fun sendList() {
        val request = requireNotNull(core).list(now().toULong())
        listRequest = request.id; listDeadline = now() + 15_000
        requireNotNull(socket).frame(request.frame)
    }

    private fun apply(events: List<ClientEvent>, client: ClientConnection): Boolean {
        var update = false
        val registry = events.filterIsInstance<ClientEvent.Registry>().lastOrNull()
        check(registry?.outcome !in setOf("runtime_gen_mismatch", "resurrection"))
        if (registry?.outcome == "buffered" && listRequest == null) { requestList(); update = true }
        if (registry?.outcome == "applied" && (ready || events.any { it is ClientEvent.Session && it.op == "sessions" })) {
            val listed = client.sessions()
            sessions = listed.filter { it.state == "running" }.associateBy { it.sessionId }
            val had = kept
            kept = listed.filterNot { it.state in ENDED }.map { it.sessionId }.toSet()
            val ended = !ready || !kept.containsAll(had)
            reviews?.sync(sessions)
            if (chat?.let { sessions[it.session]?.processGen != it.process } == true) {
                prompts?.select(null, null)
                chat = null
            }
            listRequest = null; notice = null; ready = true; update = true
            if (ended) listener.sessionsEnded()
        }
        for (event in events) when (event) {
            is ClientEvent.Outgoing -> requireNotNull(socket).frame(event.frame)
            is ClientEvent.Error -> {
                hostExchanges[event.re]?.answer?.completeExceptionally(HostWorkRefused(event.code))
                items?.refused(event.re, event.code)
                event.re?.let { listener.creds(MobileCustody.ChannelEvent.Refused(it, event.code)) }
                check(listRequest == null || event.re != listRequest)
                if (prompts?.receive("error", event.re, event.json) == true) update = true
                if (launchProfiles?.refused(event.re, event.code) == true) update = true
                if (launches?.refused(event.re, event.code, event.detail, now()) == true) update = true
            }
            is ClientEvent.Session -> {
                if (prompts?.receive(event.op, event.re, event.json) == true ||
                    reviews?.receive(event.op, event.json, sessions) == true) update = true
            }
            is ClientEvent.Family -> when {
                event.family == "agentChat" && chat?.receive(event.json) == true -> update = true
                event.family == "session" && event.op in CREDS ->
                    listener.creds(MobileCustody.ChannelEvent.Update(requireNotNull(event.op), event.json))
                event.family == "session" && event.op == "activity_changed" ->
                    if (items?.receiveChange(event.json) == true) { activityChanges++; update = true }
                event.family == "session" && event.op == "host_work_result" -> {
                    if (receiveHostWork(event.json) || items?.receive(event.json) == true ||
                        launchProfiles?.receive(event.json) == true) update = true
                    else if (launches?.receive(event.json, now()) == true) {
                        val receipt = launches?.last
                        if (receipt?.status == "started" && listRequest == null &&
                            sessions[receipt.session]?.processGen != receipt.process) sendList()
                        update = true
                    }
                }
            }
            is ClientEvent.CredChanged -> listener.creds(MobileCustody.ChannelEvent.Cred(event.cred))
            else -> Unit
        }
        return update
    }

    private fun target(session: SessionInfo): Map<String, Any> = mapOf("account" to owner, "host" to host,
        "trustGeneration" to trust, "session" to session.sessionId, "processGeneration" to session.processGen)

    fun recentChat(target: MobileChatTarget): MobileRecentChat? {
        val row = sessions[target.session] ?: return null
        if (!online || target.host != host || target.trust != trust || row.processGen != target.process ||
            "chat-v1" !in row.capabilities || welcome?.features?.contains("chat.history_end") != true) return null
        return MobileRecentChat(target, row.cwdLabel.ifEmpty { row.sessionId }, row.provider,
            MobileDeviceEnrollment.number(JSONObject(row.json), "activity_since"))
    }

    val openedConversation get() = chat?.let { recentChat(MobileChatTarget(host, trust, it.session, it.process)) }

    private fun checkTarget(input: Map<*, *>): SessionInfo {
        check(online)
        val row = requireNotNull(sessions[input["session"]])
        require(input["account"] == owner && input["host"] == host && input["processGeneration"] == row.processGen &&
            (input["trustGeneration"] == trust || (input["trustGeneration"] as? Int)?.toLong() == trust))
        return row
    }

    fun watch(input: Map<*, *>, earlier: Boolean) {
        val item = checkTarget(input)
        require("chat-v1" in item.capabilities && welcome?.features?.contains("chat.history_end") == true)
        if (earlier) {
            val active = requireNotNull(chat)
            require(active.session == item.sessionId && active.process == item.processGen && welcome?.features?.contains("chat.history") == true)
            active.earlier()
        } else {
            chat?.close()
            val connection = requireNotNull(core)
            val binding = JSONObject(requireNotNull(connection.bindingJson(item.sessionId, false, now().toULong())))
            val active = MobileAgentChat(item.sessionId, item.processGen, binding,
                { json -> check(online); requireNotNull(socket).frame(connection.sendJson(json, now().toULong())) }, ::now)
            chat = active
            active.open()
            prompts?.select(item.sessionId, item.processGen)
        }
        changed()
    }
    fun leave(input: Map<*, *>) {
        if (!online) return
        val active = chat ?: return
        val row = sessions[active.session] ?: return
        if (input["session"] == active.session && runCatching { checkTarget(input) }.getOrNull() == row) {
            prompts?.select(null, null)
            chat = null; active.close(); changed()
        }
    }
    suspend fun send(input: Map<*, *>, text: String, expected: Map<*, *>?): Map<String, Any?> {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen && "chat-v1" in row.capabilities)
        return requireNotNull(prompts).submit(row.sessionId, row.processGen, text, expected)
    }

    suspend fun requestControl(input: Map<*, *>, attachment: String): Boolean {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen)
        return requireNotNull(prompts).requestControl(row, attachment)
    }

    fun releaseControl(input: Map<*, *>, lease: String) {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen)
        requireNotNull(prompts).releaseControl(row, lease)
    }

    suspend fun interrupt(input: Map<*, *>, review: String): Map<String, Any?> {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen)
        return requireNotNull(prompts).interrupt(row, review)
    }

    suspend fun stopAgent(input: Map<*, *>, lease: String): Map<String, Any?> {
        val row = checkTarget(input)
        require(chat?.session == row.sessionId && chat?.process == row.processGen)
        return requireNotNull(prompts).stopAgent(row, lease)
    }

    suspend fun lookup(input: Map<*, *>, id: String): Map<String, Any?> {
        val row = checkTarget(input)
        require(MobileHostPairing.uuid(id))
        return requireNotNull(prompts).lookup(row.sessionId, row.processGen, id)
    }
    fun approvals() = if (online) reviews?.approvals { target(sessions.getValue(it)) }.orEmpty() else emptyList()
    fun rules() = if (online) reviews?.rules { target(sessions.getValue(it)) }.orEmpty() else emptyList()
    fun markApprovalSeen(input: Map<*, *>, args: Map<*, *>) {
        val session = checkTarget(input)
        val id = reviews?.approvalForAttendance(session, args) ?: return
        val relay = requireNotNull(socket)
        val report = requireNotNull(core).approvalSeen(session.sessionId, id, now().toULong())
        try { relay.frame(report.frame) } catch (failure: Exception) { relay.close(); throw failure }
    }

    suspend fun decide(input: Map<*, *>, args: Map<*, *>, revoke: Boolean) =
        requireNotNull(reviews).decide(checkTarget(input), args, revoke)
    fun agents(): List<Map<String, Any>> = if (!online) emptyList() else sessions.values.map { row ->
        val since = MobileDeviceEnrollment.number(JSONObject(row.json), "activity_since")
        val item = mutableMapOf<String, Any>("target" to target(row), "name" to row.cwdLabel.ifEmpty { row.sessionId },
            "provider" to row.provider, "activity" to row.activity, "lifecycle" to "running",
            "updatedAt" to MobileAgentChat.date(since), "preview" to "", "connected" to true, "canControl" to
                ("chat-v1" in row.capabilities && prompts?.canSend(row.sessionId, row.processGen) == true),
            "chatAvailable" to ("chat-v1" in row.capabilities && welcome?.features?.contains("chat.history_end") == true))
        row.model?.let { item["model"] = it }
        if (welcome?.features?.contains("session.model") == true) item["models"] = row.models
        row.signIn?.let { item["signIn"] = it }
        item
    }
    fun conversations(): List<Map<String, Any?>> {
        val active = chat ?: return emptyList()
        val row = sessions[active.session] ?: return emptyList()
        if (!online || row.processGen != active.process) return emptyList()
        return listOf(active.snapshot(target(row), welcome?.features?.contains("chat.history") == true) +
            ("requestControlAttachment" to prompts?.requestControlAttachment(row)) +
            ("controlLease" to prompts?.controlLease(row)) +
            ("interruptReview" to prompts?.interruptReview(row)) +
            ("requests" to prompts?.recent(row.sessionId, row.processGen).orEmpty()) +
            ("tasks" to items?.rows(row.sessionId).orEmpty()) + ("canSendTask" to canSendTask) +
            ("taskNotice" to if (access == "control") null else "Tasks need control access on this phone."))
    }

    private companion object {
        /** States of a session that is over. */
        val ENDED = setOf("exited", "closed", "removed")
        val CREDS = setOf("cred_requests_result", "cred_answer_result")
    }
}

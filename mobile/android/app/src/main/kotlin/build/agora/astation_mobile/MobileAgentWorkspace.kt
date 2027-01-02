package build.agora.astation_mobile

import android.os.SystemClock
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import uniffi.atem_client_ffi.ChatFile
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.ClientIdentity
import uniffi.atem_client_ffi.MachineLoad
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.PrincipalKind
import uniffi.atem_client_ffi.ScheduleSession
import uniffi.atem_client_ffi.ScheduleTiming
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultAnswers
import uniffi.atem_client_ffi.itemTargetSession
import uniffi.atem_client_ffi.loadRead
import java.util.UUID

internal class HostWorkRefused(val reason: String) : Exception()
/** A refusal whose message is shown to the user as is. */
internal class AgentRequestRefused(message: String) : Exception(message)

internal data class MobileChatTarget(val host: String, val trust: Long, val session: String, val process: String) {
    fun presentation(owner: String) = mapOf("account" to owner, "host" to host, "trustGeneration" to trust,
        "session" to session, "processGeneration" to process)
    fun json() = JSONObject().put("host", host).put("trust", trust).put("session", session).put("process", process)
    companion object {
        /** As the pages name an agent, whose host may be away. */
        fun named(row: Map<*, *>) = MobileChatTarget(row["host"] as String, (row["trustGeneration"] as Number).toLong(),
            row["session"] as String, row["processGeneration"] as String)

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

        /** What Chats shows until a host is connected: the chats that [online] hosts have now, and those saved of the others. */
        fun current(saved: List<MobileRecentChat>, online: Map<String, List<MobileRecentChat>>): List<MobileRecentChat> {
            val now = online.values.flatten()
            val kept = saved.mapNotNull { chat -> if (chat.target.host in online) now.firstOrNull { it.target == chat.target } else chat }
            return kept.andNew(now.sortedByDescending { it.activitySince })
        }
    }
}

/** As the phone's pages read it. */
internal val MachineLoad.presentation: Map<String, Any?> get() = mapOf("cpu" to cpu?.toInt(), "cpuLong" to cpuLong,
    "memory" to memory?.toInt(), "disks" to disks.mapValues { it.value.toInt() })

/** These chats, then those of [more] that aren't among them. */
internal fun List<MobileRecentChat>.andNew(more: List<MobileRecentChat>) = (this + more).distinctBy { it.target }.take(MobileRecentChat.limit)

/** How many hosts this phone keeps connected at once. */
internal object MobileAgentLimit {
    const val HOSTS = 5

    /** The host to close before one more connects. [connected] starts with the one used longest ago; [chats] have the open
     * chat and a discussion's and stay. Null while there is room. */
    fun toClose(connected: List<String>, chats: List<String>): String? =
        if (connected.size < HOSTS) null else connected.first { it !in chats }
}

/** Main-thread presentation for one verified host, isolated from the home manager's pairing room. [tasks], [schedules],
 * [needs], [repos], [commands] and [files] outlive it. */
internal class MobileAgentWorkspace(val owner: String, override val host: String, val trust: Long, private val tasks: MobileHostTasks,
    private val schedules: MobileHostSchedules,
    private val needs: MobileAgentNeeds, private val repos: MobileHostRepos, private val commands: MobileSessionCommands,
    private val files: MobileChatFileSender, private val fileRows: MobileChatFileRows,
    private val current: () -> Boolean, private val listener: Listener) : MobileCredChannel, MobileTalkHost {
    /** What the rest of the app hears of this host. */
    interface Listener {
        fun changed()
        /** Its lock's state, and its answers to [MobileCredChannel]'s requests. */
        fun creds(event: MobileCustody.ChannelEvent)
        /** What its agents need from a person changed. */
        fun needsChanged()
        /** Its sessions were listed, or one of them went. */
        fun sessionsEnded()
        /** A running discussion is or was about this chat. */
        fun discusses(target: MobileChatTarget): Boolean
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
    private val chats = MobileFollowedChats { listener.discusses(MobileChatTarget(host, trust, it.session, it.process)) }
    private val chat get() = chats.open
    private var prompts: MobileAgentPrompts? = null
    private var reviews: MobileAgentApprovals? = null
    private var launchProfiles: MobileLaunchProfiles? = null
    private var launches: MobileLaunchRecovery? = null
    private var items: MobileHostItems? = null
    /** How many changed messages and tasks the host has told of on this connection. */
    var activityChanges = 0
        private set
    /** How busy the host is, as it last said on this connection. */
    var load: MachineLoad? = null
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
    override val attachment get() = welcome?.attachmentGen?.takeIf { online }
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
        val client = ClientConnection(host, ClientIdentity(PrincipalKind.NATIVE, device, device, null), null)
        val commandLink = object : MobileSessionCommandLink {
            override fun commandsOnRequest(now: Long) = client.commandsOnRequest(log, now.toULong())
            override fun commandRunRequest(session: String, text: String, now: Long) = client.commandRunRequest(log, session, text, now.toULong())
            override fun chatCommandRequest(session: String, text: String, now: Long) = client.chatCommandRequest(log, session, text, now.toULong())
            override fun perform(operation: MobileCommandOperation) = sendCommand(operation)
        }
        client.use {
            // Outside the `try`, which ends with this workspace closed: a host that was busy is served again.
            val (info, receivedAt) = relay.authenticate(client, log, device, host, trust.toULong(), current, welcomed, sign)
            core = client
            socket = relay
            try {
                require("view" in info.permissions)
                authorizedUntil = receivedAt + info.authorizationMsLeft.toLong()
                welcome = info
                this.device = device
                listener.creds(MobileCustody.ChannelEvent.Ready(info.displayName, info.features, info.cred))
                prompts = MobileAgentPrompts(journal, info, client, relay::frame, { online }, ::now, relay::close, ::changed) { session, process ->
                    if (session !in kept) files.forgotten(MobileChatTarget(host, trust, session, process))
                }
                reviews = MobileAgentApprovals(info, requireNotNull(prompts))
                requestList()
                launchProfiles = MobileLaunchProfiles(info).also { profiles ->
                    profiles.load(now()) { relay.frame(client.sendJson(it, now().toULong())) }
                }
                launches = MobileLaunchRecovery(info, journal, { online }) { json ->
                    relay.frame(client.sendJson(json, now().toULong()))
                }
                tasks.opened(device)
                val manages = "manage" in log.member(device)?.roles.orEmpty()
                val items = MobileHostItems({ MobileHostItems.seal(client, info, it, now().toULong()) },
                    relay::frame, tasks, manages && "host.activity" in info.features, ::changed, listener::needsChanged, agentNeeds = needs,
                    schedules = schedules)
                this.items = items
                commands.connected(commandLink, info.runtimeGen, "host.commands" in info.features && "control" in info.permissions, manages)
                changed()
                coroutineScope {
                    launch { items.follow() }
                    if (takesSchedules) launch { items.readSchedules() }
                    if (manages) launch { repos.ask(host) { readWorkspaces(null) } }
                    launch {
                        while (true) {
                            delay(250)
                            check(current() && now() < authorizedUntil && (listRequest == null || now() < listDeadline))
                            prompts?.tick(sessions.keys, files.messages.filter { it.target.host == host }.map { it.request }.toSet())
                            if (launchProfiles?.tick(now()) == true) changed()
                            if (launches?.tick(now()) == true) changed()
                            if (chats.all.count { it.tick() } > 0) changed()
                            files.advance(this@MobileAgentWorkspace)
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
                if (ready) needs.keep(sessions.keys)
                // What follows publishes: a closing connection mustn't show as connecting, or nothing brings it back.
                finished = true
                failed = current()
                ready = false
                // A waiting exchange may resume in place and take itself out of the map.
                val waiting = hostExchanges.values.toList()
                hostExchanges.clear()
                for (read in waiting) read.answer.completeExceptionally(HostWorkRefused("disconnected"))
                anyway?.complete(null)
                prompts?.disconnect()
                prompts = null
                reviews = null
                launchProfiles = null
                launches = null
                items?.disconnect()
                items = null
                commands.disconnected(commandLink)
                listener.creds(MobileCustody.ChannelEvent.Closed)
                listener.needsChanged()
                core = null
                socket = null
                client.disconnect()
            }
        }
    }

    fun disconnected(description: String, failed: Boolean) {
        finished = true; ready = false; welcome = null; chats.clear(); sessions = emptyMap(); notice = description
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
        MobileSessionName(MobileAgentRequests.agent(it.provider), it.cwdLabel.ifEmpty { it.sessionId }, it.groupId)
    }

    fun runs(session: String) = session in sessions

    override fun runs(target: MobileChatTarget) =
        online && target.host == host && target.trust == trust && sessions[target.session]?.processGen == target.process

    override fun works(target: MobileChatTarget) = sessions[target.session]?.activity in setOf("working", "waiting")

    private fun sendFile(target: MobileChatTarget, controls: Boolean = true, operation: (ClientConnection) -> Outgoing): String? {
        if (controls && access != "control" || !runs(target)) return null
        val outgoing = try { operation(requireNotNull(core)) } catch (_: Exception) { return null }
        val relay = requireNotNull(socket)
        // A sealed frame that doesn't go leaves a gap the host refuses.
        return try { relay.frame(outgoing.frame); outgoing.id } catch (_: Exception) { relay.close(); null }
    }

    private fun sendCommand(operation: MobileCommandOperation): String {
        val client = core
        val relay = socket
        if (client == null || relay == null || !current() || finished || now() >= authorizedUntil) throw MobileCommandLinkClosed()
        val now = now().toULong()
        val outgoing = when (operation) {
            is MobileCommandOperation.Set -> client.sendCommandsSet(operation.on, now)
            is MobileCommandOperation.Open -> client.sendCommandOpen(operation.session, now)
            is MobileCommandOperation.Run -> client.sendCommandRun(operation.signed, now)
            is MobileCommandOperation.Stop -> client.sendCommandStop(operation.session, operation.run, now)
            is MobileCommandOperation.Read -> client.sendCommandRead(operation.session, operation.run, operation.from, now)
        }
        try { relay.frame(outgoing.frame) } catch (_: Exception) { relay.close(); throw MobileCommandLinkClosed() }
        return outgoing.id
    }

    override fun openFile(target: MobileChatTarget, file: MobileChatFile) = sendFile(target) {
        it.sendFileOpen(target.session, ChatFile(file.id, file.name, file.size.toULong(), file.digest, file.mediaType), now().toULong())
    }

    override fun putFile(target: MobileChatTarget, id: String, offset: Long, piece: ByteArray) = sendFile(target) {
        it.sendFilePut(target.session, id, offset.toULong(), piece, now().toULong())
    }

    override fun dropFile(target: MobileChatTarget, id: String) {
        sendFile(target) { it.sendFileDrop(target.session, id, now().toULong()) }
    }

    override fun getFile(target: MobileChatTarget, id: String, offset: Long) = sendFile(target, controls = false) {
        it.sendFileGet(target.session, id, offset.toULong(), now().toULong())
    }

    override fun submit(target: MobileChatTarget, request: String, text: String, files: List<String>, takeover: Boolean) =
        runs(target) && prompts?.submit(target.session, target.process, request, text, files, takeover) == true

    override fun run(target: MobileChatTarget, request: String, text: String, command: CredSigned, takeover: MobileController?) =
        runs(target) && prompts?.run(target.session, target.process, request, text, command, takeover) == true

    override fun request(id: String) = prompts?.record(id)

    override fun menuOpen(target: MobileChatTarget) = chat(target)?.menuOpen == true

    override fun controls(target: MobileChatTarget): Boolean? {
        val row = sessions[target.session]?.takeIf { runs(target) } ?: return null
        return if (prompts?.controlLease(row) != null) true
            else if (row.controllerSession != null && row.controllerSession != welcome?.controllerSession) false else null
    }

    override fun controller(target: MobileChatTarget): MobileController? {
        val row = sessions[target.session]?.takeIf { controls(target) == false } ?: return null
        return MobileController(row.controllerSession ?: return null, row.leaseEpoch?.toLong() ?: return null)
    }

    override fun takeControl(target: MobileChatTarget, takeover: Boolean) {
        if (runs(target)) prompts?.takeControl(sessions.getValue(target.session), takeover)
    }

    override fun closeMenu(target: MobileChatTarget) = if (runs(target)) prompts?.closeMenu(sessions.getValue(target.session)) else null

    override fun kept(request: String) = followedChat?.let { target ->
        chat?.waiting?.find { it.request == request }?.let { target to it }
    }

    override fun openChat(target: MobileChatTarget) = chat(target)?.takeIf { it.isOpen }?.conversation

    override fun askBack(target: MobileChatTarget, request: String) =
        access == "control" && openChat(target) != null && runCatching { requireNotNull(chat(target)).cancel(request) }.isSuccess

    private var anyway: CompletableDeferred<String?>? = null

    /** What waits for the open agent goes in spite of the text typed in its terminal. What became of that text, or null
     * without an answer. */
    suspend fun sendAnyway(input: Map<*, *>): String? {
        val target = target(input)
        check(access == "control" && openChat(target) != null && anyway == null)
        val answer = CompletableDeferred<String?>().also { anyway = it }
        try {
            requireNotNull(chat(target)).sendAnyway()
            changed()
            return withTimeoutOrNull(15_000) { answer.await() }
        } finally {
            anyway = null
            changed()
        }
    }

    /** What the open chat of [target] says of the messages that wait. */
    private fun waits(target: MobileChatTarget) = object : MobileAgentChat.Waits {
        override fun keeps(message: MobileAgentChat.Kept) = files.keeps(message, target, isOwn = prompts?.record(message.request) != null)
        override fun keepsOnly(requests: List<String>, unsent: Boolean) {
            files.keepsOnly(requests, target)
            // This connection isn't told of what went out on another one.
            if (unsent) prompts?.askSoon()
        }
        override fun answered(request: String, cancelled: Boolean) = files.answeredBack(request, cancelled)
        override fun sentAnyway(outcome: String) { anyway?.complete(outcome) }
    }

    override fun canSend(target: MobileChatTarget) = runs(target) && "chat-v1" in sessions.getValue(target.session).capabilities &&
        prompts?.canSend(target.session, target.process) == true

    override fun activity(target: MobileChatTarget) = if (runs(target)) sessions.getValue(target.session).activity else null

    override fun chat(target: MobileChatTarget) = if (runs(target)) chats.find(target) else null

    override fun approvals(target: MobileChatTarget) =
        if (runs(target)) reviews?.waiting(target.session, target.process).orEmpty() else emptySet()

    /** Sends a message, once the host has its files. It goes on by itself, also when the chat is left. */
    fun send(input: Map<*, *>, text: String, picked: List<MobileChatFile>) {
        val target = target(input)
        require(canSend(target) && (text.isNotBlank() || picked.isNotEmpty()))
        files.send(text, picked, target, this)
    }

    /** A `!` command for the chat, before its owner is asked. [again]: the message that is tried once more. [name] and [agent]
     * as the pages have them. */
    fun command(input: Map<*, *>, text: String, name: String, agent: String, hasFiles: Boolean, again: String?): MobileSessionCommands.Chat {
        val target = target(input)
        val open = chat(target)
        val ready = activity(target) == "ready" && open?.menuOpen != true && open?.why == null && open?.waiting.isNullOrEmpty() &&
            approvals(target).isEmpty() && items?.rows(target.session).orEmpty().none { it["status"] == "working" } &&
            !files.hasUnderway(target)
        return MobileSessionCommands.Chat(target.session, text, name, agent, hasFiles, controls = access == "control", isReady = ready,
            refused = { why -> again?.let { files.notRun(it, why) } }, hold = { files.hold(text, target, this, again) }) { confirmed, request, signed ->
            files.run(confirmed, request, signed, target, this, again)
        }
    }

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
        val page = exchange(if (folder == null) "workspace_list" else "workspace_browse", fields)
        if (folder == null) repos.keep(host, page)
        return page.toString()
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

    /** One page of the host's activity list for `group`, as the gateway hands it over. */
    suspend fun activity(group: String, after: Long): Map<String, Any> {
        check(online)
        return requireNotNull(items).activity(group, after)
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

    private val takesSchedules get() = access == "control" && welcome?.features?.contains("host.schedules") == true

    /** The host repeats tasks, and this device may say so now. */
    val canSchedule get() = online && takesSchedules

    /** One with its whole text and its last runs, as the gateway hands it over. */
    suspend fun schedule(id: String): Map<String, Any> {
        check(canSchedule)
        val (schedule, detail) = requireNotNull(items).schedule(id)
        return MobileHostSchedules.presentation(detail) + ("schedule" to MobileHostSchedules.presentation(schedule))
    }

    /** A new one for the agent `target` names, or a change to the one `id` names, for the gateway's `saveSchedule`. */
    suspend fun saveSchedule(input: Map<*, *>): Map<String, Any> {
        fun number(name: String, row: Map<*, *> = input) = (row[name] as Number).toLong()
        val text = input["text"] as String
        val timing = (input["timing"] as? Map<*, *>)?.let { row ->
            ScheduleTiming(number("every", row).toULong(), number("length", row).toULong(), (row["firstAt"] as? Number)?.toLong()?.toULong())
        }
        val id = input["id"] as? String
        return change(if (id == null) {
            val agent = checkTarget(input["target"] as Map<*, *>)
            MobileHostSchedules.Change.Add(ScheduleSession(agent.sessionId, agent.processGen), text, number("run"), requireNotNull(timing))
        } else MobileHostSchedules.Change.Edit(id, number("rev"), text, number("run"), timing))
    }

    suspend fun actOnSchedule(id: String, rev: Long, act: String) =
        change(MobileHostSchedules.Change.Act(id, rev, MobileHostSchedules.act(act)))

    private suspend fun change(change: MobileHostSchedules.Change): Map<String, Any> {
        check(canSchedule)
        return MobileHostSchedules.presentation(requireNotNull(items).send(change))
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

    fun launch(profile: String, revision: Long, workspace: Map<*, *>, auth: String?, model: String?, group: String?): Map<String, Any> {
        val choices = requireNotNull(launchProfiles)
        require(online && !profileReconnectRequired &&
            profiles.any { it["id"] == profile && it["revision"] == revision })
        require(if (choices.agentOptions) choices.options(profile, revision)?.allows(auth, model) == true
            else auth == null && model == null)
        val receipt = requireNotNull(launches).launch(profile, revision, workspace, auth, model, now(), group)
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
        ready = false; sessions = emptyMap(); chats.clear(); notice = "Loading agents..."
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
            if (chats.keep { sessions[it.session]?.processGen == it.process }) prompts?.select(null, null)
            listRequest = null; notice = null; ready = true; update = true
            followDiscussed()
            if (ended) listener.sessionsEnded()
        }
        for (event in events) when (event) {
            is ClientEvent.Outgoing -> requireNotNull(socket).frame(event.frame)
            is ClientEvent.Error -> {
                hostExchanges[event.re]?.answer?.completeExceptionally(HostWorkRefused(event.code))
                items?.refused(event.re, event.code)
                event.re?.let { listener.creds(MobileCustody.ChannelEvent.Refused(it, event.code)) }
                event.re?.let { commands.refused(it, event.code, event.detail) }
                check(listRequest == null || event.re != listRequest)
                if (prompts?.receive("error", event.re, event.json) == true) update = true
                if (launchProfiles?.refused(event.re, event.code) == true) update = true
                if (launches?.refused(event.re, event.code, event.detail, now()) == true) update = true
                event.re?.let {
                    files.answered(it, null, event.code, this)
                    files.fetcher.answered(it, null, event.code, this)
                }
            }
            is ClientEvent.Session -> {
                if (prompts?.receive(event.op, event.re, event.json) == true ||
                    reviews?.receive(event.op, event.json, sessions) == true) update = true
                if (event.op == "file_state") event.re?.let { asked ->
                    val state = JSONObject(event.json).getJSONObject("data")
                    files.answered(asked, MobileChatFileSender.Received(state.getString("file_id"),
                        MobileDeviceEnrollment.number(state, "received"), state.getBoolean("ready")), null, this)
                }
                if (event.op == "file_data") event.re?.let { asked ->
                    val data = JSONObject(event.json).getJSONObject("data")
                    files.fetcher.answered(asked, MobileChatFileFetcher.Piece(data.getString("file_id"),
                        MobileDeviceEnrollment.number(data, "offset"), data.getString("data")), null, this)
                }
            }
            is ClientEvent.Family -> when {
                event.family == "agentChat" && chats.all.any { it.receive(event.json) } -> update = true
                event.family == "session" && event.op in CREDS ->
                    listener.creds(MobileCustody.ChannelEvent.Update(requireNotNull(event.op), event.json))
                event.family == "session" && commands.receive(event.op, event.json) -> Unit
                event.family == "session" && event.op == "load" -> {
                    val said = runCatching { loadRead(event.json) }.getOrNull()
                    if (said != null && said != load) { load = said; update = true }
                }
                event.family == "session" && event.op == "activity_changed" ->
                    if (items?.receiveChange(event.json) == true) { activityChanges++; update = true }
                event.family == "session" && event.op == "schedule_changed" ->
                    if (items?.receiveSchedule(event.json) == true) update = true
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

    val recentChats get() = sessions.values.mapNotNull { recentChat(MobileChatTarget(host, trust, it.sessionId, it.processGen)) }

    val openedConversation get() = chat?.let { recentChat(MobileChatTarget(host, trust, it.session, it.process)) }

    /** The chat [conversations] has. */
    val followedChat get() = chat?.takeIf { online && sessions[it.session]?.processGen == it.process }
        ?.let { MobileChatTarget(host, trust, it.session, it.process) }

    private fun checkTarget(input: Map<*, *>): SessionInfo {
        check(online)
        val row = requireNotNull(sessions[input["session"]])
        require(input["account"] == owner && input["host"] == host && input["processGeneration"] == row.processGen &&
            (input["trustGeneration"] == trust || (input["trustGeneration"] as? Int)?.toLong() == trust))
        return row
    }

    /** [input], as the pages name an agent, once it is known to run here. */
    fun target(input: Map<*, *>) = checkTarget(input).let { MobileChatTarget(host, trust, it.sessionId, it.processGen) }

    fun watch(input: Map<*, *>, earlier: Boolean) {
        val item = checkTarget(input)
        require(canChat(item))
        if (earlier) {
            val active = requireNotNull(chat)
            require(active.session == item.sessionId && active.process == item.processGen && welcome?.features?.contains("chat.history") == true)
            active.loadEarlier()
        } else {
            chats.open(newChat(item))
            prompts?.select(item.sessionId, item.processGen)
        }
        changed()
    }
    private fun canChat(item: SessionInfo) = "chat-v1" in item.capabilities && welcome?.features?.contains("chat.history_end") == true
    private fun newChat(item: SessionInfo): MobileAgentChat {
        val connection = requireNotNull(core)
        val binding = JSONObject(requireNotNull(connection.bindingJson(item.sessionId, false, now().toULong())))
        return MobileAgentChat(item.sessionId, item.processGen, binding,
            { json -> check(online); requireNotNull(socket).frame(connection.sendJson(json, now().toULong())) }, ::now,
            fileRows, files::arrived, waits(MobileChatTarget(host, trust, item.sessionId, item.processGen)))
    }
    /** After a lost connection a discussion's chats are read again, also those that aren't open. */
    private fun followDiscussed() = sessions.values.map { it to MobileChatTarget(host, trust, it.sessionId, it.processGen) }
        .filter { (item, target) -> listener.discusses(target) && chats.find(target) == null && canChat(item) }
        .forEach { (item, _) -> chats.follow(newChat(item)) }
    fun leave(input: Map<*, *>) {
        if (!online) return
        val active = chat ?: return
        val row = sessions[active.session] ?: return
        if (input["session"] == active.session && runCatching { checkTarget(input) }.getOrNull() == row) leaveChat()
    }
    /** Stops following the open chat, whichever it is. */
    fun leaveChat() {
        if (!online) return
        if (chat == null) return
        prompts?.select(null, null)
        chats.leave(); changed()
    }
    fun forgetDiscussed() = chats.forgetDiscussed()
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
        val target = followedChat ?: return emptyList()
        val active = requireNotNull(chat)
        val row = sessions.getValue(target.session)
        return listOf(active.snapshot(target(row), welcome?.features?.contains("chat.history") == true, files::isDiscussed) +
            ("sending" to fileRows.sending(files.messages.filter { it.target == target }, active, access == "control", anyway != null)) +
            ("requestControlAttachment" to prompts?.requestControlAttachment(row)) +
            ("controlLease" to prompts?.controlLease(row)) +
            ("interruptReview" to prompts?.interruptReview(row)) +
            ("tasks" to items?.rows(row.sessionId).orEmpty()) + ("canSendTask" to canSendTask) +
            ("taskNotice" to if (access == "control") null else "Tasks need control access on this phone."))
    }

    private companion object {
        /** States of a session that is over. */
        val ENDED = setOf("exited", "closed", "removed")
        val CREDS = setOf("cred_requests_result", "cred_answer_result")
    }
}

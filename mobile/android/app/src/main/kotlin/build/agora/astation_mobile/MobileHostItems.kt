package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityPage
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ItemInfo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemResult
import uniffi.atem_client_ffi.ItemResultMessage
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.ScheduleAct
import uniffi.atem_client_ffi.ScheduleDetail
import uniffi.atem_client_ffi.ScheduleInfo
import uniffi.atem_client_ffi.ScheduleSession
import uniffi.atem_client_ffi.ScheduleTiming
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.activityChangedRead
import uniffi.atem_client_ffi.itemResultRead
import uniffi.atem_client_ffi.itemStatusInfo
import uniffi.atem_client_ffi.scheduleChangedRead

/**
 * A host channel's messages and tasks (Atem's messages-and-tasks contract): a page of its activity list (section 12),
 * the owner's decisions on an item (sections 9 and 10), [tasks], sent from here and kept current, its [schedules]
 * (section 16), and what its agents need from a person ([MobileAgentNeeds]). The connection checks the answers.
 */
internal class MobileHostItems(
    /** Seals one request for the host's ready channel. */
    private val seal: (Request) -> Outgoing,
    private val frame: (ByteArray) -> Unit,
    private val tasks: MobileHostTasks,
    /** This device may read the host's activity list. */
    private val lists: Boolean,
    private val changed: () -> Unit = {},
    /** What the agents need changed. */
    private val needsChanged: () -> Unit = {},
    private val read: (String) -> ItemResultMessage = { itemResultRead(it) },
    private val readChange: (String) -> ActivityEntry = { activityChangedRead(it).entry },
    private val statusName: (ItemStatus) -> String = { itemStatusInfo(it).name },
    private val now: () -> Long = System::currentTimeMillis,
    private val makeId: () -> String = { UUID.randomUUID().toString() },
    /** Kept across the host's channels, as [tasks]. */
    private val agentNeeds: MobileAgentNeeds = MobileAgentNeeds(now),
    /** Kept across the host's channels, as [tasks]. */
    private val schedules: MobileHostSchedules = MobileHostSchedules(),
    private val readSchedule: (String) -> ScheduleInfo = { scheduleChangedRead(it).schedule },
    /** How long the host has for an answer, in milliseconds. */
    private val patience: Long = 15_000,
) {
    sealed interface Request {
        /** `activity_list {group_id?, after}` */
        data class Activity(val group: String?, val after: Long) : Request
        /** `work_resume {task_id, request_id}` */
        data class Resume(val task: String, val request: String) : Request
        /** `work_done {task_id, request_id}` */
        data class Done(val task: String, val request: String) : Request
        /** `work_cancel {task_id}`, with a task's ID or a message's. */
        data class Cancel(val item: String) : Request
        /** `work_query {task_id}` */
        data class Query(val task: String) : Request
        /** `work_enqueue {task}` */
        data class Enqueue(val task: JSONObject) : Request
        /** `message_query {message_id}` */
        data class Read(val message: String) : Request
        /** `message_publish {message}` */
        data class Publish(val message: JSONObject) : Request
        /** `schedule_list` */
        data object Schedules : Request
        /** `schedule_get {schedule_id}` */
        data class Schedule(val id: String) : Request
        /** `schedule_put`, for a new one (`rev` 0, with its `session`) or a change */
        data class PutSchedule(val id: String, val request: String, val rev: Long, val text: String, val run: Long,
            val timing: ScheduleTiming?, val session: ScheduleSession?) : Request
        /** `schedule_act {schedule_id, request_id, rev, act}` */
        data class ActSchedule(val id: String, val request: String, val rev: Long, val act: ScheduleAct) : Request
    }


    private val pending = mutableMapOf<String, CompletableDeferred<ItemResult>>()
    /** The `seq` of the last entry read without a group. */
    private var cursor = 0L
    /** Tasks to ask the host about. */
    private val asked = linkedSetOf<String>()
    /** Replies the host hasn't answered, by need and words: the same words go again as the very same message. */
    private val unanswered = mutableMapOf<Pair<String, String>, JSONObject>()
    private val wake = Channel<Unit>(Channel.CONFLATED)

    /** One page as the gateway hands it over. `after` is the `seq` of the last entry read, 0 at first. */
    suspend fun activity(group: String, after: Long): Map<String, Any> {
        val page = page(group, after)
        // The latest answered list decides which changes the host sends: now only this group's.
        if (lists) wake.trySend(Unit)
        return presentation(page)
    }

    /** The owner's `cancel`, `resume` or `done` on the item `id`. The host answers the item's status. */
    suspend fun decide(id: String, request: String) {
        tasks.take(item(id, when (request) {
            "cancel" -> Request.Cancel(id)
            "resume" -> Request.Resume(id, makeId())
            "done" -> Request.Done(id, makeId())
            else -> throw IllegalArgumentException(request)
        }))
        ask(id)
        changed()
    }

    /** Sends `words` as a task to the session `target` names, to start within `deadline` ms. Its ID, once the host took it. */
    suspend fun send(target: JSONObject, words: String, deadline: Long): String {
        if (words.toByteArray().size > LONGEST_TASK) throw HostWorkRefused(TOO_LARGE)
        val at = now()
        val session = target.getString("session_id")
        tasks.unanswered.values.removeAll { it.getLong("expires_at") <= at }
        val task = tasks.unanswered.getOrPut(session to words) {
            JSONObject().put("task_id", makeId()).put("workflow_id", makeId()).put("target", target)
                .put("expires_at", at + minOf(deadline, LONGEST_DEADLINE)).put("prompt", words).put("context", JSONArray())
        }
        val id = task.getString("task_id")
        val item = try { item(id, Request.Enqueue(task)) }
        catch (refused: HostWorkRefused) {
            if (refused.reason != "disconnected") tasks.unanswered -= session to words
            throw refused
        }
        tasks.unanswered -= session to words
        tasks.sent(id, session, words, at)
        tasks.take(item)
        changed()
        return id
    }

    /**
     * Reads the host's schedules. It sends each change after that. Nothing else brings them on this channel, so a host that
     * doesn't answer is asked again.
     */
    suspend fun readSchedules() = attempt {
        var list: ItemResult? = null
        while (list == null) {
            // The connection's own end can come as a timeout too.
            currentCoroutineContext().ensureActive()
            list = try { exchange(Request.Schedules) } catch (_: TimeoutCancellationException) { null }
        }
        schedules.read((list as? ItemResult.Schedules ?: throw HostWorkRefused("changed")).schedules)
        changed()
    }

    /** One with its whole text and its last runs, newest first. */
    suspend fun schedule(id: String): Pair<ScheduleInfo, ScheduleDetail> {
        val (schedule, detail) = scheduled(id, Request.Schedule(id))
        return schedule to (detail ?: throw HostWorkRefused("changed"))
    }

    /** Sends a new schedule, a change or a decision. Returns the schedule as it is then. */
    suspend fun send(change: MobileHostSchedules.Change): ScheduleInfo {
        val names = schedules.names(change, makeId)
        val (id, request) = names
        val schedule = try {
            scheduled(id, when (change) {
                is MobileHostSchedules.Change.Add -> Request.PutSchedule(id, request, 0, change.text, change.run, change.timing, change.session)
                is MobileHostSchedules.Change.Edit -> Request.PutSchedule(id, request, change.rev, change.text, change.run, change.timing, null)
                is MobileHostSchedules.Change.Act -> Request.ActSchedule(id, request, change.rev, change.act)
            }).schedule
        } catch (error: Exception) {
            // A refusal is an answer.
            if ((error as? HostWorkRefused)?.reason in setOf(null, "disconnected", "changed")) schedules.unanswered[change] = names
            else schedules.unanswered -= change
            throw error
        }
        schedules.unanswered -= change
        return schedule
    }

    private suspend fun scheduled(id: String, request: Request): ItemResult.Schedule {
        val answer = try { exchange(request) } catch (refused: HostWorkRefused) {
            if (refused.reason == "forbidden") { schedules.drop(id); changed() }
            throw refused
        }
        if (answer !is ItemResult.Schedule || answer.schedule.scheduleId != id) throw HostWorkRefused("changed")
        schedules.take(answer.schedule)
        changed()
        return answer
    }

    /** What the agents need from a person, oldest first. */
    val needs: List<MobileAgentNeeds.Need> get() = agentNeeds.open()

    /** The host's running sessions: what any other one needed is over. */
    fun sessions(running: Set<String>) = noting { agentNeeds.keep(running) }

    /** Sends `words` from [sender] to the session `target` names, as the reply to its [need]. */
    suspend fun reply(need: String, sender: String, target: JSONObject, words: String) {
        if (words.toByteArray().size > LONGEST_MESSAGE) throw AgentRequestRefused("This reply is too long. Shorten it and try again.")
        val at = now()
        val message = unanswered.getOrPut(need to words) {
            JSONObject().put("message_id", makeId()).put("workflow_id", makeId()).put("sender", sender).put("created_at", at)
                .put("expires_at", at + LONGEST_DEADLINE).put("target", target).put("text", words).put("context", JSONArray())
        }
        try { item(message.getString("message_id"), Request.Publish(message)) }
        catch (refused: HostWorkRefused) {
            if (refused.reason != "disconnected") unanswered -= need to words
            throw refused
        }
        unanswered -= need to words
        noting { agentNeeds.replied(need) }
    }

    private inline fun noting(change: () -> Unit) {
        val before = needs
        change()
        if (needs != before) needsChanged()
    }

    /** Keeps [tasks] current while the channel lasts. A failed read goes on when the next one is due. */
    suspend fun follow() {
        // A hint may have come while no channel was open.
        if (!lists) asked += tasks.unfinished
        while (true) {
            if (lists) attempt(::readTasks)
            for (id in agentNeeds.unread()) attempt {
                val content = item(id, Request.Read(id)).content ?: throw HostWorkRefused("changed")
                noting { agentNeeds.read(id, content.text) }
            }
            while (asked.isNotEmpty()) {
                val id = asked.first()
                asked -= id
                attempt { tasks.take(item(id, Request.Query(id))) }
                changed()
            }
            wake.receive()
        }
    }

    private suspend fun readTasks() {
        do {
            val page = page(null, cursor)
            noting { page.entries.forEach(::take) }
            cursor = page.next.toLong()
            changed()
        } while (page.more)
        tasks.listed()
    }

    private fun take(entry: ActivityEntry) {
        tasks.take(entry)
        agentNeeds.take(entry)
    }

    private suspend fun attempt(read: suspend () -> Unit) {
        try { read() }
        catch (_: TimeoutCancellationException) {}
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {}
    }

    /** Reads the status of a task sent from here, unless the list already brings it. */
    fun ask(id: String) {
        if (lists || !tasks.isSent(id)) return
        asked += id
        wake.trySend(Unit)
    }

    private suspend fun page(group: String?, after: Long): ActivityPage =
        (exchange(Request.Activity(group, after)) as? ItemResult.Activity ?: throw HostWorkRefused("changed")).page

    private suspend fun item(id: String, request: Request): ItemInfo =
        (exchange(request) as? ItemResult.Item)?.item?.takeIf { it.id == id } ?: throw HostWorkRefused("changed")

    private suspend fun exchange(request: Request): ItemResult {
        check(pending.size < 4)
        val sent = seal(request)
        val answer = CompletableDeferred<ItemResult>()
        pending[sent.id] = answer
        try {
            frame(sent.frame)
            return withTimeout(patience) { answer.await() }
        } finally { pending.remove(sent.id) }
    }

    /** A `host_work_result`. True when it answers one of these requests. */
    fun receive(json: String): Boolean {
        if (pending.isEmpty()) return false
        val answer = pending[JSONObject(json).getJSONObject("data").opt("re")] ?: return false
        try { answer.complete(read(json).result) }
        catch (_: Exception) { answer.completeExceptionally(HostWorkRefused("changed")) }
        return true
    }

    /** An `activity_changed`. */
    fun receiveChange(json: String): Boolean {
        val entry = try { readChange(json) } catch (_: Exception) { return false }
        noting { take(entry) }
        if (agentNeeds.unread().isNotEmpty()) wake.trySend(Unit)
        return true
    }

    /** A `schedule_changed`. */
    fun receiveSchedule(json: String): Boolean {
        schedules.take(try { readSchedule(json) } catch (_: Exception) { return false })
        return true
    }

    fun refused(re: String?, code: String) {
        pending[re]?.completeExceptionally(HostWorkRefused(code))
    }

    fun disconnect() {
        // A waiting request may resume in place and take itself out of the map.
        val waiting = pending.values.toList()
        pending.clear()
        for (answer in waiting) answer.completeExceptionally(HostWorkRefused("disconnected"))
    }

    /** The agent's tasks as the gateway hands them over. */
    fun rows(session: String) = tasks.rows(session, ::presentation)

    fun presentation(page: ActivityPage): Map<String, Any> =
        mapOf("entries" to page.entries.map(::presentation), "next" to page.next.toLong(), "more" to page.more)

    /** `host` is absent for the people in Astation, `group` for an item with none, `schedule` for all but a schedule's
     * runs; `createdAt` is in milliseconds. */
    fun presentation(entry: ActivityEntry): Map<String, Any> {
        val row = mutableMapOf<String, Any>("id" to entry.id,
            "kind" to when (entry.kind) { ItemKind.MESSAGE -> "message"; ItemKind.TASK -> "task" },
            "from" to entry.from.sender, "status" to statusName(entry.status), "n" to entry.n.toLong(),
            "createdAt" to entry.createdAt.toLong())
        (entry.to as? ActivityTo.Host)?.let { row["host"] = it.hostId }
        entry.groupId?.let { row["group"] = it }
        entry.reason?.let { row["reason"] = it.text }
        entry.scheduleId?.let { row["schedule"] = it }
        return row
    }

    companion object {
        /** [request] for the host that [client] is connected to. */
        fun seal(client: ClientConnection, info: WelcomeInfo, request: Request, time: ULong): Outgoing = when (request) {
            is Request.Activity -> client.sendActivityList(request.group, request.after.toULong(), time)
            is Request.Resume -> client.sendWorkResume(request.task, request.request, time)
            is Request.Done -> client.sendWorkDone(request.task, request.request, time)
            is Request.Cancel -> client.sendWorkCancel(request.item, time)
            is Request.Query -> client.sendWorkQuery(request.task, time)
            // The core has no typed `work_enqueue`: it goes as a host-work message.
            is Request.Enqueue -> UUID.randomUUID().toString().let { id ->
                Outgoing(id, client.sendJson(info.hostWorkRequest("work_enqueue", id, fields = JSONObject().put("task", request.task)), time))
            }
            is Request.Read -> client.sendMessageQuery(request.message, time)
            is Request.Publish -> UUID.randomUUID().toString().let { id ->
                Outgoing(id, client.sendJson(info.messagePublish(id, request.message), time))
            }
            Request.Schedules -> client.sendScheduleList(time)
            is Request.Schedule -> client.sendScheduleGet(request.id, time)
            is Request.PutSchedule -> client.sendSchedulePut(request.id, request.request, request.rev.toULong(), request.text,
                request.run.toULong(), request.timing, request.session, time)
            is Request.ActSchedule -> client.sendScheduleAct(request.id, request.request, request.rev.toULong(), request.act, time)
        }

        /** Atem's limit on a task's text, in bytes. */
        const val LONGEST_TASK = 17 * 1024
        /** Atem refuses a task that ends more than 24 h ahead by its host's clock, which may be a little behind this one. */
        private const val LONGEST_DEADLINE = 86_340_000L
        private const val TOO_LARGE = "too_large"
        /** Atem's limit on a message's text, in bytes. */
        const val LONGEST_MESSAGE = 16 * 1024

        /** Why a read or a decision didn't go through, as the gateway's code and text. A refusal keeps the host's code. */
        fun failure(error: Throwable): Pair<String, String> {
            val reason = (error as? HostWorkRefused)?.reason
            return when {
                reason == TOO_LARGE -> TOO_LARGE to "This task is too large. Shorten it and try again."
                reason == "disconnected" || error is TimeoutCancellationException ->
                    "request_unavailable" to "The host didn’t answer. Try again."
                reason != null && reason != "changed" -> reason to "Atem refused the request ($reason)."
                else -> "request_unavailable" to "The request wasn’t sent. Try again."
            }
        }
    }
}

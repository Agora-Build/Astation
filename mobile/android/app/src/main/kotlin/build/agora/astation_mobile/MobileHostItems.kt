package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityPage
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemResult
import uniffi.atem_client_ffi.ItemResultMessage
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.itemResultRead
import uniffi.atem_client_ffi.itemStatusInfo

/**
 * A host channel's messages and tasks (Atem's messages-and-tasks contract): a page of its activity list (section 12)
 * and the owner's decisions on an item (sections 9 and 10). `activity_list`, `work_resume` and `work_done` are the
 * shared core's typed requests, whose answers the connection checks; `work_cancel` has none, so its answer is
 * checked here against the item it named.
 */
internal class MobileHostItems(
    /** Seals one request for the host's ready channel. */
    private val seal: (Request) -> Outgoing,
    private val frame: (ByteArray) -> Unit,
    private val read: (String) -> ItemResultMessage = { itemResultRead(it) },
    private val statusName: (ItemStatus) -> String = { itemStatusInfo(it).name },
    private val makeId: () -> String = { UUID.randomUUID().toString() },
) {
    sealed interface Request {
        /** `activity_list {project_id, after}` */
        data class Activity(val project: String, val after: Long) : Request
        /** `work_resume {task_id, request_id}` */
        data class Resume(val task: String, val request: String) : Request
        /** `work_done {task_id, request_id}` */
        data class Done(val task: String, val request: String) : Request
        /** `work_cancel {task_id}`, with a task's ID or a message's. */
        data class Cancel(val item: String) : Request
    }

    private val pending = mutableMapOf<String, CompletableDeferred<ItemResult>>()

    /** One page as the gateway hands it over. `after` is the `seq` of the last entry read, 0 at first. */
    suspend fun activity(project: String, after: Long): Map<String, Any> {
        val result = exchange(Request.Activity(project, after)) as? ItemResult.Activity ?: throw HostWorkRefused("changed")
        return presentation(result.page)
    }

    /** The owner's `cancel`, `resume` or `done` on the item `id`. The host answers the item's status. */
    suspend fun decide(id: String, request: String) {
        val result = exchange(when (request) {
            "cancel" -> Request.Cancel(id)
            "resume" -> Request.Resume(id, makeId())
            "done" -> Request.Done(id, makeId())
            else -> throw IllegalArgumentException(request)
        })
        if ((result as? ItemResult.Item)?.item?.id != id) throw HostWorkRefused("changed")
    }

    private suspend fun exchange(request: Request): ItemResult {
        check(pending.size < 4)
        val sent = seal(request)
        val answer = CompletableDeferred<ItemResult>()
        pending[sent.id] = answer
        try {
            frame(sent.frame)
            return withTimeout(15_000) { answer.await() }
        } finally { pending.remove(sent.id) }
    }

    /** A `host_work_result`. True when it answers one of these requests. */
    fun receive(json: String): Boolean {
        if (pending.isEmpty()) return false
        val answer = pending[JSONObject(json).getJSONObject("data").opt("re")] ?: return false
        try { answer.complete(read(json).result) } catch (_: Exception) { answer.completeExceptionally(HostWorkRefused("changed")) }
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

    fun presentation(page: ActivityPage): Map<String, Any> =
        mapOf("entries" to page.entries.map(::presentation), "next" to page.next.toLong(), "more" to page.more)

    /** `host` is absent for the people in Astation, `project` for an item with none; `createdAt` is in milliseconds. */
    fun presentation(entry: ActivityEntry): Map<String, Any> {
        val row = mutableMapOf<String, Any>("id" to entry.id,
            "kind" to when (entry.kind) { ItemKind.MESSAGE -> "message"; ItemKind.TASK -> "task" },
            "from" to entry.from.sender, "status" to statusName(entry.status), "n" to entry.n.toLong(),
            "createdAt" to entry.createdAt.toLong())
        (entry.to as? ActivityTo.Host)?.let { row["host"] = it.hostId }
        entry.projectId?.let { row["project"] = it }
        entry.reason?.let { row["reason"] = it.text }
        return row
    }

    companion object {
        /** Why a read or a decision didn't go through, as the gateway's code and text. A refusal keeps the host's code. */
        fun failure(error: Throwable): Pair<String, String> {
            val reason = (error as? HostWorkRefused)?.reason
            return when {
                reason == "disconnected" || error is TimeoutCancellationException ->
                    "request_unavailable" to "The host didn’t answer. Try again."
                reason != null && reason != "changed" -> reason to "Atem refused the request ($reason)."
                else -> "request_unavailable" to "The request wasn’t sent. Try again."
            }
        }
    }
}

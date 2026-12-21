package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.hostWorkResultId
import uniffi.atem_client_ffi.hostWorkWorkspaceRoutesAllowed

/** One native task sender on an authenticated host attachment. Only original task IDs and session IDs are journaled. */
internal class MobileHostTasks(private val welcome: WelcomeInfo, private val journal: MobilePromptJournal,
    private val hints: MobileTaskHintBoard, private val current: () -> Boolean, private val sessions: () -> Collection<SessionInfo>,
    mayResolve: () -> Boolean,
    private val exchange: suspend (String, JSONObject, () -> Unit) -> JSONObject) {
    data class Route(val id: String, val revision: Long, val label: String)
    data class Submission(val id: String, val description: String)

    private val authorized get() = current() && welcome.clientKind == "native" && "control" in welcome.permissions
    val canSend get() = authorized && welcome.features.containsAll(listOf("host.work", "host.delegated"))
    val canReadStatus get() = authorized && "host.work" in welcome.features
    val canReadReply get() = authorized && "host.reply" in welcome.features
    val discoversRoutes get() = authorized && "host.routes" in welcome.features
    val outcomes = MobileHostOutcomes(welcome.atemDeviceId, { authorized && "host.alerts" in welcome.features },
        { "host.delegated" in welcome.features && mayResolve() }, exchange)
    val recent get() = if (authorized) journal.recentTasks.asReversed() else emptyList()
    /** The task's state from its latest hint, shown until `work_query` is read. */
    fun hinted(id: String) = if (authorized) hints.latest(welcome.accountId, welcome.atemDeviceId, welcome.hostTrustGen, id)
        ?.let { listOf(it.state, it.detail).filter(String::isNotBlank).joinToString(" - ") } else null
    val running get() = if (canSend) sessions().filter { it.state == "running" }.sortedBy { it.sessionId } else emptyList()
    private fun checkSession(session: SessionInfo) {
        check(canSend && running.any { it.sessionId == session.sessionId && it.processGen == session.processGen })
    }

    suspend fun routes(session: SessionInfo): List<Route> {
        checkSession(session)
        check(discoversRoutes)
        val fields = JSONObject().put("session_id", session.sessionId).put("process_gen", session.processGen)
        if (hostWorkWorkspaceRoutesAllowed(welcome.features)) fields.put("include_workspace", true)
        val rows = exchange("host_routes", fields) {}.getJSONArray("routes")
        checkSession(session)
        return (0 until rows.length()).map { i ->
            val row = rows.getJSONObject(i)
            Route(row.getString("id"), MobileDeviceEnrollment.number(row, "revision"), row.getString("label"))
        }
    }

    suspend fun send(session: SessionInfo, route: Route, prompt: String): Submission {
        checkSession(session)
        val id = UUID.randomUUID().toString()
        val target = JSONObject().put("account_id", welcome.accountId).put("atem_device_id", welcome.atemDeviceId)
            .put("host_trust_gen", welcome.hostTrustGen.toLong()).put("session_id", session.sessionId)
            .put("process_gen", session.processGen)
        val task = JSONObject().put("task_id", id).put("workflow_id", UUID.randomUUID().toString())
            .put("target", target).put("expires_at", System.currentTimeMillis() + 3_600_000)
            .put("prompt", prompt).put("context", JSONArray())
        val fields = JSONObject().put("route_id", route.id).put("route_revision", route.revision).put("task", task)
        var saved = false
        try {
            val result = exchange("work_enqueue", fields) {
                checkSession(session)
                journal.rememberTask(id, session.sessionId)
                saved = true
            }
            check(authorized)
            return Submission(id, describeWork(result, id))
        } catch (timeout: TimeoutCancellationException) {
            if (!saved || !authorized) throw timeout
            return Submission(id, "Delivery is unconfirmed. Check the original task in Recent tasks.")
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (!saved || !authorized) throw failure
            val description = if (failure is HostWorkRefused && failure.reason == "forbidden")
                "Atem refused the task. Choose the session again to review its current routes."
            else if (failure is HostWorkRefused && failure.reason !in setOf("disconnected", "changed"))
                "Atem refused the task (${failure.reason})."
            else "Delivery is unconfirmed. Check the original task in Recent tasks."
            return Submission(id, description)
        }
    }

    suspend fun status(id: String): String {
        check(canReadStatus)
        val result = exchange("work_query", JSONObject().put("task_id", id)) {}
        check(canReadStatus)
        return describeWork(result, id)
    }

    private fun describeWork(result: JSONObject, id: String): String {
        val work = result.getJSONObject("work")
        require(work.getString("task_id") == id)
        return listOf(work.getString("state"), work.getString("detail")).filter(String::isNotBlank).joinToString(" - ")
    }

    suspend fun reply(id: String): String {
        check(canReadReply)
        val result = exchange("reply_query", JSONObject().put("task_id", id)) {}
        check(canReadReply)
        if (result.isNull("reply")) return "No reply has been saved for this task."
        val reply = result.getJSONObject("reply")
        require(reply.getString("result_id") == hostWorkResultId(id))
        if (reply.getBoolean("dropped")) return "The host no longer retains this reply."
        val text = reply.getString("text")
        return when (reply.getString("state")) {
            "submitted" -> text.ifEmpty { "The agent submitted an empty reply." }
            "publishing" -> listOf("The host is publishing the reply.", text).filter(String::isNotEmpty).joinToString("\n\n")
            "refused" -> listOf("The host refused this reply.", text).filter(String::isNotEmpty).joinToString("\n\n")
            else -> error("Unknown reply state")
        }
    }
}

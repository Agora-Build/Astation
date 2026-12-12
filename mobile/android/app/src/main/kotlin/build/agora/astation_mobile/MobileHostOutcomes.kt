package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson

/** One authenticated attachment. A review names the complete alert that the owner saw. */
internal class MobileHostOutcomes(private val host: String, private val readable: () -> Boolean,
    private val writable: () -> Boolean, private val exchange: suspend (String, JSONObject, () -> Unit) -> JSONObject) {
    data class Alert(val id: String, val seq: Long, val session: String, val task: String,
        val sender: String, val reason: String, val createdAt: Long)

    val available get() = readable()
    var needsReconnect = false
        private set
    val canResolve get() = available && writable() && !needsReconnect
    private var listed: List<Alert> = emptyList()

    suspend fun list(): List<Alert> {
        check(available && !needsReconnect)
        listed = emptyList()
        val rows = mutableListOf<Alert>()
        val ids = mutableSetOf<String>()
        val tasks = mutableSetOf<String>()
        do {
            val fields = JSONObject()
            rows.lastOrNull()?.let { fields.put("after", it.id) }
            val result = exchange("alert_list", fields) { check(available) }
            check(available && result.getString("kind") == "alerts")
            val page = result.getJSONArray("alerts")
            val more = result.get("more") as Boolean
            require(page.length() <= 64 && rows.size + page.length() <= 256 &&
                (!more || (page.length() > 0 && rows.size + page.length() < 256)))
            for (i in 0 until page.length()) {
                val row = page.getJSONObject(i)
                val alert = Alert(row.getString("alert_id"), MobileDeviceEnrollment.number(row, "seq"),
                    row.getString("session_id"), row.getString("task_id"), row.getString("sender"),
                    row.getString("reason"), MobileDeviceEnrollment.number(row, "created_at"))
                require(row.getString("host_id") == host && row.getString("kind") == "outcome_unknown" &&
                    alert.seq > (rows.lastOrNull()?.seq ?: 0) && ids.add(alert.id) && tasks.add(alert.task))
                rows.add(alert)
            }
        } while (more)
        listed = rows.toList()
        return listed
    }

    suspend fun record(reviewed: Alert, done: Boolean, input: String): String {
        check(canResolve && listed.any { it === reviewed })
        require(input.isNotBlank() && input.length <= 1_048_576 && input.toByteArray().size <= 1_048_576)
        val resolution = if (done) JSONObject().put("kind", "done").put("result", JSONObject(canonicalJson(input)))
            else JSONObject().put("kind", "failed").put("detail", input)
        val current = list().firstOrNull { it == reviewed } ?: error("The reviewed outcome changed")
        check(canResolve)
        val fields = JSONObject().put("task_id", reviewed.task).put("resolution", resolution)
        var submitted = false
        try {
            val result = exchange("work_resolve", fields) {
                check(canResolve && listed.any { it === current })
                listed = emptyList()
                submitted = true
            }
            val work = result.getJSONObject("work")
            check(available && work.getString("task_id") == reviewed.task && !work.isNull("resolved"))
            return "Atem recorded the outcome: " + work.getString("state") + "."
        } catch (cancelled: CancellationException) {
            if (submitted) needsReconnect = true
            throw cancelled
        } catch (error: Exception) {
            if (!submitted) throw error
            if (error is HostWorkRefused && error.reason !in setOf("changed", "disconnected")) {
                return "Atem refused the resolution. Refresh the host's outcomes before deciding again."
            }
            needsReconnect = true
            return "The resolution is unconfirmed. Reopen Tasks and reconnect to check this host."
        }
    }
}

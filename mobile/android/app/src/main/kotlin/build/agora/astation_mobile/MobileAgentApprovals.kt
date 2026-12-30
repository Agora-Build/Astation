package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.ApprovalChoice
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.WelcomeInfo

/** Review identities belong to one authenticated member attachment. */
internal class MobileAgentApprovals(private val host: WelcomeInfo, private val prompts: MobileAgentPrompts) {
    private data class Rule(val id: String, val label: String, val scope: String) {
        fun presentation() = mapOf("id" to id, "label" to label, "scope" to scope)
    }
    private data class Request(val session: String, val process: String, val id: String, val tool: String,
        val summary: String, val created: Long, val rules: List<Rule>)
    private data class Review<T>(val value: T, val id: String = UUID.randomUUID().toString())
    private data class Grant(val process: String, val rule: Rule, val previousRevoke: String?)
    private val requests = linkedMapOf<String, Review<Request>>()
    private val closed = mutableSetOf<String>()
    private val grants = mutableMapOf<String, Map<String, Review<Grant>>>()

    fun sync(sessions: Map<String, SessionInfo>) {
        requests.entries.removeAll { (_, entry) -> sessions[entry.value.session]?.processGen != entry.value.process }
        grants.entries.removeAll { (id, rows) -> rows.values.firstOrNull()?.value?.process != sessions[id]?.processGen }
    }

    private fun text(json: JSONObject, key: String, min: Int, max: Int): String {
        val value = json.get(key) as String
        require(value.toByteArray().size in min..max && value.none { it.isISOControl() })
        return value
    }

    private fun parseRules(values: JSONArray, max: Int): List<Rule> {
        require(values.length() <= max)
        val rows = (0 until values.length()).map { i ->
            val row = values.getJSONObject(i)
            Rule(text(row, "rule_id", 1, 128), text(row, "label", 1, 256), text(row, "scope", 1, 256))
        }
        require(rows.map { it.id }.distinct().size == rows.size && rows.all { OPAQUE.matches(it.id) })
        return rows
    }

    fun receive(op: String, json: String, sessions: Map<String, SessionInfo>): Boolean {
        if ("control" !in host.permissions || op !in OPS) return false
        val data = JSONObject(json).getJSONObject("data")
        if (op == "approval_closed") {
            val id = data.getString("approval_id")
            require(MobileHostPairing.uuid(id) && (closed.size < 4096 || id in closed))
            closed.add(id)
            requests.remove(id)
            return true
        }
        val session = data.getString("session_id")
        val process = data.getString("process_gen")
        if (sessions[session]?.processGen != process) return false
        if (op == "approval_rules") {
            if ("approval.session_rules" !in host.features) return false
            val rows = parseRules(data.getJSONArray("rules"), 32)
            require(rows.all { it.scope == "session" })
            if (rows.isEmpty()) {
                grants.remove(session)
                return true
            }
            val previous = grants[session].orEmpty()
            grants[session] = rows.associate { rule ->
                val old = prompts.lastDecision(session, process, "approval_rule_revoke", rule.id)
                val grant = Grant(process, rule, old?.takeIf { it.status == "completed" }?.id)
                rule.id to (previous[rule.id]?.takeIf { it.value == grant } ?: Review(grant))
            }
        } else {
            val id = data.getString("approval_id")
            require(MobileHostPairing.uuid(id))
            if (id in closed) return false
            val previous = requests[id]
            require(previous?.let { it.value.session == session && it.value.process == process } ?: (requests.size < 64))
            val item = Request(session, process, id, text(data, "tool", 1, 128), text(data, "summary", 0, 512),
                MobileDeviceEnrollment.number(data, "created_at"), parseRules(data.getJSONArray("always_rules"), 8))
            requests[id] = previous?.takeIf { it.value == item } ?: Review(item)
        }
        return true
    }

    private fun canAnswer(item: Request): Boolean {
        val previous = prompts.lastDecision(item.session, item.process, "approval", item.id)
        return "approval.lease_free" in host.features && (previous == null || previous.status == "rejected")
    }

    private fun canRevoke(session: String, grant: Grant): Boolean {
        val previous = prompts.lastDecision(session, grant.process, "approval_rule_revoke", grant.rule.id)
        return previous == null || previous.status == "rejected" || previous.id == grant.previousRevoke
    }

    /** The IDs of a session's requests. */
    fun waiting(session: String, process: String): Set<String> =
        requests.values.map { it.value }.filter { it.session == session && it.process == process }.map { it.id }.toSet()

    fun approvals(target: (String) -> Map<String, Any>): List<Map<String, Any>> =
        requests.values.sortedWith(compareBy({ it.value.created }, { it.value.id })).map { entry ->
            val item = entry.value
            val row = mutableMapOf<String, Any>("target" to target(item.session), "id" to item.id, "reviewId" to entry.id,
                "summary" to item.tool, "command" to item.summary, "rules" to item.rules.map { it.presentation() },
                "state" to "pending", "canAnswer" to canAnswer(item))
            prompts.lastDecision(item.session, item.process, "approval", item.id)?.let { row["receipt"] = it.result() }
            row
        }

    fun rules(target: (String) -> Map<String, Any>): List<Map<String, Any>> = grants.toSortedMap().flatMap { (session, rows) ->
        rows.toSortedMap().values.map { entry ->
            mapOf("target" to target(session), "rule" to entry.value.rule.presentation(),
                "reviewId" to entry.id, "canRevoke" to canRevoke(session, entry.value))
        }
    }

    private fun reviewedRequest(session: SessionInfo, args: Map<*, *>): Request {
        val entry = requireNotNull(requests[args["approvalId"]])
        val item = entry.value
        require(entry.id == args["reviewId"] && item.session == session.sessionId && item.process == session.processGen)
        return item
    }

    fun approvalForAttendance(session: SessionInfo, args: Map<*, *>): String? {
        if ("control" !in host.permissions || "approval.seen" !in host.features) return null
        return reviewedRequest(session, args).id
    }

    suspend fun decide(session: SessionInfo, args: Map<*, *>, revoke: Boolean): Map<String, Any?> {
        if (revoke) {
            val entry = requireNotNull(grants[session.sessionId]?.get(args["ruleId"]))
            val grant = entry.value
            require(entry.id == args["reviewId"] && grant.process == session.processGen && canRevoke(session.sessionId, grant))
            return prompts.decide(session.sessionId, session.processGen, "approval_rule_revoke", grant.rule.id,
                JSONObject().put("rule_id", grant.rule.id), null)
        }
        val item = reviewedRequest(session, args)
        require(canAnswer(item))
        val choice = when (args["decision"]) {
            "allowAlways" -> ApprovalChoice.ALLOW_ALWAYS
            "allowOnce" -> ApprovalChoice.ALLOW_ONCE
            "deny" -> ApprovalChoice.DENY
            else -> error("Unknown approval decision")
        }
        val rule = args["ruleId"]
        require(if (choice == ApprovalChoice.ALLOW_ALWAYS) item.rules.any { it.id == rule } else rule == null)
        val message = args["message"]
        require(message == null || (choice == ApprovalChoice.DENY && message is String &&
            message.toByteArray().size <= 512 && message.none { it.isISOControl() && it != '\n' }))
        val payload = JSONObject().put("approval_id", item.id).put("decision", choice.name.lowercase())
            .put("rule_id", rule).put("message", message)
        return prompts.decide(item.session, item.process, "approval", item.id, payload, choice)
    }

    companion object {
        private val OPAQUE = Regex("[A-Za-z0-9._:-]{1,128}")
        private val OPS = setOf("approval_request", "approval_rules", "approval_closed")
    }
}

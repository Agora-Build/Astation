package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.*

/** Review identities belong to one authenticated member attachment. */
internal class MobileAgentApprovals(private val host: WelcomeInfo, private val prompts: MobileDecisions) {
    private data class Rule(val id: String, val label: String, val scope: String) {
        fun presentation() = mapOf("id" to id, "label" to label, "scope" to scope)
    }
    private data class Request(val session: String, val process: String, val id: String, val tool: String,
        val summary: String, val created: Long, val rules: List<Rule>, val ask: MobileAsk?)
    private data class Review<T>(val value: T, val id: String = UUID.randomUUID().toString())
    private data class Grant(val process: String, val rule: Rule, val previousRevoke: String?)
    private val requests = linkedMapOf<String, Review<Request>>()
    private val closed = mutableSetOf<String>()
    private val grants = mutableMapOf<String, Map<String, Review<Grant>>>()

    fun sync(sessions: Map<String, SessionInfo>) {
        requests.entries.removeAll { (_, entry) -> sessions[entry.value.session]?.processGen != entry.value.process }
        grants.entries.removeAll { (id, rows) -> rows.values.firstOrNull()?.value?.process != sessions[id]?.processGen }
    }

    private fun parseRules(values: JSONArray, max: Int): List<Rule> {
        require(values.length() <= max)
        val rows = (0 until values.length()).map { i ->
            val row = values.getJSONObject(i)
            Rule(boundedText(row, "rule_id", 1, 128), boundedText(row, "label", 1, 256), boundedText(row, "scope", 1, 256))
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
            val item = Request(session, process, id, boundedText(data, "tool", 1, 128), boundedText(data, "summary", 0, 512),
                MobileDeviceEnrollment.number(data, "created_at"), parseRules(data.getJSONArray("always_rules"), 8), MobileAsk.read(data))
            requests[id] = previous?.takeIf { it.value == item } ?: Review(item)
        }
        return true
    }

    private fun canAnswer(item: Request): Boolean {
        val previous = prompts.lastDecision(item.session, item.process, "approval", item.id)
        // A refused answer to a question or a plan can be given again: the host took nothing.
        return "approval.lease_free" in host.features && (previous == null || previous.status == "rejected" ||
            (item.ask != null && previous.status == "refused"))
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
            item.ask?.let { row += it.presentation() }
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
                JSONObject().put("rule_id", grant.rule.id)) { request, at -> submitRuleRevoke(session.sessionId, request, grant.rule.id, at) }
        }
        val item = reviewedRequest(session, args)
        require(canAnswer(item))
        val (decision, choice) = when (args["decision"]) {
            "allowAlways" -> "allow_always" to ApprovalChoice.ALLOW_ALWAYS
            "allowOnce" -> "allow_once" to ApprovalChoice.ALLOW_ONCE
            "deny" -> "deny" to ApprovalChoice.DENY
            "answer" -> "answer" to ApprovalChoice.ANSWER
            else -> error("Unknown approval decision")
        }
        val rule = args["ruleId"] as String?
        require(if (decision == "allow_always") item.rules.any { it.id == rule } else rule == null)
        val message = args["message"] as String?
        require(message == null || (decision == "deny" && isBoundedText(message, 0, MobileAsk.MOST_WORDS, "\n\t")))
        val answers = args["answers"]?.let(MobileAsk::chosen)
        if (decision == "answer") {
            require(item.ask?.takes(answers.orEmpty()) == true)
            // Own words need what a message needs.
            require(answers.orEmpty().all { it.text == null } || "chat-v1" in session.capabilities)
        } else require(answers == null && (decision == "deny" || item.ask?.questions.isNullOrEmpty()))
        val payload = JSONObject().put("approval_id", item.id).put("decision", decision).put("rule_id", rule)
            .put("message", message).put("answers", answers?.let { rows -> JSONArray(rows.map { it.json() }) })
        val given = answers?.map { answer -> QuestionAnswer(answer.options.map { it.toUInt() }, answer.text) }
        return prompts.decide(item.session, item.process, "approval", item.id, payload) { request, at ->
            submitApproval(item.session, request, item.id, choice, rule, message, given, at)
        }
    }

    companion object {
        private val OPAQUE = Regex("[A-Za-z0-9._:-]{1,128}")
        private val OPS = setOf("approval_request", "approval_rules", "approval_closed")
    }
}

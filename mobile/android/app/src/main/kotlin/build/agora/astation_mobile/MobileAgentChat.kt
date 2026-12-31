package build.agora.astation_mobile

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** A single ordered chat subscription, scoped to one session and process on the verified channel. */
internal class MobileAgentChat(val session: String, val process: String, private val binding: JSONObject,
    private val send: (String) -> Unit, private val now: () -> Long, private val files: MobileChatFileRows,
    /** The owner's message of this request shows. */
    private val arrived: (request: String) -> Unit, private val waits: Waits? = null) {
    /** A message the host keeps until the agent can take it. [text] is null until the host has told it. */
    class Kept(val request: String, val text: String? = null, val files: List<Map<String, Any?>> = emptyList())
    /** Why messages wait. [anyway]: the text typed in the terminal can be set aside for them. */
    data class Why(val reason: String, val anyway: Boolean)
    /** Hears what the chat is told of the messages that wait on the host (session-v1 §J). */
    interface Waits {
        /** One more waits. */
        fun keeps(message: Kept)
        /** Only these wait. [unsent]: the receipt of another one says why it didn't go. */
        fun keepsOnly(requests: List<String>, unsent: Boolean)
        /** The answer to a cancel. */
        fun answered(request: String, cancelled: Boolean)
        fun sentAnyway(outcome: String)
    }

    var conversation = UUID.randomUUID().toString()
        private set
    var sequence = -1L
        private set
    private var loaded = false
    private var ended = false
    private var truncated = false
    private var notice: String? = null
    private var pageFailed = false
    private var page: String? = null
    private var next: String? = null
    private var before: String? = null
    private val pageRows = linkedMapOf<String, Row>()
    private val order = mutableListOf<String>()
    private data class Row(val value: Map<String, Any?>, val said: Said, val bytes: Int, val predecessor: String?, val sequence: Long)
    private val messages = mutableMapOf<String, Row>()
    private var total = 0
    private var received = 0
    private var pageBytes = 0
    private var deadline = 0L
    private var retryOpenAt: Long? = null
    private var reopens = 0

    companion object {
        /** More than a host keeps for an agent. */
        private const val MOST_WAITING = 64
        private val dates = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        private val seconds = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXX", Locale.US)
        fun date(value: Long): String = synchronized(dates) { dates.format(Date(value)) }
        /** A date as [androidDate] takes it, without the parts of a second. */
        private fun time(date: String): Long {
            val zone = date.drop(19).dropWhile { it == '.' || it.isDigit() }.replace(":", "")
            return synchronized(seconds) { requireNotNull(seconds.parse(date.take(19) + zone)).time }
        }
    }

    /** A message as a discussion reads it. */
    class Said(val request: String?, val turn: String?, val fromAgent: Boolean, val at: Long, text: String, val tools: List<MobileTalkContext.Tool>,
        val files: List<String>) {
        /** What somebody wrote, without the framing and the notes. */
        val written by lazy { MobileChatText.written(byUser = !fromAgent, text) }
    }
    val said get() = order.mapNotNull { messages[it]?.said }
    /** The agent has a menu open, which takes the keys. */
    var menuOpen = false
        private set
    /** The messages that wait on the host, in their order, and why. */
    var waiting = emptyList<Kept>()
        private set
    var why: Why? = null
        private set
    /** Its newest page is here, and it is still followed. */
    val isWhole get() = loaded && notice == null

    private fun packet(op: String) = JSONObject().put("v", 1).put("op", op).put("agentId", session)
        .put("conversationId", conversation).put("binding", binding)
    private fun emit(data: JSONObject) = send(JSONObject().put("type", "agentChat").put("data", data).toString())
    fun open() { emit(packet("open")); deadline = now() + 10_000 }
    fun close() = emit(packet("close"))
    /** Whether the host has it open. */
    val isOpen get() = sequence >= 0 && notice == null
    /** Asks for a message back that waits on the host. */
    fun cancel(request: String) = emit(packet("cancel").put("requestId", request))
    /** What waits goes in spite of the text typed in the terminal. */
    fun sendAnyway() = emit(packet("send_anyway"))
    /** What stands above the oldest message: `none`, `available`, `loading` or `failed`. */
    val earlier get() = when {
        !loaded || ended || truncated || notice != null || order.isEmpty() || messages.size >= 500 -> "none"
        page != null -> "loading"
        pageFailed -> "failed"
        else -> "available"
    }
    fun loadEarlier() {
        if (earlier == "loading") return
        check(earlier != "none")
        val id = UUID.randomUUID().toString()
        val command = packet("history").put("page_id", id).put("generation", process)
        if (next == null) command.put("before", order.first()) else command.put("next", next)
        emit(command)
        page = id; before = order.first(); pageFailed = false; deadline = now() + 10_000
    }
    private fun endPage(failed: Boolean) {
        page = null; before = null; pageRows.clear(); pageBytes = 0; received = 0; deadline = 0
        pageFailed = failed
        if (failed) next = null
    }
    private fun finishWithNotice() {
        retryOpenAt = null
        deadline = 0; notice = "Could not load chat."
    }
    fun tick(): Boolean {
        val time = now()
        if (deadline != 0L && time >= deadline) {
            if (page != null) endPage(failed = true) else finishWithNotice()
            return true
        }
        val retry = retryOpenAt ?: return false
        if (time < retry) return false
        retryOpenAt = null
        conversation = UUID.randomUUID().toString()
        emit(packet("open"))
        return true
    }
    private fun reopen() {
        retryOpenAt = null
        close()
        if (++reopens > 2) { finishWithNotice(); return }
        conversation = UUID.randomUUID().toString()
        messages.clear(); order.clear(); endPage(failed = false)
        waiting = emptyList(); why = null
        sequence = -1; total = 0; loaded = false; ended = false; truncated = false
        next = null; open()
    }
    fun receive(json: String): Boolean {
        val data = JSONObject(json).getJSONObject("data")
        if (data.opt("agentId") != session || data.opt("conversationId") != conversation || notice != null) return false
        try {
            require(data.getInt("v") == 1 && json.toByteArray().size <= 1_048_576)
            val op = data.getString("op")
            if (op == "close") {
                if (data.opt("reason") in listOf("switched", "withdrawn", "restarted", "evicted", "fenced", "reset")) reopen()
                else finishWithNotice()
                return true
            }
            if (op == "error" && !data.has("sequence")) {
                if (data.has("generation") && data.opt("generation") != process) return false
                if (data.has("page_id")) {
                    if (data.opt("page_id") != page) return false
                    endPage(failed = true)
                } else if (data.has("requestId")) waits?.answered(data.getString("requestId"), cancelled = false)
                else if (data.opt("code") == "busy" && sequence == -1L) {
                    if (retryOpenAt == null) retryOpenAt = now() + 1_000
                } else finishWithNotice()
                return true
            }
            if (data.opt("generation") != process) return false
            val incoming = MobileDeviceEnrollment.number(data, "sequence")
            if (incoming <= sequence) return false
            if (incoming != sequence + 1) { reopen(); return true }
            require((op == "opened") == (sequence == -1L))
            sequence = incoming
            val pageID = data.opt("page_id") as? String
            if (pageID != null && pageID != page) return false
            when (op) {
                "message" -> {
                    val id = data.getString("messageId")
                    val size = json.toByteArray().size
                    require(id.toByteArray().size in 1..128)
                    if (pageID != null || (!loaded && data.opt("history") == true && !data.has("after_message_id"))) {
                        received++; pageBytes += size; require(received <= 50 && pageBytes <= 1_048_576)
                    }
                    val old = messages[id]
                    val recovered = data.has("after_message_id")
                    val predecessor = if (recovered) data.opt("after_message_id") as? String else old?.predecessor
                    val (value, said) = presentMessage(id, data)
                    val row = Row(value, said, size, predecessor, sequence)
                    if (pageID != null) {
                        pageRows[id] = row
                        return true
                    }
                    messages[id] = row
                    total += size - (old?.bytes ?: 0)
                    val moved = recovered && id in order && (predecessor != old?.predecessor ||
                        (predecessor == null && id != order.firstOrNull()))
                    if (old == null || moved) {
                        if (recovered) {
                            order.remove(id)
                            order.add(order.indexOf(predecessor) + 1, id)
                        } else if (id in pageRows) order.add(order.indexOf(before).coerceAtLeast(0), id)
                        else order.add(id)
                        reconcileRecoveredMessages()
                    }
                    trimMessages()
                    if (data.opt("role") == "user") (data.opt("requestId") as? String)?.let(arrived)
                }
                "history_end" -> {
                    val end = data.getJSONObject("page")
                    require(end.getString("selector") == (if (pageID == null) "newest" else "before") &&
                        end.getInt("count") == received && pageBytes + json.toByteArray().size <= 1_048_576)
                    val complete = end.getBoolean("end")
                    val cursor = end.opt("next") as? String
                    require(complete == (cursor == null) && (cursor == null || Regex("[A-Za-z0-9_-]{1,512}").matches(cursor)))
                    if (pageID == null) require(!loaded) else {
                        var position = order.indexOf(before).coerceAtLeast(0)
                        val ids = pageRows.keys.toList()
                        for ((offset, id) in ids.withIndex()) {
                            val row = pageRows.getValue(id)
                            val old = messages[id]
                            if (old == null || old.sequence < row.sequence) {
                                messages[id] = row
                                total += row.bytes - (old?.bytes ?: 0)
                            }
                            val existing = order.indexOf(id)
                            if (existing >= 0) position = existing + 1
                            else {
                                // An overlapping live row anchors the unseen messages before it.
                                val following = ids.subList(offset + 1, ids.size).firstOrNull { it in order }
                                val index = following?.let(order::indexOf) ?: position
                                order.add(index, id)
                                position = index + 1
                            }
                        }
                        reconcileRecoveredMessages()
                        trimMessages()
                        next = cursor
                    }
                    loaded = true; ended = complete; endPage(failed = false)
                }
                "error" -> if (pageID != null) endPage(failed = true)
                    else if (data.has("requestId")) waits?.answered(data.getString("requestId"), cancelled = false)
                    else finishWithNotice()
                "opened" -> {
                    retryOpenAt = null
                    data.optJSONObject("status")?.let(::status)
                    val requests = data.optJSONArray("waiting")
                    require((requests?.length() ?: 0) <= MOST_WAITING)
                    waiting = (0 until (requests?.length() ?: 0)).map { Kept(requests!!.getString(it)) }
                    waits?.keepsOnly(waiting.map { it.request }, unsent = false)
                }
                "status" -> status(data)
                "waiting" -> {
                    val request = data.getString("requestId")
                    val text = data.getString("text")
                    require(MobileHostPairing.uuid(request) && text.toByteArray().size <= 131_072)
                    val kept = Kept(request, text, presentFiles(data.optJSONArray("files")))
                    waiting = if (waiting.any { it.request == request }) waiting.map { if (it.request == request) kept else it } else waiting + kept
                    require(waiting.size <= MOST_WAITING)
                    waits?.keeps(kept)
                }
                "waiting_gone" -> {
                    waiting = waiting.filterNot { it.request == data.opt("requestId") }
                    waits?.keepsOnly(waiting.map { it.request }, unsent = data.opt("outcome") != "given")
                }
                "cancel_result" -> waits?.answered(data.getString("requestId"), cancelled = data.opt("outcome") == "cancelled")
                "send_anyway_result" -> waits?.sentAnyway(when {
                    data.opt("draft") == "set_aside" -> "setAside"
                    data.opt("outcome") == "done" || waiting.isEmpty() -> "done"
                    else -> "notPossible"
                })
                "coverage", "rules", "complete", "heartbeat" -> Unit
                else -> finishWithNotice()
            }
        } catch (_: Exception) { finishWithNotice() }
        return true
    }

    private fun status(data: JSONObject) {
        menuOpen = data.opt("menu") == true
        why = data.optJSONObject("waiting")?.let { Why(it.getString("reason"), it.opt("anyway") == true) }
    }

    private fun trimMessages() {
        while (messages.size > 500 || total > 8_388_608) {
            total -= messages.remove(order.removeAt(0))!!.bytes
            truncated = true
        }
    }

    private fun reconcileRecoveredMessages() {
        val retained = order.toHashSet()
        val followers = mutableMapOf<String, MutableList<String>>()
        for (id in order) {
            val predecessor = messages.getValue(id).predecessor ?: continue
            if (predecessor in retained) followers.getOrPut(predecessor) { mutableListOf() }.add(id)
        }
        if (followers.isEmpty()) return

        // Expand chains from their retained roots. A cycle has no root, so its rows keep their positions.
        val chains = mutableMapOf<String, List<String>>()
        val moved = mutableSetOf<String>()
        for (root in order) {
            if (root !in followers || messages.getValue(root).predecessor in retained) continue
            val chain = mutableListOf<String>()
            val pending = ArrayDeque(followers.getValue(root).asReversed())
            while (pending.isNotEmpty()) {
                val id = pending.removeLast()
                chain.add(id)
                followers[id]?.let { pending.addAll(it.asReversed()) }
            }
            chains[root] = chain
            moved.addAll(chain)
        }
        val previous = order.toList()
        order.clear()
        for (id in previous) {
            if (id in moved) continue
            order.add(id)
            chains[id]?.let(order::addAll)
        }
    }

    private fun presentMessage(id: String, data: JSONObject): Pair<Map<String, Any?>, Said> {
        val role = data.getString("role")
        require(role == "user" || role == "assistant")
        val (created, at) = when (val value = data.get("createdAt")) {
            is Number -> date(value.toLong()) to value.toLong()
            is String -> { require(androidDate.matches(value)); value to time(value) }
            else -> throw IllegalArgumentException("invalid chat date")
        }
        val parts = data.getJSONArray("parts")
        require(parts.length() <= 2048)
        val text = mutableListOf<String>()
        val tools = mutableListOf<Map<String, String>>()
        val asks = mutableListOf<Map<String, Any?>>()
        val isCommand = data.opt("command") == true
        var output: Map<String, Any?>? = null
        var textBytes = 0
        val used = mutableListOf<MobileTalkContext.Tool>()
        for (i in 0 until parts.length()) {
            val part = parts.getJSONObject(i)
            textBytes += MobileAsk.textBytes(part)
            val kind = part.getString("kind")
            val ask = if (kind == "approval") MobileAsk.record(part) else null
            when {
                ask != null -> if (asks.size < 64) asks.add(ask)
                kind == "text" -> text.add(part.getString("markdown"))
                kind == "output" -> {
                    require(output == null && role == "user" && isCommand)
                    output = shellOutput(part)
                }
                kind == "tool" || kind == "approval" -> if (tools.size < 64) {
                    val title = ((part.opt("name") ?: part.opt("tool") ?: "Approval") as String).take(4096)
                    val detail = part.getString("summary").take(4096)
                    tools.add(mapOf("title" to title, "detail" to detail))
                    if (kind == "tool" && role == "assistant") used.add(MobileTalkContext.Tool(title, detail))
                }
            }
        }
        val markdown = text.joinToString("\n\n")
        require(textBytes <= 131_072)
        val files = presentFiles(data.optJSONArray("files"))
        // A shell command isn't something that was said.
        val said = if (isCommand && markdown.startsWith("!")) "" else markdown
        return mapOf("id" to id, "role" to role, "createdAt" to created, "markdown" to markdown, "tools" to tools, "asks" to asks, "files" to files,
            "command" to isCommand, "output" to output) to
            Said(data.opt("requestId") as? String, data.opt("turnId") as? String, role == "assistant", at, said, used, files.map { it["name"] as String })
    }

    /** What a `!` command printed, and how it ended where the agent says so. */
    private fun shellOutput(part: JSONObject): Map<String, Any?> {
        require(part.opt("id") == "output")
        val code = if (part.has("exit_code")) part.get("exit_code").also { require(it is Int || it is Long) } else null
        return mapOf("text" to boundedText(part, "text", 0, 16_384, "\n\t"), "exitCode" to code)
    }

    private fun presentFiles(sent: JSONArray?): List<Map<String, Any?>> {
        if (sent == null) return emptyList()
        require(sent.length() <= 10)
        return (0 until sent.length()).map(sent::getJSONObject).map { file ->
            val id = file.getString("file_id")
            val name = file.getString("name")
            val type = file.getString("media_type")
            require(MobileHostPairing.uuid(id) && name.toByteArray().size in 1..255 && type.length in 1..127)
            files.row(id, name, MobileDeviceEnrollment.number(file, "size"), type, removed = file.opt("removed") == true)
        }
    }

    /** [discussed]: a discussion sent the message of this request. */
    fun snapshot(target: Map<String, Any>, history: Boolean, discussed: (request: String?) -> Boolean) = mapOf("target" to target,
        "messages" to order.mapNotNull { messages[it] }.map { it.value + ("discussed" to discussed(it.said.request)) }, "loading" to (!loaded && notice == null),
        "earlier" to (if (history) earlier else "none"), "canRetryChat" to (notice != null), "notice" to notice)
}
private val androidDate = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})""")

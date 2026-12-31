package build.agora.astation_mobile

import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.atem_client_ffi.CommandTextProblem
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.commandTextProblem

/** Every host's switch and the CMD tab on the screen. Flutter hears of them on a channel of its own: output comes often.
 * The twin of the iPhone's `PhoneCommands`. */
internal class MobileCommands(private val scope: CoroutineScope, private val now: () -> Long,
    private val problem: (String) -> CommandTextProblem? = ::commandTextProblem,
    /** Asks the owner afresh each time, and signs. null: the answer is no. */
    private val sign: suspend (SignRequest, MobileSessionCommands.Question, Names) -> ByteArray?) : EventChannel.StreamHandler {
    /** As the pages call them. */
    data class Names(val host: String, val session: String)

    private class Shown(val host: String, val session: String, val name: String) {
        /** Flutter's number for the text it typed last. */
        var typed = 0
        /** How much of each run's output Flutter has. */
        val outputs = mutableMapOf<String, ULong>()
    }

    private val hosts = mutableMapOf<String, MobileSessionCommands>()
    private var shown: Shown? = null
    /** The last one from a chat. Its page wants to know what came of it. */
    private var inChat: MobileSessionCommands.Question? = null
    private var names = Names("", "")
    private var update: Job? = null
    /** [update] comes soon, not with the next second. */
    private var isSoon = false
    private var sink: EventChannel.EventSink? = null

    /** A host's commands, kept over its connections. */
    fun host(id: String) = hosts.getOrPut(id) { MobileSessionCommands(now, { request, asked -> sign(request, asked, names) }, ::show, problem) }

    /** The tab is on the screen, until it is hidden. */
    fun show(host: String, session: String, name: String) {
        shown?.let { hide(it.host, it.session) }
        shown = Shown(host, session, name)
        host(host).show(session)
        showNow()
    }

    fun hide(host: String, session: String) {
        if (shown?.host != host || shown?.session != session) return
        shown = null
        host(host).hide(session)
    }

    fun type(host: String, session: String, text: String, number: Int) {
        shown?.takeIf { it.host == host && it.session == session }?.typed = number
        host(host).type(text, session)
    }

    /** Without a [session]: whether to turn commands on. Flutter has the question before this returns. */
    fun ask(host: String, session: String?) {
        if (session == null) host(host).askToTurnOn() else host(host).askToRun(session)
        showNow()
    }

    /** Whether to run a chat's `!` command. Why it can't, or null: then Flutter has the question before this returns. */
    fun askInChat(host: String, chat: MobileSessionCommands.Chat): String? {
        val why = host(host).askInChat(chat)
        if (why == null) inChat = host(host).question
        showNow()
        return why
    }

    suspend fun confirm(host: String, question: String, names: Names) {
        val asked = host(host).question?.takeIf { it.id == question } ?: return
        this.names = names
        host(host).confirm(asked)
    }

    fun run(host: String, session: String, id: String) = host(host).page(session).runs.find { it.id == id }

    /** The account is signed out, or another one is signed in. */
    fun forget() {
        shown = null
        inChat = null
        val gone = hosts.values.toList()
        hosts.clear()
        gone.forEach { it.forget() }
        showNow()
    }

    private fun show() {
        if (isSoon) return
        update?.cancel()
        isSoon = true
        update = scope.launch { delay(50); showNow() }
    }

    private fun showNow() {
        update?.cancel()
        update = null
        isSoon = false
        val sink = sink ?: return
        sink.success(presentation())
        // Its time counts on.
        val page = shown?.let { host(it.host).page(it.session) } ?: return
        if (page.isRunning) update = scope.launch { delay(1000); showNow() }
    }

    private fun presentation(): Map<String, Any?> = mapOf(
        "hosts" to hosts.mapValues { (_, host) ->
            mapOf("on" to host.on, "ready" to host.isReady, "manages" to host.manages, "changing" to host.isChanging, "note" to host.switchNote)
        },
        "question" to hosts.entries.firstNotNullOfOrNull { (id, host) ->
            host.question?.let { mapOf("host" to id, "id" to it.id, "text" to it.run?.text, "length" to if (it.run == null) null else it.length, "confirming" to host.isConfirming) }
        },
        "answer" to inChat?.let { mapOf("id" to it.id, "sent" to it.isSent, "why" to it.why) },
        "page" to shown?.let { shown ->
            val host = host(shown.host)
            val page = host.page(shown.session)
            mapOf("host" to shown.host, "session" to shown.session, "draft" to page.draft, "typed" to shown.typed, "sending" to (page.sent != null),
                "canRun" to host.canRun(shown.session), "hint" to host.hint(shown.session, shown.name), "runs" to page.runs.map { row(it, shown) })
        })

    private fun row(run: MobileSessionCommands.Run, shown: Shown): Map<String, Any?> {
        val row = mapOf("id" to run.id, "device" to run.info.deviceId, "text" to run.info.text, "state" to run.state(now()),
            "running" to run.isRunning, "failed" to run.isFailed, "stopping" to run.isStopping, "read" to run.isRead)
        // A long output goes over only when there is more of it.
        val next = run.output.next
        if (next == (shown.outputs[run.id] ?: 0uL)) return row
        shown.outputs[run.id] = next
        return row + ("output" to mapOf("head" to run.output.head, "gap" to run.output.gap, "tail" to run.output.tail))
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        this.sink = sink
        shown?.outputs?.clear()
        showNow()
    }
    override fun onCancel(arguments: Any?) { sink = null }
}

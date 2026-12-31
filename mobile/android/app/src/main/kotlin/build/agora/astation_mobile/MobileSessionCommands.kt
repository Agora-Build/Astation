package build.agora.astation_mobile

import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CommandMessage
import uniffi.atem_client_ffi.CommandRequestInterface
import uniffi.atem_client_ffi.CommandRun
import uniffi.atem_client_ffi.CommandRunState
import uniffi.atem_client_ffi.CommandRunStatement
import uniffi.atem_client_ffi.CommandStatement
import uniffi.atem_client_ffi.CommandTextProblem
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.commandMessageRead
import uniffi.atem_client_ffi.commandTextProblem
import java.util.Locale
import java.util.UUID

/** What a device sends to a host for its commands. */
internal sealed interface MobileCommandOperation {
    /** The switch, with its signed statement, or off without one. */
    data class Set(val on: CredSigned?) : MobileCommandOperation
    /** Hears of the runs of [session] from now on, or of none. */
    data class Open(val session: String?) : MobileCommandOperation
    data class Run(val signed: CredSigned) : MobileCommandOperation
    data class Stop(val session: String, val run: String) : MobileCommandOperation
    data class Read(val session: String, val run: String, val from: ULong) : MobileCommandOperation
}

/** The open channel to a host, as its commands use it. */
internal interface MobileSessionCommandLink {
    /** [now]: the host counts the statement's age from its own welcome, so it is the clock the channel has. */
    fun commandsOnRequest(now: Long): CommandRequestInterface
    fun commandRunRequest(session: String, text: String, now: Long): CommandRequestInterface
    fun chatCommandRequest(session: String, text: String, now: Long): CommandRequestInterface
    /** The sent request's ID. */
    fun perform(operation: MobileCommandOperation): String
}

/** The channel closed before this went out. */
internal class MobileCommandLinkClosed : Exception()

/** The shell commands of one host's sessions: the switch, the runs with their output, and what is typed. Kept over a new
 * connection and in memory only: no command, no output and nothing typed goes to the disk, the log or the Station. The
 * twin of the Mac's and the iPhone's `AtemSessionCommands`. */
internal class MobileSessionCommands(
    /** The clock of this phone's channels, in milliseconds. */
    private val now: () -> Long,
    /** Asks the owner afresh each time. null: the answer is no. */
    private val sign: suspend (SignRequest, Question) -> ByteArray?,
    private val changed: () -> Unit = {},
    /** The client's own check. */
    private val problem: (String) -> CommandTextProblem? = ::commandTextProblem) {

    /** What the owner reads before the fingerprint. It has the text that is signed, not the one in the box. Without [run]
     * it turns commands on. */
    class Question(internal val statement: CommandStatement, internal val chat: Chat? = null) {
        val id = UUID.randomUUID().toString()
        val run get() = statement.run
        /** A chat's command is on its way. */
        var isSent = false
            internal set
        /** Or why nothing came of it, unless the owner said no. */
        var why: String? = null
            internal set(why) {
                field = why
                if (why != null) chat?.refused?.invoke(why)
            }

        /** The start of the command, for the system's own window. */
        val start get(): String {
            val text = run?.text.orEmpty().split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
            return if (text.codePointCount(0, text.length) > 60) text.substring(0, text.offsetByCodePoints(0, 60)) + "…" else text
        }

        /** Under a command that doesn't fit. It counts the command's own lines, not the wrapped ones. */
        val length get(): String {
            val text = run?.text.orEmpty()
            val lines = text.count { it == '\n' } + if (text.endsWith('\n')) 0 else 1
            return "$lines ${if (lines == 1) "line" else "lines"}. Scroll to read all of it."
        }
    }

    /** A `!` command of [session]'s chat, which the agent itself runs. [host] and [agent] are their names. */
    class Chat(val session: String, val text: String, val host: String, val agent: String, val hasFiles: Boolean,
        /** This phone may control the agent. */
        val controls: Boolean,
        /** The agent waits for nothing, and nothing for it. */
        val isReady: Boolean,
        /** Hears why it didn't go. */
        val refused: (why: String) -> Unit = {},
        /** While another device controls the agent, the command waits in the chat until its owner takes over. False: nobody
         * else does, or they are taking over. */
        val hold: () -> Boolean = { false },
        /** It goes as the message [request], with what the owner signed. False: it can't go now. */
        val send: (text: String, request: String, signed: CredSigned) -> Boolean)

    class Run(info: CommandRun, /** When [info] came. */ private var heardAt: Long) {
        var info = info
            private set
        val output = MobileCommandOutput()
        var isStopping = false
        /** The host had nothing more to read, until it says something new of the run. */
        internal var isReadOut = false

        val id get() = info.runId
        val isRunning get() = info.state == CommandRunState.RUNNING
        val isFailed get() = info.state == CommandRunState.EXITED && info.exitCode != 0.toUByte()
        /** All there is of it so far is here. */
        val isRead get() = output.next >= info.size || isReadOut

        internal fun hear(info: CommandRun, at: Long) { this.info = info; heardAt = at; isReadOut = false }

        /** It counts on from what the host said, since the two clocks may differ. */
        fun state(now: Long): String {
            val took = info.elapsedMs.toLong() + if (isRunning) maxOf(0, now - heardAt) else 0
            val time = "${took / 60_000}:${(took / 1000 % 60).toString().padStart(2, '0')}"
            return when (info.state) {
                CommandRunState.RUNNING -> "Running · $time"
                CommandRunState.EXITED -> if (isFailed) "Exit ${info.exitCode ?: 1} · $time" else "Done · $time"
                CommandRunState.STOPPED -> "Stopped · $time"
                CommandRunState.TIMED_OUT -> "Stopped after 30 minutes"
                CommandRunState.FAILED -> "Couldn’t start"
            }
        }
    }

    /** One session's CMD tab. */
    class Page {
        var draft = ""
            internal set(value) { if (field != value) note = null; field = value }
        var runs = emptyList<Run>()
            internal set
        /** Why the last command didn't run. */
        var note: String? = null
            internal set
        /** The host's list came on this connection. */
        var isListed = false
            internal set
        /** Why it doesn't come. */
        var refusal: String? = null
            internal set
        /** The command on its way. Its text stays in the box until the host has it. */
        var sent: Sent? = null
            internal set
        val isRunning get() = runs.any { it.isRunning }
    }

    class Sent(val id: String, internal val connection: Any, internal val runtime: String)

    private sealed interface Pending {
        data object Set : Pending
        data class Open(val session: String?) : Pending
        data class Run(val session: String, val id: String) : Pending
        data class Stop(val session: String, val id: String) : Pending
        data class Read(val session: String, val id: String, val from: ULong) : Pending
    }

    /** The switch as the host last said it, kept while it connects again. null: it runs no commands for this phone. */
    var on: Boolean? = null
        private set
    /** The host said it on this connection. */
    var isReady = false
        private set
    /** This phone may turn the switch. */
    var manages = false
        private set
    /** The switch's change is on its way. */
    var isChanging = false
        private set
    /** Why the switch didn't change. It has no agent that could have been started again. */
    var switchNote: String? = null
        private set(value) { field = if (value == OTHER_AGENT) LOST_NOW else value }
    var question: Question? = null
        private set
    /** The system's window is open. */
    var isConfirming = false
        private set
    private val pages = mutableMapOf<String, Page>()

    private var link: MobileSessionCommandLink? = null
    private var isOffered = false
    private var connection = Any()
    private var runtime = ""
    private val pending = mutableMapOf<String, Pending>()
    /** The session on the screen, and the one the host was asked for. */
    private var shown: String? = null
    private var opened: String? = null
    /** Runs whose card is or was on the screen. */
    private val seen = mutableSetOf<String>()

    // The connection

    /** A new channel is ready. [offered]: the host runs commands and this phone may control it, so it says next whether
     * they are on. */
    fun connected(link: MobileSessionCommandLink, runtime: String, offered: Boolean, manages: Boolean) {
        disconnected()
        this.link = link
        this.runtime = runtime
        this.manages = manages
        isOffered = offered
        connection = Any()
        // The host ends this phone's older connections when it reads this. What they sent and it doesn't know by then never
        // ran, so it goes out before anything asks for receipts.
        if (offered) runCatching { link.perform(MobileCommandOperation.Open(null)) }.getOrNull()?.let { pending[it] = Pending.Open(null) }
        else on = null
        changed()
    }

    /** [old]: only if it is still the one in use. */
    fun disconnected(old: MobileSessionCommandLink? = null) {
        if (old != null && old !== link) return
        link = null
        opened = null
        pending.clear()
        isReady = false
        question?.let { note(it, LOST, LOST_NOW) }
        question = null
        if (isChanging) { isChanging = false; switchNote = LOST_NOW }
        for (page in pages.values) {
            page.isListed = false
            for (run in page.runs) run.isStopping = false
        }
        changed()
    }

    /** Reads a `session` message of the commands; false: it isn't one. */
    fun receive(op: String?, json: String): Boolean {
        if (op !in OPS) return false
        runCatching { commandMessageRead(json) }.getOrNull()?.let(::receive)
        return true
    }

    fun receive(message: CommandMessage) {
        when (message) {
            is CommandMessage.Commands -> {
                if (message.re?.let(pending::remove) == Pending.Set) isChanging = false
                if (link == null) return
                on = message.on
                isReady = true
                question?.takeIf { message.on == (it.run == null) }?.let {
                    it.why = OFF
                    question = null
                }
                if (!message.on) {
                    opened = null
                    for (page in pages.values) page.isListed = false
                }
                open()
            }
            is CommandMessage.Command -> {
                message.re?.let(pending::remove)
                take(message.run, message.sessionId)
            }
            is CommandMessage.CommandRuns -> {
                val session = message.sessionId
                if (pending.remove(message.re) != Pending.Open(session) || session == null || session != opened) return
                list(message.runs, session)
            }
            is CommandMessage.CommandText -> {
                val asked = pending.remove(message.re) as? Pending.Read ?: return
                if (asked.id != message.runId) return
                run(asked.id, asked.session)?.let {
                    if (message.next > asked.from) it.output.add(message.text, message.from, message.next)
                    it.isReadOut = message.text.isEmpty() || message.next <= asked.from
                }
                read(asked.id, asked.session)
            }
        }
        changed()
    }

    /** The host refused one of the requests sent here; false: it wasn't one. */
    fun refused(re: String, code: String, detail: String?): Boolean {
        val request = pending.remove(re) ?: return false
        val why = reason(code, detail)
        when (request) {
            Pending.Set -> { isChanging = false; switchNote = why }
            is Pending.Open -> pages[request.session]?.let { page ->
                if (page.sent?.connection !== connection) page.sent = null
                page.refusal = why
            }
            is Pending.Run -> pages[request.session]?.takeIf { it.sent?.id == request.id }?.let { it.sent = null; it.note = why }
            is Pending.Stop -> {
                run(request.id, request.session)?.isStopping = false
                pages[request.session]?.note = why
            }
            is Pending.Read -> run(request.id, request.session)?.isReadOut = true
        }
        changed()
        return true
    }

    /** The account is signed out, or another one is signed in. */
    fun forget() {
        disconnected()
        on = null
        manages = false
        switchNote = null
        pages.clear()
        seen.clear()
        shown = null
        changed()
    }

    // The switch

    fun askToTurnOn() {
        val link = link
        if (!isReady || on != false || !manages || isChanging || question != null || link == null) return
        switchNote = null
        try { question = Question(make(null, null, link).statement) } catch (error: Exception) { switchNote = reason(error) }
        changed()
    }

    fun turnOff() {
        val link = link
        if (!isReady || on != true || !manages || isChanging || link == null) return
        switchNote = null
        try {
            pending[link.perform(MobileCommandOperation.Set(null))] = Pending.Set
            isChanging = true
        } catch (error: Exception) { switchNote = reason(error) }
        changed()
    }

    // Running

    fun page(session: String) = pages[session] ?: Page()

    fun type(text: String, session: String) {
        val page = pages.getOrPut(session) { Page() }
        if (page.sent != null) return
        page.draft = text
        changed()
    }

    /** The session's tab is on the screen, until it is hidden. */
    fun show(session: String) {
        shown = session
        pages.getOrPut(session) { Page() }
        open()
        changed()
    }

    fun hide(session: String) {
        if (shown != session) return
        shown = null
        if (opened == null) return
        opened = null
        pages[session]?.isListed = false
        runCatching { link?.perform(MobileCommandOperation.Open(null)) }.getOrNull()?.let { pending[it] = Pending.Open(null) }
        changed()
    }

    fun canRun(session: String): Boolean {
        val page = page(session)
        return isReady && on == true && page.isListed && page.sent == null && !page.isRunning && question == null &&
            page.draft.isNotBlank() && problem(page.draft).let { it == null || it == CommandTextProblem.OTHER_SPACE }
    }

    /** The line under the box: why Run is off, or why the last command didn't run. */
    fun hint(session: String, host: String): String? {
        val page = page(session)
        if (!isReady) return "Not connected to $host."
        (page.refusal ?: page.note)?.let { return it }
        if (page.isRunning) return "One command runs at a time."
        return problem(page.draft)?.let(::reason)
    }

    /** Asks the owner to confirm what is in the box. */
    fun askToRun(session: String) {
        val link = link
        val page = pages[session]
        if (!canRun(session) || link == null || page == null) return
        // Other spaces, as a paste may bring them. In the box too, so what is read is what stands there.
        if (problem(page.draft) == CommandTextProblem.OTHER_SPACE) {
            page.draft = page.draft.replace(OTHER_SPACES, " ")
            if (!canRun(session)) return changed()
        }
        try {
            question = Question(make(session to page.draft, null, link).statement)
        } catch (error: Exception) { page.note = reason(error) }
        changed()
    }

    /** Asks the owner to confirm a chat's `!` command. Why it can't go now, or null: then the question is there, or the
     * command waits in the chat for them to take over. */
    fun askInChat(chat: Chat): String? {
        val why = problem(chat) ?: try {
            check(question == null)
            if (chat.hold()) return null
            // As in the CMD tab, other spaces become ordinary ones.
            question = Question(make(chat.session to chat.text.trim().replace(OTHER_SPACES, " "), chat, requireNotNull(link)).statement, chat)
            changed()
            return null
        } catch (error: Exception) { reason(error, inChat = true) }
        chat.refused(why)
        return why
    }

    /** Why it can't go. The host looks again, in the same order. */
    private fun problem(chat: Chat): String? {
        val away = "Not connected to ${chat.host}."
        return when {
            link == null -> away
            !chat.controls -> CANT_CONTROL
            !isOffered -> NOT_HERE
            !isReady -> away
            on != true -> "Commands are off on ${chat.host}. " +
                if (manages) "Switch them on, on the host’s page." else "A manager can switch them on, on the host’s page."
            chat.text.drop(1).isBlank() -> NOTHING
            '\n' in chat.text -> ONE_LINE
            chat.hasFiles -> NO_FILES
            else -> problem(chat.text)?.let(::reason) ?: if (chat.isReady) null else "A ! command runs only while ${chat.agent} is ready."
        }
    }

    fun cancelQuestion() {
        if (isConfirming) return
        question = null
        changed()
    }

    /** The fingerprint, and then the signed statement goes to the host. A no sends nothing. */
    suspend fun confirm(asked: Question) {
        if (isConfirming || question !== asked) return
        isConfirming = true
        changed()
        var note: String? = null
        try {
            val (fresh, signature) = try {
                // The host takes a statement for five minutes and the page may have been read for longer, so this is a new
                // one. It is signed only when it says what was read.
                val fresh = make(asked.run?.let { it.sessionId to it.text }, asked.chat, requireNotNull(link))
                if (!isSame(fresh.statement, asked.statement)) throw Changed()
                fresh to sign(fresh.toSign, asked)
            } finally { isConfirming = false }
            // Its statement fits the connection it was made for and no other.
            if (question === asked && signature != null) {
                fresh.send(signature)
                asked.isSent = true
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (error: Exception) { note = reason(error, inChat = asked.chat != null) }
        finally {
            if (question === asked) {
                question = null
                note(asked, note)
            }
            changed()
        }
    }

    private class Changed : Exception()

    /** What the client made for a question, and what goes to the host with its signature. */
    private class Made(val statement: CommandStatement, val toSign: SignRequest, val send: (ByteArray) -> Unit)

    /** For the switch, or for a [command]: its session and its text. */
    private fun make(command: Pair<String, String>?, chat: Chat?, link: MobileSessionCommandLink): Made {
        if (command == null) {
            val request = link.commandsOnRequest(now())
            return Made(request.statement(), request.signRequest()) {
                pending[link.perform(MobileCommandOperation.Set(request.finish(it)))] = Pending.Set
                isChanging = true
            }
        }
        val (session, text) = command
        if (chat != null) {
            val request = link.chatCommandRequest(session, text, now())
            val statement = request.statement()
            return Made(statement, request.signRequest()) {
                check(chat.send(requireNotNull(statement.run).text, statement.runId, request.finish(it)))
            }
        }
        val request = link.commandRunRequest(session, text, now())
        val id = request.statement().runId
        return Made(request.statement(), request.signRequest()) {
            pending[link.perform(MobileCommandOperation.Run(request.finish(it)))] = Pending.Run(session, id)
            pages[session]?.sent = Sent(id, connection, runtime)
        }
    }

    /** In all but its age and its ID, which are new each time. */
    private fun isSame(one: CommandStatement, other: CommandStatement) =
        one.copy(ageMs = 0uL, runId = "") == other.copy(ageMs = 0uL, runId = "")

    /** Why nothing came of [asked]: for a command under its box, for the switch under it. */
    private fun note(asked: Question, note: String?, forSwitch: String? = note) {
        val run = asked.run
        if (asked.chat != null) asked.why = note
        else if (run != null) pages[run.sessionId]?.note = note else switchNote = forSwitch
    }

    fun stop(run: String, session: String) {
        val link = link
        val known = run(run, session)
        if (!isReady || link == null || known == null || !known.isRunning || known.isStopping) return
        try {
            pending[link.perform(MobileCommandOperation.Stop(session, run))] = Pending.Stop(session, run)
            known.isStopping = true
        } catch (error: Exception) { pages[session]?.note = reason(error) }
        changed()
    }

    /** The run's card is on the screen, so its output is fetched. */
    fun appeared(run: String, session: String) {
        if (seen.add(run)) read(run, session)
    }

    // The host's runs

    private fun open() {
        val shown = shown
        val link = link
        if (!isReady || on != true || link == null || shown == null || opened == shown) return
        pages[shown]?.refusal = null
        try {
            pending[link.perform(MobileCommandOperation.Open(shown))] = Pending.Open(shown)
            opened = shown
        } catch (error: Exception) { pages[shown]?.refusal = reason(error) }
    }

    /** The host's list is the truth. A command that was sent on an earlier connection and isn't in it never ran. */
    private fun list(list: List<CommandRun>, session: String) {
        val page = pages.getOrPut(session) { Page() }
        page.isListed = true
        page.runs = list.map { info ->
            (run(info.runId, session) ?: Run(info, now())).also { it.hear(info, now()) }
        }
        page.sent?.let { sent ->
            if (page.runs.any { it.id == sent.id }) {
                page.sent = null
                page.draft = ""
            } else if (sent.connection !== connection) {
                page.sent = null
                page.note = if (sent.runtime == runtime) LOST else RESTARTED
            }
        }
        for (run in page.runs) read(run.id, session)
    }

    private fun take(info: CommandRun, session: String) {
        val page = pages[session] ?: return
        val known = run(info.runId, session)
        if (known != null) {
            known.hear(info, now())
            if (!known.isRunning) known.isStopping = false
        } else page.runs = (page.runs + Run(info, now())).takeLast(MAXIMUM_RUNS)
        if (page.sent?.id == info.runId) {
            page.sent = null
            page.draft = ""
        }
        read(info.runId, session)
    }

    private fun run(id: String, session: String) = pages[session]?.runs?.find { it.id == id }

    /** Asks for the next part of a run's output, one at a time. */
    private fun read(id: String, session: String) {
        val link = link
        val run = run(id, session)
        if (!isReady || link == null || id !in seen || run == null || run.isRead ||
            pending.values.any { it is Pending.Read && it.session == session && it.id == id }) return
        val from = run.output.next
        val sent = runCatching { link.perform(MobileCommandOperation.Read(session, id, from)) }.getOrNull() ?: return
        pending[sent] = Pending.Read(session, id, from)
    }

    companion object {
        const val MAXIMUM_RUNS = 20
        const val MAXIMUM_MESSAGE = 32_768
        const val OUTPUT_FILE = "Command output.txt"
        private val OPS = setOf("commands", "command", "command_runs", "command_text")

        private const val LOST = "The connection was lost before this ran."
        private const val LOST_NOW = "The connection was lost. Try again."
        private const val RESTARTED = "Atem was restarted, so it isn’t known whether this ran."
        private const val OTHER_AGENT = "The agent was started again. Try again."
        const val STOPPED = "This agent has stopped."
        private const val OFF = "Commands are off on this host."
        private const val NOT_HERE = "This host can’t run commands."
        private const val CANT_CONTROL = "This device can’t control this host."
        private const val NO_FILES = "A ! command can’t have files."
        private const val ONE_LINE = "A ! command is one line."
        private const val NOTHING = "Write a command after the !."
        private val OTHER_SPACES = Regex("\\p{Zs}")
        private val IN_CHAT = Regex("^[\\s\\p{Z}\\p{Cf}\\u0085\\u034F\\u115F\\u1160\\u17B4\\u17B5\\u180B-\\u180F\\u2065\\u2800\\u3164\\uFE00-\\uFE0F\\uFFA0\\uFFF0-\\uFFF8\\x{E0000}-\\x{E0FFF}]*!")

        /** Whether the host takes a message for a `!` command: its first character that shows something is one. As the
         * client's `isChatCommand`, which only a phone can call. */
        fun isInChat(text: String) = IN_CHAT.containsMatchIn(text)

        fun reason(problem: CommandTextProblem) = when (problem) {
            CommandTextProblem.EMPTY, CommandTextProblem.OTHER_SPACE -> null
            CommandTextProblem.TOO_LONG -> "This command is too long. It can have up to 16 KB."
            CommandTextProblem.CONTROL_CHARACTER -> "This text has hidden control characters, so it can’t run."
            CommandTextProblem.HIDDEN_CHARACTER -> "This text has hidden characters, so it can’t run."
            CommandTextProblem.BLANK_AFTER_BACKSLASH -> "There is a space after the \\ at the end of a line. Take it out."
        }

        private fun reason(error: Exception, inChat: Boolean = false) = when (error) {
            is AtemException.Request -> if (inChat) reasonInChat(error.detail) else reason("", error.detail)
            is MobileCommandLinkClosed -> LOST_NOW
            is Changed -> OTHER_AGENT
            else -> reason("", null)
        }

        /** The host's refusals, and the client's own before it sends anything. */
        fun reason(code: String, detail: String?) = when {
            detail == "commands are off on this host" -> OFF
            detail == "needs control" || detail == "only the owner's devices" -> CANT_CONTROL
            detail == "needs manage" -> "Only a manager can turn this on."
            detail == "the signature doesn't fit" -> "The signature didn’t fit. Try again."
            detail == "not attached" -> LOST_NOW
            detail == "host feature not available" -> NOT_HERE
            code == "unknown_session" || code == "session_closed" || detail == "unknown session" -> STOPPED
            code == "busy" -> "One command runs already."
            detail == "confirmed too long ago" -> "That took too long. Run it again."
            code == "stale_target" && detail != "its time doesn't fit" -> OTHER_AGENT
            else -> "This didn’t work. Try again."
        }

        /** Why a chat's `!` command didn't run, from the host's words or its code. null: it never arrived. */
        fun reasonInChat(detail: String?) = when (detail) {
            null -> LOST
            "a ! command needs all five permissions" -> "This needs all five permissions."
            "a ! command needs its confirmation" -> "This needs your confirmation. Try again."
            "a ! command starts with the !" -> "A ! command starts with the !."
            "a ! command is empty" -> NOTHING
            "a command is one line" -> ONE_LINE
            "a ! command takes no files" -> NO_FILES
            "a ! command never waits" -> "A ! command never waits. Try again."
            "the agent is busy; wait for the current turn to finish" -> "The agent is working. Try again when it is ready."
            "a task is running; send when it ends" -> "A task is running. Try again when it ends."
            "an approval is waiting; answer it, then send" -> "An approval comes first. Answer it, then try again."
            "the agent is asking a question in the terminal; answer it there, then send" ->
                "A question in the terminal comes first. Answer it there, then try again."
            "a menu is open in the agent; close it, then send" -> "The agent has a menu open. Close it, then try again."
            "the terminal has unsent input; finish or clear it there" ->
                "Text is typed in the terminal. Send or clear it there, then try again."
            "other messages wait" -> "Other messages wait. Try again when the agent has them."
            "busy" -> "A ! command runs only while the agent is ready."
            // Of the statement, as for the CMD tab.
            else -> reason(detail, detail)
        }

        /** What Send to Agent puts in front of the message box's text, and the output as a file when both together are
         * longer than a message may be. */
        fun message(run: Run, before: String): Pair<String, String?> {
            val whole = text(run) + "\n\n" + before
            if (whole.toByteArray().size <= MAXIMUM_MESSAGE) return whole to null
            return "$ ${run.info.text}\n\n$before" to run.output.text
        }

        /** The command and its output, as in a terminal. */
        fun text(run: Run): String {
            val output = run.output.text
            return if (output.isEmpty()) "$ ${run.info.text}" else "$ ${run.info.text}\n${output.removeSuffix("\n")}"
        }
    }
}

/** A run's output as far as it is here. As on the host, a long one keeps its first and its last part. */
internal class MobileCommandOutput {
    var head = ""
        private set
    /** The bytes that aren't here between [head] and [tail]. */
    var leftOut = 0uL
        private set
    var tail = ""
        private set
    /** Where the next part begins, in bytes of the whole output. */
    var next = 0uL
        private set

    fun add(text: String, from: ULong, next: ULong) {
        if (from > this.next) leftOut += from - this.next
        this.next = next
        if (leftOut == 0uL && tail.isEmpty() && size(head) + size(text) <= PART) { head += text; return }
        tail += text
        // Cut now and then, not at each part.
        if (size(tail) <= PART * 2) return
        var cut = tail.length
        var kept = 0
        while (kept < PART) {
            val character = tail.codePointBefore(cut)
            kept += size(character)
            cut -= Character.charCount(character)
        }
        leftOut += (size(tail) - kept).toULong()
        tail = tail.substring(cut)
    }

    /** In the place of what was left out. */
    val gap get() = if (leftOut > 0uL) "… ${size(leftOut.toLong())} left out …" else null

    val text: String get() {
        val gap = gap ?: return head + tail
        return head + (if (head.isEmpty() || head.endsWith("\n")) "" else "\n") + gap + "\n" + tail
    }

    companion object {
        const val PART = 131_072

        private fun size(character: Int) = if (character < 0x80) 1 else if (character < 0x800) 2 else if (character < 0x10000) 3 else 4

        /** In bytes of UTF-8. */
        fun size(text: String): Int {
            var size = 0
            var at = 0
            while (at < text.length) {
                val character = text.codePointAt(at)
                size += size(character)
                at += Character.charCount(character)
            }
            return size
        }

        // As the Mac and the iPhone write it.
        private fun size(bytes: Long): String = when {
            bytes < 1024 -> if (bytes == 1L) "1 byte" else "$bytes bytes"
            bytes < 1024 * 1024 -> "${(bytes + 512) / 1024} KB"
            else -> "%.1f MB".format(Locale.ROOT, bytes / 1048576.0).replace(".0 ", " ")
        }
    }
}

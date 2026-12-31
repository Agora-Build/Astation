package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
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
import uniffi.atem_client_ffi.SigningPurpose

internal class FakeCommandRequest(private val statement: CommandStatement, private val refusesSignature: Boolean,
    private val finished: MutableList<String>) : CommandRequestInterface {
    private val run get() = statement.run
    override fun statement() = statement
    override fun statementBytes() = "${if (run?.inChat == true) "chat" else "statement"}:${run?.text ?: "on"}".toByteArray()
    override fun signRequest() = SignRequest("phone", SigningPurpose.COMMAND, true, "atem-command-v1", statementBytes(), null)
    override fun finish(signature: ByteArray): CredSigned {
        if (refusesSignature) throw AtemException.Invalid("bad_signature", "")
        finished += statement.runId
        return CredSigned(statementBytes(), signature)
    }
}

/** A made-up client: it builds the statements and keeps what is sent. */
internal class FakeCommandLink(private val name: String = "a") : MobileSessionCommandLink {
    val sent = mutableListOf<MobileCommandOperation>()
    /** The first request, which ends the older connections, came. It isn't in [sent]. */
    var isOpened = false
        private set
    var refusal: Exception? = null
    var refusesSignature = false
    /** When each request was built. */
    val built = mutableListOf<Long>()
    /** The IDs of those that were signed. */
    val finished = mutableListOf<String>()
    /** What the client says of the next ones, in place of what it was asked for. */
    var says: (CommandStatement) -> CommandStatement = { it }
    /** The ID of the last one's run. */
    val run get() = "run-$name${built.size}"

    override fun commandsOnRequest(now: Long) = FakeCommandRequest(statement(null, now), refusesSignature, finished)
    override fun commandRunRequest(session: String, text: String, now: Long) =
        FakeCommandRequest(statement(session to text, now), refusesSignature, finished)
    override fun chatCommandRequest(session: String, text: String, now: Long) =
        FakeCommandRequest(statement(session to text, now, UUID.randomUUID().toString()), refusesSignature, finished)
    /** [id]: of a chat's message. */
    private fun statement(asked: Pair<String, String>?, now: Long, id: String? = null): CommandStatement {
        refusal?.let { throw it }
        built += now
        return says(CommandStatement("account", "phone", "genie", "channel", now.toULong(), id ?: run,
            asked?.let { (session, text) -> CommandRunStatement(session, "process", text, inChat = id != null) }))
    }
    override fun perform(operation: MobileCommandOperation): String {
        refusal?.let { throw it }
        if (sent.isEmpty() && !isOpened && operation == MobileCommandOperation.Open(null)) { isOpened = true; return "$name-opening" }
        sent += operation
        return last
    }
    /** The ID of the last request. */
    val last get() = "$name-${sent.size}"
    val signed get() = sent.filterIsInstance<MobileCommandOperation.Run>().map { String(it.signed.statement) }
    val reads get() = sent.filterIsInstance<MobileCommandOperation.Read>().map { it.from.toInt() }
    val opens get() = sent.filterIsInstance<MobileCommandOperation.Open>().map { it.session }
}

internal fun commandRun(id: String, text: String = "ls", state: CommandRunState = CommandRunState.RUNNING, code: Int? = null, took: Long = 0,
    size: Int = 0, device: String = "phone") =
    CommandRun(id, device, text, 1uL, if (state == CommandRunState.RUNNING) null else 2uL, took.toULong(), state, code?.toUByte(), size.toULong())

/** The same as the Mac's and the iPhone's `AtemSessionCommandsTests`. */
class MobileSessionCommandsTest {
    private var time = 1_000_000L
    private val asked = mutableListOf<Pair<SignRequest, String?>>()
    private var answer: () -> ByteArray? = { "signature".toByteArray() }
    private var beforeAnswer: () -> Unit = {}
    private val link = FakeCommandLink()
    private val s = "ses-1"
    private val exited = CommandRunState.EXITED

    /** The client's check is native, so not here. */
    private fun problem(text: String) = when {
        text.isEmpty() -> CommandTextProblem.EMPTY
        text.length > 16_384 -> CommandTextProblem.TOO_LONG
        '\u001B' in text -> CommandTextProblem.CONTROL_CHARACTER
        text.any { it in "\u200D\u2028\u202E" } -> CommandTextProblem.HIDDEN_CHARACTER
        text.any { it in "\u00A0\u3000\u2003" } -> CommandTextProblem.OTHER_SPACE
        "\\ \n" in text -> CommandTextProblem.BLANK_AFTER_BACKSLASH
        else -> null
    }

    private fun commands(on: Boolean? = true, manages: Boolean = true, listed: List<CommandRun>? = emptyList()): MobileSessionCommands {
        val commands = MobileSessionCommands({ time }, { request, question ->
            asked += request to question.run?.text
            beforeAnswer()
            answer()
        }, problem = ::problem)
        commands.connected(link, "runtime-1", offered = true, manages = manages)
        if (on != null) commands.receive(CommandMessage.Commands(null, on))
        commands.show(s)
        if (listed != null && on == true) commands.receive(CommandMessage.CommandRuns(link.last, s, listed))
        return commands
    }

    private fun MobileSessionCommands.confirmAsked() = runBlocking { confirm(requireNotNull(question)) }

    /** Types and confirms it, and the host answers with the run. */
    private fun start(text: String, commands: MobileSessionCommands, size: Int = 0): String {
        commands.type(text, s)
        commands.askToRun(s)
        commands.confirmAsked()
        return link.run.also { commands.receive(CommandMessage.Command(link.last, s, commandRun(it, text, size = size))) }
    }

    // The switch

    @Test fun withoutTheHostsWordThereIsNoTabAndNoSwitch() {
        val commands = commands(on = null)
        assertNull(commands.on)
        assertFalse(commands.isReady)
        assertTrue("nothing is asked for", link.sent.isEmpty())
        commands.askToTurnOn()
        assertNull(commands.question)
        assertFalse(commands.canRun(s))
    }

    @Test fun turnedOnWithOneConfirmationAndOffWithNone() {
        val commands = commands(on = false)
        assertEquals(false, commands.on)
        assertTrue(link.sent.isEmpty())
        commands.askToTurnOn()
        assertNull(requireNotNull(commands.question).run)
        assertTrue("not before the owner's yes", link.sent.isEmpty())
        commands.confirmAsked()
        val signed = requireNotNull((link.sent.single() as MobileCommandOperation.Set).on)
        assertEquals("statement:on" to "signature", String(signed.statement) to String(signed.signature))
        assertEquals("it moves when the host has answered", false, commands.on)
        assertTrue(commands.isChanging)
        assertNull(commands.question)
        commands.receive(CommandMessage.Commands(link.last, true))
        assertEquals(true, commands.on)
        assertFalse(commands.isChanging)
        assertEquals("the open tab gets its list", listOf(s), link.opens)

        commands.turnOff()
        assertEquals(MobileCommandOperation.Set(null), link.sent.last())
        assertEquals("off asks for nothing", 1, asked.size)
        assertEquals(true, commands.on)
        commands.receive(CommandMessage.Commands(link.last, false))
        assertEquals(false, commands.on)
        assertFalse(commands.canRun(s))
        // Another manager turns it on again.
        commands.receive(CommandMessage.Commands(null, true))
        assertEquals(true, commands.on)
        assertEquals(listOf(s, s), link.opens)
    }

    @Test fun onlyAManagerTurnsIt() {
        val off = commands(on = false, manages = false)
        off.askToTurnOn()
        assertNull(off.question)
        off.receive(CommandMessage.Commands(null, true))
        assertEquals("it runs commands all the same", true, off.on)
        val count = link.sent.size
        off.turnOff()
        assertEquals(count, link.sent.size)
    }

    @Test fun aRefusedSwitchStaysAndSaysWhy() {
        val commands = commands(on = false)
        commands.askToTurnOn()
        commands.confirmAsked()
        assertTrue(commands.refused(link.last, "forbidden", "needs manage"))
        assertEquals(false, commands.on)
        assertFalse(commands.isChanging)
        assertEquals("Only a manager can turn this on.", commands.switchNote)
        commands.askToTurnOn()
        assertNull(commands.switchNote)
        commands.confirmAsked()
        assertTrue(commands.refused(link.last, "stale_target", null))
        assertEquals("the switch has no agent", "The connection was lost. Try again.", commands.switchNote)
        commands.askToTurnOn()
        commands.confirmAsked()
        commands.disconnected()
        assertFalse(commands.isChanging)
        assertEquals("The connection was lost. Try again.", commands.switchNote)
    }

    @Test fun aHostThatNoLongerOffersCommandsLosesItsTab() {
        val commands = commands()
        commands.disconnected()
        assertEquals("the tab stays while it connects again", true, commands.on)
        assertFalse(commands.isReady)
        commands.connected(FakeCommandLink("b"), "runtime-1", offered = false, manages = true)
        assertNull(commands.on)
    }

    // Running

    @Test fun whatIsShownIsWhatIsSignedAndSent() {
        val commands = commands()
        val text = "echo “a”  \n\tls -la\n"
        commands.type(text, s)
        assertTrue(commands.canRun(s))
        commands.askToRun(s)
        assertEquals(text, commands.question?.run?.text)
        commands.confirmAsked()
        assertEquals(listOf(text), asked.map { it.second })
        assertEquals("statement:$text", String(asked.first().first.input))
        assertTrue(asked.first().first.freshConfirmation)
        assertEquals(listOf("statement:$text"), link.signed)
        assertNull(commands.question)
        assertEquals("until the host has it", text, commands.page(s).draft)
        assertNotNull(commands.page(s).sent)
        assertFalse(commands.canRun(s))
        commands.type("other", s)
        assertEquals(text, commands.page(s).draft)
        commands.receive(CommandMessage.Command(link.last, s, commandRun(link.run, text)))
        assertEquals("", commands.page(s).draft)
        assertNull(commands.page(s).sent)
        assertEquals(listOf(link.run), commands.page(s).runs.map { it.id })

        commands.receive(CommandMessage.Command(null, s, commandRun(link.run, text, exited, code = 0)))
        commands.type("ls", s)
        commands.askToRun(s)
        commands.confirmAsked()
        assertEquals("each one is confirmed", 2, asked.size)
    }

    @Test fun anEventBeforeTheAnswerIsTheSameRun() {
        val commands = commands()
        commands.type("ls", s)
        commands.askToRun(s)
        commands.confirmAsked()
        val answer = link.last
        commands.receive(CommandMessage.Command(null, s, commandRun(link.run)))
        assertEquals("", commands.page(s).draft)
        commands.type("next", s)
        commands.receive(CommandMessage.Command(answer, s, commandRun(link.run)))
        assertEquals(1, commands.page(s).runs.size)
        assertEquals("what was typed since stays", "next", commands.page(s).draft)
    }

    @Test fun aRefusedOrCancelledConfirmationSendsNothing() {
        val commands = commands()
        commands.type("rm -rf build", s)
        val count = link.sent.size
        commands.askToRun(s)
        commands.cancelQuestion()
        assertNull(commands.question)
        assertTrue(asked.isEmpty())

        answer = { null }
        commands.askToRun(s)
        commands.confirmAsked()
        assertNull(commands.question)
        assertNull(commands.hint(s, "Genie"))

        answer = { throw MobileDeviceIdentityFailure("missing_identity") }
        commands.askToRun(s)
        commands.confirmAsked()
        assertEquals("This didn’t work. Try again.", commands.hint(s, "Genie"))

        answer = { "signature".toByteArray() }
        link.refusesSignature = true
        commands.askToRun(s)
        commands.confirmAsked()
        assertEquals(count, link.sent.size)
        assertEquals("rm -rf build", commands.page(s).draft)
        assertNull(commands.page(s).sent)
        assertFalse(commands.isConfirming)
    }

    @Test fun aTextThatCantRunSaysWhy() {
        val commands = commands()
        for ((text, why) in listOf("a\u001Bb" to "This text has hidden control characters, so it can’t run.",
            "a\u202Eb" to "This text has hidden characters, so it can’t run.",
            "echo done #\u2028rm x" to "This text has hidden characters, so it can’t run.",
            "echo done #\u200D rm x" to "This text has hidden characters, so it can’t run.",
            "a".repeat(16_385) to "This command is too long. It can have up to 16 KB.")) {
            commands.type(text, s)
            assertFalse(commands.canRun(s))
            assertEquals(why, commands.hint(s, "Genie"))
        }
        val blank = "There is a space after the \\ at the end of a line. Take it out."
        commands.type("make \\ \n all", s)
        assertFalse(commands.canRun(s))
        assertEquals(blank, commands.hint(s, "Genie"))
        commands.type("make \\\u00A0\n all", s)
        assertTrue(commands.canRun(s))
        commands.askToRun(s)
        assertNull(commands.question)
        assertEquals("the other space became an ordinary one", blank, commands.hint(s, "Genie"))
        for (text in listOf("", " \n")) {
            commands.type(text, s)
            assertFalse(commands.canRun(s))
            assertNull(commands.hint(s, "Genie"))
        }
        commands.type("ls", s)
        link.refusal = AtemException.Request("needs control")
        commands.askToRun(s)
        assertNull(commands.question)
        assertEquals("This device can’t control this host.", commands.hint(s, "Genie"))
        commands.type("ls -l", s)
        assertNull("typing takes it away", commands.hint(s, "Genie"))
        for (error in listOf(AtemException.Request("not attached"), MobileCommandLinkClosed())) {
            link.refusal = error
            commands.askToRun(s)
            assertNull(commands.question)
            assertEquals("The connection was lost. Try again.", commands.hint(s, "Genie"))
        }
    }

    @Test fun refusalsPutTheTextBackAndSayWhy() {
        val commands = commands()
        for ((code, detail, why) in listOf(Triple("forbidden", "commands are off on this host", "Commands are off on this host."),
            Triple("forbidden", "the signature doesn't fit", "The signature didn’t fit. Try again."),
            Triple("forbidden", "needs control", "This device can’t control this host."),
            Triple("busy", "a command runs already", "One command runs already."),
            Triple("stale_target", null, "The agent was started again. Try again."),
            Triple("stale_target", "its time doesn't fit", "This didn’t work. Try again."),
            Triple("session_closed", null, "This agent has stopped."),
            Triple("invalid_request", "text", "This didn’t work. Try again."))) {
            commands.type("ls", s)
            commands.askToRun(s)
            commands.confirmAsked()
            assertTrue(commands.refused(link.last, code, detail))
            assertEquals(why, commands.hint(s, "Genie"))
            assertEquals("ls", commands.page(s).draft)
            assertTrue(commands.canRun(s))
        }
        assertFalse("somebody else's request", commands.refused("another", "busy", null))
    }

    @Test fun oneCommandAtATimeAlsoFromAnotherDevice() {
        val commands = commands(listed = listOf(commandRun("theirs", "cargo test", took = 41_000, device = "mac")))
        commands.type("ls", s)
        assertFalse(commands.canRun(s))
        assertEquals("One command runs at a time.", commands.hint(s, "Genie"))
        assertEquals("mac", commands.page(s).runs.first().info.deviceId)
        assertEquals("Running · 0:41", commands.page(s).runs.first().state(1_000_000))
        assertEquals("it counts on by this device's clock", "Running · 1:01", commands.page(s).runs.first().state(1_020_500))
        commands.receive(CommandMessage.Command(null, s, commandRun("theirs", "cargo test", exited, code = 0, took = 62_000)))
        assertTrue(commands.canRun(s))
        assertNull(commands.hint(s, "Genie"))
        val another = commands(listed = emptyList())
        another.type("ls", "ses-2")
        assertFalse("its list isn't here", another.canRun("ses-2"))
    }

    @Test fun howARunEnds() {
        val commands = commands(listed = listOf(commandRun("1", "a", exited, code = 0, took = 5_400), commandRun("2", "b", exited, code = 101, took = 5_000),
            commandRun("3", "c", CommandRunState.STOPPED, took = 12_000), commandRun("4", "d", CommandRunState.TIMED_OUT, took = 1_800_000),
            commandRun("5", "e", CommandRunState.FAILED)))
        assertEquals(listOf("Done · 0:05", "Exit 101 · 0:05", "Stopped · 0:12", "Stopped after 30 minutes", "Couldn’t start"),
            commands.page(s).runs.map { it.state(5_000_000) })
        assertEquals(listOf(false, true, false, false, false), commands.page(s).runs.map { it.isFailed })
    }

    @Test fun stopOnceAndWhyNot() {
        val commands = commands()
        val id = start("sleep 100", commands)
        commands.stop(id, s)
        assertEquals(MobileCommandOperation.Stop(s, id), link.sent.last())
        assertTrue(commands.page(s).runs.first().isStopping)
        val count = link.sent.size
        commands.stop(id, s)
        assertEquals(count, link.sent.size)
        assertTrue(commands.refused(link.last, "stale_target", null))
        assertFalse(commands.page(s).runs.first().isStopping)
        commands.stop(id, s)
        commands.receive(CommandMessage.Command(link.last, s, commandRun(id, "sleep 100", CommandRunState.STOPPED, took = 12_000)))
        assertFalse(commands.page(s).runs.first().isStopping)
        assertEquals("Stopped · 0:12", commands.page(s).runs.first().state(0))
        val after = link.sent.size
        commands.stop(id, s)
        assertEquals(after, link.sent.size)
    }

    @Test fun theLastTwentyRunsStay() {
        val commands = commands(listed = (1..20).map { commandRun("$it", "ls", exited, code = 0) })
        commands.receive(CommandMessage.Command(null, s, commandRun("21")))
        assertEquals((2..21).map { "$it" }, commands.page(s).runs.map { it.id })
    }

    // Output

    @Test fun outputComesInPartsOnlyForCardsThatWereOnTheScreen() {
        val commands = commands(listed = listOf(commandRun("old", "ls", exited, code = 0, size = 4)))
        val id = start("cargo test", commands, size = 10)
        assertEquals(emptyList<Int>(), link.reads)
        commands.appeared(id, s)
        assertEquals(MobileCommandOperation.Read(s, id, 0uL), link.sent.last())
        val first = link.last
        commands.appeared(id, s)
        commands.receive(CommandMessage.Command(null, s, commandRun(id, "cargo test", size = 20)))
        assertEquals("one request at a time", listOf(0), link.reads)
        commands.receive(CommandMessage.CommandText(first, id, 0uL, "é漢\n1", 7uL))
        assertEquals(listOf(0, 7), link.reads)
        assertFalse(commands.page(s).runs.last().isRead)
        commands.receive(CommandMessage.CommandText(link.last, id, 7uL, "🦀 5\n", 20uL))
        assertEquals("all of it is here", listOf(0, 7), link.reads)
        assertEquals("é漢\n1🦀 5\n", commands.page(s).runs.last().output.text)
        assertTrue(commands.page(s).runs.last().isRead)
        commands.receive(CommandMessage.CommandText(first, id, 0uL, "again", 5uL))
        assertEquals("an answer counts once", "é漢\n1🦀 5\n", commands.page(s).runs.last().output.text)
        commands.receive(CommandMessage.Command(null, s, commandRun(id, "cargo test", exited, code = 0, size = 24)))
        assertEquals(listOf(0, 7, 20), link.reads)
        assertEquals("nobody looked at the other one", "", commands.page(s).runs.first().output.text)
    }

    @Test fun aPartLeftOutSaysSoInItsPlace() {
        val commands = commands(listed = listOf(commandRun("1", "ls", exited, code = 0, size = 12_308)))
        commands.appeared("1", s)
        commands.receive(CommandMessage.CommandText(link.last, "1", 0uL, "first line\n", 11uL))
        commands.receive(CommandMessage.CommandText(link.last, "1", 12_299uL, "last line", 12_308uL))
        assertEquals("first line\n… 12 KB left out …\nlast line", commands.page(s).runs[0].output.text)
        assertTrue(commands.page(s).runs[0].isRead)
    }

    @Test fun howMuchWasLeftOut() {
        for ((bytes, words) in listOf(1 to "1 byte", 900 to "900 bytes", 12_288 to "12 KB", 1_572_864 to "1.5 MB", 3_145_728 to "3 MB")) {
            val output = MobileCommandOutput().apply { add("a", bytes.toULong(), bytes.toULong() + 1uL) }
            assertEquals("… $words left out …", output.gap)
        }
    }

    @Test fun aNewStatementIsBuiltRightBeforeTheFingerprint() {
        val commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        val read = time
        val first = requireNotNull(commands.question).statement
        assertEquals(read.toULong() to link.run, first.ageMs to first.runId)
        time += 6 * 60_000
        beforeAnswer = { time += 20_000 }
        commands.confirmAsked()
        assertEquals("however long the page was read", listOf(read, read + 6 * 60_000), link.built)
        assertEquals(1, asked.size)
        assertEquals(listOf("statement:make"), link.signed)
        assertNotEquals(first.runId, link.run)
        assertEquals("the new one is sent", listOf(link.run), link.finished)
        assertEquals(link.run, commands.page(s).sent?.id)
        assertTrue(commands.refused(link.last, "stale_target", "confirmed too long ago"))
        assertEquals("That took too long. Run it again.", commands.hint(s, "Genie"))
        assertEquals("make", commands.page(s).draft)
    }

    @Test fun onlyWhatWasReadIsSigned() {
        val others = listOf<(CommandStatement) -> CommandStatement>({ it.copy(account = "other") }, { it.copy(signer = "other") },
            { it.copy(hostId = "other") }, { it.copy(channelId = "other") }, { it.copy(run = it.run?.copy(sessionId = "other")) },
            { it.copy(run = it.run?.copy(processGen = "other")) }, { it.copy(run = it.run?.copy(text = "other")) }, { it.copy(run = null) })
        val commands = commands()
        val count = link.sent.size
        for (other in others) {
            link.says = { it }
            commands.type("make", s)
            commands.askToRun(s)
            link.says = other
            commands.confirmAsked()
            assertNull(commands.question)
            assertFalse(commands.isConfirming)
            assertEquals("The agent was started again. Try again.", commands.hint(s, "Genie"))
        }
        assertTrue(asked.isEmpty())
        assertEquals(count, link.sent.size)

        link.says = { it }
        commands.receive(CommandMessage.Commands(null, false))
        commands.askToTurnOn()
        link.says = { it.copy(hostId = "other") }
        commands.confirmAsked()
        assertTrue(asked.isEmpty())
        assertEquals("the switch has no agent", "The connection was lost. Try again.", commands.switchNote)
    }

    @Test fun otherSpacesBecomeOrdinaryOnes() {
        val commands = commands()
        commands.type("git\u00A0status\u3000-s", s)
        assertTrue(commands.canRun(s))
        assertNull(commands.hint(s, "Genie"))
        commands.askToRun(s)
        assertEquals("git status -s", commands.question?.run?.text)
        assertEquals("in the box too", "git status -s", commands.page(s).draft)
        commands.confirmAsked()
        assertEquals(listOf("statement:git status -s"), link.signed)
    }

    @Test fun theLengthCountsTheCommandsOwnLines() {
        val commands = commands()
        for ((text, length) in listOf("a".repeat(3000) to "1 line. Scroll to read all of it.", "a\nb\n" to "2 lines. Scroll to read all of it.",
            (1..40).joinToString("\n") { "echo $it" } to "40 lines. Scroll to read all of it.")) {
            commands.type(text, s)
            commands.askToRun(s)
            assertEquals(length, commands.question?.length)
            commands.cancelQuestion()
        }
    }

    @Test fun aReadThatBringsNothingIsntAskedAgain() {
        val commands = commands(listed = listOf(commandRun("1", size = 5)))
        commands.appeared("1", s)
        commands.receive(CommandMessage.CommandText(link.last, "1", 0uL, "", 0uL))
        assertEquals(listOf(0), link.reads)
        assertTrue(commands.page(s).runs.single().isRead)
        commands.receive(CommandMessage.Command(null, s, commandRun("1", size = 5)))
        assertEquals("its next event, also of the same size", listOf(0, 0), link.reads)
        commands.receive(CommandMessage.CommandText(link.last, "1", 3uL, "", 3uL))
        assertEquals("an empty text ends it, wherever it stands", listOf(0, 0), link.reads)
        assertEquals(3uL, commands.page(s).runs.single().output.next)
        commands.receive(CommandMessage.Command(null, s, commandRun("1", size = 6)))
        assertEquals(listOf(0, 0, 3), link.reads)
        assertTrue(commands.refused(link.last, "stale_target", null))
        assertEquals(listOf(0, 0, 3), link.reads)
        assertEquals("a read that fails says nothing under the box", "One command runs at a time.", commands.hint(s, "Genie"))
    }

    @Test fun aLongOutputKeepsItsTwoEnds() {
        val output = MobileCommandOutput()
        var at = 0uL
        val line = "漢字🦀 a line of the output that goes on and on\n"
        val part = line.repeat(1000)
        fun size(text: String) = text.toByteArray().size
        repeat(40) { output.add(part, at, at + size(part).toULong()); at += size(part).toULong() }
        assertEquals(at, output.next)
        assertTrue(size(output.head) <= MobileCommandOutput.PART)
        assertTrue(size(output.tail) in MobileCommandOutput.PART..MobileCommandOutput.PART * 2)
        assertEquals("each byte is here or counted", at, (size(output.head) + size(output.tail)).toULong() + output.leftOut)
        assertTrue(output.head.startsWith(line) && output.tail.endsWith(line))
        assertFalse("no character is cut", "?" in String(output.text.toByteArray()))
        assertNotNull(output.gap)

        val whole = MobileCommandOutput()
        val quarter = "a".repeat(65_536)
        for (index in 0uL until 4uL) whole.add(quarter, index * 65_536uL, (index + 1uL) * 65_536uL)
        assertEquals("what the host keeps fits", 262_144, whole.text.length)
        assertNull(whole.gap)

        val almost = MobileCommandOutput()
        for ((text, from) in listOf("a".repeat(131_070) to 0, "bcd" to 131_070, "e" to 131_073))
            almost.add(text, from.toULong(), (from + text.length).toULong())
        assertTrue("in its order, also where the first part is almost full", almost.text.endsWith("aabcde"))
    }

    // The connection

    @Test fun aLostCommandIsFoundAgain() {
        val commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        commands.confirmAsked()
        commands.disconnected()
        assertEquals("Not connected to Genie.", commands.hint(s, "Genie"))
        assertEquals("make", commands.page(s).draft)
        val next = FakeCommandLink("b")
        commands.connected(next, "runtime-1", offered = true, manages = true)
        assertTrue("the host speaks first", next.sent.isEmpty())
        commands.receive(CommandMessage.Commands(null, true))
        commands.disconnected(link)
        assertTrue("the old connection ends late", commands.isReady)
        assertEquals(listOf(MobileCommandOperation.Open(s)), next.sent)
        commands.receive(CommandMessage.CommandRuns(next.last, s, listOf(commandRun(link.run, "make", took = 3000, size = 9))))
        assertEquals("", commands.page(s).draft)
        assertNull(commands.page(s).sent)
        assertEquals(listOf(link.run), commands.page(s).runs.map { it.id })
        assertTrue("nothing is sent twice", next.signed.isEmpty())
    }

    @Test fun aCommandThatIsntInTheListNeverRan() {
        for ((runtime, why) in listOf("runtime-1" to "The connection was lost before this ran.",
            "runtime-2" to "Atem was restarted, so it isn’t known whether this ran.")) {
            val commands = commands()
            val next = FakeCommandLink("b")
            commands.type("make", s)
            commands.askToRun(s)
            commands.confirmAsked()
            commands.disconnected()
            commands.connected(next, runtime, offered = true, manages = true)
            commands.receive(CommandMessage.Commands(null, true))
            assertFalse("not before the list", commands.canRun(s))
            commands.receive(CommandMessage.CommandRuns(next.last, s, emptyList()))
            assertEquals("make", commands.page(s).draft)
            assertEquals(why, commands.hint(s, "Genie"))
            assertTrue(commands.canRun(s))
            assertTrue("it never waits and runs later", next.signed.isEmpty())
        }
    }

    @Test fun aListOnTheSameConnectionDoesntTakeACommandBack() {
        val commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        commands.confirmAsked()
        commands.hide(s)
        assertEquals(MobileCommandOperation.Open(null), link.sent.last())
        commands.show(s)
        commands.receive(CommandMessage.CommandRuns(link.last, s, emptyList()))
        assertNotNull(commands.page(s).sent)
    }

    @Test fun aConnectionLostWhileTheOwnerReadsSendsNothing() {
        val commands = commands()
        val next = FakeCommandLink("b")
        commands.type("make", s)
        commands.askToRun(s)
        beforeAnswer = {
            commands.disconnected()
            commands.connected(next, "runtime-1", offered = true, manages = true)
            commands.receive(CommandMessage.Commands(null, true))
            commands.receive(CommandMessage.CommandRuns(next.last, s, emptyList()))
        }
        commands.confirmAsked()
        assertNull(commands.question)
        assertFalse(commands.isConfirming)
        assertTrue(link.signed.isEmpty() && next.signed.isEmpty())
        assertEquals("make", commands.page(s).draft)
        assertEquals("The connection was lost before this ran.", commands.hint(s, "Genie"))
        assertTrue(commands.canRun(s))
    }

    @Test fun theOutputGoesOnAfterANewConnection() {
        val commands = commands(listed = listOf(commandRun("1", size = 8)))
        val next = FakeCommandLink("b")
        commands.appeared("1", s)
        commands.receive(CommandMessage.CommandText(link.last, "1", 0uL, "1234", 4uL))
        commands.disconnected()
        commands.connected(next, "runtime-1", offered = true, manages = true)
        commands.receive(CommandMessage.Commands(null, true))
        commands.receive(CommandMessage.CommandRuns(next.last, s, listOf(commandRun("1", "ls", exited, code = 0, size = 8))))
        assertEquals(listOf(4), next.reads)
        commands.receive(CommandMessage.CommandText(next.last, "1", 4uL, "5678", 8uL))
        assertEquals("12345678", commands.page(s).runs[0].output.text)
    }

    @Test fun aClosedSessionSaysSoAndKeepsTheText() {
        val commands = commands()
        val next = FakeCommandLink("b")
        commands.type("make", s)
        commands.askToRun(s)
        commands.confirmAsked()
        commands.disconnected()
        commands.connected(next, "runtime-1", offered = true, manages = true)
        commands.receive(CommandMessage.Commands(null, true))
        assertTrue(commands.refused(next.last, "unknown_session", null))
        assertNull(commands.page(s).sent)
        assertEquals("make", commands.page(s).draft)
        commands.type("make all", s)
        assertEquals("This agent has stopped.", commands.hint(s, "Genie"))
        assertFalse(commands.canRun(s))
    }

    @Test fun eachSessionKeepsItsOwnText() {
        val commands = commands()
        commands.type("one", s)
        commands.hide(s)
        commands.show("ses-2")
        assertEquals(listOf(s, null, "ses-2"), link.opens)
        assertEquals("", commands.page("ses-2").draft)
        commands.type("two", "ses-2")
        commands.receive(CommandMessage.CommandRuns(link.last, "ses-2", emptyList()))
        assertTrue(commands.canRun("ses-2"))
        assertFalse(commands.canRun(s))
        assertEquals("one", commands.page(s).draft)
    }

    @Test fun afterSigningOutNothingIsLeft() {
        val commands = commands()
        start("secret", commands)
        commands.type("more", s)
        commands.forget()
        assertNull(commands.on)
        assertTrue(commands.page(s).runs.isEmpty())
        assertEquals("", commands.page(s).draft)
        commands.receive(CommandMessage.Command(null, s, commandRun(link.run, "secret")))
        assertTrue(commands.page(s).runs.isEmpty())
    }

    // From the chat

    /** What went to the sender: the text, the request and what was signed. */
    private val given = mutableListOf<Triple<String, String, CredSigned>>()
    private var takes = true
    /** What the message that is tried again hears. */
    private val refused = mutableListOf<String>()
    private fun chat(text: String, files: Boolean = false, controls: Boolean = true, ready: Boolean = true, hold: () -> Boolean = { false }) =
        MobileSessionCommands.Chat(s, text, "Genie", "Claude", files, controls, ready, { refused += it }, hold) { said, request, signed ->
            takes && given.add(Triple(said, request, signed))
        }

    @Test fun aChatsCommandGoesAsItWasReadAndSigned() {
        val commands = commands()
        val before = link.sent.size
        assertNull(commands.askInChat(chat("!cargo test  --all")))
        val question = requireNotNull(commands.question)
        assertEquals("!cargo test  --all", question.run?.text)
        assertTrue("not before the owner's yes", given.isEmpty() && asked.isEmpty())
        commands.confirmAsked()
        val (text, request, signed) = given.single()
        assertEquals("!cargo test  --all", text)
        assertEquals("chat:!cargo test  --all" to "signature", String(signed.statement) to String(signed.signature))
        assertEquals("the message has the run's ID", link.finished.single(), request)
        assertTrue(MobileHostPairing.uuid(request))
        assertEquals("!cargo test  --all", asked.single().second)
        assertTrue(question.isSent)
        assertNull(question.why)
        assertNull(commands.question)
        assertEquals("nothing for the CMD tab", before, link.sent.size)
        assertEquals("", commands.page(s).draft)

        // The same once more is another one.
        assertNull(commands.askInChat(chat("!cargo test  --all")))
        commands.confirmAsked()
        assertNotEquals(request, given.last().second)
    }

    @Test fun aChatsCommandSaysWhyItCannotGoBeforeAnybodyIsAsked() {
        fun why(commands: MobileSessionCommands, chat: MobileSessionCommands.Chat) =
            commands.askInChat(chat).also { assertNull(commands.question) }
        val commands = commands()
        for ((chat, why) in listOf(
            chat("!ls", controls = false) to "This device can’t control this host.",
            chat("!ls", files = true) to "A ! command can’t have files.",
            chat("!ls\n!pwd") to "A ! command is one line.",
            chat("!") to "Write a command after the !.",
            chat("!  ") to "Write a command after the !.",
            chat("!" + "a".repeat(16_384)) to "This command is too long. It can have up to 16 KB.",
            chat("!ls \u001B[31m") to "This text has hidden control characters, so it can’t run.",
            chat("!ls \u202E") to "This text has hidden characters, so it can’t run.",
            chat("!ls", ready = false) to "A ! command runs only while Claude is ready.",
            chat("!ls\n!pwd", files = true, ready = false) to "A ! command is one line.",
        )) {
            assertEquals(why, why(commands, chat))
            assertEquals(why, refused.last())
        }
        assertEquals("Commands are off on Genie. Switch them on, on the host’s page.", why(commands(on = false), chat("!ls", ready = false)))
        assertEquals("Commands are off on Genie. A manager can switch them on, on the host’s page.",
            why(commands(on = false, manages = false), chat("!ls", files = true)))
        assertEquals("the host hasn't said it yet", "Not connected to Genie.", why(commands(on = null), chat("!ls")))
        commands.connected(link, "runtime-1", offered = false, manages = true)
        assertEquals("This host can’t run commands.", why(commands, chat("!ls")))
        commands.disconnected()
        assertEquals("Not connected to Genie.", why(commands, chat("!ls", controls = false)))
        assertTrue(asked.isEmpty() && given.isEmpty())
    }

    @Test fun takingOverComesBeforeTheQuestion() {
        val commands = commands()
        var held = 0
        assertNull(commands.askInChat(chat("!ls") { held++ == 0 }))
        assertNull("it waits in the chat", commands.question)
        assertNull(commands.askInChat(chat("!ls") { held++ == 0 }))
        assertNotNull("its owner takes over", commands.question)
        assertEquals(2, held)
        commands.cancelQuestion()
        assertNotNull("a command that can't run says why first", commands.askInChat(chat("!ls", ready = false) { held++; true }))
        assertEquals(2, held)
        assertEquals(1, refused.size)
    }

    @Test fun aNewConnectionEndsTheOlderOnesFirst() {
        val commands = commands(on = null)
        val next = FakeCommandLink("b")
        commands.connected(next, "runtime-1", offered = true, manages = true)
        assertTrue(next.isOpened && next.sent.isEmpty())
        assertTrue("commands may be off there", commands.refused("b-opening", "forbidden", "commands are off on this host"))
        val without = FakeCommandLink("c")
        commands.connected(without, "runtime-1", offered = false, manages = true)
        assertFalse(without.isOpened)
    }

    @Test fun whatTheHostTakesForACommandOfTheChat() {
        for (text in listOf("!ls", "!", "!!", " !ls", "\n\t!ls", "\u00a0\u200b !ls", "\u2028!ls", "\ufeff!ls", "\u200e!ls", "\udb40\udc01!ls", "\u2800!ls", "\u3164!ls",
            "\uffa0!ls", "\u115f!ls", "\u1160!ls", "\u034f!ls", "\u17b4!ls", "\u180b!ls", "\ufe0f!ls", "\udb40\udd00!ls", " \u2800\ufe0f\n\u3164!ls"))
            assertTrue(JSONObject.quote(text), MobileSessionCommands.isInChat(text))
        for (text in listOf("", " \u2800\n", "ls", "ls !", "\u2800ls!", "/config", "\\!ls", "\u001b!ls", "\uff01ls", "\u00a1ls"))
            assertFalse(JSONObject.quote(text), MobileSessionCommands.isInChat(text))
    }

    @Test fun otherSpacesInAChatsCommandBecomeOrdinaryOnes() {
        val commands = commands()
        assertNull(commands.askInChat(chat(" !ls\u00A0-la ")))
        commands.confirmAsked()
        assertEquals("!ls -la", given.single().first)
        assertEquals("chat:!ls -la", String(given.single().third.statement))
    }

    @Test fun aNoAndCancelSendNothingFromTheChat() {
        val commands = commands()
        commands.askInChat(chat("!ls"))
        val cancelled = requireNotNull(commands.question)
        commands.cancelQuestion()
        commands.askInChat(chat("!ls"))
        val declined = requireNotNull(commands.question)
        answer = { null }
        commands.confirmAsked()
        for (question in listOf(cancelled, declined)) assertEquals(false to null, question.isSent to question.why)
        assertTrue(given.isEmpty() && refused.isEmpty())
    }

    @Test fun whatEndsAChatsQuestionSaysWhy() {
        fun why(during: Boolean = false, end: (MobileSessionCommands) -> Unit): String? {
            val commands = commands()
            assertNull(commands.askInChat(chat("!ls")))
            val question = requireNotNull(commands.question)
            if (during) { beforeAnswer = { end(commands) }; commands.confirmAsked(); beforeAnswer = {} } else end(commands)
            assertNull(commands.question)
            assertFalse(question.isSent)
            assertNull("the CMD tab says nothing of it", commands.page(s).note)
            assertEquals(question.why, refused.last())
            return question.why
        }
        for (during in listOf(false, true)) {
            assertEquals("The connection was lost before this ran.", why(during) { it.disconnected() })
            assertEquals("Commands are off on this host.", why(during) { it.receive(CommandMessage.Commands(null, false)) })
        }
        takes = false
        assertEquals("This didn’t work. Try again.", why { it.confirmAsked() })
        takes = true
        link.says = { it.copy(run = it.run?.copy(processGen = "another")) }
        val commands = commands()
        commands.askInChat(chat("!ls"))
        link.says = { it }
        val question = requireNotNull(commands.question)
        commands.confirmAsked()
        assertEquals("The agent was started again. Try again.", question.why)
        assertTrue(given.isEmpty())
    }

    @Test fun whyAChatsCommandDidNotRun() {
        for ((detail, words) in listOf(
            null to "The connection was lost before this ran.",
            "commands are off on this host" to "Commands are off on this host.",
            "a ! command needs all five permissions" to "This needs all five permissions.",
            "a ! command needs its confirmation" to "This needs your confirmation. Try again.",
            "a ! command starts with the !" to "A ! command starts with the !.",
            "a ! command is empty" to "Write a command after the !.",
            "a command is one line" to "A ! command is one line.",
            "a ! command takes no files" to "A ! command can’t have files.",
            "a ! command never waits" to "A ! command never waits. Try again.",
            "the agent is busy; wait for the current turn to finish" to "The agent is working. Try again when it is ready.",
            "a task is running; send when it ends" to "A task is running. Try again when it ends.",
            "an approval is waiting; answer it, then send" to "An approval comes first. Answer it, then try again.",
            "the agent is asking a question in the terminal; answer it there, then send" to
                "A question in the terminal comes first. Answer it there, then try again.",
            "a menu is open in the agent; close it, then send" to "The agent has a menu open. Close it, then try again.",
            "the terminal has unsent input; finish or clear it there" to
                "Text is typed in the terminal. Send or clear it there, then try again.",
            "other messages wait" to "Other messages wait. Try again when the agent has them.",
            "busy" to "A ! command runs only while the agent is ready.",
            "confirmed too long ago" to "That took too long. Run it again.",
            "the signature doesn't fit" to "The signature didn’t fit. Try again.",
            "session_closed" to "This agent has stopped.",
            "anything else" to "This didn’t work. Try again.",
        )) assertEquals(words, MobileSessionCommands.reasonInChat(detail))
    }

    // Words

    @Test fun theSystemsWindowGetsTheStart() {
        val commands = commands()
        fun start(text: String): String {
            commands.type(text, s)
            commands.askToRun(s)
            return requireNotNull(commands.question).start.also { commands.cancelQuestion() }
        }
        assertEquals("npm run build", start("npm run build"))
        assertEquals("cd web && npm test", start("cd web &&\n\tnpm test\n"))
        assertEquals("a".repeat(60), start("a".repeat(60)))
        assertEquals("a".repeat(60) + "…", start("a".repeat(61)))
        assertEquals("🦀".repeat(60) + "…", start("🦀".repeat(61)))
    }

    @Test fun whatGoesToTheAgent() {
        val commands = commands(listed = listOf(commandRun("1", "git status --short", exited, code = 0, size = 21), commandRun("2", "true", exited, code = 0),
            commandRun("3", "yes", CommandRunState.STOPPED, size = 32_768)))
        for (id in listOf("1", "2", "3")) commands.appeared(id, s)
        val first = link.sent.size
        commands.receive(CommandMessage.CommandText("a-${first - 1}", "1", 0uL, " M src/sign-in.ts\n?? \n", 21uL))
        commands.receive(CommandMessage.CommandText("a-$first", "3", 0uL, "y\n".repeat(16_384), 32_768uL))
        val runs = commands.page(s).runs
        fun message(run: Int, before: String) = MobileSessionCommands.message(runs[run], before)
        assertEquals("$ git status --short\n M src/sign-in.ts\n?? \n\nWhy?" to null, message(0, "Why?"))
        assertEquals("$ true\n\n", message(1, "").first)
        val long = message(2, "Why?")
        assertEquals("$ yes\n\nWhy?", long.first)
        assertEquals(32_768, long.second?.length)
        assertNull(message(0, "a".repeat(32_768 - 45)).second)
        assertNotNull("together with what is typed", message(0, "a".repeat(32_768)).second)
    }
}

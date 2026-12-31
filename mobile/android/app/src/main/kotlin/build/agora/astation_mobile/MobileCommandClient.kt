package build.agora.astation_mobile

import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

// STAND-IN for the client's `host.commands` (session-v1 §R9.19), with the client's own names. The pinned client doesn't
// have them yet, so nothing here reaches a host: with the first one that does, this whole file goes, and its names are
// imported from the client instead. The twin of the Mac's and the iPhone's `RemoteCommandClient.swift`.

internal interface CommandRequestInterface {
    /** What is signed and what runs. */
    fun statement(): CommandStatement
    fun signRequest(): SignRequest
    fun statementBytes(): ByteArray
    fun finish(signature: ByteArray): CredSigned
}

/** Without [run] it turns the switch on. [ageMs]: how long after the welcome it was made. */
internal data class CommandStatement(val account: String, val signer: String, val hostId: String, val channelId: String,
    val ageMs: ULong, val runId: String, val run: CommandRunStatement?)

internal data class CommandRunStatement(val sessionId: String, val processGen: String, val text: String)

internal enum class CommandTextProblem { EMPTY, TOO_LONG, CONTROL_CHARACTER, HIDDEN_CHARACTER, OTHER_SPACE, BLANK_AFTER_BACKSLASH }

internal sealed class CommandMessage {
    data class Commands(val re: String?, val on: Boolean) : CommandMessage()
    data class Command(val re: String?, val sessionId: String, val run: CommandRun) : CommandMessage()
    data class CommandRuns(val re: String, val sessionId: String?, val runs: List<CommandRun>) : CommandMessage()
    data class CommandText(val re: String, val runId: String, val from: ULong, val text: String, val next: ULong) : CommandMessage()
}

internal enum class CommandRunState { RUNNING, EXITED, STOPPED, TIMED_OUT, FAILED }

internal data class CommandRun(val runId: String, val deviceId: String, val text: String, val startedAt: ULong, val endedAt: ULong?,
    val elapsedMs: ULong, val state: CommandRunState, val exitCode: UByte?, val size: ULong)

/** The first that applies. The client's own check decides again when the request is built. */
internal fun commandTextProblem(text: String): CommandTextProblem? = when {
    text.isEmpty() -> CommandTextProblem.EMPTY
    text.toByteArray().size > 16_384 -> CommandTextProblem.TOO_LONG
    text.any { it.isISOControl() && it != '\n' && it != '\t' } -> CommandTextProblem.CONTROL_CHARACTER
    hasHidden(text.codePoints().toArray()) -> CommandTextProblem.HIDDEN_CHARACTER
    text.any { it != ' ' && Character.getType(it) == Character.SPACE_SEPARATOR.toInt() } -> CommandTextProblem.OTHER_SPACE
    Regex("""\\[ \t]+\n""").containsMatchIn(text) -> CommandTextProblem.BLANK_AFTER_BACKSLASH
    else -> null
}

private fun hasHidden(text: IntArray) = text.indices.any { at ->
    when (Character.getType(text[at]).toByte()) {
        Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR -> true
        // An emoji and some scripts' words have a joiner inside.
        Character.FORMAT -> text[at] !in 0x200C..0x200D || !isInWord(text.getOrNull(at - 1)) || !isInWord(text.getOrNull(at + 1))
        else -> false
    }
}

private fun isInWord(character: Int?) = character != null && (Character.isAlphabetic(character) || when (Character.getType(character).toByte()) {
    Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK -> true
    Character.OTHER_SYMBOL, Character.MODIFIER_SYMBOL -> character >= 0x80
    else -> false
})

internal fun commandMessageRead(messageJson: String): CommandMessage = throw notInTheClientYet()

internal val SigningPurpose.Companion.COMMAND get() = SigningPurpose.HOST_LOCK

internal fun ClientConnection.commandsOnRequest(log: MembershipLog, nowMs: ULong): CommandRequestInterface = throw notInTheClientYet()
internal fun ClientConnection.commandRunRequest(log: MembershipLog, sessionId: String, text: String, nowMs: ULong): CommandRequestInterface =
    throw notInTheClientYet()
internal fun ClientConnection.sendCommandsSet(on: CredSigned?, nowMs: ULong): Outgoing = throw notInTheClientYet()
internal fun ClientConnection.sendCommandOpen(sessionId: String?, nowMs: ULong): Outgoing = throw notInTheClientYet()
internal fun ClientConnection.sendCommandRun(command: CredSigned, nowMs: ULong): Outgoing = throw notInTheClientYet()
internal fun ClientConnection.sendCommandStop(sessionId: String, runId: String, nowMs: ULong): Outgoing = throw notInTheClientYet()
internal fun ClientConnection.sendCommandRead(sessionId: String, runId: String, from: ULong, nowMs: ULong): Outgoing = throw notInTheClientYet()

private fun notInTheClientYet() = AtemException.Request("host feature not available")

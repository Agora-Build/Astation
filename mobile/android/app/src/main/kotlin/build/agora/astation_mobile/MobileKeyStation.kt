package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import java.io.IOException
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyModeKind
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.keyStateParse
import uniffi.atem_client_ffi.keyStateToJson

/** What the Station did with a manager's v2 account state. Only [Stored] moved its encryption replica. */
internal sealed class MobileKeyStateStore {
    data object Stored : MobileKeyStateStore()
    /** An `enabling` for a kid this signer or the account is already `on` for (409 `account_state_superseded`). */
    data object Superseded : MobileKeyStateStore()
    /**
     * The replica can't move to it yet (409 `migration_incomplete`: fields still sealed under an older kid, or
     * `migration_not_started`): no host gets an `on` meanwhile; try again later.
     */
    data class NotYet(val code: String) : MobileKeyStateStore()
    /** The Station's list moved under the state (409 `account_state_changed`): read the list again, then try again. */
    data object ListChanged : MobileKeyStateStore()
}

/**
 * The Station's copies of each manager's `atem-account-state-v2` (K rotation v2), at
 * `/logs/{genesis}/account-states/{signer}`: at most one `enabling` (while its kid is current) and the newest `on`
 * (while its kid is listed), each `{"statement","signature"}` in standard base64. Storing one moves the Station's
 * encryption replica in the same transaction. Every Station call of K rotation v2's states goes through here.
 */
internal interface MobileKeyStation {
    /** The signer's kept states, `enabling` first; empty when it keeps none. The caller verifies each against its own list. */
    suspend fun keyStates(genesis: String, signer: String): List<KeySignedState>
    /**
     * Stores the signer's own state. Throws for a state the Station finds malformed (400 `invalid_account_state`).
     * [leaveObsolete]: the owner chose to leave rows no host could move behind, so an `on` finishes with fields still
     * under older kids (`?leave_obsolete=true`) instead of waiting for them.
     */
    suspend fun storeKeyState(state: KeySignedState, genesis: String, signer: String, leaveObsolete: Boolean = false): MobileKeyStateStore
}

internal object MobileKeyStateWire {
    const val MAXIMUM_FIELD = 1024
    const val MAXIMUM_BODY = 4096

    private fun invalid() = IOException("The Station's account state is invalid.")

    /** The spec's wire: exactly `statement` and `signature`, standard base64 with canonical padding. */
    fun parse(value: Any?): KeySignedState {
        if (value !is JSONObject || value.fieldNames() != setOf("statement", "signature")) throw invalid()
        return KeySignedState(decode(value.opt("statement")), decode(value.opt("signature")))
    }

    /** The Station's `{"enabling"?, "on"?}` answer, `enabling` first. [mode] reads a statement's mode. */
    fun parseKept(text: String, mode: (ByteArray) -> KeyModeKind? = { try { keyStateParse(it).mode } catch (_: Exception) { null } }):
        List<KeySignedState> {
        val value = try { JSONObject(text) } catch (_: Exception) { throw invalid() }
        if (value.length() == 0 || !setOf("enabling", "on").containsAll(value.fieldNames())) throw invalid()
        return listOf("enabling" to KeyModeKind.ENABLING, "on" to KeyModeKind.ON).mapNotNull { (name, expected) ->
            if (!value.has(name)) return@mapNotNull null
            parse(value.get(name)).also { if (mode(it.statement) != expected) throw invalid() }
        }
    }

    fun json(state: KeySignedState): String {
        val body = keyStateToJson(state)
        if (body.toByteArray(Charsets.UTF_8).size > MAXIMUM_BODY) throw invalid()
        return body
    }

    fun same(left: KeySignedState, right: KeySignedState) =
        left.statement.contentEquals(right.statement) && left.signature.contentEquals(right.signature)

    /** A 409 code of a PUT, or null for one that isn't K rotation v2's. */
    fun refusal(code: String): MobileKeyStateStore? = when (code) {
        "account_state_superseded" -> MobileKeyStateStore.Superseded
        "migration_incomplete", "migration_not_started" -> MobileKeyStateStore.NotYet(code)
        "account_state_changed" -> MobileKeyStateStore.ListChanged
        else -> null
    }

    private fun decode(value: Any?): ByteArray {
        val text = value as? String ?: throw invalid()
        val bytes = try { Base64.decode(text, Base64.NO_WRAP) } catch (_: IllegalArgumentException) { throw invalid() }
        if (bytes.size !in 1..MAXIMUM_FIELD || Base64.encodeToString(bytes, Base64.NO_WRAP) != text) throw invalid()
        return bytes
    }
}

private fun JSONObject.fieldNames(): Set<String> = keys().asSequence().toSet()

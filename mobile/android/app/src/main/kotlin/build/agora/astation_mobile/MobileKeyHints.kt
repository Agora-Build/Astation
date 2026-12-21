package build.agora.astation_mobile

import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.HintOffer
import uniffi.atem_client_ffi.KeyHintStateInfo
import uniffi.atem_client_ffi.KeyNeedKind
import uniffi.atem_client_ffi.KeyNeedRef
import uniffi.atem_client_ffi.KeyReason
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PushHintBook
import uniffi.atem_client_ffi.PushVerifier
import uniffi.atem_client_ffi.verifyKeyHint

/**
 * Verified `key_needed` hints for this custodian (session-v1 R9.9, K rotation v2), deduplicated by the core's book,
 * as native-remote's RemoteKeyHints. An open one says which kid the host needs and what for; answer it on a channel
 * with `key_get`, then `key_put`. A need's resolved hint dominates its opens whatever order they arrive in.
 */
internal class MobileKeyHints(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    sealed class Event {
        data class Open(val ref: KeyNeedRef, val kid: String, val need: KeyNeedKind, val expiresAt: ULong) : Event()
        /** The need ended: `applied` (what it asked for arrived) or `ended`. */
        data class Resolved(val ref: KeyNeedRef, val reason: KeyReason) : Event()
    }

    /** A verified open hint for this device whose sealed part didn't open; its next copy tries again. */
    class OpenFailed(val ref: KeyNeedRef, cause: Exception) : Exception(cause.message, cause)

    private val book = PushHintBook()
    /** Accepted opens whose sealed part didn't open yet, by `need_id`, until the hint expires. */
    private val unopened = mutableMapOf<String, ULong>()

    /** Null for a repeat, an open after its resolved hint, or an open for another device. */
    fun receive(json: String, log: MembershipLog, now: ULong): Event? {
        val hint = verifyKeyHint(json, log, now, PushVerifier.CLIENT)
        book.prune(now)
        unopened.entries.removeAll { it.value + 300_000uL <= now }
        val offer = book.offerKey(hint)
        val ref = hint.need()
        return when (val state = hint.state()) {
            is KeyHintStateInfo.Open -> {
                if (state.deviceId != device || !(offer == HintOffer.ACCEPTED || (offer == HintOffer.IDEMPOTENT && ref.needId in unopened))) {
                    return null
                }
                val plain = try { hint.open(provider, encKeyId, device) }
                catch (error: Exception) {
                    unopened[ref.needId] = hint.expiresAt()
                    throw OpenFailed(ref, error)
                }
                unopened.remove(ref.needId)
                Event.Open(ref, plain.kid, plain.need, hint.expiresAt())
            }
            is KeyHintStateInfo.Resolved -> {
                unopened.remove(ref.needId)
                if (offer == HintOffer.ACCEPTED) Event.Resolved(ref, state.reason) else null
            }
        }
    }

    fun isResolved(ref: KeyNeedRef): Boolean = try { book.isKeyResolved(ref) } catch (_: Exception) { false }
}

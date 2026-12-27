package build.agora.astation_mobile

import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.HintOffer
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PushHintBook
import uniffi.atem_client_ffi.PushVerifier
import uniffi.atem_client_ffi.encKid
import uniffi.atem_client_ffi.verifyAstationMessageHint

/**
 * What a verified `astation_message` hint (Atem messages.md §4.3) said: an agent's message to the people in Astation.
 * [fromSession] is null from the owner's terminal; [text] is the start of the message's text, at most 256 bytes,
 * perhaps empty. A nudge only: the activity list and `message_query` stay the authority. The Station serves a hint
 * until it is stale, so the same message comes again after a restart or a new custody session: whoever shows it keeps
 * one per [messageId].
 */
internal data class MobileAstationMessage(val account: String, val host: String, val generation: ULong, val messageId: String,
    val fromSession: String?, val text: String, val createdAt: ULong)

/**
 * A manager's message hints, as the Station serves them while the app is open, as native-remote's RemoteAstationMessages:
 * each verified against the list for this device, which must still hold `manage`, then opened with its `enc_key`.
 * A message has one hint: nothing follows or replaces it.
 */
internal class MobileAstationMessages(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    private val book = PushHintBook()

    /** Null for a repeat. */
    fun receive(json: String, log: MembershipLog, now: ULong): MobileAstationMessage? {
        val member = log.member(device)
        val encKey = member?.encKey
        check(member != null && member.kind == "native" && member.status == MemberStatusKind.ACTIVE && "manage" in member.roles &&
            encKey != null)
        val hint = verifyAstationMessageHint(json, log, now, PushVerifier.CLIENT)
        require(hint.deviceId() == device && encKid(encKey) == hint.encKid())
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        val message = hint.open(provider, encKeyId, device)
        book.prune(now)
        if (book.offerAstationMessage(hint) != HintOffer.ACCEPTED) return null
        val about = hint.hint()
        return MobileAstationMessage(about.accountId, about.hostId, about.hostTrustGen, message.messageId, message.fromSession,
            message.text, hint.createdAt())
    }
}

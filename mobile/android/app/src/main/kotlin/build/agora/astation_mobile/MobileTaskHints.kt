package build.agora.astation_mobile

import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.HintContent
import uniffi.atem_client_ffi.HintOffer
import uniffi.atem_client_ffi.HintStateInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PushHintBook
import uniffi.atem_client_ffi.PushVerifier
import uniffi.atem_client_ffi.encKid
import uniffi.atem_client_ffi.verifyPushHint

/** The task a verified `task_status` hint is about. A nudge only: what it says of the task isn't kept, `work_query` answers. */
internal data class MobileTaskHint(val host: String, val generation: ULong, val task: String)

/**
 * A task sender's hints, as the Station serves them while the app is open, as native-remote's RemoteTaskHints: each
 * verified against the list for this device, which must still hold `control`, then opened with its `enc_key`.
 */
internal class MobileTaskHints(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    private val book = PushHintBook()

    /** Null for a repeat, or a task's earlier hint after a later one. */
    fun receive(json: String, log: MembershipLog, now: ULong): MobileTaskHint? {
        val member = log.member(device)
        val encKey = member?.encKey
        check(member != null && member.kind == "native" && member.status == MemberStatusKind.ACTIVE && "control" in member.roles &&
            encKey != null)
        val hint = verifyPushHint(json, log, now, PushVerifier.CLIENT)
        val state = hint.state()
        require(state is HintStateInfo.TaskStatus && state.deviceId == device && encKid(encKey) == state.encKid)
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        val content = hint.open(provider, encKeyId, device)
        require(content is HintContent.TaskStatus)
        book.prune(now)
        if (book.offer(hint) != HintOffer.ACCEPTED) return null
        val about = hint.task()
        return MobileTaskHint(about.hostId, about.hostTrustGen, content.taskId)
    }
}

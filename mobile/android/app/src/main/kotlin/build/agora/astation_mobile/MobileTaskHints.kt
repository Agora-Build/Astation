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

/** What a verified `task_status` hint (Atem #297) said about one of this phone's own tasks. A nudge only:
 * `work_query` stays the authority on the task. [state] is never `outcome_unknown`; [detail] is plain text. */
internal data class MobileTaskHint(val account: String, val host: String, val trust: ULong, val taskId: String,
    val state: String, val detail: String, val createdAt: ULong)

/** A task sender's hints as the Station serves them while the app is open: each verified against the list for this
 * device, which must still hold `control`, then opened with its `enc_key`. A task's later hint wins in any order. */
internal class MobileTaskHints(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    private val book = PushHintBook()

    /** Null for a repeat or a task's earlier hint after a later one. */
    fun receive(json: String, log: MembershipLog, now: ULong): MobileTaskHint? {
        val member = log.member(device)
        val encKey = member?.encKey
        check(member != null && member.kind == "native" && member.status == MemberStatusKind.ACTIVE &&
            "control" in member.roles && encKey != null)
        val hint = verifyPushHint(json, log, now, PushVerifier.CLIENT)
        val state = hint.state()
        require(state is HintStateInfo.TaskStatus && state.deviceId == device && state.encKid == encKid(encKey))
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        val content = hint.open(provider, encKeyId, device)
        require(content is HintContent.TaskStatus)
        book.prune(now)
        if (book.offer(hint) != HintOffer.ACCEPTED) return null
        val task = hint.task()
        return MobileTaskHint(task.accountId, task.hostId, task.hostTrustGen, content.taskId, content.state, content.detail,
            hint.createdAt())
    }
}

/** The latest hint per task for the Recent tasks list, newest 64 kept. */
internal class MobileTaskHintBoard {
    private val hints = linkedMapOf<String, MobileTaskHint>()

    @Synchronized fun put(hint: MobileTaskHint) {
        val earlier = hints[hint.taskId]
        if (earlier != null && earlier.createdAt >= hint.createdAt) return
        hints.remove(hint.taskId)
        hints[hint.taskId] = hint
        while (hints.size > 64) hints.remove(hints.keys.first())
    }

    @Synchronized fun latest(account: String, host: String, trust: ULong, taskId: String): MobileTaskHint? =
        hints[taskId]?.takeIf { it.account == account && it.host == host && it.trust == trust }
}

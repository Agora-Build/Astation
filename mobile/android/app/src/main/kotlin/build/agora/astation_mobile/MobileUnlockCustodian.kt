package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CheckedUnlockRequest
import uniffi.atem_client_ffi.CustodyStanding
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.UnlockConfirmation
import uniffi.atem_client_ffi.UnlockDenied
import uniffi.atem_client_ffi.UnlockDeniedCode
import uniffi.atem_client_ffi.UnlockGrantRequest
import uniffi.atem_client_ffi.UnlockGrantWire
import uniffi.atem_client_ffi.UnlockOutcome
import uniffi.atem_client_ffi.UnlockReleaseAlarm
import uniffi.atem_client_ffi.UnlockStaleKey
import uniffi.atem_client_ffi.UnlockVerdict
import uniffi.atem_client_ffi.custodyStanding
import uniffi.atem_client_ffi.unlockRequestParse

/**
 * A custodian's unlocks (e2e-encryption.md "Unlock requests: the carrier"), as native-remote's
 * RemoteUnlockCustodian: one prompt per `unlock_id`, however many paths carry it, and any number of
 * hosts at once. Confined to the main thread.
 */
internal class MobileUnlockCustodian(private val custodian: MobileCustodian, private val env: Environment,
    private val scope: CoroutineScope) {
    /** Where an unlock arrived and where its answer goes. */
    sealed class Path {
        /** The paired host's home link (`unlockRequest`). */
        data class Link(val id: String) : Path()
        /** The r9 `host.unlock` ops on this phone's channel to the host. */
        data class Channel(val host: String) : Path()
    }

    sealed class Decision {
        data class Approve(val confirmed: List<UnlockConfirmation>) : Decision()
        object Deny : Decision()
        /** `owner_denied` with `revoked`, then `remove_host`. */
        object DenyAndRevoke : Decision()
    }

    data class Prompt(val unlockId: String, val hostId: String, val bootId: String, val requestTime: ULong,
        val copyCreatedAt: ULong, val lastRelease: ULong?, val staleKey: UnlockStaleKey?, val confirmations: List<UnlockConfirmation>)

    sealed class Notice {
        data class ReleaseAlarm(val alarm: UnlockReleaseAlarm) : Notice()
        /** A signed copy that doesn't open: a host bug, or someone holding its channel key. */
        data class HostCopyUnreadable(val host: String, val code: String) : Notice()
        /** The host refused the key this custodian sent; the unlock stays open. */
        data class GrantRefused(val host: String) : Notice()
        /** The checks keep failing (the Station, the list or the key store); they run again until the request expires. */
        data class CheckFailing(val host: String, val reason: String) : Notice()
        data class Failed(val host: String, val reason: String) : Notice()
    }

    interface Environment {
        suspend fun log(): MembershipLog
        suspend fun refreshLog(): MembershipLog
        suspend fun fetchCopy(host: String): String?
        /** The custodian's `auth_key` id. */
        val keyId: String
        /** Runs [block] with this device's keys at hand (Android opens its identity per operation). */
        suspend fun <T> withKeys(block: () -> T): T
        /** `sign_unlock_grant` through the platform provider, after the owner's confirmations; inside [withKeys]. */
        fun sign(request: UnlockGrantRequest, confirmed: List<UnlockConfirmation>, log: MembershipLog): UnlockGrantWire
        fun present(prompt: Prompt, decide: (Decision) -> Unit): () -> Unit
        fun send(path: Path, unlockId: String, body: UnlockAnswerBody)
        fun revoke(host: String, generation: ULong)
        /** [host] opened its storage with the key this custodian sent. */
        fun accepted(host: String) {}
        fun notify(notice: Notice)
        fun after(delayMs: Long, work: () -> Unit)
        /** A monotonic clock, ms. */
        fun elapsed(): Long
    }

    private sealed class Phase {
        object Checking : Phase()
        object Retrying : Phase()
        class Prompting(val cancel: () -> Unit) : Phase()
        class Answered(val body: UnlockAnswerBody) : Phase()
        object Closed : Phase()
    }

    private class Unlock(val id: String, val statement: ByteArray, val signature: ByteArray, path: Path) {
        val paths = mutableSetOf(path)
        var phase: Phase = Phase.Checking
        /** The prompt's copy; its storage key is already wiped, the grant holds it. */
        var held: MobileCustodian.Held? = null
        var grant: UnlockGrantRequest? = null
        /** The host the statement names; null when it doesn't parse. */
        val host = try { unlockRequestParse(statement).deviceId } catch (_: Exception) { null }
        var failures = 0
        var finishedAt = Long.MAX_VALUE
        val isOpen get() = phase !is Phase.Answered && phase !is Phase.Closed
    }

    private val unlocks = mutableMapOf<String, Unlock>()
    private val listFetchedAt = mutableMapOf<String, Long>()

    fun isPrompting(unlockId: String) = unlocks[unlockId]?.phase is Phase.Prompting
    fun knows(unlockId: String) = unlockId in unlocks
    fun host(unlockId: String) = unlocks[unlockId]?.host
    /** An unlock of [host] waits for this custodian's answer. */
    fun isOpen(host: String) = unlocks.values.any { it.host == host && it.isOpen }

    /** A host's request, on either path. A second path joins the first prompt; a resend after the answer gets the same answer. */
    fun request(unlockId: String, statement: ByteArray, signature: ByteArray, path: Path) {
        if (!uuid(unlockId)) return
        unlocks[unlockId]?.let { unlock ->
            if (!unlock.statement.contentEquals(statement) || !unlock.signature.contentEquals(signature)) return
            unlock.paths += path
            when (val phase = unlock.phase) {
                is Phase.Answered -> env.send(path, unlockId, phase.body)
                Phase.Retrying -> recheck(unlock)
                else -> {}
            }
            return
        }
        if (unlocks.values.count { it.isOpen && path in it.paths } >= MAXIMUM_OPEN_PER_PATH) return
        if (unlocks.size >= MAXIMUM_KEPT) {
            unlocks.values.filterNot { it.isOpen }.sortedBy { it.finishedAt }.take(unlocks.size - MAXIMUM_KEPT + 1)
                .forEach { unlocks.remove(it.id) }
            if (unlocks.size >= MAXIMUM_KEPT) return
        }
        val unlock = Unlock(unlockId, statement, signature, path)
        unlocks[unlockId] = unlock
        env.after(WINDOW_MS) { if (unlocks[unlockId] === unlock) close(unlock) }
        scope.launch { check(unlock) }
    }

    /** The host's resolved hint, or its `ended`: close the prompt. */
    fun resolved(unlockId: String) { unlocks[unlockId]?.let(::close) }

    /** The account, list or device changed: every open prompt closes unanswered. */
    fun closeAll() { unlocks.values.toList().forEach(::close) }

    /** A path closed. An unlock no path can answer stops prompting and is forgotten, so the host's resend on a
     * new path starts it again. */
    fun pathLost(path: Path) {
        for (unlock in unlocks.values.toList()) {
            if (unlock.paths.remove(path) && unlock.paths.isEmpty() && unlock.isOpen) {
                close(unlock)
                unlocks.remove(unlock.id)
            }
        }
    }

    /** The `unlock_result` on [host]'s channel: only that host's own unlock. */
    fun result(unlockId: String, outcome: UnlockOutcome, host: String) {
        val unlock = unlocks[unlockId]?.takeIf { it.host == host } ?: return
        when (outcome) {
            UnlockOutcome.REFUSED -> env.notify(Notice.GrantRefused(host))
            UnlockOutcome.ENDED -> close(unlock)
            // An accepted denial opened nothing.
            UnlockOutcome.ACCEPTED -> if ((unlock.phase as? Phase.Answered)?.body is UnlockAnswerBody.Grant) env.accepted(host)
            UnlockOutcome.RECORDED -> {}
        }
    }

    private suspend fun check(unlock: Unlock) {
        var held: MobileCustodian.Held? = null
        try {
            var log = env.log()
            val host = unlock.host
            if (host != null && log.frozen() == null && custodyStanding(log, custodian.device) == CustodyStanding.CUSTODIAN) {
                read(host, log).let { held = it.first; log = it.second }
            }
            if (!isChecking(unlock)) return
            // The checks, the clock and the grant's seal use no key: nothing here waits on the identity.
            when (val checked = custodian.check(unlock.statement, unlock.signature, held, log)) {
                is MobileCustodian.Check.Deny -> answer(unlock, UnlockAnswerBody.Denied(checked.denied))
                is MobileCustodian.Check.Prompt -> try { prompt(unlock, checked.checked, held, log) } finally { checked.checked.destroy() }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: AtemException) {
            // The core refused without an answer: checking again decides the same.
            if (!isChecking(unlock)) return
            env.notify(Notice.Failed(unlock.host ?: "", error.message ?: "The unlock check failed."))
            close(unlock)
        } catch (error: Exception) {
            if (!isChecking(unlock)) return
            retry(unlock, error)
        } finally { held?.wipe() }
    }

    private fun prompt(unlock: Unlock, checked: CheckedUnlockRequest, held: MobileCustodian.Held?, log: MembershipLog) {
        if (held == null) return close(unlock)
        val grant = try { UnlockGrantRequest(log, checked, held.storageKey, custodian.now(), env.keyId) }
            catch (error: AtemException.Custody) { return answer(unlock, UnlockAnswerBody.Denied(error.denied ?: throw error)) }
        if (!isChecking(unlock)) return grant.destroy()
        val request = checked.request()
        unlock.grant = grant
        unlock.held = held
        val cancel = env.present(Prompt(unlock.id, request.deviceId, request.bootId, request.time, checked.held().rotation.createdAt,
            custodian.lastRelease(request.deviceId), (checked.verdict() as? UnlockVerdict.StaleKeyPrompt)?.staleKey,
            checked.confirmations())) { decide(unlock, it) }
        if (isChecking(unlock)) unlock.phase = Phase.Prompting(cancel) else cancel()
    }

    /** A check that failed on the Station, the list or the key store runs again: at once on the host's next request,
     * else after a backoff, until the window closes the unlock. A lasting failure is shown once. */
    private fun retry(unlock: Unlock, error: Exception) {
        unlock.phase = Phase.Retrying
        unlock.failures += 1
        if (unlock.failures == FAILURES_BEFORE_NOTICE) {
            env.notify(Notice.CheckFailing(unlock.host ?: "", error.message ?: "The unlock check failed."))
        }
        env.after(retryDelayMs(unlock.failures)) { recheck(unlock) }
    }

    private fun recheck(unlock: Unlock) {
        if (unlocks[unlock.id] !== unlock || unlock.phase != Phase.Retrying) return
        unlock.phase = Phase.Checking
        scope.launch { check(unlock) }
    }

    /**
     * Reads the copy now, fetching the list once a minute per host when the copy is ahead of it. With no copy of its own
     * at the Station, a promoted custodian answers from the copy a manager handoff bridged.
     */
    private suspend fun read(host: String, start: MembershipLog): Pair<MobileCustodian.Held?, MembershipLog> {
        var log = start
        repeat(2) { attempt ->
            val copy = env.fetchCopy(host) ?: return env.withKeys { custodian.bridged(host) } to log
            when (val read = env.withKeys { custodian.read(copy, log) }) {
                is MobileCustodian.Read.Held -> {
                    read.alarm?.let { env.notify(Notice.ReleaseAlarm(it)) }
                    return read.held to log
                }
                is MobileCustodian.Read.Fallback -> {
                    if (read.hostFault) env.notify(Notice.HostCopyUnreadable(host, read.code))
                    return read.held to log
                }
                is MobileCustodian.Read.Refused -> return null to log
                MobileCustodian.Read.ListBehind -> {
                    val fetched = listFetchedAt[host]
                    if (attempt != 0 || (fetched != null && env.elapsed() - fetched < 60_000)) return null to log
                    log = env.refreshLog()
                    listFetchedAt[host] = env.elapsed()
                }
            }
        }
        return null to log
    }

    private fun decide(unlock: Unlock, decision: Decision) {
        if (unlock.phase !is Phase.Prompting) return
        unlock.phase = Phase.Checking
        val held = unlock.held
        when (decision) {
            Decision.Deny -> answer(unlock, UnlockAnswerBody.Denied(UnlockDenied(UnlockDeniedCode.OWNER_DENIED,
                "The owner denied this unlock.", null, null)))
            Decision.DenyAndRevoke -> {
                answer(unlock, UnlockAnswerBody.Denied(UnlockDenied(UnlockDeniedCode.OWNER_DENIED,
                    "The owner denied this unlock and is removing the host.", true, null)))
                held?.body?.rotation?.let { env.revoke(it.hostId, it.hostTrustGen) }
            }
            is Decision.Approve -> {
                // The signing below owns the grant now: an unlock that closes meanwhile can't destroy it mid-use.
                val grant = unlock.grant
                unlock.grant = null
                if (grant == null || held == null) { grant?.destroy(); close(unlock); return }
                val host = held.body.rotation.hostId
                scope.launch {
                    try {
                        val log = env.log()
                        // An unlock that closed while the identity was busy releases and logs nothing.
                        val wire = env.withKeys {
                            if (!isChecking(unlock)) null else env.sign(grant, decision.confirmed, log).also { custodian.released(held) }
                        }
                        if (wire != null && isChecking(unlock)) answer(unlock, UnlockAnswerBody.Grant(wire))
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (error: AtemException.Custody) {
                        if (!isChecking(unlock)) return@launch
                        val denied = error.denied
                        if (denied != null) answer(unlock, UnlockAnswerBody.Denied(denied))
                        else {
                            // `cancelled` answers nothing: the unlock stays open for the other custodians.
                            if (error.code != "cancelled") env.notify(Notice.Failed(host, error.code))
                            close(unlock)
                        }
                    } catch (error: Exception) {
                        if (!isChecking(unlock)) return@launch
                        env.notify(Notice.Failed(host, error.message ?: "The grant could not be signed."))
                        close(unlock)
                    } finally { grant.destroy() }
                }
            }
        }
    }

    private fun answer(unlock: Unlock, body: UnlockAnswerBody) {
        (unlock.phase as? Phase.Prompting)?.cancel?.invoke()
        unlock.phase = Phase.Answered(body)
        unlock.finishedAt = env.elapsed()
        drop(unlock)
        for (path in unlock.paths.toList()) env.send(path, unlock.id, body)
        // A request that doesn't parse names no host: its refusal isn't kept for resends.
        if (unlock.host == null) {
            if (unlocks[unlock.id] === unlock) unlocks.remove(unlock.id)
            return
        }
        forgetLater(unlock)
    }

    private fun isChecking(unlock: Unlock) = unlocks[unlock.id] === unlock && unlock.phase == Phase.Checking

    private fun close(unlock: Unlock) {
        (unlock.phase as? Phase.Prompting)?.cancel?.invoke()
        if (!unlock.isOpen) return
        unlock.phase = Phase.Closed
        unlock.finishedAt = env.elapsed()
        drop(unlock)
        forgetLater(unlock)
    }

    private fun drop(unlock: Unlock) {
        unlock.grant?.destroy()
        unlock.grant = null
        unlock.held?.wipe()
        unlock.held = null
    }

    private fun forgetLater(unlock: Unlock) {
        env.after(MEMORY_MS) { if (unlocks[unlock.id] === unlock && !unlock.isOpen) unlocks.remove(unlock.id) }
    }

    companion object {
        /** The host's request window: a prompt never outlives it. */
        const val WINDOW_MS = 300_000L
        /** Answers kept for resends, as the host keeps its outcomes. */
        const val MEMORY_MS = 600_000L
        const val MAXIMUM_OPEN_PER_PATH = 8
        const val MAXIMUM_KEPT = 256
        const val FAILURES_BEFORE_NOTICE = 3

        fun retryDelayMs(failures: Int): Long = minOf(2_000L shl (maxOf(failures, 1) - 1).coerceAtMost(5), 30_000L)

        private val pattern = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        fun uuid(value: String) = pattern.matches(value)
    }
}

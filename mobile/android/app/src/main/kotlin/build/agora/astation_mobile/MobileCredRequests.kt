package build.agora.astation_mobile

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredAnswerOutcome
import uniffi.atem_client_ffi.CredAnswerResult
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredRequestHintStateInfo
import uniffi.atem_client_ffi.CredRequestsResult
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.HintOffer
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PushHintBook
import uniffi.atem_client_ffi.PushVerifier
import uniffi.atem_client_ffi.credAnswerResultRead
import uniffi.atem_client_ffi.credRequestsResultRead
import uniffi.atem_client_ffi.verifyCredRequestHint

/** What a channel sends to a host that lists `host.creds`. An operation's id, or null (false) when it wasn't sent. */
internal interface MobileCredChannel {
    fun sendCredRequests(): String? = null
    fun sendCredAnswer(requestId: String, answer: CredAnswer): String? = null
    fun sendHostLock(lock: CredSigned): Boolean = false
}

/** The app's agent channels, by host, while each is open to one that lists `host.creds`. */
internal class MobileAgentChannels {
    private val channels = mutableMapOf<String, MobileCredChannel>()
    val hosts get() = channels.keys.toList()
    operator fun get(host: String) = channels[host]

    fun heard(host: String, channel: MobileCredChannel, event: MobileCustody.ChannelEvent) {
        if (event is MobileCustody.ChannelEvent.Ready) {
            if ("host.creds" in event.features) channels[host] = channel else channels -= host
        }
        // A newer channel to the host may be up already.
        if (event is MobileCustody.ChannelEvent.Closed && channels[host] === channel) channels -= host
    }
}

/** What a verified `cred_requested` hint said. A null [request]: that one is over. */
internal class MobileCredRequestHint(val host: String, val requestId: String, val request: CredRequest?)

/** A custodian's hints of access requests, as the Station serves them while the app is open: each verified against the
 * list, and an open one for this device opened with its `enc_key`. A resolved hint dominates its opens in either order. */
internal class MobileCredRequestHints(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    private val book = PushHintBook()

    /** Null for a repeat, an open after its resolved hint, or an open for another device. */
    fun receive(json: String, log: MembershipLog, now: ULong): MobileCredRequestHint? {
        val hint = verifyCredRequestHint(json, log, now, PushVerifier.CLIENT)
        val about = hint.request()
        val state = hint.state()
        if (state is CredRequestHintStateInfo.Open && (state.deviceId != device || book.isCredRequestResolved(about))) return null
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        val request = if (state is CredRequestHintStateInfo.Open) hint.open(provider, encKeyId, device) else null
        book.prune(now)
        if (book.offerCredRequest(hint) != HintOffer.ACCEPTED) return null
        return MobileCredRequestHint(about.hostId, about.requestId, request)
    }
}

/**
 * What agents on the hosts ask access for (Atem credentials.md "Requests"), from the hosts' own lists and the hints, and
 * the owner's answers to it. A host's list is what counts: a request it no longer lists is over. Confined to the main
 * thread.
 */
internal class MobileCredRequests(private val env: Environment,
    private val readList: (String) -> CredRequestsResult = { credRequestsResultRead(it) },
    private val readAnswer: (String) -> CredAnswerResult = { credAnswerResultRead(it) }) {

    interface Environment {
        /** The channel open to [host] that takes `host.creds`. */
        fun channel(host: String): MobileCredChannel?
        /** The open requests changed. */
        fun changed()
        /** [host] answered its list: nothing here needs its channel any more. */
        fun settled(host: String)
        fun wall(): Long
    }

    data class Open(val host: String, val request: CredRequest)

    private class Reading(val host: String, val until: Long)
    private class Answering(val channel: MobileCredChannel, val outcome: CompletableDeferred<CredAnswerOutcome>)

    private val hosts = mutableMapOf<String, List<CredRequest>>()
    private val lists = mutableMapOf<String, Reading>()
    private val answers = mutableMapOf<String, Answering>()

    /** Oldest first. */
    val open: List<Open> get() = hosts.flatMap { (host, rows) -> rows.map { Open(host, it) } }
        .filter { it.request.expiresAt.toLong() > env.wall() }.sortedBy { it.request.createdAt }

    fun find(host: String, requestId: String) = open.firstOrNull { it.host == host && it.request.requestId == requestId }

    /** Asks [host] for what it has open, on a channel that is open. */
    fun ask(host: String) {
        env.channel(host)?.sendCredRequests()?.let { lists[it] = Reading(host, env.wall() + ANSWER_MS) }
    }

    /** [host]'s list is on its way. */
    fun asking(host: String) = lists.values.any { it.host == host && it.until > env.wall() }

    fun hinted(hint: MobileCredRequestHint) {
        update(hint.host, hosts[hint.host].orEmpty().filterNot { it.requestId == hint.requestId } + listOfNotNull(hint.request))
        if (hint.request != null) ask(hint.host)
    }

    private fun update(host: String, rows: List<CredRequest>) {
        if (hosts[host].orEmpty() == rows) return
        if (rows.isEmpty()) hosts.remove(host) else hosts[host] = rows
        env.changed()
    }

    /** A `cred_requests_result` or `cred_answer_result`: the core checked that it answers what was asked on that channel. */
    fun receive(op: String, json: String) {
        when (op) {
            "cred_requests_result" -> {
                val result = try { readList(json) } catch (_: Exception) { return }
                val host = lists.remove(result.re)?.host ?: return
                update(host, result.requests)
                env.settled(host)
            }
            "cred_answer_result" -> {
                val result = try { readAnswer(json) } catch (_: Exception) { return }
                answers[result.re]?.outcome?.complete(result.outcome)
            }
        }
    }

    fun refused(re: String, code: String) {
        lists.remove(re)?.let { env.settled(it.host) }
        answers[re]?.outcome?.completeExceptionally(HostWorkRefused(code))
    }

    fun closed(channel: MobileCredChannel) {
        answers.values.filter { it.channel === channel }.forEach { it.outcome.completeExceptionally(HostWorkRefused(UNANSWERED)) }
    }

    /** Tells [host] the owner's answer over [channel], again while it is `busy`. The first answer a host has stays. One
     * that never left is refused [UNSENT]. */
    suspend fun answer(host: String, requestId: String, answer: CredAnswer, channel: MobileCredChannel): CredAnswerOutcome {
        repeat(TRIES) { attempt ->
            if (attempt > 0) delay(RETRY_MS)
            val outcome = try { exchange(requestId, answer, channel) }
                catch (refused: HostWorkRefused) { if (refused.reason == "busy") return@repeat else throw refused }
            update(host, hosts[host].orEmpty().filterNot { it.requestId == requestId })
            return outcome
        }
        throw HostWorkRefused("busy")
    }

    private suspend fun exchange(requestId: String, answer: CredAnswer, channel: MobileCredChannel): CredAnswerOutcome {
        val id = channel.sendCredAnswer(requestId, answer) ?: throw HostWorkRefused(UNSENT)
        val waiting = Answering(channel, CompletableDeferred())
        answers[id] = waiting
        try { return withTimeout(ANSWER_MS) { waiting.outcome.await() } }
        catch (_: TimeoutCancellationException) { throw HostWorkRefused(UNANSWERED) }
        finally { answers.remove(id) }
    }

    companion object {
        const val ANSWER_MS = 15_000L
        const val TRIES = 5
        const val RETRY_MS = 1_000L
        const val UNSENT = "unsent"
        const val UNANSWERED = "unanswered"

        /** Dart's `AgentAnswer`. */
        fun answer(name: String?): CredAnswer? =
            if (name == "group") CredAnswer.PROJECT else CredAnswer.entries.find { it.name.lowercase() == name }

        fun outcome(outcome: CredAnswerOutcome) = when (outcome) {
            CredAnswerOutcome.RECORDED -> "recorded"
            CredAnswerOutcome.ENDED -> "ended"
        }
    }
}

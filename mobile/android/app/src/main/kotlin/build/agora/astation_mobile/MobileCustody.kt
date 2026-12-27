package build.agora.astation_mobile

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredAnswerOutcome
import uniffi.atem_client_ffi.CredCause
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredState
import uniffi.atem_client_ffi.CustodyStanding
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.LockState
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.ProviderException
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.UnlockAskedBy
import uniffi.atem_client_ffi.UnlockOutcome
import uniffi.atem_client_ffi.UnlockPlain
import uniffi.atem_client_ffi.UnlockStaleKey
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.custodyStanding
import uniffi.atem_client_ffi.itemTargetSession
import uniffi.atem_client_ffi.keysAllowed
import uniffi.atem_client_ffi.signUnlockGrant
import uniffi.atem_client_ffi.unlockAllowed
import uniffi.atem_client_ffi.unlockPendingMatches
import uniffi.atem_client_ffi.unlockPendingRead
import uniffi.atem_client_ffi.unlockResultRead
import org.json.JSONObject
import java.io.IOException
import java.util.UUID

/** A channel the phone opened to fetch and answer an unlock (`host.unlock`). */
internal interface MobileUnlockChannel : MobileCredChannel {
    /** The `unlock_get`'s operation id, or null when it wasn't sent. */
    fun sendUnlockGet(unlockId: String, hinted: UnlockPlain): String?
    /** `unlock_begin`: an unlock for the whole host, or the one it has open. The operation's id, or null. */
    fun sendUnlockBegin(): String? = null
    fun sendUnlockAnswer(unlockId: String, body: UnlockAnswerBody): Boolean
    /** The host's activity list and the decisions on its items. */
    val items: MobileHostItems get() = throw HostWorkRefused("disconnected")
    /** A message to [session], which said what it needs. */
    suspend fun reply(need: String, session: String, text: String) { throw HostWorkRefused("disconnected") }
    fun close()
}

/**
 * The channel a waiting unlock opens by itself, with nobody asked. This class is what limits it: `unlock_get`,
 * `unlock_answer` and the replies to them pass, and nothing else does. The other operations stay unsent, as
 * [MobileUnlockChannel] and [MobileCredChannel] have them by default, and it is no [MobileKeyChannel]. It closes once
 * the unlock has ended or a person is asked.
 */
internal class MobileUnlockOnlyChannel(private val channel: MobileUnlockChannel) : MobileUnlockChannel {
    override fun sendUnlockGet(unlockId: String, hinted: UnlockPlain) = channel.sendUnlockGet(unlockId, hinted)
    override fun sendUnlockAnswer(unlockId: String, body: UnlockAnswerBody) = channel.sendUnlockAnswer(unlockId, body)
    override fun close() = channel.close()

    companion object {
        /** What of the host's words is heard on it. */
        fun heard(event: MobileCustody.ChannelEvent): MobileCustody.ChannelEvent? = when (event) {
            is MobileCustody.ChannelEvent.Ready ->
                MobileCustody.ChannelEvent.Ready(event.name, event.features.filter { it == "host.unlock" })
            is MobileCustody.ChannelEvent.Update -> event.takeIf { it.op == "unlock_pending" || it.op == "unlock_result" }
            is MobileCustody.ChannelEvent.Cred -> null
            is MobileCustody.ChannelEvent.Refused, MobileCustody.ChannelEvent.Closed -> event
        }
    }
}

/** A host's session, as the pages name it. [project] is its project's id. */
internal data class MobileSessionName(val agent: String, val workspace: String, val project: String?)

/**
 * The phone as an unlock custodian (e2e-encryption.md "Unlock custody (#234)"), as native-remote's
 * RemotePhoneCustody. Requests arrive on a paired host's home link (`unlockRequest` with `unlock_id`) and,
 * from the Station's hints polled while the app is in front, through `unlock_get` on a channel this phone
 * opens to the host. The host's pages show each, and lock and unlock a host here.
 * Confined to the main thread.
 */
internal class MobileCustody(private val env: Environment, private val work: CoroutineScope) {
    data class Scope(val owner: String, val genesis: String, val device: String, val station: String)

    sealed class ChannelEvent {
        class Ready(val name: String?, val features: List<String>, val cred: CredState? = null) : ChannelEvent()
        class Update(val op: String, val json: String) : ChannelEvent()
        class Cred(val cred: CredState) : ChannelEvent()
        /** An `error` answering the operation [re]. */
        class Refused(val re: String, val code: String? = null) : ChannelEvent()
        object Closed : ChannelEvent()
    }

    /** The custodian's checkpoint, written without the identity. */
    interface Store {
        fun read(): ByteArray?
        fun write(state: ByteArray)
    }

    /** The owner declined the confirmation that opens a channel. */
    class Declined : Exception("The owner declined.")

    /** A quiet channel needs the owner's confirmation, which isn't live: the host waits for a channel that is. */
    class NeedsOwner : Exception("The owner's confirmation isn't live.")

    interface Environment {
        fun scope(): Scope?
        suspend fun log(): MembershipLog
        suspend fun refreshLog(): MembershipLog
        fun station(scope: Scope): MobileCustodyStationApi
        /** This phone's custody keys; usable only inside [withKeys]. */
        suspend fun keys(scope: Scope): MobileCustodyKeys
        fun store(scope: Scope): Store
        /** Runs [block] with [keys] usable (Android opens its identity per operation). */
        suspend fun <T> withKeys(keys: MobileCustodyKeys, block: () -> T): T
        /** Sends an answer on the home link it arrived on; false once that link is gone. */
        fun sendLink(link: String, unlockId: String, body: UnlockAnswerBody): Boolean
        /** Opens this phone's own channel to [host] for something the owner does, which [reason] names: they confirm it
         * unless their confirmation is live; [Declined] if they say no. */
        suspend fun connect(host: String, reason: String, events: (ChannelEvent) -> Unit): MobileUnlockChannel
        /** Opens one that only answers waiting unlocks ([MobileUnlockOnlyChannel]): it asks nothing, and neither needs nor
         * makes the owner's confirmation. Only while the app is in front. */
        suspend fun connectForUnlock(host: String, events: (ChannelEvent) -> Unit): MobileUnlockChannel
        fun hostName(host: String): String?
        /** The owner's screen lock for one unlock. */
        suspend fun authenticate(reason: String): Boolean
        /** The separate confirmation of a key copy older than 7 days. */
        suspend fun releaseOldKey(host: String, stale: UnlockStaleKey): Boolean
        /** Publishes `remove_host` after its own confirmation: true once the list no longer holds the host, false
         * when it was paired again. */
        suspend fun revoke(host: String, generation: ULong): Boolean
        /** A removal a failure left signed and saved. */
        suspend fun pendingRemoval(): Pair<String, ULong>?
        suspend fun cancelRemoval(host: String)
        /**
         * A promoted manager's handed-on copies, handed to [take] with the identity open (none: an empty list). The keys
         * of the floors it reports bridged stay in protected storage; the copies then leave the saved handoff, unless a
         * list behind them asks to take them again.
         */
        suspend fun bridge(log: MembershipLog, take: (handing: String?, bridges: List<MobileCustodyBridge>) -> MobileCustodyReceipt):
            MobileCustodyReceipt? = null
        /** Every account key this phone holds, by kid (K rotation v2). The caller clears them. */
        suspend fun accountKeys(scope: Scope): Map<String, ByteArray> = emptyMap()
        /** Where K rotation v2's book is kept; it holds no plain key. Null leaves keys out. */
        fun keyBook(scope: Scope): Store? = null
        /** Runs [block] with this phone's routine K rotation v2 signer. */
        suspend fun <T> withKeySigner(scope: Scope, block: (MobileKeySigner) -> T): T = throw MobileDeviceIdentityFailure("context_changed")
        /** [MobileKeyController.Environment.resealProjects]. */
        suspend fun resealProjects(scope: Scope, kid: String) { throw MobileDeviceIdentityFailure("context_changed") }
        /** [MobileKeyController.Environment.resealRows]. */
        suspend fun resealRows(scope: Scope, kids: List<String>, delete: Int): Int = throw MobileDeviceIdentityFailure("context_changed")
        fun keyStation(scope: Scope): MobileKeyStation =
            station(scope) as? MobileKeyStation ?: throw MobileDeviceIdentityFailure("context_changed")
        /** Opens a channel to [host] like [connect], only while the owner's confirmation is live; else [NeedsOwner]. */
        suspend fun connectQuietly(host: String, events: (ChannelEvent) -> Unit): MobileUnlockChannel = throw NeedsOwner()
        /**
         * At most every minute while this phone is a key custodian: a rotation that is due or pending runs by rule. True
         * when the next poll may try again at once (it committed, or another was running).
         */
        suspend fun rotateKeys(): Boolean = false
        /** Nothing about a host's lock is signed while the app isn't in front. */
        fun inFront(): Boolean = true
        /** The `auth_key` signature of a host lock statement ([MobileHostLocks.Environment.sign]). */
        suspend fun signHostLock(scope: Scope, request: SignRequest, log: MembershipLog, confirmed: Boolean): ByteArray =
            throw MobileDeviceIdentityFailure("context_changed")
        /** The session [id] of [host], when this phone knows it. */
        fun session(host: String, id: String): MobileSessionName? = null
        /** A verified, opened hint of an agent's message to the people in Astation. */
        fun messageHinted(message: MobileAstationMessage) {}
        /** A verified, opened hint about a task this device sent. */
        fun taskHinted(hint: MobileTaskHint) {}
        fun changed()
        fun after(delayMs: Long, work: () -> Unit)
        fun wall(): Long
        fun elapsed(): Long
    }

    data class Removal(val host: String, val generation: ULong, val reason: String, val canCancel: Boolean)

    data class Notice(val id: String, val title: String, val text: String)

    /** One unlock waiting for the owner. */
    private class Entry(val prompt: MobileUnlockCustodian.Prompt, val decide: (MobileUnlockCustodian.Decision) -> Unit) {
        /** The owner is being asked. */
        var deciding = false
    }

    private class Waiting(val hinted: UnlockPlain, val expires: Long)

    /** Why a channel is opened, and so whether the owner is asked. */
    private enum class Opening {
        /** Something the owner does: their confirmation, asked for unless it is live. */
        OWNER,
        /** A host's need of this phone's keys: only under a live confirmation. */
        QUIET,
        /** A waiting unlock: nobody is asked, and the channel carries nothing else. */
        UNLOCK,
    }

    private class Channel(val unlockOnly: Boolean) {
        var channel: MobileUnlockChannel? = null
        var ready = false
        /** Completes with [channel] once the host's welcome is read, or with why it isn't. */
        val up = CompletableDeferred<MobileUnlockChannel>()
        /** What the owner does right now needs it. */
        var uses = 0
        /** `unlock_begin`s sent, by their id. */
        val begun = mutableMapOf<String, CompletableDeferred<Entry?>>()
        /** The host lists `host.unlock`, `host.keys` and `host.creds`. */
        var unlocks = false
        var keys = false
        var creds = false
        var name: String? = null
        var job: Job? = null
        /** Unlocks already fetched on this channel, with their `unlock_get`'s id. */
        val asked = mutableMapOf<String, String>()
        /** The host answered an `unlock_get` here: a close after that isn't backed off. */
        var answered = false
        /** After an `error` answer: refused `unlock_get`s in a row, and when to ask again. */
        var refusals = 0
        var retryAt = 0L
    }

    private class Session(val scope: Scope, val keys: MobileCustodyKeys, val custodian: MobileCustodian, val station: MobileCustodyStationApi) {
        val hints = MobileUnlockHints(scope.device, MobileCustodyKeys.ENC, keys)
        val messages = MobileAstationMessages(scope.device, MobileCustodyKeys.ENC, keys)
        val tasks = MobileTaskHints(scope.device, MobileCustodyKeys.ENC, keys)
        val asks = MobileCredRequestHints(scope.device, MobileCustodyKeys.ENC, keys)
        lateinit var flow: MobileUnlockCustodian
        lateinit var locks: MobileHostLocks
        lateinit var requests: MobileCredRequests
        /** Hosts this phone sent a grant to that hasn't been reported, until when it may still be accepted. */
        val granted = mutableMapOf<String, Long>()
        /** The hosts the Station last saw a second copy of. */
        var copies = emptySet<String>()
        /** Home links with an unlock on them, by link key. */
        val links = mutableMapOf<String, String>()
        val channels = mutableMapOf<String, Channel>()
        /** The channels that waiting unlocks opened with nobody asked. They are kept apart from [channels], which is where
         * everything else looks for one. */
        val unlockOnly = mutableMapOf<String, Channel>()
        fun beside(entry: Channel) = if (entry.unlockOnly) unlockOnly else channels
        /** When a host's channel may be tried again after it failed to open. */
        val channelRetry = mutableMapOf<String, Pair<Int, Long>>()
        /** Hinted unlocks to fetch with `unlock_get`, by host, until their hint expires. */
        val waiting = mutableMapOf<String, MutableMap<String, Waiting>>()
        /** Hints for this phone whose sealed part didn't open, by `unlock_id`: failures in a row. */
        val unopened = mutableMapOf<String, Int>()
        /** The saved handoff's copies are still to be taken. */
        var bridgePending = true
    }

    private var session: Session? = null
    /** The scope the listed removals and notices belong to. */
    private var offered: Scope? = null
    private val opening = Mutex()
    /** Hosts with an authenticated home link: their requests arrive there, so no channel is opened for them. */
    private val linked = mutableMapOf<String, MutableSet<String>>()
    private var polling: Job? = null
    private var pollFailures = 0
    private var rotationAt = 0L
    /** The app's agent channel, while it is open to a host that lists `host.creds`. */
    private var agent: Pair<String, MobileCredChannel>? = null
    private val queue = mutableListOf<Entry>()
    /** Unlocks the owner began here, by `unlock_id`, until their checks end: with their prompt, or null when nobody is asked. */
    private val arriving = mutableMapOf<String, CompletableDeferred<Entry?>>()
    private val removalList = mutableListOf<Removal>()
    private val noticeList = mutableListOf<Notice>()
    private val bridgeRefusalsShown = mutableSetOf<String>()
    /** Moves when a host's lock, or an unlock that waits, may read differently: the pages read them again. */
    private var lockRevision = 0

    /** K rotation v2: this phone answers hosts' `key_needed` on the channels custody opens. */
    val keyController = MobileKeyController(keyEnvironment(), work)

    val requests: List<MobileUnlockCustodian.Prompt> get() = queue.map { it.prompt }
    val removals: List<Removal> get() = removalList.toList()
    val notices: List<Notice> get() = noticeList.toList()

    // The home link

    /** An `unlockRequest` with `unlock_id` on [host]'s authenticated home link [link]. */
    suspend fun linkRequest(host: String, link: String, request: MobileCustodyLink.Request) {
        val session = current() ?: return
        // The link may have closed while the session opened.
        if (linked[host]?.contains(link) != true) return
        session.links[link] = host
        session.flow.request(request.unlockId, request.statement, request.signature, MobileUnlockCustodian.Path.Link(link), request.ask)
    }

    /** [host] authenticated on [link]: its requests come there. */
    fun linkUp(host: String, link: String) { linked.getOrPut(host) { mutableSetOf() } += link }

    fun linkLost(host: String, link: String) {
        linked[host]?.let { if (it.remove(link) && it.isEmpty()) linked.remove(host) }
        val session = session ?: return
        if (session.links.remove(link) == null) return
        session.flow.pathLost(MobileUnlockCustodian.Path.Link(link))
    }

    // Hints

    /** A signed `unlock_requested` hint from the Station's list. */
    suspend fun receiveHint(json: String) {
        val session = current() ?: return
        val log = try { env.log() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return }
        receiveHint(json, session, log)
    }

    private suspend fun receiveHint(json: String, session: Session, log: MembershipLog) {
        val event = try { env.withKeys(session.keys) { session.hints.receive(json, log, env.wall().toULong()) } }
        catch (failed: MobileUnlockHints.OpenFailed) {
            // Opened again on the hint's next copy; a lasting failure is shown once.
            if (this.session !== session) return
            val failures = (session.unopened[failed.unlock.unlockId] ?: 0) + 1
            if (session.unopened.size >= 128) session.unopened.clear()
            session.unopened[failed.unlock.unlockId] = failures
            if (failures == MobileUnlockCustodian.FAILURES_BEFORE_NOTICE) {
                notify(MobileUnlockCustodian.Notice.CheckFailing(failed.unlock.hostId, failed.message ?: "The hint didn't open."))
            }
            return
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { return }
        if (this.session !== session) return
        when (event) {
            is MobileUnlockHints.Event.Open -> {
                session.unopened.remove(event.unlock.unlockId)
                val expires = event.expiresAt.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
                session.waiting.getOrPut(event.unlock.hostId) { mutableMapOf() }[event.unlock.unlockId] = Waiting(event.hinted, expires)
                fetch(event.unlock.hostId, session)
            }
            is MobileUnlockHints.Event.Resolved -> {
                session.unopened.remove(event.unlock.unlockId)
                session.waiting[event.unlock.hostId]?.remove(event.unlock.unlockId)
                session.flow.resolved(event.unlock.unlockId)
                closeIdleChannel(event.unlock.hostId, session)
            }
            null -> {}
        }
    }

    /** Polls the Station's hint list while the app is in front (designs/custody-station.md), backing off while it fails. */
    fun startPolling() {
        if (polling != null) return
        pollFailures = 0
        polling = work.launch {
            while (isActive) delay(poll())
        }
    }

    /** The app left the front: polling stops and the phone's channels close. Prompts stay until their unlock ends. */
    fun stopPolling() {
        polling?.cancel()
        polling = null
        val session = session ?: return
        for ((host, entry) in session.channels.toList() + session.unlockOnly.toList()) {
            close(entry, session)
            session.flow.pathLost(MobileUnlockCustodian.Path.Channel(host, entry.unlockOnly))
            if (!entry.unlockOnly) keyController.channelClosed(host)
        }
        session.channels.clear()
        session.unlockOnly.clear()
        session.flow.stopped()
    }

    /** One poll; returns the delay before the next. Failures double it up to a minute. */
    suspend fun poll(): Long {
        val session = current() ?: return POLL_MS
        takeBridge(session)
        val log = try { env.log() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return POLL_MS }
        // Before the custodian check: a manager that is no custodian reads its message hints too.
        val member = log.member(session.scope.device)
        readMessageHints(session.station, session.scope.genesis, member,
            { json -> env.withKeys(session.keys) { session.messages.receive(json, log, env.wall().toULong()) } },
            { if (this.session === session) env.messageHinted(it) })
        readTaskHints(session.station, session.scope.genesis, member,
            { json -> env.withKeys(session.keys) { session.tasks.receive(json, log, env.wall().toULong()) } },
            { if (this.session === session) env.taskHinted(it) })
        if (this.session !== session || custodyStanding(log, session.scope.device) != CustodyStanding.CUSTODIAN) return POLL_MS
        readHints({ session.station.credRequestHints(session.scope.genesis, session.scope.device) },
            { json -> env.withKeys(session.keys) { session.asks.receive(json, log, env.wall().toULong()) } },
            { if (this.session === session) session.requests.hinted(it) })
        if (this.session !== session) return POLL_MS
        val next = try {
            val hints = session.station.unlockHints(session.scope.genesis, session.scope.device)
            pollFailures = 0
            if (this.session !== session) return POLL_MS
            for (hint in hints) receiveHint(hint, session, log)
            for (host in session.waiting.keys.toList()) fetch(host, session)
            POLL_MS
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            pollFailures += 1
            pollDelay(pollFailures)
        }
        pollKeys(session)
        return next
    }

    /** K rotation v2's part of the poll: key hints, channels for the hosts that need this phone, and a rotation by rule. */
    private suspend fun pollKeys(session: Session) {
        val hints = try { session.station.keyHints(session.scope.genesis, session.scope.device) }
            catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { emptyList() }
        if (this.session !== session) return
        keyController.poll(hints)
        if (this.session !== session) return
        for (host in keyController.needed) reachKeys(host, session)
        for (host in session.channels.keys + session.unlockOnly.keys) closeIdleChannel(host, session)
        val now = env.wall()
        if (now >= rotationAt) {
            rotationAt = now + ROTATION_MS
            work.launch {
                val again = try { env.rotateKeys() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { false }
                if (again && this@MobileCustody.session === session) rotationAt = 0
            }
        }
    }

    /** The account, list or device changed, or the phone signed out: every prompt closes unanswered. */
    fun reset() = end(keepOffers = false)

    /** Ends the session. A rebuild in the same scope keeps the removals and notices it offered. */
    private fun end(keepOffers: Boolean) {
        val session = session
        this.session = null
        keyController.reset()
        session?.flow?.closeAll()
        session?.run { channels.values + unlockOnly.values }?.forEach { close(it, session) }
        session?.channels?.clear()
        session?.unlockOnly?.clear()
        val dropped = !keepOffers && (removalList.isNotEmpty() || noticeList.isNotEmpty())
        if (!keepOffers) offered = null
        if (session == null && queue.isEmpty() && !dropped) return
        queue.clear()
        if (!keepOffers) {
            removalList.clear()
            noticeList.clear()
        }
        env.changed()
    }

    private fun present(prompt: MobileUnlockCustodian.Prompt, decide: (MobileUnlockCustodian.Decision) -> Unit): () -> Unit {
        val entry = Entry(prompt, decide)
        queue += entry
        arriving.remove(prompt.unlockId)?.complete(entry)
        lockChanged()
        return { if (queue.remove(entry)) lockChanged() }
    }

    private fun finish(entry: Entry, decision: MobileUnlockCustodian.Decision) {
        queue.remove(entry)
        lockChanged()
        entry.decide(decision)
    }

    private fun lockChanged() {
        lockRevision += 1
        env.changed()
    }

    /** For the Connections page ([MobileHostLocks.defaults]). */
    suspend fun hostDefaults(): List<Map<String, Any?>> = current()?.locks?.defaults().orEmpty()

    // What agents ask access for

    /** The requests the hosts have open, oldest first. */
    suspend fun credRequests(): List<MobileCredRequests.Open> = current()?.requests?.open.orEmpty()

    /**
     * The owner's [answer] to a request: [write] commits what an approval gives at the Station, then the host is told,
     * over a channel that is open or one opened for it. One that is over writes nothing.
     */
    suspend fun answerCredRequest(host: String, requestId: String, answer: CredAnswer, write: suspend (MobileCredRequests.Open) -> Unit):
        CredAnswerOutcome {
        val session = current() ?: throw MobileDeviceIdentityFailure("context_changed")
        val open = session.requests.find(host, requestId) ?: return CredAnswerOutcome.ENDED
        if (answer != CredAnswer.DENIED) write(open)
        if (this.session !== session) throw MobileDeviceIdentityFailure("context_changed")
        agent?.takeIf { it.first == host }?.let { (_, channel) ->
            // The owner's prompt may have closed that channel.
            try { return session.requests.answer(host, requestId, answer, channel) }
            catch (refused: HostWorkRefused) { if (refused.reason != MobileCredRequests.UNSENT) throw refused }
        }
        return withChannel(host, session, "Answer an agent's request") { _, opened ->
            session.requests.answer(host, requestId, answer, opened)
        }
    }

    /**
     * Runs [use] on this phone's own channel to [host], for something the owner does. They are asked once, by [reason],
     * unless their confirmation is live; [Declined] if they say no.
     */
    suspend fun <T> withHost(host: String, reason: String, use: suspend (MobileUnlockChannel) -> T): T {
        val session = current() ?: throw MobileDeviceIdentityFailure("context_changed")
        return withChannel(host, session, reason) { _, channel -> use(channel) }
    }

    /** An agent's need came or went: it is listed beside the requests. */
    fun needsChanged() = lockChanged()

    private fun credChannel(host: String, session: Session): MobileCredChannel? =
        session.channels[host]?.takeIf { it.ready && it.creds }?.channel ?: agent?.takeIf { it.first == host }?.second

    /** What [host] says on the app's agent channel [channel] of its lock and of its agents' requests. */
    suspend fun agentEvent(host: String, channel: MobileCredChannel, event: ChannelEvent) {
        if (event is ChannelEvent.Ready) agent = (host to channel).takeIf { "host.creds" in event.features }
        if (event is ChannelEvent.Closed && agent?.second === channel) agent = null
        val session = current() ?: return
        when (event) {
            is ChannelEvent.Ready -> {
                credReported(host, event.cred, session)
                session.requests.ask(host)
            }
            is ChannelEvent.Cred -> credReported(host, event.cred, session)
            is ChannelEvent.Update -> session.requests.receive(event.op, event.json)
            is ChannelEvent.Refused -> session.requests.refused(event.re, event.code.orEmpty())
            ChannelEvent.Closed -> session.requests.closed(channel)
        }
    }

    // A host's lock, on its page

    /** What the page shows, as Dart's `HostLock.fromJson` reads it. A Station that can't be read still leaves the host's
     * own report and the unlock that waits. */
    suspend fun hostLock(host: String): Map<String, Any> {
        val session = current() ?: throw MobileDeviceIdentityFailure("context_changed")
        val newest = try { session.locks.newest(host) } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { session.locks.seen(host) }
        val page = mutableMapOf<String, Any>()
        session.locks.cred(host)?.let { cred ->
            page["state"] = mapOf("state" to MobileHostCred.state(cred), "since" to cred.since.toLong(),
                "cause" to MobileHostCred.cause(cred), "sessions" to MobileHostCred.sessions(cred).map { sessionRow(host, it) }) +
                (cred.by?.let { mapOf("by" to it) } ?: emptyMap())
        }
        if (host in session.copies) page["copied"] = true
        if (newest?.signed != null) page["automatic"] = newest.auto
        entry(host)?.prompt?.let { page["request"] = requestRow(host, it, session) }
        return page
    }

    /** Who asks for an unlock, as Dart's `HostUnlockRequest.fromJson` reads it. */
    private suspend fun requestRow(host: String, prompt: MobileUnlockCustodian.Prompt, session: Session): Map<String, Any> {
        val row = mutableMapOf<String, Any>("id" to prompt.unlockId)
        when (val by = prompt.ask.by) {
            UnlockAskedBy.Auto -> {
                row["by"] = "auto"
                row["change"] = (prompt.change ?: when {
                    prompt.staleKey != null -> MobileUnlockCustodian.Change.OLD_KEY
                    host in session.copies -> MobileUnlockCustodian.Change.COPY
                    else -> MobileUnlockCustodian.Change.UNCHECKED
                }).wire
            }
            UnlockAskedBy.Person -> row["by"] = "person"
            is UnlockAskedBy.Session -> {
                row["by"] = "session"
                row["session"] = sessionRow(host, by.sessionId)
            }
        }
        return row
    }

    /** A session as Dart's `HostLockSession` reads it: "Claude Code in Astation", and its project's name. */
    private suspend fun sessionRow(host: String, id: String): Map<String, Any> {
        val known = env.session(host, id) ?: return mapOf("id" to id, "name" to "An agent")
        val project = known.project?.let { project ->
            try { env.log().projects().firstOrNull { it.id == project }?.name } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { null }
        }
        return mapOf("id" to id, "name" to display("${known.agent} in ${known.workspace}")) +
            (project?.let { mapOf("project" to display(it)) } ?: emptyMap())
    }

    /** An offline host locks when it is back. */
    suspend fun lockHost(host: String) = locks().lock(host)

    /** [confirm] is the owner's fresh confirmation, asked only when the core wants one. */
    suspend fun setAutomaticUnlock(host: String, on: Boolean, confirm: suspend () -> Boolean) = locks().setAutomatic(host, on, confirm)

    /**
     * Unlocks [host] under the page's [reason]: for the session [asking] alone, by approving its request, or for every
     * agent, by approving the whole host's open request or one begun here. A copy older than W then asks for Release
     * Old Key. A lock that can't be cleared stops the release: the request waits for a new approval.
     */
    suspend fun unlockHost(host: String, asking: String?, reason: String) {
        val session = current() ?: throw MobileDeviceIdentityFailure("context_changed")
        var entry = queue.firstOrNull { entry ->
            entry.prompt.hostId == host && (entry.prompt.ask.by as? UnlockAskedBy.Session)?.sessionId == asking
        }
        if (entry == null && asking != null) throw MobileHostLocks.ended()
        if (entry?.deciding == true) throw MobileDeviceIdentityFailure("busy")
        var released = false
        entry?.deciding = true
        try {
            if (!env.authenticate(reason)) throw MobileDeviceIdentityFailure("confirmation_required")
            // Null: it was the host's own after a start, and was answered by itself.
            val shown = entry ?: begin(host, session, reason) ?: return
            entry = shown
            shown.deciding = true
            val prompt = shown.prompt
            if (prompt.staleKey?.let { env.releaseOldKey(label(host), it) } == false)
                throw MobileDeviceIdentityFailure("confirmation_required")
            // Ended while the owner was asked: nothing is signed.
            if (shown in queue) answering(shown, session, reason) {
                if (shown in queue) session.locks.unlock(host) {
                    if (shown !in queue) return@unlock
                    released = true
                    finish(shown, MobileUnlockCustodian.Decision.Approve(prompt.confirmations))
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) { if (entry == null || entry in queue) throw error }
        finally { entry?.deciding = false }
        if (!released) throw MobileHostLocks.ended()
    }

    /** `unlock_begin`, then the checks every unlock gets. Null when they answered it with nobody to ask. */
    private suspend fun begin(host: String, session: Session, reason: String): Entry? = withChannel(host, session, reason) { entry, channel ->
        val id = channel.sendUnlockBegin() ?: throw IOException("The unlock wasn't sent.")
        val begun = CompletableDeferred<Entry?>()
        entry.begun[id] = begun
        try { withTimeout(BEGIN_MS) { begun.await() } }
        catch (_: TimeoutCancellationException) { throw IOException("The host didn't answer.") }
        finally {
            entry.begun.remove(id)
            arriving.values.remove(begun)
        }
    }

    /**
     * Runs [answer], a person's answer to an unlock. One that was read on a [MobileUnlockOnlyChannel] has no path left:
     * the answer takes a channel the owner confirms by [reason], unless their confirmation is live. That channel fetches
     * the unlock again, which sends the answer ([MobileUnlockCustodian.request]).
     */
    private suspend fun answering(entry: Entry, session: Session, reason: String, answer: suspend () -> Unit) {
        if (session.flow.answerable(entry.prompt.unlockId)) answer()
        else withChannel(entry.prompt.hostId, session, reason) { _, _ -> answer() }
    }

    suspend fun denyHostUnlock(host: String, unlockId: String) {
        val session = current() ?: throw MobileDeviceIdentityFailure("context_changed")
        val entry = queue.firstOrNull { it.prompt.hostId == host && it.prompt.unlockId == unlockId } ?: throw MobileHostLocks.ended()
        answering(entry, session, "Deny this unlock") {
            if (entry !in queue) throw MobileHostLocks.ended()
            finish(entry, MobileUnlockCustodian.Decision.Deny)
        }
    }

    private suspend fun locks() = (current() ?: throw MobileDeviceIdentityFailure("context_changed")).locks

    private fun entry(host: String) = queue.firstOrNull { it.prompt.hostId == host }

    /** The `cred` of a welcome or of `cred_changed` of [host]. */
    private fun credReported(host: String, cred: CredState?, session: Session) {
        val before = session.locks.cred(host)
        session.locks.heard(host, cred)
        if (cred != before) lockChanged()
        if (cred == null) return
        // A grant over the home link has no answer of its own.
        if (cred.state != LockState.Locked && cred.by == session.scope.device) accepted(host, session)
        // A grant for the whole host ends its sessions' unlocks too.
        if (cred.state == LockState.Unlocked) session.flow.unlocked(host)
        if (cred.cause != CredCause.COMMAND || unlocking(host, session)) return
        // Locked in a terminal: kept outside the host, unless a newer statement is on its way there or someone unlocks it.
        lockByItself(host, session) { it.counter == cred.lock && !unlocking(host, session) }
    }

    /** An unlock of [host] is under way on this phone. */
    private fun unlocking(host: String, session: Session) = entry(host) != null || session.flow.isOpen(host) ||
        session.waiting[host]?.isEmpty() == false || (session.granted[host] ?: 0) > env.elapsed()

    /** The hosts the Station sees a second copy of: each is locked until its owner unlocks it. */
    suspend fun secondCopies(hosts: Set<String>) {
        val session = current() ?: return
        if (session.copies != hosts) {
            session.copies = hosts
            lockChanged()
        }
        for (host in hosts) lockByItself(host, session, copy = true) { true }
    }

    private fun lockByItself(host: String, session: Session, copy: Boolean = false, allowed: (MobileHostLocks.Newest) -> Boolean) {
        work.launch {
            // One that fails is tried again when the host or the Station next says the same.
            val locked = try { session.locks.lockByItself(host, copy) { this@MobileCustody.session === session && allowed(it) } }
                catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { false }
            // It doesn't say the host is locked: only the host's own report does.
            if (locked && copy && this@MobileCustody.session === session) post(label(host), "Another machine says it is this host.")
        }
    }

    /** [host] opened its storage with this phone's grant: reported once, whichever way the phone hears it. */
    private fun accepted(host: String, session: Session) {
        if (session.locks.cred(host)?.state == LockState.Locked) {
            // A channel for unlocks alone brings no `cred`: until the host reports its state, nothing says it.
            session.locks.heard(host, null)
            lockChanged()
        }
        if ((session.granted.remove(host) ?: return) > env.elapsed()) work.launch { session.locks.report(host) }
    }

    /** Under a pairing's approval, while the caller holds the identity that [sign] uses. */
    suspend fun clearPairedLock(host: String, log: MembershipLog, sign: suspend (SignRequest, MembershipLog, Boolean) -> ByteArray) {
        // The caller holds the identity: a session isn't opened here.
        val session = session?.takeIf { env.scope() == it.scope && log.genesisHash() == it.scope.genesis } ?: return
        try { session.locks.paired(host, log, sign) } finally { lockChanged() }
    }

    /** The owner just paired [host], which leaves it unlocked: reported once its link is up. */
    fun hostPaired(host: String) {
        work.launch { current()?.locks?.report(host, MobileHostLocks.PAIRED_REPORTS) }
    }

    // Removals

    /** `remove_host` asks its own confirmation. A removal that doesn't finish leaves the host on the list, where other
     * custodians still release its key: the owner retries it, or cancels the draft it saved. [scope] is the removal's own:
     * a scope that is briefly gone fails the removal, which stays offered; another account's or list's scope drops it. */
    private fun removeHost(host: String, generation: ULong, scope: Scope) {
        work.launch {
            try {
                if (env.scope().let { it != null && it != scope }) return@launch
                val removed = env.revoke(host, generation)
                if (offered != scope) return@launch
                removalList.removeAll { it.host == host }
                if (!removed) post("${label(host)} Stays", "It was paired again since.")
                env.changed()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                if (offered != scope) return@launch
                offerRemoval(host, generation, removalReason(error))
            }
        }
    }

    private suspend fun offerRemoval(host: String, generation: ULong, reason: String) {
        val saved = try { env.pendingRemoval() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
        var shown = reason
        if (saved != null && saved != (host to generation)) {
            // One signed removal is saved at a time: that one is finished or cancelled first.
            if (removalList.none { it.host == saved.first }) {
                removalList += Removal(saved.first, saved.second, "Removing it didn't finish.", true)
            }
            shown = "Removing ${label(saved.first)} is still waiting: retry or cancel that first."
        }
        removalList.removeAll { it.host == host }
        removalList += Removal(host, generation, shown, saved == (host to generation))
        env.changed()
    }

    fun retryRemoval(host: String) {
        val removal = removalList.firstOrNull { it.host == host } ?: return
        val scope = offered ?: return
        removalList.removeAll { it.host == host }
        env.changed()
        removeHost(host, removal.generation, scope)
    }

    suspend fun cancelRemoval(host: String) {
        val removal = removalList.firstOrNull { it.host == host } ?: return
        if (!removal.canCancel) return
        try {
            env.cancelRemoval(host)
            removalList.removeAll { it.host == host }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) { post("Couldn't Cancel the Removal", removalReason(error)) }
        env.changed()
    }

    /** Later: the saved removal is offered again when custody next starts. */
    fun dismissRemoval(host: String) {
        removalList.removeAll { it.host == host }
        env.changed()
    }

    // The bridge

    /** After a manager activation: the handoff it saved may carry copies handed on to this phone. */
    suspend fun receiveBridge() {
        val session = current() ?: return
        session.bridgePending = true
        takeBridge(session)
    }

    /** Takes a promoted manager's handed-on copies once per handoff; until that works, each poll tries again. */
    private suspend fun takeBridge(session: Session) {
        if (!session.bridgePending) return
        try {
            val log = env.log()
            val receipt = env.bridge(log) { handing, bridges ->
                session.custodian.receive(if (handing == null) emptyList() else bridges, handing.orEmpty(), log)
            }
            if (this.session !== session) return
            if (receipt != null) {
                for (alarm in receipt.alarms) notify(MobileUnlockCustodian.Notice.ReleaseAlarm(alarm))
                // A list behind the copy is taken again once the list catches up.
                if (receipt.retake) return
                for (refusal in receipt.refused) {
                    if (refusal.code in OVERTAKEN || !bridgeRefusalsShown.add(refusal.host + " " + refusal.code)) continue
                    post("${label(refusal.host)}'s Handed-On Key Copy Was Refused", "The copy of this host's storage key another " +
                        "manager handed to this phone didn't check (${refusal.code}). This phone answers its unlocks once it has a copy of its own.")
                }
            }
            session.bridgePending = false
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {}
    }

    /**
     * This phone's copies for the manager handoffs it seals at [log]'s head, read now (see [MobileCustodian.handover])
     * through [identity], which the caller holds open. Null when custody isn't running for that list here or this phone
     * isn't one of its custodians.
     */
    suspend fun handover(log: MembershipLog, identity: MobileCustodyIdentity): MobileCustodyHanding? {
        // The caller holds the identity: a session isn't opened here.
        val session = session ?: return null
        val scope = session.scope
        if (session.custodian.storageUncertain || env.scope() != scope || scope.genesis != log.genesisHash() ||
            custodyStanding(log, scope.device) != CustodyStanding.CUSTODIAN) return null
        return session.keys.lend(identity) {
            session.custodian.handover(log, { host ->
                MobileCustodyRead.copy(session.station, scope.genesis, host, scope.device) { session.keys.signRead(it) }
            }) { if (this.session === session) notify(it) }
        }
    }

    // Notices

    fun dismissNotice(id: String) {
        noticeList.removeAll { it.id == id }
        env.changed()
    }

    private fun post(title: String, text: String) {
        if (noticeList.any { it.title == title }) return
        noticeList += Notice(UUID.randomUUID().toString(), title, text)
        while (noticeList.size > MAXIMUM_NOTICES) noticeList.removeAt(0)
        env.changed()
    }

    private fun notify(notice: MobileUnlockCustodian.Notice) = when (notice) {
        is MobileUnlockCustodian.Notice.ReleaseAlarm -> post("Reset ${label(notice.alarm.host)}", notice.alarm.text)
        is MobileUnlockCustodian.Notice.HostCopyUnreadable -> post("${label(notice.host)}'s Key Copy Doesn't Open",
            "The copy of this host's storage key kept for this phone doesn't open. Reset the host and rotate its key.")
        is MobileUnlockCustodian.Notice.GrantRefused -> post("${label(notice.host)} Refused the Unlock",
            "The host couldn't open its storage with the key this phone released. Its key may have changed; try the unlock again.")
        is MobileUnlockCustodian.Notice.CheckFailing -> post("Can't Check ${label(notice.host)}'s Unlock",
            notice.reason + " Astation keeps trying until the request expires.")
        is MobileUnlockCustodian.Notice.Failed -> post("${label(notice.host)}'s Unlock Didn't Complete", notice.reason)
    }

    private fun label(host: String): String = if (host.isEmpty()) "A Host" else MobileHostName.label(hostName(host), host)

    private fun hostName(host: String): String? =
        MobileHostName.read(session?.run { channels[host] ?: unlockOnly[host] }?.name) ?: MobileHostName.read(env.hostName(host))

    // Channels

    private fun fetch(host: String, session: Session) {
        val now = env.wall()
        session.waiting[host]?.entries?.removeAll { it.value.expires <= now }
        if (session.waiting[host]?.isEmpty() == true) session.waiting.remove(host)
        val waiting = session.waiting[host] ?: return closeIdleChannel(host, session)
        (session.channels[host] ?: session.unlockOnly[host])?.let { entry ->
            val channel = entry.channel
            if (!entry.ready || !entry.unlocks || channel == null || entry.retryAt > now) return
            for ((unlockId, value) in waiting) {
                if ((session.flow.knows(unlockId) && !session.flow.wantsChannel(unlockId)) || unlockId in entry.asked) continue
                channel.sendUnlockGet(unlockId, value.hinted)?.let { entry.asked[unlockId] = it }
            }
            return
        }
        session.channelRetry[host]?.let { if (it.second > now) return }
        // A host that asks by itself is answered by itself over this phone's own channel only. Any other request of a
        // linked host is on its link already, and one this phone knows needs no fetch.
        if (waiting.keys.any(session.flow::wantsChannel) || (host !in linked && !waiting.keys.all(session.flow::knows)))
            open(host, session, Opening.UNLOCK)
    }

    /** A host that needs this phone's keys gets a channel only if that needs no owner prompt. */
    private fun reachKeys(host: String, session: Session) {
        if (session.channels[host] != null) return
        session.channelRetry[host]?.let { if (it.second > env.wall()) return }
        open(host, session, Opening.QUIET)
    }

    /**
     * Runs [use] on this phone's channel to [host] for something the owner does now: the one that is open, or a new one,
     * which asks for their confirmation by [reason] unless that is live.
     */
    private suspend fun <T> withChannel(host: String, session: Session, reason: String,
        use: suspend (Channel, MobileUnlockChannel) -> T): T {
        var entry = session.channels[host] ?: open(host, session, Opening.OWNER, reason)
        entry.uses += 1
        try {
            val channel = try { entry.up.await() } catch (_: NeedsOwner) {
                // It was being opened for something that may not ask.
                entry.uses -= 1
                entry = session.channels[host] ?: open(host, session, Opening.OWNER, reason)
                entry.uses += 1
                entry.up.await()
            }
            return use(entry, channel)
        } finally {
            entry.uses -= 1
            if (session.channels[host] === entry) closeIdleChannel(host, session)
        }
    }

    private fun open(host: String, session: Session, opening: Opening, reason: String = ""): Channel {
        val entry = Channel(unlockOnly = opening == Opening.UNLOCK)
        val channels = session.beside(entry)
        channels[host] = entry
        entry.job = work.launch {
            try {
                val events: (ChannelEvent) -> Unit = { event -> channelEvent(host, entry, event, session) }
                val channel = when (opening) {
                    Opening.OWNER -> env.connect(host, reason, events)
                    Opening.QUIET -> env.connectQuietly(host, events)
                    Opening.UNLOCK -> MobileUnlockOnlyChannel(env.connectForUnlock(host) { MobileUnlockOnlyChannel.heard(it)?.let(events) })
                }
                if (this@MobileCustody.session !== session || channels[host] !== entry) { channel.close(); return@launch }
                entry.channel = channel
                if (entry.ready) channelReady(host, entry, session)
            } catch (cancelled: CancellationException) {
                if (channels[host] === entry) channels.remove(host)
                throw cancelled
            } catch (error: Exception) {
                entry.up.completeExceptionally(error)
                if (channels[host] !== entry) return@launch
                channels.remove(host)
                // Only a channel the app opens by itself waits its turn.
                if (opening != Opening.OWNER && error !is NeedsOwner) backOff(host, session)
            } finally {
                if (entry.channel == null) entry.up.completeExceptionally(IOException("The channel closed."))
            }
        }
        return entry
    }

    private fun channelEvent(host: String, entry: Channel, event: ChannelEvent, session: Session) {
        val channels = session.beside(entry)
        if (this.session !== session || channels[host] !== entry) return
        when (event) {
            is ChannelEvent.Ready -> {
                entry.name = event.name
                entry.creds = "host.creds" in event.features
                if (!entry.unlockOnly) credReported(host, event.cred, session)
                entry.unlocks = unlockAllowed(event.features)
                entry.keys = keysAllowed(event.features)
                if (!entry.unlocks) session.waiting.remove(host)
                if (!entry.unlocks && !entry.keys && !entry.creds) {
                    close(entry, session)
                    channels.remove(host)
                    return
                }
                entry.ready = true
                if (entry.channel != null) channelReady(host, entry, session)
            }
            is ChannelEvent.Update -> when (event.op) {
                "unlock_pending" -> {
                    val pending = try { unlockPendingRead(event.json) } catch (_: Exception) { return }
                    entry.begun[pending.re]?.let { begun ->
                        // From here it is as one a hint named.
                        session.waiting.getOrPut(host) { mutableMapOf() }[pending.unlockId] =
                            Waiting(UnlockPlain(pending.requestHash), env.wall() + MobileUnlockCustodian.WINDOW_MS)
                        val open = queue.firstOrNull { it.prompt.unlockId == pending.unlockId }
                        if (open != null) begun.complete(open) else arriving[pending.unlockId] = begun
                    }
                    val hinted = session.waiting[host]?.get(pending.unlockId)?.hinted ?: return
                    if ((try { unlockPendingMatches(pending, hinted) } catch (_: Exception) { false }) != true) return
                    entry.answered = true
                    entry.refusals = 0
                    session.channelRetry.remove(host)
                    session.flow.request(pending.unlockId, pending.request, pending.signature,
                        MobileUnlockCustodian.Path.Channel(host, entry.unlockOnly), pending.ask)
                }
                "unlock_result" -> {
                    val result = try { unlockResultRead(event.json) } catch (_: Exception) { return }
                    entry.answered = true
                    session.flow.result(result.unlockId, result.outcome, host)
                    if (result.outcome != UnlockOutcome.REFUSED) session.waiting[host]?.remove(result.unlockId)
                    closeIdleChannel(host, session)
                }
                "cred_requests_result", "cred_answer_result" -> session.requests.receive(event.op, event.json)
                "key_info", "key_put_result" -> {
                    val reply = try { MobileKeyCustodian.Reply.read(event.op, event.json) } catch (_: Exception) { null } ?: return
                    keyController.channelReply(host, reply)
                }
            }
            is ChannelEvent.Cred -> credReported(host, event.cred, session)
            is ChannelEvent.Refused -> {
                session.requests.refused(event.re, event.code.orEmpty())
                entry.begun[event.re]?.completeExceptionally(
                    if (event.code == "stale_target") MobileHostLocks.alreadyUnlocked() else HostWorkRefused(event.code.orEmpty()))
                if (keyController.channelRefused(host, event.re, event.code.orEmpty())) return
                // A refused `unlock_get` (`busy`, say) is asked again after a backoff.
                val unlockId = entry.asked.entries.firstOrNull { it.value == event.re }?.key ?: return
                entry.asked.remove(unlockId)
                entry.refusals += 1
                entry.retryAt = env.wall() + pollDelay(entry.refusals)
            }
            ChannelEvent.Closed -> {
                channels.remove(host)
                session.flow.pathLost(MobileUnlockCustodian.Path.Channel(host, entry.unlockOnly))
                if (!entry.unlockOnly) keyController.channelClosed(host)
                ended(entry, session)
                // Closed (or refused by the Station) before the host answered: the next try waits its turn.
                if (!entry.answered && session.waiting[host]?.isEmpty() == false) backOff(host, session)
            }
        }
    }

    /**
     * A ready channel fetches every hinted unlock again (a resend after the answer gets the same answer), and starts a
     * key exchange when the host lists `host.keys`.
     */
    private fun channelReady(host: String, entry: Channel, session: Session) {
        val channel = entry.channel ?: return
        val now = env.wall()
        if (entry.unlocks) for ((unlockId, value) in session.waiting[host].orEmpty()) {
            if (value.expires > now && (!entry.unlockOnly || session.flow.byItself(unlockId))) channel.sendUnlockGet(unlockId, value.hinted)?.let { entry.asked[unlockId] = it }
        }
        if (entry.keys) keyController.channelReady(host)
        if (entry.creds) session.requests.ask(host)
        entry.up.complete(channel)
        closeIdleChannel(host, session)
    }

    /** The next try at [host]'s channel waits its turn, doubling up to a minute. */
    private fun backOff(host: String, session: Session) {
        val failures = (session.channelRetry[host]?.first ?: 0) + 1
        session.channelRetry[host] = failures to env.wall() + pollDelay(failures)
    }

    /** Closes [host]'s channel once nothing waits on it: an unlock, a list of requests, something the owner does, or a key
     * exchange; and the host no longer needs this phone's keys. The one opened with nobody asked closes as soon as no
     * unlock is left that is still to be read or is answered by itself: a person's answer goes over another
     * ([answering]). */
    private fun closeIdleChannel(host: String, session: Session) {
        session.unlockOnly[host]?.takeIf { it.channel != null && session.waiting[host].orEmpty().keys.none(session.flow::byItself) }?.let {
            session.unlockOnly.remove(host)
            close(it, session)
        }
        val entry = session.channels[host] ?: return
        if (entry.channel == null || entry.uses > 0 || session.waiting[host]?.isEmpty() == false || session.requests.asking(host) ||
            keyController.busy(host) || host in keyController.needed) return
        session.channels.remove(host)
        close(entry, session)
    }

    private fun close(entry: Channel, session: Session) {
        entry.channel?.close()
        entry.job?.cancel()
        ended(entry, session)
    }

    /** What waited on [entry]'s channel hears that it closed. */
    private fun ended(entry: Channel, session: Session) {
        entry.up.completeExceptionally(IOException("The channel closed."))
        entry.begun.values.forEach { it.completeExceptionally(IOException("The channel closed.")) }
        entry.channel?.let(session.requests::closed)
    }

    // Session

    private suspend fun current(): Session? {
        val scope = env.scope() ?: run { reset(); return null }
        session?.let { if (it.scope == scope && !it.custodian.storageUncertain) return it }
        return opening.withLock {
            session?.let { if (it.scope == scope && !it.custodian.storageUncertain) return@withLock it }
            // A custodian whose write failed is read again from its store; its open unlocks close, and the hosts resend.
            end(keepOffers = offered == scope)
            try {
                val log = env.log()
                if (log.genesisHash() != scope.genesis) return@withLock null
                val keys = env.keys(scope)
                val store = env.store(scope)
                val custodian = MobileCustodian(log.accountId(), scope.genesis, scope.device, MobileCustodyKeys.ENC, keys, store.read(),
                    store::write, env::wall, keys::bridgeKey)
                if (env.scope() != scope) return@withLock null
                val made = Session(scope, keys, custodian, env.station(scope))
                made.flow = MobileUnlockCustodian(custodian, flowEnvironment(made), work)
                made.locks = MobileHostLocks(scope, made.station, custodian, lockEnvironment(made))
                made.requests = MobileCredRequests(requestEnvironment(made))
                session = made
                agent?.let { made.requests.ask(it.first) }
                if (offered != scope) {
                    offered = scope
                    lockChanged()
                }
                takeBridge(made)
                env.pendingRemoval()?.let { (host, generation) ->
                    if (session === made) offerRemoval(host, generation, "Removing it didn't finish.")
                }
                made
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        }
    }

    private fun keyEnvironment() = object : MobileKeyController.Environment {
        override fun scope() = env.scope()
        override suspend fun log() = env.log()
        override suspend fun keys(scope: Scope) = env.accountKeys(scope)
        override fun readBook(scope: Scope) = env.keyBook(scope)?.read()?.let { MobileKeyBook.read(String(it, Charsets.UTF_8)) }
        override fun writeBook(scope: Scope, book: MobileKeyBook) =
            (env.keyBook(scope) ?: throw MobileDeviceIdentityFailure("context_changed")).write(book.json().toByteArray(Charsets.UTF_8))
        override suspend fun <T> withSigner(scope: Scope, block: (MobileKeySigner) -> T) = env.withKeySigner(scope, block)
        override suspend fun resealProjects(scope: Scope, kid: String) = env.resealProjects(scope, kid)
        override suspend fun resealRows(scope: Scope, kids: List<String>, delete: Int) = env.resealRows(scope, kids, delete)
        override fun station(scope: Scope) = env.keyStation(scope)
        override suspend fun hintKeys(scope: Scope): AppKeyProvider = env.keys(scope)
        override suspend fun <T> withHintKeys(keys: AppKeyProvider, block: () -> T) = env.withKeys(keys as MobileCustodyKeys, block)
        override val encKeyId = MobileCustodyKeys.ENC
        override fun send(host: String, operation: MobileKeyController.Operation): String? {
            val entry = session?.channels?.get(host) ?: return null
            if (!entry.ready || !entry.keys) return null
            val channel = entry.channel as? MobileKeyChannel ?: return null
            return when (operation) {
                MobileKeyController.Operation.KeyGet -> channel.sendKeyGet()
                is MobileKeyController.Operation.KeyPut -> channel.sendKeyPut(operation.state, operation.grants)
            }
        }
        override fun ready() = session?.channels?.filter { (_, entry) -> entry.ready && entry.keys && entry.channel != null }?.keys?.toList()
            .orEmpty()
        override fun reach(host: String) { session?.let { reachKeys(host, it) } }
        override fun settled(host: String) { session?.let { closeIdleChannel(host, it) } }
        override fun changed() = env.changed()
        override fun wall() = env.wall()
    }

    private fun requestEnvironment(session: Session) = object : MobileCredRequests.Environment {
        override fun channel(host: String) = credChannel(host, session)
        override fun changed() { if (this@MobileCustody.session === session) lockChanged() }
        override fun settled(host: String) { if (this@MobileCustody.session === session) closeIdleChannel(host, session) }
        override fun wall() = env.wall()
    }

    private fun lockEnvironment(session: Session) = object : MobileHostLocks.Environment {
        override suspend fun log() = env.log()
        private fun front() { if (!env.inFront()) throw MobileDeviceIdentityFailure("context_changed") }
        override suspend fun sign(request: SignRequest, log: MembershipLog, confirmed: Boolean): ByteArray {
            front()
            return env.signHostLock(session.scope, request, log, confirmed)
        }
        override fun send(host: String, lock: CredSigned) { credChannel(host, session)?.sendHostLock(lock) }
        override suspend fun reportUnlocked(host: String) {
            val scope = session.scope
            front()
            MobileCustodyRead.unlocked(session.station, scope.genesis, host, scope.device) { input ->
                env.withKeys(session.keys) { session.keys.signRead(input) }
            }
        }
        override fun stored() { if (this@MobileCustody.session === session) lockChanged() }
        override fun wall() = env.wall()
    }

    private fun flowEnvironment(session: Session) = object : MobileUnlockCustodian.Environment {
        override suspend fun log() = env.log()
        override suspend fun refreshLog() = env.refreshLog()
        override suspend fun fetchCopy(host: String): String? {
            val scope = session.scope
            return MobileCustodyRead.copy(session.station, scope.genesis, host, scope.device) { input ->
                env.withKeys(session.keys) { session.keys.signRead(input) }
            }
        }
        override suspend fun link(host: String): MobileHostLink? = try {
            session.station.hostLink(session.scope.genesis, host).also {
                if (it.copies && this@MobileCustody.session === session) lockByItself(host, session, copy = true) { true }
            }
        } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
        override val keyId = session.keys.keyId
        override suspend fun <T> withKeys(block: () -> T): T = env.withKeys(session.keys, block)
        override fun sign(request: uniffi.atem_client_ffi.UnlockGrantRequest, confirmed: List<uniffi.atem_client_ffi.UnlockConfirmation>,
            log: MembershipLog): uniffi.atem_client_ffi.UnlockGrantWire {
            // The decision that calls this came from the prompt's authentication, or from the core's check of an automatic
            // unlock, whose routine grant is signed only while the app is in front: approve exactly this grant.
            val signing = request.signRequest()
            if (signing.purpose == SigningPurpose.UNLOCK_GRANT_ROUTINE && !env.inFront()) throw MobileDeviceIdentityFailure("context_changed")
            session.keys.approval.approve(signing)
            try { return signUnlockGrant(session.keys, request, confirmed, log, session.custodian) }
            finally { session.keys.approval.withdraw() }
        }
        override fun present(prompt: MobileUnlockCustodian.Prompt, decide: (MobileUnlockCustodian.Decision) -> Unit): () -> Unit =
            if (this@MobileCustody.session !== session) ({})
            else this@MobileCustody.present(prompt, decide).also { closeIdleChannel(prompt.hostId, session) }
        override fun send(path: MobileUnlockCustodian.Path, unlockId: String, body: UnlockAnswerBody) {
            if (this@MobileCustody.session !== session) return
            if (body is UnlockAnswerBody.Grant) session.flow.host(unlockId)?.let {
                session.granted[it] = env.elapsed() + MobileUnlockCustodian.WINDOW_MS
            }
            // Answered with no prompt: by itself, or refused by the checks.
            arriving.remove(unlockId)?.let {
                if (body is UnlockAnswerBody.Grant) it.complete(null) else it.completeExceptionally(IOException("The unlock was refused."))
            }
            when (path) {
                is MobileUnlockCustodian.Path.Link -> env.sendLink(path.id, unlockId, body)
                is MobileUnlockCustodian.Path.Channel ->
                    (if (path.unlockOnly) session.unlockOnly else session.channels)[path.host]?.channel?.sendUnlockAnswer(unlockId, body)
            }
        }
        override fun revoke(host: String, generation: ULong) = removeHost(host, generation, session.scope)
        override fun accepted(host: String) = accepted(host, session)
        override fun notify(notice: MobileUnlockCustodian.Notice) {
            if (this@MobileCustody.session === session) this@MobileCustody.notify(notice)
        }
        override fun after(delayMs: Long, work: () -> Unit) = env.after(delayMs, work)
        override fun elapsed() = env.elapsed()
    }

    // Presentation

    /** The custody part of the app's state, for the Flutter bridge. */
    fun presentation(): Map<String, Any> {
        // Flutter's model reads at most 64.
        val removals = removalList.take(MAXIMUM_PRESENTED).map { removal ->
            val row = mutableMapOf<String, Any>("host" to removal.host, "generation" to removal.generation.toLong(),
                "reason" to removal.reason, "canCancel" to removal.canCancel)
            hostName(removal.host)?.let { row["hostName"] = it }
            row
        }
        // Titles hold only checked names (in their bidi isolates) and atem_ids.
        val notices = noticeList.map { mapOf("id" to it.id, "title" to it.title, "text" to display(it.text, 1000)) }
        return mapOf("lockRevision" to lockRevision, "hostRemovals" to removals, "custodyNotices" to notices)
    }

    companion object {
        const val POLL_MS = 5_000L
        const val MAXIMUM_POLL_MS = 60_000L
        /** A due rotation runs by rule at most this often. */
        const val ROTATION_MS = 60_000L
        /** For the host's answer to `unlock_begin`, and for the checks of what it began. */
        const val BEGIN_MS = 20_000L
        const val MAXIMUM_NOTICES = 8
        const val MAXIMUM_PRESENTED = 64

        /** Refusals of a copy that is no longer current (a newer copy, or the host or this phone's standing changed): nothing to show. */
        val OVERTAKEN = setOf("stale", "host_not_current", "host_trust_gen_not_current", "not_a_custodian")

        fun pollDelay(failures: Int): Long = minOf(POLL_MS shl minOf(failures, 8), MAXIMUM_POLL_MS)

        /**
         * A manager's message hints ride the custody poll; a failure here leaves the rest of the poll as it is. [member] is
         * this device as the list has it, [receive] the session's reader (null for a repeat).
         */
        suspend fun readMessageHints(station: MobileCustodyStationApi, genesis: String, member: MemberInfo?,
            receive: suspend (String) -> MobileAstationMessage?, hinted: (MobileAstationMessage) -> Unit) {
            if (member?.status != MemberStatusKind.ACTIVE || "manage" !in member.roles) return
            readHints({ station.messageHints(genesis, member.deviceId) }, receive, hinted)
        }

        /** The same for the hints about the tasks a device without `manage` sent: a manager's list says more by itself. */
        suspend fun readTaskHints(station: MobileCustodyStationApi, genesis: String, member: MemberInfo?,
            receive: suspend (String) -> MobileTaskHint?, hinted: (MobileTaskHint) -> Unit) {
            if (member?.status != MemberStatusKind.ACTIVE || "control" !in member.roles || "manage" in member.roles) return
            readHints({ station.taskHints(genesis, member.deviceId) }, receive, hinted)
        }

        private suspend fun <T : Any> readHints(read: suspend () -> List<String>, receive: suspend (String) -> T?, hinted: (T) -> Unit) {
            val hints = try { read() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return }
            for (json in hints) {
                val hint = try { receive(json) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
                if (hint != null) hinted(hint)
            }
        }

        fun removalReason(error: Exception): String = when ((error as? MobileDeviceIdentityFailure)?.reason) {
            "confirmation_required" -> "The removal wasn't confirmed."
            "busy" -> "Another account change is in progress."
            "approval_pending", "decision_pending" -> "Another account change is waiting, or the account's list needs review."
            else -> "Removing the host didn't finish. Check the connection and retry."
        }

        fun display(value: String, limit: Int = 200): String = buildString {
            var count = 0
            var index = 0
            while (index < value.length && count < limit) {
                val point = value.codePointAt(index)
                index += Character.charCount(point)
                val type = Character.getType(point)
                if (type == Character.CONTROL.toInt() || type == Character.FORMAT.toInt()) continue
                appendCodePoint(point)
                count += 1
            }
        }
    }
}

/** What custody uses of this device's identity: [MobileDeviceIdentity] in the app. */
internal interface MobileCustodyIdentity : java.io.Closeable {
    val deviceId: String
    fun signUnlockGrant(request: SignRequest, approval: MobileUnlockGrantApproval): ByteArray
    fun signCustodyRead(input: ByteArray): ByteArray
    fun openCustody(enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray): ByteArray
    /** The key a manager handoff handed on for [host]'s bridged [copy], kept in [station]'s home checkpoint. */
    fun custodyBridgeKey(station: String, host: String, copy: String): ByteArray? = null
}

/**
 * This phone's custody keys, attached to its identity only inside [attach] or [lend]; [attach] opens it on first use.
 * Bridged keys are read from [station]'s home checkpoint.
 */
internal class MobileCustodyKeyProvider(override val keyId: String, private val authPublic: ByteArray, private val encPublic: ByteArray,
    private val station: String? = null, private val openIdentity: () -> MobileCustodyIdentity) : MobileCustodyKeys {
    override val approval = MobileUnlockGrantApproval()
    // Unsynchronized: MainActivity calls attach (withKeys) and lend (handover, inside withManager) only under identityLock.
    private var attached = false
    private var identity: MobileCustodyIdentity? = null

    fun <T> attach(block: () -> T): T {
        check(!attached)
        attached = true
        try { return block() }
        finally {
            attached = false
            identity?.close()
            identity = null
        }
    }

    override suspend fun <T> lend(identity: MobileCustodyIdentity, block: suspend () -> T): T {
        check(!attached)
        if (identity.deviceId != keyId) throw MobileDeviceIdentityFailure("context_changed")
        attached = true
        this.identity = identity
        // The lender closes it.
        try { return block() } finally {
            attached = false
            this.identity = null
        }
    }

    override fun bridgeKey(host: String, copy: String): ByteArray? = station?.let { identity().custodyBridgeKey(it, host, copy) }

    private fun identity(): MobileCustodyIdentity {
        if (!attached) throw MobileDeviceIdentityFailure("context_changed")
        return identity ?: openIdentity().also {
            if (it.deviceId != keyId) { it.close(); throw MobileDeviceIdentityFailure("context_changed") }
            identity = it
        }
    }

    override fun publicKey(keyId: String): PublicKeyData = when (keyId) {
        this.keyId -> PublicKeyData(KeyAlg.P256, authPublic.copyOf())
        MobileCustodyKeys.ENC -> PublicKeyData(KeyAlg.X25519, encPublic.copyOf())
        else -> throw ProviderException.UnknownKey()
    }

    override fun sign(request: SignRequest): ByteArray {
        if (request.keyId != keyId) throw ProviderException.UnknownKey()
        return provider { identity().signUnlockGrant(request, approval) }
    }

    override fun signRead(input: ByteArray): ByteArray = identity().signCustodyRead(input)

    override fun x25519(keyId: String, peer: ByteArray): ByteArray = throw ProviderException.UnknownKey()

    override fun hpkeOpen(keyId: String, enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray): ByteArray {
        if (keyId != MobileCustodyKeys.ENC) throw ProviderException.UnknownKey()
        return provider { identity().openCustody(enc, ct, info, aad) }
    }

    private fun provider(work: () -> ByteArray): ByteArray = try { work() }
        catch (error: ProviderException) { throw error }
        catch (error: Exception) { throw ProviderException.Failed(error.message ?: "The key store failed.") }
}

/** This phone's own channel to a host, used only for unlocks, `key_get` and `key_put`, `host.creds`, and its [items]. */
internal class MobileCustodyChannel(private val relay: MobileMemberRelay, private val client: ClientConnection,
    private val info: WelcomeInfo, private val device: String, override val items: MobileHostItems,
    private val elapsed: () -> Long = SystemClock::elapsedRealtime) : MobileUnlockChannel, MobileKeyChannel {
    private var closed = false
    private var sessions: CompletableDeferred<List<SessionInfo>>? = null

    override fun sendUnlockGet(unlockId: String, hinted: UnlockPlain) =
        send { client.sendUnlockGet(unlockId, hinted, elapsed().toULong()) }

    override fun sendUnlockBegin() = send { client.sendUnlockBegin(elapsed().toULong()) }

    override fun sendUnlockAnswer(unlockId: String, body: UnlockAnswerBody) =
        send { client.sendUnlockAnswer(unlockId, body, elapsed().toULong()) } != null

    override fun sendCredRequests() = send { client.sendCredRequests(elapsed().toULong()) }

    override fun sendCredAnswer(requestId: String, answer: CredAnswer) =
        send { client.sendCredAnswer(requestId, answer, elapsed().toULong()) }

    override fun sendHostLock(lock: CredSigned) = send { client.sendHostLock(lock, elapsed().toULong()) } != null

    override fun sendKeyGet() = send { client.sendKeyGet(elapsed().toULong()) }

    override fun sendKeyPut(state: KeySignedState?, grants: List<KeyGrantWire>) =
        send { client.sendKeyPut(state, grants, elapsed().toULong()) }

    override suspend fun reply(need: String, session: String, text: String) {
        // A message names the session's process, which the host's list gives.
        val listed = sessions?.takeIf { it.isActive } ?: CompletableDeferred<List<SessionInfo>>().also { sessions = it }
        send { client.list(elapsed().toULong()) } ?: throw HostWorkRefused("disconnected")
        val running = withTimeout(LIST_MS) { listed.await() }.filter { it.state == "running" }
        items.sessions(running.map { it.sessionId }.toSet())
        val row = running.firstOrNull { it.sessionId == session } ?: throw AgentRequestRefused("The agent’s session has ended.")
        items.reply(need, "member:$device", JSONObject(itemTargetSession(info.accountId, info.atemDeviceId, info.hostTrustGen,
            row.sessionId, row.processGen)), text)
    }

    private fun send(operation: () -> Outgoing): String? {
        if (closed || relay.ended) return null
        return try { operation().let { relay.frame(it.frame); it.id } } catch (_: Exception) { null }
    }

    /** Reads frames until the channel ends or its authorization runs out; then [events] hears `Closed`. */
    suspend fun serve(authorizedUntil: Long, events: (MobileCustody.ChannelEvent) -> Unit) {
        try {
            while (!closed) {
                val frame = withTimeoutOrNull((authorizedUntil - elapsed()).coerceAtLeast(1)) { relay.receive() } ?: return
                val heard = client.onFrame(frame, elapsed().toULong())
                if (heard.any { it is ClientEvent.Session && it.op == "sessions" } &&
                    heard.any { it is ClientEvent.Registry && it.outcome == "applied" }) sessions?.complete(client.sessions())
                for (event in heard) when (event) {
                    is ClientEvent.Outgoing -> relay.frame(event.frame)
                    is ClientEvent.Fenced -> return
                    is ClientEvent.MembershipHead -> if (event.head != info.head) return
                    is ClientEvent.Family -> {
                        val op = event.op
                        if (event.family == "session" && op != null && !(op == "host_work_result" && items.receive(event.json)))
                            events(MobileCustody.ChannelEvent.Update(op, event.json))
                    }
                    is ClientEvent.CredChanged -> events(MobileCustody.ChannelEvent.Cred(event.cred))
                    is ClientEvent.Error -> {
                        items.refused(event.re, event.code)
                        event.re?.let { events(MobileCustody.ChannelEvent.Refused(it, event.code)) }
                    }
                    else -> {}
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { /* The channel ended. */ }
        finally {
            val open = !closed
            close()
            if (open) events(MobileCustody.ChannelEvent.Closed)
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        items.disconnect()
        sessions?.completeExceptionally(HostWorkRefused("disconnected"))
        try { client.disconnect() } catch (_: Exception) {}
        relay.close()
    }

    companion object {
        /** For the host's list of its sessions. */
        const val LIST_MS = 15_000L
    }
}

package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.CustodyStanding
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyHost
import uniffi.atem_client_ffi.KeyInfoMessage
import uniffi.atem_client_ffi.KeyItemOutcome
import uniffi.atem_client_ffi.KeyModeKind
import uniffi.atem_client_ffi.KeyPutResultInfo
import uniffi.atem_client_ffi.KeySigned
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.custodyStanding
import uniffi.atem_client_ffi.keyCurrentKid
import uniffi.atem_client_ffi.keyListedKids
import uniffi.atem_client_ffi.keyStateRequest

/**
 * A phone as a key custodian of K rotation v2 (e2e-encryption.md "K rotation v2 (#234)"), as native-remote's
 * RemoteKeyController. A host that lacks a grant, a state or `on` hints `key_needed`; the phone answers while
 * Astation is in front, with no notification, over the host's r9 channel: `key_get`, then `key_put`, then `key_get`
 * again. Signing is routine (no prompt). A state of this phone's goes to the Station before any host gets it; an `on`
 * the Station refuses for now goes to no host. Confined to the main thread.
 */
internal class MobileKeyController(private val env: Environment, private val work: CoroutineScope) {
    sealed class Operation {
        data object KeyGet : Operation()
        class KeyPut(val state: KeySignedState?, val grants: List<KeyGrantWire>) : Operation()
    }

    interface Environment {
        fun scope(): MobileCustody.Scope?
        suspend fun log(): MembershipLog
        /** `K` by kid: every key this phone holds for the account. The caller clears the arrays. */
        suspend fun keys(scope: MobileCustody.Scope): Map<String, ByteArray>
        fun readBook(scope: MobileCustody.Scope): MobileKeyBook?
        fun writeBook(scope: MobileCustody.Scope, book: MobileKeyBook)
        /** Runs [block] with this phone's routine signer (Android opens its identity per operation). */
        suspend fun <T> withSigner(scope: MobileCustody.Scope, block: (MobileKeySigner) -> T): T
        /**
         * Before this phone signs the `on` of [kid], the current key: every live project's repos document stored again
         * under it (projects.md, section 3). Throws when one isn't.
         */
        suspend fun resealProjects(scope: MobileCustody.Scope, kid: String)
        /**
         * Before the same `on`: every memory, skill and vault row still under an older key sealed again. [kids] are the
         * current one, then each older one no `on` has retired. Answers how many rows nobody can seal; when they are at most
         * [delete], they are deleted instead.
         */
        suspend fun resealRows(scope: MobileCustody.Scope, kids: List<String>, delete: Int): Int
        fun station(scope: MobileCustody.Scope): MobileKeyStation
        /** Opens the sealed part of a hint (this phone's `enc` key), under [encKeyId]; usable only inside [withHintKeys]. */
        suspend fun hintKeys(scope: MobileCustody.Scope): AppKeyProvider
        suspend fun <T> withHintKeys(keys: AppKeyProvider, block: () -> T): T
        val encKeyId: String
        /** A `host.keys` operation on [host]'s ready r9 channel: its id, or null when none is ready. */
        fun send(host: String, operation: Operation): String?
        /** Hosts with a ready r9 channel that lists `host.keys`. */
        fun ready(): List<String>
        /** A hinted host with no ready channel: open one if that needs no owner prompt. */
        fun reach(host: String) {}
        /** Nothing waits on [host]'s channel for keys any more. */
        fun settled(host: String) {}
        fun changed() {}
        fun wall(): Long
    }

    private class Host {
        val exchange = MobileKeyCustodian.Exchange()
        var get: String? = null
        var put: Pair<String, MobileKeyCustodian.Put>? = null
        /** A reply is being judged, or a state of this phone's is on its way to the Station first. */
        var working = false
        var retryAt: Long? = null
    }

    private class Session(val scope: MobileCustody.Scope, val keys: AppKeyProvider, val hints: MobileKeyHints) {
        val hosts = mutableMapOf<String, Host>()
        /** Open needs by host, until they expire or resolve. */
        val needs = mutableMapOf<String, Long>()
        var announcing = false
        /** The Station's copies were read once this session. */
        var synced = false
        /** The last look at the account's rows found some nobody can seal: the next one waits until then. */
        var rowsAt = 0L
    }

    private var session: Session? = null
    private val opening = Mutex()

    // Hints and channels

    /** A `key_needed` hint from the Station's list. True for a new open need this phone took. */
    suspend fun receiveHint(json: String): Boolean {
        val session = current() ?: return false
        val log = try { env.log() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return false }
        return receiveHint(json, session, log)
    }

    private suspend fun receiveHint(json: String, session: Session, log: MembershipLog): Boolean {
        val event = try { env.withHintKeys(session.keys) { session.hints.receive(json, log, env.wall().toULong()) } }
            catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return false }
        if (this.session !== session) return false
        return when (event) {
            is MobileKeyHints.Event.Open -> {
                session.needs[event.ref.hostId] = event.expiresAt.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
                start(event.ref.hostId, session)
                true
            }
            is MobileKeyHints.Event.Resolved -> {
                session.needs.remove(event.ref.hostId)
                false
            }
            null -> false
        }
    }

    /** The custody poll: its key hints, then any host whose wait is over and the phone's own pending announcement. */
    suspend fun poll(hints: List<String>) {
        val session = current() ?: return
        if (hints.isNotEmpty()) {
            val log = try { env.log() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
            if (log != null) for (json in hints) {
                if (this.session !== session) return
                receiveHint(json, session, log)
            }
        }
        if (this.session !== session) return
        val now = env.wall()
        session.needs.entries.removeAll { it.value <= now }
        for ((host, entry) in session.hosts.toList()) {
            if (entry.retryAt?.let { it <= now } != true) continue
            entry.retryAt = null
            start(host, session)
        }
        val first = !session.synced
        session.synced = true
        work.launch {
            if (first) learn(session, own = true)
            announce(session)
        }
    }

    /**
     * The list changed or this phone just became a manager: its state goes to the Station again unless the Station
     * still keeps it, and the other managers' states are read again.
     */
    fun resync() {
        work.launch {
            val session = current() ?: return@launch
            session.synced = true
            learn(session, own = true)
            announce(session)
        }
    }

    /** Hosts with an open need this phone took: the ones a channel is kept open for. */
    val needed: Set<String>
        get() {
            val session = existing() ?: return emptySet()
            val now = env.wall()
            return session.needs.filter { it.value > now }.keys.toSet()
        }

    /** Whether an exchange with [host] waits for its reply or the Station: its channel stays open meanwhile. */
    fun busy(host: String): Boolean {
        val entry = session?.hosts?.get(host) ?: return false
        return entry.get != null || entry.put != null || entry.working
    }

    /** An r9 channel to [host] that lists `host.keys` became ready: a new exchange starts with `key_get`. */
    fun channelReady(host: String) {
        val session = existing()
        if (session != null) {
            session.hosts[host] = Host()
            start(host, session)
            return
        }
        work.launch {
            val made = current() ?: return@launch
            if (made.hosts[host] == null) made.hosts[host] = Host()
            start(host, made)
        }
    }

    /** The channel to [host] closed: whatever it waited for is asked again on the next one. */
    fun channelClosed(host: String) {
        val entry = session?.hosts?.get(host) ?: return
        entry.get = null
        entry.put = null
    }

    /** `key_info` or `key_put_result` from [host]'s channel. */
    fun channelReply(host: String, reply: MobileKeyCustodian.Reply) {
        val session = existing() ?: return
        val entry = session.hosts[host] ?: return
        when (reply) {
            is MobileKeyCustodian.Reply.Info -> {
                if (entry.get == null || entry.get != reply.info.re) return
                entry.get = null
                entry.working = true
                work.launch { received(reply.info, host, entry, session) }
            }
            is MobileKeyCustodian.Reply.Result -> {
                val sent = entry.put ?: return
                if (sent.first != reply.result.re) return
                entry.put = null
                entry.working = true
                work.launch { received(reply.result, sent, host, entry, session) }
            }
        }
    }

    /** The host refused a `key_get` or `key_put` this phone sent as [re]. True when it was one of this phone's. */
    fun channelRefused(host: String, re: String, code: String): Boolean {
        val session = existing() ?: return false
        val entry = session.hosts[host] ?: return false
        if (entry.get != re && entry.put?.first != re) return false
        entry.get = null
        entry.put = null
        if (MobileKeyCustodian.Refusal.of(code) == MobileKeyCustodian.Refusal.Busy) entry.retryAt = env.wall() + RETRY_DELAY
        settle(host, entry)
        return true
    }

    /**
     * A `k_backup` this phone committed names [kid] first. Only now may it sign `enabling` for it (or `on`, when the
     * list names one kid); the state goes to the Station, then every ready host gets `key_get`.
     */
    suspend fun committed(kid: String) {
        val session = current() ?: return
        try { markCommitted(kid, session.scope) } catch (_: Exception) { return }
        env.changed()
        announce(session)
    }

    /**
     * The durable "committed, not yet announced" marker for [kid] in [scope]'s book: written before a rotation's
     * pending key is cleared. Each poll's announcement signs and stores the state until the Station keeps it.
     */
    fun markCommitted(kid: String, scope: MobileCustody.Scope) {
        val book = book(scope)
        book.committed = kid
        book.failure = null
        book.waitingForKeys = false
        env.writeBook(scope, book)
    }

    /**
     * A rotation stopped; the Account screen shows why while it stays due. A key this phone doesn't hold is a wait
     * ([MobileKeyBook.waitingForKeys]), not a failure.
     */
    suspend fun rotationStopped(error: Throwable) {
        val session = current() ?: return
        try {
            val book = book(session)
            book.waitingForKeys = error is MobileKeyRotationError.KeysMissing
            book.failure = if (book.waitingForKeys) null else MobileKeyRotationError.reason(error)
            env.writeBook(session.scope, book)
        } catch (_: Exception) { return }
        env.changed()
    }

    /**
     * The kids with a verified `on`, after reading the other current managers' states from the Station: what a
     * rotation keeps after the new key. Call it without the identity held.
     */
    suspend fun onKids(): Set<String> {
        val session = current() ?: return emptySet()
        learn(session, own = false)
        if (this.session !== session) return emptySet()
        return try { book(session).on } catch (_: Exception) { emptySet() }
    }

    /**
     * What a pairing at [log] (after the new host's `add_host`) hands [host], with the [keys] and [signer] the caller
     * holds under the identity. None when the scope isn't [log]'s.
     */
    fun pairingItems(log: MembershipLog, host: KeyHost, keys: Map<String, ByteArray>, signer: MobileKeySigner):
        Pair<KeySignedState?, List<KeyGrantWire>> {
        val scope = env.scope() ?: return null to emptyList()
        if (log.genesisHash() != scope.genesis || signer.deviceId != scope.device) return null to emptyList()
        val book = book(scope)
        val on = keyCurrentKid(log)?.let { current ->
            book.own(KeyModeKind.ON, current, scope.device)?.takeIf { it.stateHash in book.stored }?.wire
        }
        return MobilePairingKeyItems.build(log, host, keys, book.retired, on, signer)
    }

    /** Where the key stands at [log]; [hosts] are the hosts current there. Reads only the saved book. */
    fun status(log: MembershipLog, hosts: List<String>, due: Boolean): MobileKeyStatus {
        val scope = env.scope() ?: return MobileKeyStatus.Unavailable
        if (log.genesisHash() != scope.genesis) return MobileKeyStatus.Unavailable
        val book = try { book(scope) } catch (_: Exception) { return MobileKeyStatus.Unavailable }
        return MobileKeyStatus.read(log, book, hosts, due)
    }

    /**
     * The owner confirmed deleting the [count] rows nobody can seal under [kid], the current key: they are gone, unless
     * more were found. Every ready host is asked again. False when some are left.
     */
    suspend fun deleteUnreadableRows(kid: String, count: Int): Boolean {
        val session = current() ?: return false
        try {
            val log = env.log()
            if (keyCurrentKid(log) != kid || !resealRows(log, session, delete = count)) return false
        } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return false }
        for (host in env.ready()) start(host, session)
        return true
    }

    /** The saved book for the current scope, or null. */
    fun savedBook(): MobileKeyBook? = env.scope()?.let { scope -> try { book(scope) } catch (_: Exception) { null } }

    /** The account, list or device changed, or the phone signed out. */
    fun reset() { session = null }

    // The exchange

    private fun start(host: String, session: Session) {
        val entry = session.hosts.getOrPut(host) { Host() }
        if (entry.get != null || entry.put != null || entry.working) return
        val id = env.send(host, Operation.KeyGet)
        if (id == null) {
            if (session.needs[host]?.let { it > env.wall() } == true) env.reach(host)
            return
        }
        entry.get = id
    }

    private fun custodian(session: Session, book: MobileKeyBook, keys: Map<String, ByteArray>) =
        MobileKeyCustodian(session.scope.device, keys, book.states, book.retired, book.committed)

    private suspend fun received(info: KeyInfoMessage, host: String, entry: Host, session: Session) {
        var keys: Map<String, ByteArray> = emptyMap()
        try {
            val log = env.log()
            keys = env.keys(session.scope)
            if (!live(session, host, entry)) return
            var book = book(session)
            val custodian = custodian(session, book, keys)
            val head = custodian.head(log, host)
            // The host's claim counts for its status only; `answer` reads what it retires for this answer alone.
            val before = book.json()
            val claim = info.state
            val generation = log.host(host)?.hostTrustGen
            if (claim != null && claim.mode == KeyModeKind.ON && claim.kid == head.currentKid && host in head.hosts && generation != null) {
                book.hostOn(host, claim.kid, generation)
            } else {
                book.hostNotOn(host)
            }
            if (book.json() != before) {
                env.writeBook(session.scope, book)
                env.changed()
            }
            var answer = custodian.answer(info, host, head)
            // What no host sealed again is this phone's to seal before it signs `on`. Until then the grants go alone, and
            // the host is asked again later.
            if (sealsFirst(answer) && !resealed(log, session)) {
                entry.retryAt = env.wall() + RETRY_DELAY
                (answer as? MobileKeyCustodian.Answer.Put)?.let { answer = it.copy(state = null) }
            }
            if (!live(session, host, entry)) return
            val given = entry.exchange.next(answer)
            if (given !is MobileKeyCustodian.Answer.Put) return
            val put = env.withSigner(session.scope) { signer -> custodian.put(given, info, log, signer) } ?: return
            if (!live(session, host, entry)) return
            val known = put.known
            if (put.signed && known != null) {
                book = book(session)
                book.keep(known, keyListedKids(log))
                env.writeBook(session.scope, book)
            }
            if (known != null && known.signer == session.scope.device && known.stateHash !in book.stored) {
                storeThenPut(put, known, host, entry, session)
            } else {
                send(put, host, entry)
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            entry.retryAt = env.wall() + RETRY_DELAY
        } finally {
            keys.values.forEach { it.fill(0) }
            entry.working = false
            settle(host, entry)
        }
    }

    /**
     * The Station keeps this phone's state before any host gets it (only after its 200). A state it doesn't keep goes
     * to no host: the grants go alone, and the host is asked again later.
     */
    private suspend fun storeThenPut(put: MobileKeyCustodian.Put, known: MobileKeyCustodian.KnownState, host: String, entry: Host,
        session: Session) {
        val outcome = store(known, session)
        if (!live(session, host, entry)) return
        if (outcome == MobileKeyStateStore.Stored) {
            send(put, host, entry)
            return
        }
        entry.retryAt = env.wall() + RETRY_DELAY
        put.grantsOnly?.let { send(it, host, entry) }
    }

    private fun send(put: MobileKeyCustodian.Put, host: String, entry: Host) {
        val id = env.send(host, Operation.KeyPut(put.state, put.grants)) ?: return
        entry.put = id to put
    }

    private suspend fun received(result: KeyPutResultInfo, sent: Pair<String, MobileKeyCustodian.Put>, host: String, entry: Host,
        session: Session) {
        var keys: Map<String, ByteArray> = emptyMap()
        try {
            val log = env.log()
            keys = env.keys(session.scope)
            if (!live(session, host, entry)) return
            val book = book(session)
            val custodian = custodian(session, book, keys)
            val outcome = custodian.outcome(result, sent.second, sent.first, custodian.head(log, host)) ?: return
            val current = keyCurrentKid(log)
            for (item in outcome.results) {
                if (item.outcome != KeyItemOutcome.APPLIED && item.outcome != KeyItemOutcome.DUPLICATE) continue
                // The put's state is one this phone signed or checked.
                val state = item.item as? MobileKeyCustodian.Outcome.Item.State ?: continue
                val generation = log.host(host)?.hostTrustGen
                if (state.mode == KeyModeKind.ON && state.kid == current && generation != null) {
                    book.hostOn(host, state.kid, generation)
                    book.verifiedOn(state.kid, keyListedKids(log))
                }
            }
            entry.exchange.record(outcome)
            env.writeBook(session.scope, book)
            env.changed()
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {}
        finally {
            keys.values.forEach { it.fill(0) }
            entry.working = false
        }
        if (live(session, host, entry)) start(host, session)
        settle(host, entry)
    }

    private fun live(session: Session, host: String, entry: Host) = this.session === session && session.hosts[host] === entry

    private fun settle(host: String, entry: Host) {
        if (entry.get == null && entry.put == null && !entry.working) env.settled(host)
    }

    // Announcing

    /**
     * This phone's state for the current kid goes to the Station until it keeps it, then every ready host gets
     * `key_get`: after a commit its `enabling` for the new kid (`on` when the list names one kid), signed only then;
     * later its `on`, once a host's report verified. Retried at each poll.
     */
    private suspend fun announce(session: Session) {
        if (session.announcing) return
        session.announcing = true
        try {
            val log = env.log()
            val current = keyCurrentKid(log) ?: return
            if (this.session !== session) return
            var book = book(session)
            val device = session.scope.device
            val listed = keyListedKids(log)
            var state = book.own(KeyModeKind.ON, current, device)
                ?: if (current in book.on) null else book.own(KeyModeKind.ENABLING, current, device)
            if (state == null && book.committed == current && current !in book.on) {
                val mode = if (listed.size == 1) KeyModeKind.ON else KeyModeKind.ENABLING
                if (mode == KeyModeKind.ON && !resealed(log, session)) return
                val made = env.withSigner(session.scope) { signer -> keyStateRequest(log, device, mode, current).use(signer::sign) }
                if (made !is KeySigned.State || this.session !== session) return
                val known = MobileKeyCustodian.KnownState.read(made.state)
                book = book(session)
                book.keep(known, listed)
                env.writeBook(session.scope, book)
                state = known
            }
            if (state == null || state.stateHash in book.stored) return
            val outcome = store(state, session)
            if (this.session !== session) return
            if (outcome != MobileKeyStateStore.Stored && outcome != MobileKeyStateStore.Superseded) return
            for (host in env.ready()) start(host, session)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {}
        finally { session.announcing = false }
    }

    /** A new `on`, or a host that waits for one and can't name the repos of some rows. */
    private fun sealsFirst(answer: MobileKeyCustodian.Answer): Boolean = when (answer) {
        is MobileKeyCustodian.Answer.Put -> (answer.state as? MobileKeyCustodian.StatePlan.Sign)?.mode == KeyModeKind.ON
        is MobileKeyCustodian.Answer.NoPut -> answer.reason is MobileKeyCustodian.Reason.RowsLeft
    }

    /** Whether every row and every live project's repos are sealed under [log]'s current key, so its `on` may be signed. */
    private suspend fun resealed(log: MembershipLog, session: Session): Boolean = try {
        // A list with one key has no row under an older one.
        val rows = keyListedKids(log).size == 1 || resealRows(log, session)
        if (rows) env.resealProjects(session.scope, requireNotNull(keyCurrentKid(log)))
        rows
    } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { false }

    /** Whether no row is left under an older key than [log]'s current one ([Environment.resealRows]). */
    private suspend fun resealRows(log: MembershipLog, session: Session, delete: Int = 0): Boolean {
        if (delete == 0 && env.wall() < session.rowsAt) return false
        // Another manager's `on` may have retired a key since: none goes in while its states can't be read.
        if (!learn(session, own = false)) return false
        val book = book(session)
        val kid = requireNotNull(keyCurrentKid(log))
        // The Station took an `on` for it, so nothing is left.
        if (kid in book.on) return true
        val left = env.resealRows(session.scope, keyListedKids(log).filter { it !in book.retired }, delete)
        if (this.session !== session) return false
        session.rowsAt = if (left > 0) env.wall() + ROWS_DELAY else 0
        val latest = book(session)
        if (latest.rowsLeft(kid) != left) {
            latest.rowsLeft = left
            latest.rowsLeftKid = kid
            env.writeBook(session.scope, latest)
            env.changed()
        }
        return left == 0
    }

    /** Stores this phone's [state] at the Station, recording it; null when the Station couldn't be reached. */
    private suspend fun store(state: MobileKeyCustodian.KnownState, session: Session): MobileKeyStateStore? = try {
        val outcome = env.station(session.scope).storeKeyState(state.wire, session.scope.genesis, session.scope.device)
        if (this.session !== session) null else {
            if (outcome == MobileKeyStateStore.Stored || outcome == MobileKeyStateStore.Superseded) {
                val listed = if (outcome == MobileKeyStateStore.Stored && state.mode == KeyModeKind.ON) keyListedKids(env.log()) else null
                if (this.session === session) {
                    val book = book(session)
                    book.stored = book.stored + state.stateHash
                    if (listed != null) book.verifiedOn(state.kid, listed)
                    env.writeBook(session.scope, book)
                    env.changed()
                    // An `on` beat this `enabling`: the Station keeps it, so read it.
                    if (outcome == MobileKeyStateStore.Superseded) learn(session, own = false)
                }
            }
            outcome
        }
    } catch (cancelled: CancellationException) { throw cancelled }
    catch (_: Exception) { null }

    /**
     * Each other current manager's states at the Station, checked at this phone's head as a host would. A checked `on`
     * retires the kids listed after it; a state that doesn't check is ignored. With [own], a state of this phone's the
     * Station no longer keeps is sent again by [announce]. False unless every other manager's were read.
     */
    private suspend fun learn(session: Session, own: Boolean): Boolean {
        val log = try { env.log() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { return false }
        if (log.genesisHash() != session.scope.genesis) return false
        val listed = keyListedKids(log)
        if (listed.isEmpty()) return false
        val station = try { env.station(session.scope) } catch (_: Exception) { return false }
        val device = session.scope.device
        val genesis = session.scope.genesis
        val managers = log.members().map { it.deviceId }.filter { it != device && custodyStanding(log, it) == CustodyStanding.CUSTODIAN }
        val found = mutableListOf<MobileKeyCustodian.KnownState>()
        var complete = true
        for (manager in managers) {
            val kept = try { station.keyStates(genesis, manager) }
                catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { complete = false; continue }
            found += kept.mapNotNull { wire ->
                try {
                    MobileKeyCustodian.KnownState.verified(wire.statement, wire.signature, log)
                        .takeIf { it.signer == manager && it.kid in listed }
                } catch (_: Exception) { null }
            }
        }
        val mine = if (!own) null else try { station.keyStates(genesis, device) }
            catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
        if (this.session !== session) return false
        try {
            val book = book(session)
            val before = book.json()
            for (known in found) {
                book.keep(known, listed)
                if (known.mode == KeyModeKind.ON) book.verifiedOn(known.kid, listed)
            }
            if (mine != null) {
                val kept = mine.mapNotNull { try { MobileKeyCustodian.KnownState.read(it).stateHash } catch (_: Exception) { null } }.toSet()
                book.stored = book.stored.filter { hash -> hash in kept || book.states.none { it.stateHash == hash && it.signer == device } }.toSet()
            }
            if (book.json() == before) return complete
            env.writeBook(session.scope, book)
        } catch (_: Exception) { return false }
        env.changed()
        return complete
    }

    // Session

    private fun book(session: Session) = book(session.scope)

    private fun book(scope: MobileCustody.Scope): MobileKeyBook =
        env.readBook(scope)?.takeIf { it.genesis == scope.genesis } ?: MobileKeyBook(scope.genesis)

    private fun existing(): Session? = session?.takeIf { it.scope == env.scope() }

    private suspend fun current(): Session? {
        val scope = env.scope() ?: run { session = null; return null }
        session?.let { if (it.scope == scope) return it }
        return opening.withLock {
            session?.let { if (it.scope == scope) return@withLock it }
            try {
                val keys = env.hintKeys(scope)
                if (env.scope() != scope) return@withLock null
                Session(scope, keys, MobileKeyHints(scope.device, env.encKeyId, keys)).also { session = it }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        }
    }

    companion object {
        /** A refused or held-back step waits this long before `key_get` again. */
        const val RETRY_DELAY = 60_000L
        /** As often as a host looks for new repo names, which may let a row be sealed after all. */
        const val ROWS_DELAY = 600_000L
    }
}

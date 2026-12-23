package build.agora.astation_mobile

import java.security.MessageDigest
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.CustodyStanding
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyInfoMessage
import uniffi.atem_client_ffi.KeyItemOutcome
import uniffi.atem_client_ffi.KeyMigrationReport
import uniffi.atem_client_ffi.KeyModeKind
import uniffi.atem_client_ffi.KeyNeedKind
import uniffi.atem_client_ffi.KeyPutResultInfo
import uniffi.atem_client_ffi.KeySigned
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.custodyStanding
import uniffi.atem_client_ffi.keyCheckState
import uniffi.atem_client_ffi.keyCurrentKid
import uniffi.atem_client_ffi.keyGrantRequest
import uniffi.atem_client_ffi.keyInfoHost
import uniffi.atem_client_ffi.keyInfoRead
import uniffi.atem_client_ffi.keyListedKids
import uniffi.atem_client_ffi.keyPutResultRead
import uniffi.atem_client_ffi.keyStateParse
import uniffi.atem_client_ffi.keyStateRequest
import uniffi.atem_client_ffi.keyVerifyMigrationReport

/** A channel a custodian opened to answer a host's `key_needed` (`host.keys`); send only when `keysAllowed` holds for its features. */
internal interface MobileKeyChannel {
    /** The `key_get`'s operation id, or null when it wasn't sent. */
    fun sendKeyGet(): String?
    /** The `key_put`'s operation id, or null when it wasn't sent. */
    fun sendKeyPut(state: KeySignedState?, grants: List<KeyGrantWire>): String?
    fun close()
}

/**
 * A key custodian's side of K rotation v2 (e2e-encryption.md "K rotation v2 (#234)", session-v1 R9.16), as
 * native-remote's RemoteKeyCustodian: what this manager puts to a host after its `key_get`. Any current manager
 * answers; the order comes from the newest `k_backup` at this device's committed head. [answer] decides from plain
 * values, [put] signs and seals through the bindings.
 *
 * The owner's rules: `enabling` only for the kid of a `k_backup` this device just committed ([committed]); `on`
 * only after that host's own migration report checks against an `enabling` this device knows, or at once when the
 * newest `k_backup` lists one kid, and never to a host whose report left rows (`remaining` > 0) unless the owner
 * chose to leave them behind for that kid ([leaveRowsFor]); grants only to a host current at this head, sealed to
 * the key its `key_info` gave; never anything under a retired kid, and a retired kid made current again is a
 * failed rotation.
 */
internal class MobileKeyCustodian(
    val device: String,
    /** `K` by kid. */
    val keys: Map<String, ByteArray>,
    val states: List<KnownState>,
    /** Kids retired for good on this device. */
    val retired: Set<String>,
    /** The kid of a `k_backup` this device just committed: the only kid it signs `enabling` for. */
    val committed: String? = null,
    /**
     * The kid whose rows no host could move the owner chose to leave behind on this device: a report's rows left no
     * longer hold back `on` for it. The report must still check.
     */
    val leaveRowsFor: String? = null,
    private val checkReport: ReportCheck = ReportCheck { key, account, host, kid, stateHash, report ->
        try { keyVerifyMigrationReport(key, account, host, kid, stateHash, report) } catch (_: AtemException) { false }
    },
) {
    fun interface ReportCheck {
        fun check(key: ByteArray, account: String, device: String, kid: String, stateHash: String, report: KeyMigrationReport): Boolean
    }

    /**
     * A signed `atem-account-state-v2` this device knows: one it signed, or another manager's copy it verified on
     * intake ([verified]). An `enabling` names what a host's migration report must answer.
     */
    class KnownState internal constructor(val account: String, val signer: String, val mode: KeyModeKind, val kid: String,
        statement: ByteArray, signature: ByteArray) {
        private val bytes = statement.copyOf()
        private val signed = signature.copyOf()
        val statement: ByteArray get() = bytes.copyOf()
        val signature: ByteArray get() = signed.copyOf()
        /** SHA-256 of the statement's bytes, 64 lowercase hex: a migration report's `state_hash`. */
        val stateHash: String = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val wire: KeySignedState get() = KeySignedState(statement, signature)

        override fun equals(other: Any?) = other is KnownState && other.bytes.contentEquals(bytes) && other.signed.contentEquals(signed)
        override fun hashCode() = stateHash.hashCode()
        override fun toString() = "KnownState($mode $kid by $signer)"

        companion object {
            /** The statement read strictly. Its signature isn't checked here: pass only states this device signed or verified on intake. */
            fun read(statement: ByteArray, signature: ByteArray): KnownState =
                keyStateParse(statement).let { KnownState(it.account, it.signer, it.mode, it.kid, statement, signature) }

            fun read(signed: KeySignedState) = read(signed.statement, signed.signature)

            /** Another manager's stored copy, judged at [log]'s head as a host would (steps 1 to 5). */
            fun verified(statement: ByteArray, signature: ByteArray, log: MembershipLog): KnownState {
                keyCheckState(log, statement, signature)
                return read(statement, signature)
            }
        }
    }

    /** What this device's list says at its committed head. */
    data class Head(
        val account: String, val seq: ULong, val hash: String, val frozen: Boolean,
        /** `kids[0]` of the newest `k_backup`; null: no key yet. */
        val currentKid: String?,
        /** Every kid the newest `k_backup` lists, current first. */
        val listed: List<String>,
        /** Of the devices asked about, the key custodians here. */
        val custodians: Set<String>,
        /** Of the hosts asked about, those current here. */
        val hosts: Set<String>,
    ) {
        companion object {
            /** Read from [log] for [device], the [hosts] it may answer and the [signers] of the states it knows. */
            fun of(log: MembershipLog, device: String, hosts: List<String>, signers: List<String> = emptyList()): Head {
                val head = log.head()
                return Head(log.accountId(), head.seq, head.hash, log.frozen() != null, keyCurrentKid(log), keyListedKids(log),
                    (listOf(device) + signers).filter { custodyStanding(log, it) == CustodyStanding.CUSTODIAN }.toSet(),
                    hosts.filter { log.host(it) != null }.toSet())
            }
        }
    }

    sealed class StatePlan {
        abstract val item: Outcome.Item

        /** A state already signed, by this device or another custodian here. */
        data class Send(val known: KnownState) : StatePlan() {
            override val item: Outcome.Item get() = Outcome.Item.State(known.mode, known.kid)
        }

        /** Sign [mode] for [kid], the current kid. */
        data class Sign(val mode: KeyModeKind, val kid: String) : StatePlan() {
            override val item: Outcome.Item get() = Outcome.Item.State(mode, kid)
        }
    }

    sealed class Reason {
        /** This device's list is frozen: nobody signs. */
        data object Frozen : Reason()
        /** This device isn't a key custodian at its head. */
        data object NotCustodian : Reason()
        /** The `key_info` names another host than the channel's, or one this head doesn't list. */
        data object HostNotListed : Reason()
        /** The host's head is ahead of this device's: refresh the list first. */
        data object ListBehind : Reason()
        /** The host's head has this seq with another hash. */
        data object HeadMismatch : Reason()
        /** The host's cred agent is locked: its unlock comes first. */
        data object Locked : Reason()
        /** No `k_backup` yet. */
        data object NoKey : Reason()
        /** The current kid is a retired one: a failed rotation, never served. */
        data object RetiredKid : Reason()
        /** The host lacks the current kid's `K` and this device doesn't hold it. */
        data class KeyNotHeld(val kid: String) : Reason()
        /** The host needs a state and this device knows no `enabling` for the current kid it may send. */
        data object NoEnabling : Reason()
        /** `enabling` counts and the host's migration report isn't ready. */
        data object Migrating : Reason()
        /**
         * The host's report left rows under projects it can't name: no `on` until a report leaves none (the Station
         * refuses it, `migration_incomplete`).
         */
        data class RowsLeft(val remaining: ULong) : Reason()
        /** The report answers no `enabling` this device knows for the current kid. */
        data object ReportUnknown : Reason()
        /** The report's proof doesn't check with the current kid's `K`. */
        data object ReportRefused : Reason()
        /** What is left waits on the host until its next hint ([Exchange]). */
        data object Waiting : Reason()
        /** The host has what this device can give. */
        data object Satisfied : Reason()
    }

    sealed class Answer {
        /** A `key_put`: the state, if any, and the kids to grant, current first, at most 8. */
        data class Put(val state: StatePlan?, val grants: List<String>) : Answer()
        data class NoPut(val reason: Reason) : Answer()
    }

    /** The head [answer] needs from [log]: this device, [host] and the signers of the known states. */
    fun head(log: MembershipLog, host: String): Head = Head.of(log, device, listOf(host), states.map { it.signer })

    // The answer

    /** What to put to [host] (the channel's host id) after its `key_info`, judged at [head]. */
    fun answer(info: KeyInfoMessage, host: String, head: Head): Answer {
        if (head.frozen) return Answer.NoPut(Reason.Frozen)
        if (device !in head.custodians) return Answer.NoPut(Reason.NotCustodian)
        if (info.deviceId != host || host !in head.hosts) return Answer.NoPut(Reason.HostNotListed)
        if (info.head.seq > head.seq) return Answer.NoPut(Reason.ListBehind)
        if (info.head.seq == head.seq && info.head.hash != head.hash) return Answer.NoPut(Reason.HeadMismatch)
        if (info.locked) return Answer.NoPut(Reason.Locked)
        val current = head.currentKid ?: return Answer.NoPut(Reason.NoKey)
        val retired = this.retired + retiring(info, head)
        if (current in retired) return Answer.NoPut(Reason.RetiredKid)

        val held = info.held.toSet()
        // A state the host counts for an older kid (its list behind) counts nothing for this one.
        val counting = info.state?.takeIf { it.kid == current }?.mode
        var reason: Reason = Reason.Satisfied
        val grants = mutableListOf<String>()
        if (current !in held) {
            if (keys.containsKey(current)) grants += current else reason = Reason.KeyNotHeld(current)
        }
        // Older keys open older rows only until `on`: none once it counts or the report is in.
        if (counting != KeyModeKind.ON && info.need != KeyNeedKind.ON && info.migration == null) {
            grants += head.listed.drop(1).filter { it !in held && it !in retired && keys.containsKey(it) }
        }

        var state: StatePlan? = null
        when (counting) {
            KeyModeKind.ON -> {}
            KeyModeKind.ENABLING -> {
                val report = info.migration
                if (report != null && report.remaining > 0uL && leaveRowsFor != current) {
                    if (reason == Reason.Satisfied) reason = Reason.RowsLeft(report.remaining)
                } else if (head.listed.size == 1) {
                    state = on(current, head.account)
                } else if (report != null) {
                    val failure = verify(report, host, current, head.account)
                    if (failure == null) state = on(current, head.account) else if (reason == Reason.Satisfied) reason = failure
                } else if (reason == Reason.Satisfied) {
                    reason = Reason.Migrating
                }
            }
            null -> {
                val enabling = sendable(KeyModeKind.ENABLING, current, head)
                when {
                    head.listed.size == 1 -> state = on(current, head.account)
                    enabling != null -> state = StatePlan.Send(enabling)
                    committed == current -> state = StatePlan.Sign(KeyModeKind.ENABLING, current)
                    reason == Reason.Satisfied -> reason = Reason.NoEnabling
                }
            }
        }
        val capped = grants.take(MAXIMUM_GRANTS)
        return if (state == null && capped.isEmpty()) Answer.NoPut(reason) else Answer.Put(state, capped)
    }

    /** Null when the report answers an `enabling` this device knows and its proof checks with `K`. */
    private fun verify(report: KeyMigrationReport, host: String, kid: String, account: String): Reason? {
        if (report.kid != kid) return Reason.ReportUnknown
        val key = keys[kid] ?: return Reason.KeyNotHeld(kid)
        val expected = states.firstOrNull {
            it.mode == KeyModeKind.ENABLING && it.kid == kid && it.account == account && it.stateHash == report.stateHash
        } ?: return Reason.ReportUnknown
        return if (checkReport.check(key, account, host, kid, expected.stateHash, report)) null else Reason.ReportRefused
    }

    /** This device's own `on` for [kid] if it signed one, else a new one. */
    private fun on(kid: String, account: String): StatePlan =
        states.firstOrNull { it.mode == KeyModeKind.ON && it.kid == kid && it.signer == device && it.account == account }
            ?.let { StatePlan.Send(it) } ?: StatePlan.Sign(KeyModeKind.ON, kid)

    /** A known state a host at this head takes: its signer a custodian here, this device's own first. */
    private fun sendable(mode: KeyModeKind, kid: String, head: Head): KnownState? {
        val usable = states.filter { it.mode == mode && it.kid == kid && it.account == head.account && it.signer in head.custodians }
        return usable.firstOrNull { it.signer == device } ?: usable.firstOrNull()
    }

    // Retired kids

    /** The kids a host's `key_info` retires, not yet in this device's record: it counts `on` for a listed kid. Keep them durably before answering. */
    fun retiring(info: KeyInfoMessage, head: Head): Set<String> {
        val state = info.state
        if (head.frozen || info.deviceId !in head.hosts || info.head.seq > head.seq || state == null || state.mode != KeyModeKind.ON) return emptySet()
        return retiredByOn(state.kid, head.listed) - retired
    }

    // The put

    /** A `key_put`'s items, signed and sealed: send them with [MobileKeyChannel.sendKeyPut]. */
    class Put(
        val state: KeySignedState?,
        val grants: List<KeyGrantWire>,
        /** The put's state as a known state; [signed] when this put signed it (keep it with the known states). */
        val known: KnownState?,
        val signed: Boolean,
        /** The grants' kids, in the put's order. */
        val grantKids: List<String>,
    ) {
        val items: List<Outcome.Item> get() = listOfNotNull(known?.let { Outcome.Item.State(it.mode, it.kid) }) + grantKids.map { Outcome.Item.Grant(it) }

        /** The grants alone, for a host whose state can't go yet. */
        val grantsOnly: Put? get() = if (grants.isEmpty()) null else Put(null, grants, null, false, grantKids)
    }

    /**
     * Signs and seals [answer]'s put at [log] (this device's head) for the host whose `key_info` is [info]. The
     * builders refuse what a host would refuse at this head (`AtemException.Keys`) before any signature.
     */
    fun put(answer: Answer, info: KeyInfoMessage, log: MembershipLog, signer: MobileKeySigner): Put? {
        if (answer !is Answer.Put) return null
        val kids = answer.grants
        require(signer.deviceId == device && kids.size <= MAXIMUM_GRANTS && kids.toSet().size == kids.size && kids.none { it in retired })
        val current = keyCurrentKid(log)
        var known: KnownState? = null
        var signed = false
        when (val plan = answer.state) {
            is StatePlan.Send -> {
                val state = plan.known
                require(state.account == log.accountId() && state.kid == current && state.kid !in retired &&
                    (state.mode != KeyModeKind.ON || onAllowed(state.kid, info, log)))
                known = state
            }
            is StatePlan.Sign -> {
                require(plan.kid == current && plan.kid !in retired &&
                    if (plan.mode == KeyModeKind.ON) onAllowed(plan.kid, info, log) else committed == plan.kid)
                val made = keyStateRequest(log, device, plan.mode, plan.kid).use(signer::sign)
                require(made is KeySigned.State)
                known = KnownState.read(made.state)
                signed = true
            }
            null -> {}
        }
        val host = keyInfoHost(info)
        val grants = kids.map { kid ->
            val key = requireNotNull(keys[kid])
            val made = keyGrantRequest(log, device, host, kid, key).use(signer::sign)
            require(made is KeySigned.Grant)
            made.grant
        }
        if (known == null && grants.isEmpty()) return null
        return Put(known?.wire, grants, known, signed, kids)
    }

    /**
     * `on` goes to a host only on a one-kid list or after its own migration report checks, and never beside a report
     * that left rows unless the owner chose to leave them behind for [kid].
     */
    private fun onAllowed(kid: String, info: KeyInfoMessage, log: MembershipLog): Boolean {
        if ((info.migration?.remaining ?: 0uL) > 0uL && leaveRowsFor != kid) return false
        if (keyListedKids(log).size == 1) return true
        val report = info.migration ?: return false
        return verify(report, info.deviceId, kid, log.accountId()) == null
    }

    // The host's replies

    /** A `session` message on the channel that belongs to `host.keys`. */
    sealed class Reply {
        data class Info(val info: KeyInfoMessage) : Reply()
        data class Result(val result: KeyPutResultInfo) : Reply()

        companion object {
            /** Null for another op; a `key_info` or `key_put_result` that doesn't read throws. */
            fun read(op: String, json: String): Reply? = when (op) {
                "key_info" -> Info(keyInfoRead(json))
                "key_put_result" -> Result(keyPutResultRead(json))
                else -> null
            }

            fun read(event: ClientEvent): Reply? {
                if (event !is ClientEvent.Family || event.family != "session") return null
                return read(event.op ?: return null, event.json)
            }
        }
    }

    /** A refused `key_get` or `key_put` (§7's `error` with its `re`). */
    sealed class Refusal {
        /** `forbidden`: not a custodian at the host's head (its list or this one is behind). */
        data object NotCustodian : Refusal()
        /** `unsupported_version`: the host doesn't list `host.keys`. */
        data object Unsupported : Refusal()
        /** `busy`: the cred agent is unavailable or there are too many key calls; ask again after a while. */
        data object Busy : Refusal()
        data class Other(val code: String) : Refusal()

        companion object {
            fun of(code: String): Refusal = when (code) {
                "forbidden" -> NotCustodian
                "unsupported_version" -> Unsupported
                "busy" -> Busy
                else -> Other(code)
            }
        }
    }

    /**
     * What a `key_put_result` said of each item. Whatever it says, `key_get` again: `pending` items wait for the
     * host's next hint, and `refused` ones are surfaced.
     */
    data class Outcome(
        val results: List<Result>,
        /** Kids the put's `on` retired, when it applied or was a duplicate: keep them durably. */
        val retire: Set<String>,
    ) {
        sealed class Item {
            data class State(val mode: KeyModeKind, val kid: String) : Item()
            data class Grant(val kid: String) : Item()
        }

        data class Result(val item: Item, val outcome: KeyItemOutcome, val code: String? = null, val detail: String? = null)

        val refused: List<Result> get() = results.filter { it.outcome == KeyItemOutcome.REFUSED }
        val pending: List<Result> get() = results.filter { it.outcome == KeyItemOutcome.PENDING }
    }

    /** [result] read against [put], sent as [id]; null when it doesn't answer that put. */
    fun outcome(result: KeyPutResultInfo, put: Put, id: String, head: Head): Outcome? {
        if (!answers(result, id, put.known != null, put.grants.size)) return null
        val results = mutableListOf<Outcome.Result>()
        var retire = emptySet<String>()
        val known = put.known
        val state = result.state
        if (known != null && state != null) {
            results += Outcome.Result(Outcome.Item.State(known.mode, known.kid), state.outcome, state.code, state.detail)
            if (known.mode == KeyModeKind.ON && (state.outcome == KeyItemOutcome.APPLIED || state.outcome == KeyItemOutcome.DUPLICATE)) {
                retire = retiredByOn(known.kid, head.listed) - retired
            }
        }
        for ((kid, grant) in put.grantKids.zip(result.grants)) {
            results += Outcome.Result(Outcome.Item.Grant(kid), grant.outcome, grant.code, grant.detail)
        }
        return Outcome(results, retire)
    }

    /**
     * One host's exchange on a channel: `key_get`, a put, then `key_get` again after every result. An item the host
     * kept pending or refused isn't put again in this exchange (it waits for the next hint), nor anything after
     * [MAXIMUM_PUTS].
     */
    class Exchange {
        private val settled = mutableSetOf<Outcome.Item>()
        var puts = 0
            private set

        /** [answer] less what already waits on the host; a put it returns counts. */
        fun next(answer: Answer): Answer {
            if (answer !is Answer.Put) return answer
            if (puts >= MAXIMUM_PUTS) return Answer.NoPut(Reason.Waiting)
            val keep = answer.state?.takeIf { it.item !in settled }
            val left = answer.grants.filter { Outcome.Item.Grant(it) !in settled }
            if (keep == null && left.isEmpty()) return Answer.NoPut(Reason.Waiting)
            puts += 1
            return Answer.Put(keep, left)
        }

        fun record(outcome: Outcome) {
            for (result in outcome.results) {
                if (result.outcome == KeyItemOutcome.PENDING || result.outcome == KeyItemOutcome.REFUSED) settled += result.item
            }
        }

        companion object {
            const val MAXIMUM_PUTS = 4
        }
    }

    companion object {
        const val MAXIMUM_GRANTS = 8

        /** The kids listed after [kid] in the newest `k_backup`: retired for good once `on` applies for [kid]. */
        fun retiredByOn(kid: String, listed: List<String>): Set<String> {
            val index = listed.indexOf(kid)
            return if (index < 0) emptySet() else listed.drop(index + 1).toSet()
        }

        /** Whether [result] answers the put sent as [id] with a state ([state]) and [grants] grants. */
        fun answers(result: KeyPutResultInfo, id: String, state: Boolean, grants: Int): Boolean =
            result.re == id && (result.state != null) == state && result.grants.size == grants
    }
}

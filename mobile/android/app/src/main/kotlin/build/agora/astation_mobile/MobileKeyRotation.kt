package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyHost
import uniffi.atem_client_ffi.KeyModeKind
import uniffi.atem_client_ffi.KeySigned
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.keyCurrentKid
import uniffi.atem_client_ffi.keyGrantRequest
import uniffi.atem_client_ffi.keyListedKids
import uniffi.atem_client_ffi.keyStateParse
import uniffi.atem_client_ffi.signedObjectInfo

/**
 * When the account key must change, and what the next `k_backup` keeps (owner decisions, Astation #327: a removal
 * and a demotion both rotate; any manager that sees a rotation due finishes it by rule, with no prompt), as
 * native-remote's RemoteKeyRotation.
 */
internal object MobileKeyRotation {
    const val MAXIMUM_KIDS = 8

    /**
     * A `remove`, a `remove_host` or a demotion (a `set_roles` taking `manage` from a member) after the newest
     * `k_backup`, from the list's entry bodies in order. [managedBefore] answers whether a device held `manage` just
     * before entry `index`. False before the first `k_backup`: there is no key to change.
     */
    fun due(bodies: List<JSONObject>, managedBefore: (index: Int, device: String) -> Boolean): Boolean {
        val backup = bodies.indexOfLast { it.opt("action") == "k_backup" }
        if (backup < 0) return false
        for (index in backup + 1 until bodies.size) {
            val body = bodies[index]
            when (body.opt("action")) {
                "remove", "remove_host" -> return true
                "set_roles" -> {
                    val device = body.opt("device_id") as? String ?: continue
                    val roles = body.opt("roles") as? JSONArray ?: continue
                    val names = (0 until roles.length()).map { roles.opt(it) }
                    if (names.any { it !is String } || "manage" in names) continue
                    if (managedBefore(index, device)) return true
                }
            }
        }
        return false
    }

    fun due(log: MembershipLog, now: HostClock): Boolean {
        val entries = log.entries()
        return due(bodies(entries)) { index, device ->
            try {
                MembershipLog.verify(log.accountId(), log.genesisHash(), entries.take(index), now).use { before ->
                    before.member(device)?.roles?.contains("manage") == true
                }
            } catch (_: Exception) { false }
        }
    }

    private fun bodies(entries: List<String>) = entries.map { entry ->
        try { JSONObject(signedObjectInfo(entry).bodyJcs) } catch (_: Exception) { JSONObject() }
    }

    /**
     * The next `k_backup`'s kids: [new], then the listed kids up to and including the newest one with a known `on`
     * (the kids after it are retired), at most 8.
     */
    fun kids(new: String, listed: List<String>, on: Set<String>): List<String> {
        val index = listed.indexOfFirst { it in on }
        val kept = if (index < 0) listed else listed.take(index + 1)
        return (listOf(new) + kept.filter { it != new }).take(MAXIMUM_KIDS)
    }

    /** The listed kids a `k_backup` of [kids] leaves out on purpose: the trailing ones [kids] retired. */
    fun pruned(listed: List<String>, kids: List<String>): List<String> = listed.filter { it !in kids }

    /**
     * The owner saw the encryption recovery key for [shown]; it is out of date once the current kid differs. A key
     * never shown is never out of date.
     */
    fun recoveryKeyStale(shown: String?, current: String?): Boolean = shown != null && current != null && shown != current

    /** A key's kid: the first 4 bytes of its SHA-256, in lowercase hex. */
    fun kid(key: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(key).take(4).joinToString("") { "%02x".format(it) }

    /**
     * The owner's AEK1 encryption recovery key for [key] under [kid]: `[1] + kid + K + sha256(those 37)[0..4]`, in
     * base32 groups of four.
     */
    fun recoveryKeyText(kid: String, key: ByteArray): String {
        require(key.size == 32 && kid(key) == kid)
        val payload = ByteArray(41)
        return try {
            val sha = MessageDigest.getInstance("SHA-256")
            payload[0] = 1
            sha.digest(key).copyInto(payload, 1, 0, 4)
            key.copyInto(payload, 5)
            sha.update(payload, 0, 37)
            sha.digest().copyInto(payload, 37, 0, 4)
            "AEK1-" + base32(payload).chunked(4).joinToString("-")
        } finally { payload.fill(0) }
    }
}

/**
 * The kid of the encryption recovery key each owner last reviewed to the end, in the activity's preferences ([read],
 * [write]). A rotation leaves it out of date until the key is shown again.
 */
internal class MobileRecoveryKeyShown(private val read: (String) -> String?, private val write: (String, String) -> Unit) {
    /** Shows [kid]'s key through [review]: only a review the owner finished, still in its context, records it. */
    suspend fun show(owner: String, kid: String, current: () -> Boolean, review: suspend () -> Boolean) {
        if (review() && current()) write(name(owner), kid)
    }

    fun stale(owner: String, current: String?): Boolean = MobileKeyRotation.recoveryKeyStale(read(name(owner)), current)

    private fun name(owner: String) = PREFIX + owner

    companion object { const val PREFIX = "encryptionRecoveryShownKid." }
}

/**
 * What a manager keeps of K rotation v2 for one account and genesis, in protected storage (no plain keys), as
 * native-remote's RemoteKeyBook. States are saved with their parsed fields, so reading the book needs no core.
 */
internal class MobileKeyBook(val genesis: String) {
    /** v2 states this device signed, or a current manager's read from the Station and checked. */
    var states: List<MobileKeyCustodian.KnownState> = emptyList()
    /** Kids a verified `on` retired for good. A host's `key_info` claim alone never lands here. */
    var retired: Set<String> = emptySet()
    /** Kids with a verified `on`: this device's that the Station keeps, or a current manager's checked. */
    var on: Set<String> = emptySet()
    /** The kid of the `k_backup` this device committed last: the only kid it signs `enabling` for. */
    var committed: String? = null
    /** Hashes of this device's states the Station kept (or answered superseded for). */
    var stored: Set<String> = emptySet()
    /** Hosts whose latest `key_info` counted `on` for [hostsOnKid], by the trust generation it came under: for the status only. */
    var hostsOn: Map<String, Long> = emptyMap()
    var hostsOnKid: String? = null
    /** Why the last rotation stopped; cleared by the next commit. */
    var failure: String? = null
    /** The last rotation stopped for a key this phone doesn't hold: it waits, which isn't a failure. */
    var waitingForKeys = false
    /** Hosts whose latest migration report for [rowsLeftKid] left rows, and how many: for the status only. */
    var rowsLeft: Map<String, ULong> = emptyMap()
    var rowsLeftKid: String? = null
    /** The kid whose rows no host could move the owner chose to leave behind (an in-app confirmation). */
    var leaveRowsFor: String? = null

    fun own(mode: KeyModeKind, kid: String, device: String): MobileKeyCustodian.KnownState? =
        states.firstOrNull { it.mode == mode && it.kid == kid && it.signer == device }

    /** Keeps [state], and only states for kids [listed] still names (at most 16). */
    fun keep(state: MobileKeyCustodian.KnownState, listed: List<String>) {
        if (state !in states) states = states + state
        states = states.filter { it.kid in listed }.takeLast(16)
        stored = stored.filter { hash -> states.any { it.stateHash == hash } }.toSet()
    }

    fun hostOn(host: String, kid: String, generation: ULong) {
        if (hostsOnKid != kid) { hostsOnKid = kid; hostsOn = emptyMap() }
        hostsOn = hostsOn + (host to generation.toLong())
    }

    /** The host's latest `key_info` isn't `on` for the current kid. */
    fun hostNotOn(host: String) { hostsOn = hostsOn - host }

    /** Of [hosts] (each current host with its trust generation), those counted `on` for [current] under that generation. */
    fun hostsOn(current: String?, hosts: Map<String, ULong>): Set<String> {
        if (current == null || hostsOnKid != current) return emptySet()
        return hosts.filter { (host, generation) -> hostsOn[host] == generation.toLong() }.keys
    }

    /** The rows [host]'s latest migration report for [kid] left; 0 clears it. */
    fun hostRowsLeft(host: String, kid: String, remaining: ULong) {
        if (rowsLeftKid != kid) { rowsLeftKid = kid; rowsLeft = emptyMap() }
        rowsLeft = if (remaining > 0uL) rowsLeft + (host to remaining) else rowsLeft - host
    }

    /** The most rows any of [hosts] reports left for [current]. */
    fun rowsLeft(current: String?, hosts: Collection<String>): ULong {
        if (current == null || rowsLeftKid != current) return 0uL
        return hosts.mapNotNull { rowsLeft[it] }.maxOrNull() ?: 0uL
    }

    fun verifiedOn(kid: String, listed: List<String>) {
        on = on + kid
        retired = retired + MobileKeyCustodian.retiredByOn(kid, listed)
    }

    fun copy(): MobileKeyBook = read(json()) ?: error("unreadable book")

    fun json(): String {
        val saved = JSONArray()
        for (state in states) saved.put(JSONObject().put("statement", b64(state.statement)).put("signature", b64(state.signature))
            .put("account", state.account).put("signer", state.signer).put("mode", mode(state.mode)).put("kid", state.kid))
        return JSONObject().put("version", 1).put("genesis", genesis).put("states", saved)
            .put("retired", JSONArray(retired.sorted())).put("on", JSONArray(on.sorted())).put("stored", JSONArray(stored.sorted()))
            .put("hosts_on", JSONObject(hostsOn.toSortedMap() as Map<*, *>)).putOpt("hosts_on_kid", hostsOnKid).putOpt("committed", committed)
            .putOpt("failure", failure).put("waiting_for_keys", waitingForKeys)
            .put("rows_left", JSONObject(rowsLeft.mapValues { it.value.toLong() }.toSortedMap() as Map<*, *>))
            .putOpt("rows_left_kid", rowsLeftKid).putOpt("leave_rows_for", leaveRowsFor).toString()
    }

    override fun equals(other: Any?) = other is MobileKeyBook && other.json() == json()
    override fun hashCode() = json().hashCode()

    companion object {
        private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
        private fun mode(mode: KeyModeKind) = if (mode == KeyModeKind.ON) "on" else "enabling"

        /** Null for a book this build can't read: it starts again empty. */
        fun read(text: String): MobileKeyBook? = try {
            val value = JSONObject(text)
            require(value.getInt("version") == 1)
            fun strings(name: String): Set<String> = value.getJSONArray(name).let { array -> (0 until array.length()).map(array::getString).toSet() }
            MobileKeyBook(value.getString("genesis")).apply {
                val saved = value.getJSONArray("states")
                states = (0 until saved.length()).map { index ->
                    val row = saved.getJSONObject(index)
                    val mode = when (row.getString("mode")) { "on" -> KeyModeKind.ON; "enabling" -> KeyModeKind.ENABLING; else -> error("mode") }
                    MobileKeyCustodian.KnownState(row.getString("account"), row.getString("signer"), mode, row.getString("kid"),
                        Base64.decode(row.getString("statement"), Base64.NO_WRAP), Base64.decode(row.getString("signature"), Base64.NO_WRAP))
                }
                retired = strings("retired")
                on = strings("on")
                stored = strings("stored")
                hostsOn = value.getJSONObject("hosts_on").let { row -> row.keys().asSequence().associateWith { row.getLong(it) } }
                hostsOnKid = value.opt("hosts_on_kid") as? String
                committed = value.opt("committed") as? String
                failure = value.opt("failure") as? String
                waitingForKeys = value.getBoolean("waiting_for_keys")
                // Absent from a book saved before them.
                rowsLeft = value.optJSONObject("rows_left")?.let { row -> row.keys().asSequence().associateWith { row.getLong(it).toULong() } }.orEmpty()
                rowsLeftKid = value.opt("rows_left_kid") as? String
                leaveRowsFor = value.opt("leave_rows_for") as? String
            }
        } catch (_: Exception) { null }
    }
}

/** Where the account key stands, for the Account screen. */
internal sealed class MobileKeyStatus {
    data object Unavailable : MobileKeyStatus()
    data object NoKey : MobileKeyStatus()
    data class On(val kid: String) : MobileKeyStatus()
    /**
     * [rowsLeft]: the most rows a host reports it can't move (no host knows their project); [leavingRows]: the owner
     * chose to leave them behind.
     */
    data class Rotating(val kid: String, val hostsOn: Int, val hosts: Int, val rowsLeft: ULong = 0uL, val leavingRows: Boolean = false) :
        MobileKeyStatus()
    data class RotationDue(val kid: String) : MobileKeyStatus()
    data class WaitingForKeys(val kid: String) : MobileKeyStatus()
    data class RotationFailed(val kid: String, val reason: String) : MobileKeyStatus()

    /** The Flutter snapshot's `keyStatus`. */
    val presentation: Map<String, Any>
        get() = when (this) {
            Unavailable -> mapOf("state" to "unavailable")
            NoKey -> mapOf("state" to "none")
            is On -> mapOf("state" to "on", "kid" to kid)
            is Rotating -> buildMap {
                putAll(mapOf("state" to "rotating", "kid" to kid, "hostsOn" to hostsOn, "hosts" to hosts))
                // Flutter reads counts up to 2^53 - 1.
                if (rowsLeft > 0uL) put("rowsLeft", rowsLeft.coerceAtMost(9_007_199_254_740_991uL).toLong())
                if (leavingRows) put("leavingRows", true)
            }
            is RotationDue -> mapOf("state" to "rotationDue", "kid" to kid)
            is WaitingForKeys -> mapOf("state" to "waitingForKeys", "kid" to kid)
            is RotationFailed -> mapOf("state" to "failed", "kid" to kid, "reason" to reason)
        }

    companion object {
        /**
         * [current] and [listed] are the newest `k_backup`'s; [hosts] the hosts current in the list, with their trust
         * generations; [due] is [MobileKeyRotation.due].
         */
        fun read(current: String?, listed: Int, book: MobileKeyBook?, hosts: Map<String, ULong>, due: Boolean): MobileKeyStatus {
            if (current == null) return NoKey
            if (due && book?.waitingForKeys == true) return WaitingForKeys(current)
            val failure = book?.failure
            if (failure != null && due) return RotationFailed(current, failure)
            if (due) return RotationDue(current)
            if (listed == 1) return On(current)
            val on = book?.hostsOn(current, hosts).orEmpty()
            if (book?.on?.contains(current) == true && on.size == hosts.size) return On(current)
            return Rotating(current, on.size, hosts.size, book?.rowsLeft(current, hosts.keys) ?: 0uL, book?.leaveRowsFor == current)
        }

        fun read(log: MembershipLog, book: MobileKeyBook?, hosts: List<String>, due: Boolean): MobileKeyStatus =
            read(keyCurrentKid(log), keyListedKids(log).size, book, generations(log, hosts), due)

        fun generations(log: MembershipLog, hosts: List<String>): Map<String, ULong> =
            hosts.mapNotNull { host -> log.host(host)?.let { host to it.hostTrustGen } }.toMap()
    }
}

internal sealed class MobileKeyRotationError(message: String) : Exception(message) {
    /** Another manager committed a newer `k_backup` first. */
    class Superseded : MobileKeyRotationError("Another manager changed the key first.")
    /** This phone doesn't hold every key the newest `k_backup` lists. */
    class KeysMissing : MobileKeyRotationError("This phone doesn't have every account key.")

    companion object {
        /** What the Account screen says stopped a rotation. */
        fun reason(failure: Throwable): String = when (failure) {
            is MobileKeyRotationError -> requireNotNull(failure.message)
            is java.io.IOException, is MobileLoginFailure -> "This phone couldn't reach the Station."
            else -> "This phone couldn't change the key."
        }
    }
}

/**
 * Runs a rotation by rule, one at a time and silently: wanted when it is due or a saved rotation waits to finish. A
 * missing key is a wait the status shows, not a failure: every trigger then holds back for a minute. Another manager's
 * newer `k_backup` and a changed context end it quietly.
 */
internal class MobileKeyRotationRunner(private val now: () -> Long) {
    sealed class Outcome {
        data class Rotated(val kid: String) : Outcome()
        /** Another rotation or account operation is running. */
        data object Busy : Outcome()
        /** Not wanted, or waiting out a missing key. */
        data object Skipped : Outcome()
        data object KeysMissing : Outcome()
        data object Quiet : Outcome()
        data class Failed(val reason: String) : Outcome()

        /** A commit or a busy runner lets the next poll try at once; anything else waits its minute. */
        val retryAtOnce: Boolean get() = this is Rotated || this == Busy

        /** What the owner reads when their own key change didn't rotate; [stopped] is what its `stopped` got. */
        fun ownersNotice(stopped: Throwable?): String? = when {
            this is Rotated -> null
            (stopped as? MobileDeviceIdentityFailure)?.reason == "confirmation_required" -> "Key change cancelled."
            this is Failed -> reason
            this == KeysMissing || this == Skipped -> MobileKeyRotationError.KeysMissing().message
            this == Busy -> "Another account change is in progress. Try again."
            else -> "The key didn't change. Try again."
        }
    }

    private var running = false
    private var keysMissingUntil = 0L

    /**
     * [wanted] reads the saved list; [onKids] the other managers' states in full; [rotate] rotates at the refreshed list
     * (null when nothing was wanted there) and [committed] announces the new kid. A stop goes to [stopped].
     */
    suspend fun run(wanted: suspend () -> Boolean, onKids: suspend () -> Set<String>, rotate: suspend (Set<String>) -> String?,
        committed: suspend (String) -> Unit, stopped: suspend (Throwable) -> Unit): Outcome {
        if (running) return Outcome.Busy
        if (now() < keysMissingUntil) return Outcome.Skipped
        running = true
        try {
            if (!wanted()) return Outcome.Skipped
            val kid = rotate(onKids()) ?: return Outcome.Skipped
            committed(kid)
            return Outcome.Rotated(kid)
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (missing: MobileKeyRotationError.KeysMissing) {
            keysMissingUntil = now() + MobileKeyController.RETRY_DELAY
            stopped(missing)
            return Outcome.KeysMissing
        } catch (_: MobileKeyRotationError.Superseded) { return Outcome.Quiet }
        catch (failure: Exception) {
            val reason = (failure as? MobileDeviceIdentityFailure)?.reason
            if (reason == "busy") return Outcome.Busy
            if (reason in setOf("context_changed", "interrupted")) return Outcome.Quiet
            stopped(failure)
            return Outcome.Failed(MobileKeyRotationError.reason(failure))
        } finally { running = false }
    }
}

/**
 * What a pairing hands the new host (R-19): the current kid's grant and the older listed kids' this device holds
 * that aren't retired, at most 8; `on` only for a one-kid `k_backup`, this device's own the Station keeps. None
 * before the first `k_backup`. `log` is the committed list after the host's `add_host`.
 */
internal object MobilePairingKeyItems {
    /** The kids to grant: none unless this device holds the current kid's key and it isn't retired. */
    fun kids(current: String?, listed: List<String>, held: Set<String>, retired: Set<String>): List<String> {
        if (current == null || current !in held || current in retired) return emptyList()
        return (listOf(current) + listed.drop(1).filter { it !in retired && it in held }).take(MobileKeyCustodian.MAXIMUM_GRANTS)
    }

    fun build(log: MembershipLog, host: KeyHost, keys: Map<String, ByteArray>, retired: Set<String>, on: KeySignedState?,
        signer: MobileKeySigner): Pair<KeySignedState?, List<KeyGrantWire>> {
        val current = keyCurrentKid(log)
        val listed = keyListedKids(log)
        val kids = kids(current, listed, keys.keys, retired)
        if (kids.isEmpty()) return null to emptyList()
        val grants = kids.map { kid ->
            val made = keyGrantRequest(log, signer.deviceId, host, kid, requireNotNull(keys[kid])).use(signer::sign)
            require(made is KeySigned.Grant)
            made.grant
        }
        val state = on?.takeIf {
            listed.size == 1 && try {
                keyStateParse(it.statement).let { fields ->
                    fields.mode == KeyModeKind.ON && fields.kid == current && fields.account == log.accountId() && fields.signer == signer.deviceId
                }
            } catch (_: Exception) { false }
        }
        return state to grants
    }
}

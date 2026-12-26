package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.AutoUnlock
import uniffi.atem_client_ffi.CheckedUnlockRequest
import uniffi.atem_client_ffi.CustodianClock
import uniffi.atem_client_ffi.CustodyBodyInfo
import uniffi.atem_client_ffi.CustodyFloor
import uniffi.atem_client_ffi.HintOffer
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PushHintBook
import uniffi.atem_client_ffi.PushVerifier
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.UnlockAsk
import uniffi.atem_client_ffi.UnlockDenied
import uniffi.atem_client_ffi.UnlockHintStateInfo
import uniffi.atem_client_ffi.UnlockMode
import uniffi.atem_client_ffi.UnlockPlain
import uniffi.atem_client_ffi.UnlockRef
import uniffi.atem_client_ffi.UnlockReleaseAlarm
import uniffi.atem_client_ffi.UnlockReleased
import uniffi.atem_client_ffi.custodianNow
import uniffi.atem_client_ffi.custodyCheckBridge
import uniffi.atem_client_ffi.custodyFloorRaise
import uniffi.atem_client_ffi.custodyParse
import uniffi.atem_client_ffi.custodyReadCopy
import uniffi.atem_client_ffi.hostLockParse
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.unlockCheckRequest
import uniffi.atem_client_ffi.unlockCheckRequestAuto
import uniffi.atem_client_ffi.unlockReleaseAlarm
import uniffi.atem_client_ffi.unlockReleased
import uniffi.atem_client_ffi.verifyUnlockHint

/** A phone's custody keys: `enc` opens copies sealed to it; the auth key signs reads (routine) and grants
 * (only with the owner's approval from the unlock prompt). */
internal interface MobileCustodyKeys : AppKeyProvider {
    val keyId: String
    val approval: MobileUnlockGrantApproval
    fun signRead(input: ByteArray): ByteArray
    /** The key protected storage keeps for [host]'s bridged [copy], or null. The caller clears it. */
    fun bridgeKey(host: String, copy: String): ByteArray? = null
    /** Runs [block] with these keys on an [identity] the caller already holds open. */
    suspend fun <T> lend(identity: MobileCustodyIdentity, block: suspend () -> T): T = block()

    companion object { const val ENC = "enc" }
}

/**
 * The custodian reader (e2e-encryption.md "Unlock custody (#234)"): per host, keyed by the copy's own
 * `host_id`, the floor, the copy that set it and the release log; one high-water clock stored before
 * use. The shared core judges every check. A floor a manager handoff's bridge set is marked with the
 * handing manager; [bridgeKey] reads its key from protected storage, only while the identity is at hand.
 */
internal class MobileCustodian(val account: String, val genesis: String, val device: String, private val encKeyId: String,
    private val provider: AppKeyProvider, checkpoint: ByteArray?, private val persist: (ByteArray) -> Unit,
    private val wall: () -> Long = System::currentTimeMillis,
    private val bridgeKey: (host: String, copy: String) -> ByteArray? = { _, _ -> null }) : CustodianClock {

    /** A copy this custodian may release from. `storageKey` is plain: wiped once the grant holds it or the read is dropped. */
    class Held(val copy: String, val storageKey: ByteArray, val body: CustodyBodyInfo) {
        fun wipe() = storageKey.fill(0)
    }

    sealed class Read {
        /** Checks 1 to 15 passed; the floor was raised. */
        class Held(val held: MobileCustodian.Held, val alarm: UnlockReleaseAlarm?) : Read()
        /** `stale`, `conflict`, `open_failed` or `key_check_mismatch`: the floor's copy, if it still opens. */
        class Fallback(val held: MobileCustodian.Held?, val code: String, val hostFault: Boolean) : Read()
        object ListBehind : Read()
        class Refused(val code: String) : Read()
    }

    sealed class Check {
        class Deny(val denied: UnlockDenied) : Check()
        class Prompt(val checked: CheckedUnlockRequest) : Check()
    }

    /** The key store failed (not a seal that didn't open): decide nothing, read again later. */
    class KeyStoreUnavailable : Exception("This phone's key store is unavailable.")
    class StorageUncertain : Exception("This phone could not save its custody record.")

    /** [bridged] names the handing manager when [copy] came in its handoff (sealed to it, not to this device).
     * [lockCounter] is the highest of the host's lock statements this phone has seen. */
    private data class Host(val floor: CustodyFloor? = null, val copy: String? = null,
        val releases: List<UnlockReleased> = emptyList(), val alarmed: List<String> = emptyList(), val bridged: String? = null,
        val lockCounter: ULong = 0uL)

    private var highWater = 0uL
    private var hosts = mapOf<String, Host>()
    var storageUncertain = false
        private set

    init {
        require(account.isNotEmpty() && MobileDeviceEnrollment.hash(genesis) && MobileDeviceEnrollment.id(device))
        if (checkpoint != null) {
            if (checkpoint.size > 4 shl 20) throw StorageUncertain()
            val saved = try { JSONObject(MobileTokenValidator.utf8(checkpoint)) } catch (_: Exception) { throw StorageUncertain() }
            if (saved.optInt("version") != 1 || saved.optString("account") != account || saved.optString("genesis") != genesis ||
                saved.optString("device") != device) throw StorageUncertain()
            highWater = saved.getLong("high_water").toULong()
            val rows = saved.getJSONObject("hosts")
            if (rows.length() > 4096) throw StorageUncertain()
            hosts = rows.keys().asSequence().associateWith { read(rows.getJSONObject(it)) }
        }
    }

    // The clock

    /** `custodian_now`, its high-water mark stored before it is used. */
    @Synchronized fun now(): ULong = advance()

    /** The core's read after the prompt. A clock that can't be stored reads as the far future, so the
     * request's `time` check refuses and nothing is released. */
    override fun nowMs(): ULong = try { now() } catch (_: Exception) { (1uL shl 53) - 1uL }

    private fun advance(): ULong {
        val value = custodianNow(wall().coerceAtLeast(0).toULong(), highWater)
        if (value > highWater) save(highWater = value)
        return value
    }

    // Reading a copy

    /** Reads `objectJson` (the Station's bytes) at `log`'s head and raises the floor. */
    @Synchronized fun read(objectJson: String, log: MembershipLog): Read {
        val now = advance()
        val host = try { custodyParse(objectJson).body.rotation.hostId } catch (_: AtemException) { return Read.Refused("malformed") }
        val saved = hosts[host]
        return try {
            val opened = open(objectJson, log, saved?.floor, now)
            val raised = custodyFloorRaise(saved?.floor, opened.floor)
            var entry = hosts[opened.hostId] ?: Host()
            var alarm: UnlockReleaseAlarm? = null
            val found = unlockReleaseAlarm(entry.releases, objectJson)
            if (found != null && found.released !in entry.alarmed) {
                alarm = found
                entry = entry.copy(alarmed = (entry.alarmed + found.released).takeLast(MAXIMUM_RELEASES))
            }
            if (raised.moved) entry = entry.copy(floor = raised.floor, copy = objectJson, bridged = null)
            if (raised.moved || alarm != null) save(changed = mapOf(opened.hostId to entry))
            Read.Held(Held(objectJson, opened.storageKey, opened.body), alarm)
        } catch (error: AtemException.Custody) {
            when (error.code) {
                "list_behind" -> Read.ListBehind
                "stale", "conflict", "open_failed", "key_check_mismatch" -> Read.Fallback(floorCopy(host, log, now), error.code,
                    error.code == "open_failed" || error.code == "key_check_mismatch")
                "unavailable" -> throw KeyStoreUnavailable()
                else -> Read.Refused(error.code)
            }
        }
    }

    private fun open(objectJson: String, log: MembershipLog, floor: CustodyFloor?, now: ULong) =
        custodyReadCopy(provider, log, objectJson, device, floor, now, encKeyId)

    /** The floor's own copy, read again: it passes check 13 only while it is still the floor. */
    private fun floorCopy(host: String, log: MembershipLog, now: ULong): Held? {
        val saved = hosts[host] ?: return null
        val copy = saved.copy ?: return null
        val floor = saved.floor ?: return null
        if (saved.bridged != null) return bridgedHeld(host, saved)
        return try {
            val opened = open(copy, log, floor, now)
            Held(copy, opened.storageKey, opened.body)
        } catch (error: AtemException.Custody) {
            if (error.code == "unavailable") throw KeyStoreUnavailable()
            null
        }
    }

    // The bridge

    /**
     * The bridged copy that is [host]'s floor, with its key: what this custodian holds while the Station has no copy of
     * its own. The core judges it again at each request (`no_custody` once its host is gone or paired again), whoever it
     * was sealed to; it isn't checked against the handing manager's standing again.
     */
    @Synchronized fun bridged(host: String): Held? = hosts[host]?.let { bridgedHeld(host, it) }

    /** Every host whose floor a bridge set, with that copy. */
    @Synchronized fun bridgedCopies(): Map<String, String> =
        hosts.mapNotNull { (host, entry) -> entry.copy?.takeIf { entry.bridged != null }?.let { host to it } }.toMap()

    private fun bridgedHeld(host: String, saved: Host): Held? {
        val copy = saved.copy ?: return null
        if (saved.bridged == null) return null
        val body = try { custodyParse(copy).body } catch (_: AtemException) { return null }
        return bridgeKey(host, copy)?.let { Held(copy, it, body) }
    }

    /**
     * The receiving manager's side: each bridged copy checked by the core's `check_bridge` at [log]'s head against this
     * custodian's floor, then kept as the host's floor until a copy of its own replaces it. The caller keeps the keys of
     * the receipt's `kept` in protected storage. A copy at the floor's order leaves the floor as it is; a bridged copy
     * that already set it is kept again, so a key whose save failed is saved on the next try. Nothing refused is kept.
     */
    @Synchronized fun receive(bridges: List<MobileCustodyBridge>, handing: String, log: MembershipLog): MobileCustodyReceipt {
        if (bridges.isEmpty()) return MobileCustodyReceipt(emptyList(), emptyList(), emptyMap(), bridgedCopies())
        val now = advance()
        var next = hosts
        val refused = mutableListOf<MobileCustodyRefusal>()
        val alarms = mutableListOf<UnlockReleaseAlarm>()
        val kept = mutableMapOf<String, MobileCustodyBridge>()
        for (bridge in bridges) {
            val host = try { MobileCustodyBridge.host(bridge.custody) } catch (_: Exception) { "" }
            val key = MobileManagerCoding.bytes(bridge.storageKey, 32)
            try {
                if (key == null) { refused += MobileCustodyRefusal(host, "malformed"); continue }
                val saved = next[host]
                val read = custodyCheckBridge(log, bridge.custody, handing, device, saved?.floor, now, key)
                val raised = custodyFloorRaise(saved?.floor, read)
                var entry = saved ?: Host()
                val found = unlockReleaseAlarm(entry.releases, bridge.custody)
                if (found != null && found.released !in entry.alarmed) {
                    alarms += found
                    entry = entry.copy(alarmed = (entry.alarmed + found.released).takeLast(MAXIMUM_RELEASES))
                }
                if (raised.moved) entry = entry.copy(floor = raised.floor, copy = bridge.custody, bridged = handing)
                if (entry.bridged != null && entry.copy == bridge.custody) kept[host] = bridge
                next = next + (host to entry)
            } catch (error: AtemException.Custody) { refused += MobileCustodyRefusal(host, error.code) }
            catch (_: AtemException) { refused += MobileCustodyRefusal(host, "malformed") }
            finally { key?.fill(0) }
        }
        val changed = next.filter { (host, entry) -> hosts[host] != entry }
        if (changed.isNotEmpty()) save(changed = changed)
        return MobileCustodyReceipt(refused, alarms, kept, bridgedCopies())
    }

    /**
     * The handing manager's side: each current host's copy for this custodian, fetched and read now at [log]'s head (a
     * lower copy answers from the floor's). Only a key store that fails twice throws: nothing was decided, so the handoff
     * waits for its next try. Any other copy that can't be fetched or read is listed and left out; after a failure that
     * isn't one host's, the rest aren't fetched.
     */
    suspend fun handover(log: MembershipLog, fetch: suspend (String) -> String?,
        notify: (MobileUnlockCustodian.Notice) -> Unit): MobileCustodyHandover {
        val held = mutableListOf<Held>()
        val unread = mutableListOf<MobileCustodyRefusal>()
        var stopped: String? = null
        try {
            for (host in hosts(log)) {
                val stop = stopped
                if (stop != null) { unread += MobileCustodyRefusal(host, stop); continue }
                val copy = try { fetch(host) } catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) {
                    if (error is MobileCustodyStationFailure && error.status !in setOf(401, 429, 503)) {
                        unread += MobileCustodyRefusal(host, "fetch_failed")
                    } else {
                        stopped = "station_unavailable"
                        unread += MobileCustodyRefusal(host, "station_unavailable")
                    }
                    continue
                } ?: continue
                // Another host's copy in this slot would raise that host's floor and bridge it twice.
                val served = try { MobileCustodyBridge.host(copy) } catch (_: AtemException) { null }
                if (served != null && served != host) { unread += MobileCustodyRefusal(host, "not_this_host"); continue }
                val outcome = try { try { read(copy, log) } catch (_: KeyStoreUnavailable) { read(copy, log) } }
                    catch (error: KeyStoreUnavailable) { throw error }
                    catch (_: Exception) { unread += MobileCustodyRefusal(host, "read_failed"); continue }
                when (outcome) {
                    is Read.Held -> {
                        outcome.alarm?.let { notify(MobileUnlockCustodian.Notice.ReleaseAlarm(it)) }
                        held += outcome.held
                    }
                    is Read.Fallback -> {
                        if (outcome.hostFault) notify(MobileUnlockCustodian.Notice.HostCopyUnreadable(host, outcome.code))
                        val floor = outcome.held
                        if (floor != null) held += floor else unread += MobileCustodyRefusal(host, outcome.code)
                    }
                    Read.ListBehind -> unread += MobileCustodyRefusal(host, "list_behind")
                    is Read.Refused -> unread += MobileCustodyRefusal(host, outcome.code)
                }
            }
        } catch (error: Throwable) {
            held.forEach(Held::wipe)
            throw error
        }
        return MobileCustodyHandover(this, log, held, unread)
    }

    // Checking a request

    /** Checks 1 to 7 before any prompt. A copy beyond W goes the stale-key path: the fresh confirmation,
     * then the stale-key one; never released without both. */
    fun check(statement: ByteArray, signature: ByteArray, held: Held?, log: MembershipLog): Check {
        val now = now()
        fun checked(mode: UnlockMode) = unlockCheckRequest(log, device, held?.copy, statement, signature, now, mode)
        return try { Check.Prompt(checked(UnlockMode.PROMPT)) }
        catch (error: AtemException.Custody) {
            val denied = error.denied ?: throw error
            if (error.code != "copy_too_old") return Check.Deny(denied)
            try { Check.Prompt(checked(UnlockMode.STALE)) }
            catch (stale: AtemException.Custody) { Check.Deny(stale.denied ?: throw stale) }
        }
    }

    /**
     * Atem's five conditions of an automatic unlock, for a request this phone's own channel to [host] gave, with what the
     * Station just said of it. Null for a refusal, which [check] gives too.
     */
    fun checkAutomatic(host: String, statement: ByteArray, signature: ByteArray, held: Held?, ask: UnlockAsk, link: MobileHostLink,
        log: MembershipLog): AutoUnlock? {
        val checked = try {
            unlockCheckRequestAuto(log, device, held?.copy, statement, signature, now(), ask, link.evidence(lockCounter(host)))
        } catch (_: AtemException.Custody) { return null }
        // From the third condition on, the lock statement checked: its counter is saved before a release rests on it.
        if (link.lock != null && (checked is AutoUnlock.Release || (checked as? AutoUnlock.AskPerson)?.condition?.toInt()?.let { it > 2 } == true))
            sawLock(host, hostLockParse(link.lock.statement).counter)
        return checked
    }

    // The release log

    /** Logs a release from `held` before the grant leaves. Throws when it can't be stored: send nothing. */
    @Synchronized fun released(held: Held) {
        val entry = unlockReleased(held.copy, advance())
        val host = held.body.rotation.hostId
        val saved = hosts[host] ?: Host()
        save(changed = mapOf(host to saved.copy(releases = (saved.releases + entry).takeLast(MAXIMUM_RELEASES))))
    }

    @Synchronized fun lastRelease(host: String): ULong? = hosts[host]?.releases?.lastOrNull()?.releasedAt

    @Synchronized fun floor(host: String): CustodyFloor? = hosts[host]?.floor

    // The host lock

    @Synchronized fun lockCounter(host: String): ULong = hosts[host]?.lockCounter ?: 0uL

    /** A lock statement of [host] that checked: its counter only rises, and is stored before the caller uses it. */
    @Synchronized fun sawLock(host: String, counter: ULong) {
        val saved = hosts[host] ?: Host()
        if (counter > saved.lockCounter) save(changed = mapOf(host to saved.copy(lockCounter = counter)))
    }

    private fun save(highWater: ULong = this.highWater, changed: Map<String, Host> = emptyMap()) {
        if (storageUncertain) throw StorageUncertain()
        val next = hosts + changed
        val rows = JSONObject()
        for ((host, entry) in next) rows.put(host, write(entry))
        val state = JSONObject().put("version", 1).put("account", account).put("genesis", genesis).put("device", device)
            .put("high_water", highWater.toLong()).put("hosts", rows)
        try { persist(state.toString().toByteArray(Charsets.UTF_8)) }
        catch (_: Exception) { storageUncertain = true; throw StorageUncertain() }
        this.highWater = highWater
        hosts = next
    }

    private fun write(host: Host): JSONObject {
        val row = JSONObject()
        host.floor?.let { row.put("floor", JSONObject().put("host_trust_gen", it.hostTrustGen.toLong()).put("epoch", it.epoch.toLong())
            .put("body_hash", it.bodyHash)) }
        host.copy?.let { row.put("copy", it) }
        host.bridged?.let { row.put("bridged", it) }
        if (host.lockCounter > 0uL) row.put("lock_counter", host.lockCounter.toLong())
        row.put("releases", JSONArray(host.releases.map {
            JSONObject().put("host_trust_gen", it.hostTrustGen.toLong()).put("epoch", it.epoch.toLong()).put("storage_kid", it.storageKid)
                .put("created_at", it.createdAt.toLong()).put("released_at", it.releasedAt.toLong())
        }))
        return row.put("alarmed", JSONArray(host.alarmed))
    }

    private fun read(row: JSONObject): Host {
        val floor = row.optJSONObject("floor")?.let {
            CustodyFloor(it.getLong("host_trust_gen").toULong(), it.getLong("epoch").toULong(), it.getString("body_hash"))
        }
        val releases = row.getJSONArray("releases").let { list ->
            (0 until list.length()).map { list.getJSONObject(it) }.map {
                UnlockReleased(it.getLong("host_trust_gen").toULong(), it.getLong("epoch").toULong(), it.getString("storage_kid"),
                    it.getLong("created_at").toULong(), it.getLong("released_at").toULong())
            }
        }
        val alarmed = row.getJSONArray("alarmed").let { list -> (0 until list.length()).map(list::getString) }
        if (releases.size > MAXIMUM_RELEASES || alarmed.size > MAXIMUM_RELEASES) throw StorageUncertain()
        return Host(floor, row.optString("copy").takeIf { row.has("copy") }, releases, alarmed,
            row.optString("bridged").takeIf { row.has("bridged") },
            if (row.has("lock_counter")) row.getLong("lock_counter").toULong() else 0uL)
    }

    companion object {
        const val MAXIMUM_RELEASES = 64

        /** The hosts current at [log]'s head, by their `add_host` entries. */
        fun hosts(log: MembershipLog): List<String> = log.entries().mapNotNull { entry ->
            val body = try { JSONObject(signedObjectInfo(entry).bodyJcs) } catch (_: Exception) { return@mapNotNull null }
            if (body.opt("action") != "add_host") null else body.optJSONObject("host")?.opt("host_id") as? String
        }.distinct().filter { log.host(it) != null }.sorted()
    }
}

/** The approval of one exact unlock grant (its statement and `body_json`), given in the owner's prompt, or for an
 * automatic unlock by the core's routine request, and spent by the first signature within 30 s. A request without
 * `body_json` is never signed. */
internal class MobileUnlockGrantApproval(private val clock: () -> Long = android.os.SystemClock::elapsedRealtime) {
    private var approved: Pair<SignRequest, Long>? = null

    @Synchronized fun approve(request: SignRequest) {
        check(request)
        approved = request to clock() + 30_000
    }

    @Synchronized fun consume(request: SignRequest) {
        check(request)
        val saved = approved
        approved = null
        if (saved == null || !same(saved.first, request) || clock() >= saved.second) throw MobileDeviceIdentityFailure("confirmation_required")
    }

    // A data class compares its byte arrays by reference.
    private fun same(a: SignRequest, b: SignRequest) = a.keyId == b.keyId && a.purpose == b.purpose &&
        a.freshConfirmation == b.freshConfirmation && a.label == b.label && a.input.contentEquals(b.input) && a.bodyJson == b.bodyJson

    @Synchronized fun withdraw() { approved = null }

    companion object {
        fun check(request: SignRequest) {
            require((if (request.freshConfirmation) SigningPurpose.UNLOCK_GRANT else SigningPurpose.UNLOCK_GRANT_ROUTINE) == request.purpose &&
                request.label == "atem-unlock-grant-v2" &&
                !request.bodyJson.isNullOrEmpty() && request.input.isNotEmpty())
        }
    }
}

/** Verified `unlock_requested` hints for this custodian, deduplicated by the core's book. A resolved hint
 * dominates its opens whatever order they arrive in. */
internal class MobileUnlockHints(private val device: String, private val encKeyId: String, private val provider: AppKeyProvider) {
    sealed class Event {
        /** Fetch the request with `unlock_get`, checked against `hinted`. */
        class Open(val unlock: UnlockRef, val hinted: UnlockPlain, val expiresAt: ULong) : Event()
        class Resolved(val unlock: UnlockRef) : Event()
    }

    /** A verified open hint for this device whose sealed part didn't open; its next copy tries again. */
    class OpenFailed(val unlock: UnlockRef, cause: Exception) : Exception(cause.message, cause)

    private val book = PushHintBook()
    private val unopened = mutableMapOf<String, ULong>()

    /** Null for a repeat, an open after its resolved hint, or an open for another device. */
    fun receive(json: String, log: MembershipLog, now: ULong): Event? {
        val hint = verifyUnlockHint(json, log, now, PushVerifier.CLIENT)
        book.prune(now)
        unopened.entries.removeAll { it.value + 300_000uL <= now }
        val offer = book.offerUnlock(hint)
        val unlock = hint.unlock()
        return when (val state = hint.state()) {
            is UnlockHintStateInfo.Open -> {
                if (state.deviceId != device || !(offer == HintOffer.ACCEPTED || (offer == HintOffer.IDEMPOTENT && unlock.unlockId in unopened))) {
                    return null
                }
                val hinted = try { hint.open(provider, encKeyId, device) }
                catch (error: Exception) {
                    unopened[unlock.unlockId] = hint.expiresAt()
                    throw OpenFailed(unlock, error)
                }
                unopened.remove(unlock.unlockId)
                Event.Open(unlock, hinted, hint.expiresAt())
            }
            is UnlockHintStateInfo.Resolved -> {
                unopened.remove(unlock.unlockId)
                if (offer == HintOffer.ACCEPTED) Event.Resolved(unlock) else null
            }
        }
    }
}

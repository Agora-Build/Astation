package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.AtemException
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
import uniffi.atem_client_ffi.UnlockDenied
import uniffi.atem_client_ffi.UnlockHintStateInfo
import uniffi.atem_client_ffi.UnlockMode
import uniffi.atem_client_ffi.UnlockPlain
import uniffi.atem_client_ffi.UnlockRef
import uniffi.atem_client_ffi.UnlockReleaseAlarm
import uniffi.atem_client_ffi.UnlockReleased
import uniffi.atem_client_ffi.custodianNow
import uniffi.atem_client_ffi.custodyFloorRaise
import uniffi.atem_client_ffi.custodyParse
import uniffi.atem_client_ffi.custodyReadCopy
import uniffi.atem_client_ffi.unlockCheckRequest
import uniffi.atem_client_ffi.unlockReleaseAlarm
import uniffi.atem_client_ffi.unlockReleased
import uniffi.atem_client_ffi.verifyUnlockHint

/** A phone's custody keys: `enc` opens copies sealed to it; the auth key signs reads (routine) and grants
 * (only with the owner's approval from the unlock prompt). */
internal interface MobileCustodyKeys : AppKeyProvider {
    val keyId: String
    val approval: MobileUnlockGrantApproval
    fun signRead(input: ByteArray): ByteArray

    companion object { const val ENC = "enc" }
}

/**
 * The custodian reader (e2e-encryption.md "Unlock custody (#234)"): per host, keyed by the copy's own
 * `host_id`, the floor, the copy that set it and the release log; one high-water clock stored before
 * use. The shared core judges every check.
 */
internal class MobileCustodian(val account: String, val genesis: String, val device: String, private val encKeyId: String,
    private val provider: AppKeyProvider, checkpoint: ByteArray?, private val persist: (ByteArray) -> Unit,
    private val wall: () -> Long = System::currentTimeMillis) : CustodianClock {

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

    private data class Host(val floor: CustodyFloor? = null, val copy: String? = null,
        val releases: List<UnlockReleased> = emptyList(), val alarmed: List<String> = emptyList())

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
            if (raised.moved) entry = entry.copy(floor = raised.floor, copy = objectJson)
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
        return try {
            val opened = open(copy, log, floor, now)
            Held(copy, opened.storageKey, opened.body)
        } catch (error: AtemException.Custody) {
            if (error.code == "unavailable") throw KeyStoreUnavailable()
            null
        }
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
        return Host(floor, row.optString("copy").takeIf { row.has("copy") }, releases, alarmed)
    }

    companion object { const val MAXIMUM_RELEASES = 64 }
}

/** The owner's approval of one exact unlock grant (its statement and `body_json`), given in the prompt and
 * spent by the first signature within 30 s. A request without `body_json` is never signed. */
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
            require(request.purpose == SigningPurpose.UNLOCK_GRANT && request.freshConfirmation && request.label == "atem-unlock-grant-v2" &&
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

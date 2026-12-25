package build.agora.astation_mobile

import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredConfirmation
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.HostLock
import uniffi.atem_client_ffi.HostLockRequest
import uniffi.atem_client_ffi.HostLockRequestInterface
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.hostLockParse
import uniffi.atem_client_ffi.verifyHostLockForCustodian

/** Whether a host's keys are open, as the host says it: the `cred` of its welcome and of `cred_changed` (Atem
 * credentials.md "Lock states"). */
internal data class MobileHostCred(val state: String, val since: Long, val cause: String, val by: String?,
    val sessions: List<String>, val lock: ULong, val defaults: List<Default> = emptyList()) {
    /** A service's default set on this host (`atem cred default`), `ref` as `Service:name`: for the agents of [project]
     * there, or with none for the host itself. One that an agent set for its own session isn't among them. */
    data class Default(val ref: String, val project: String?)

    val open get() = state != "locked"

    companion object {
        /** Null when [message] carries none or it doesn't read: then nothing says whether the host is locked. */
        fun read(message: String): MobileHostCred? = try {
            val cred = JSONObject(message).getJSONObject("data").getJSONObject("cred")
            val state = cred.get("state") as String
            val cause = cred.get("cause") as String
            require(when (state) {
                "locked" -> cause in setOf("start", "command", "manager", "session_end", "removed")
                "unlocked", "session" -> cause == "grant"
                else -> false
            })
            require(cred.has("sessions") == (state == "session"))
            val sessions = if (state != "session") emptyList() else cred.getJSONArray("sessions").let { rows ->
                (0 until rows.length()).map { rows.get(it) as String }.also { list -> require(list.all(String::isNotEmpty)) }
            }
            MobileHostCred(state, MobileDeviceEnrollment.number(cred, "since"), cause,
                if (cred.has("by")) (cred.get("by") as String).also { require(it.isNotEmpty()) } else null, sessions,
                requireNotNull(MobileCredentialWire.counter(cred.get("lock"))), defaults(cred))
        } catch (_: Exception) { null }

        private fun defaults(cred: JSONObject): List<Default> {
            val rows = cred.optJSONArray("defaults") ?: return emptyList()
            return (0 until rows.length()).map(rows::getJSONObject).filter { !it.has("session_id") }.map {
                Default(it.get("ref") as String, if (it.has("project_id")) it.get("project_id") as String else null)
            }
        }
    }
}

/**
 * The hosts' locks (Atem credentials.md "Lock by hand, and the off switch"; designs/projects/host-lock-station.md): the
 * last state each host reported, and the one statement per host that locks it by hand and switches automatic unlock
 * off. The shared core judges every statement and says which ones need the owner's fresh confirmation. Confined to the
 * main thread.
 */
internal class MobileHostLocks(private val scope: MobileCustody.Scope, private val station: MobileCustodyStationApi,
    private val custodian: MobileCustodian, private val env: Environment, private val core: Core = Core()) {

    interface Environment {
        suspend fun log(): MembershipLog
        /** The raw `r ‖ s` of a statement the core built, only while the app is in front. [confirmed]: the owner just
         * confirmed this change; without it only a routine one is signed. */
        suspend fun sign(request: SignRequest, log: MembershipLog, confirmed: Boolean): ByteArray
        /** Sends `host_lock` over a channel this phone has open to [host]. With none the host reads it from the Station. */
        fun send(host: String, message: String)
        /** The Station's record that [host] accepted an unlock. */
        suspend fun reportUnlocked(host: String)
        /** The Station holds a new statement of this phone's. */
        fun stored() {}
        fun wall(): Long
    }

    /** The shared core's part. Open because a JVM test can't call the core and stands in for it. */
    open class Core {
        open fun parse(statement: ByteArray): HostLock = hostLockParse(statement)
        open fun verify(log: MembershipLog, lock: CredSigned, highest: ULong): HostLock =
            verifyHostLockForCustodian(log, lock.statement, lock.signature, highest)
        open fun next(log: MembershipLog, device: String, host: String, locked: Boolean, auto: Boolean, time: ULong,
            previous: CredSigned?): HostLockRequestInterface = HostLockRequest(log, device, host, locked, auto, time, previous, device)
    }

    /** A host's newest statement. With none, the host isn't locked by hand and unlocks automatically. [signerGone]: its
     * signer no longer manages the account, so its flags aren't trusted. */
    class Newest(val signed: CredSigned? = null, val counter: ULong = 0uL, val locked: Boolean = false, val auto: Boolean = true,
        val signerGone: Boolean = false) {
        fun says(other: Newest) = locked == other.locked && auto == other.auto && signerGone == other.signerGone
    }

    /** A call that did nothing, in the page's words. */
    class Refused(val code: String, message: String) : Exception(message)

    private val creds = mutableMapOf<String, MobileHostCred>()
    private val seen = mutableMapOf<String, Newest>()

    /** The state [host] last reported. The lock statement never stands in for it. */
    fun cred(host: String): MobileHostCred? = creds[host]

    /** The defaults that hosts set for themselves, as Dart's `AccountConnection.withHostDefaults` reads them. */
    fun defaults(): List<Map<String, Any?>> = creds.flatMap { (host, cred) ->
        cred.defaults.map { mapOf("host" to host, "ref" to it.ref, "project" to it.project) }
    }

    /** A welcome's or `cred_changed`'s [message]. */
    fun heard(host: String, message: String): MobileHostCred? {
        val cred = MobileHostCred.read(message)
        if (cred == null) creds.remove(host) else creds[host] = cred
        return cred
    }

    /** The last statement of [host]'s that checked, for a page while the Station can't be read. */
    fun seen(host: String): Newest? = seen[host]

    suspend fun newest(host: String): Newest = newest(host, env.log())

    private suspend fun newest(host: String, log: MembershipLog) = check(host, station.hostLock(scope.genesis, host), log)

    /** The Station's word isn't enough: a statement for another host, one it can't be judged by, or one behind what
     * this phone has seen throws. The counter is saved before anything rests on it. */
    private fun check(host: String, lock: MobileCredentialSigned?, log: MembershipLog): Newest {
        val highest = custodian.lockCounter(host)
        if (lock == null) return if (highest == 0uL) Newest() else throw IOException("The Station's host lock is behind.")
        val signed = lock.cred
        val read = core.parse(signed.statement)
        if (read.hostId != host) throw IOException("The Station's lock is another host's.")
        val signerGone = try { core.verify(log, signed, highest); false }
            catch (error: AtemException.Credential) {
                if (error.code != "signer_not_manager") throw error
                // The core refuses it before its signature. Building the next statement on it checks that and the rest.
                if (read.counter < highest) throw error
                core.next(log, scope.device, host, locked = true, auto = false, env.wall().toULong(), signed)
                true
            }
        custodian.sawLock(host, read.counter)
        return Newest(signed, read.counter, read.locked, read.auto, signerGone).also { seen[host] = it }
    }

    /**
     * Signs the flags [change] makes of the newest statement (null: nothing to do) and stores them, then tells the host.
     * [confirm] answers the core when it asks for the owner's fresh confirmation. A conflict is built again once on the
     * statement the Station holds; one that needs the owner's confirmation only while that says what [first] did. False
     * when nothing was signed.
     */
    private suspend fun write(host: String, log: MembershipLog, first: Newest, confirm: suspend () -> Boolean,
        sign: suspend (SignRequest, MembershipLog, Boolean) -> ByteArray, tries: Int = 2,
        change: (Newest) -> Pair<Boolean, Boolean>?): Boolean {
        var newest = first
        var confirmed = false
        repeat(tries) {
            val (locked, auto) = change(newest) ?: return false
            val request = core.next(log, scope.device, host, locked, auto, env.wall().toULong(), newest.signed)
            if (request.confirmation() != CredConfirmation.ROUTINE) {
                if (!newest.says(first) || !(confirmed || confirm())) throw MobileDeviceIdentityFailure("confirmation_required")
                confirmed = true
            }
            val lock = MobileCredentialSigned(request.statementBytes(), request.finish(sign(request.signRequest(), log, confirmed)))
            when (val stored = station.storeHostLock(scope.genesis, host, lock)) {
                is MobileHostLockStore.Stored -> {
                    if (stored.counter != newest.counter + 1uL) throw IOException("The Station's host lock is invalid.")
                    custodian.sawLock(host, stored.counter)
                    seen[host] = Newest(lock.cred, stored.counter, locked, auto)
                    env.stored()
                    env.send(host, message(lock))
                    return true
                }
                is MobileHostLockStore.Conflict -> newest = check(host, stored.lock, log)
            }
        }
        throw MobileCustodyStationFailure(409, "lock_conflict")
    }

    /** By hand: always a new statement, so a host that serves one session locks too. */
    suspend fun lock(host: String) {
        val log = env.log()
        write(host, log, newest(host, log), { false }, env::sign, change = ::byHand)
    }

    /** Flags of a statement whose signer is gone aren't carried on: `auto` clear is what asks no confirmation then. */
    private fun byHand(newest: Newest) = true to (newest.auto && !newest.signerGone)

    /**
     * Without the owner, unless the newest statement already locks the host or [allowed] says no to it. For a second
     * [copy] the Station's mark is read again with that statement: an unlock may just have ended it. One try: after a
     * conflict someone may be unlocking the host.
     */
    suspend fun lockByItself(host: String, copy: Boolean = false, allowed: (Newest) -> Boolean = { true }): Boolean {
        val log = env.log()
        val newest = if (copy) {
            val link = station.hostLink(scope.genesis, host)
            if (!link.copies) return false
            check(host, link.lock, log)
        } else newest(host, log)
        return write(host, log, newest, { false }, env::sign, tries = 1) {
            if (it.locked || !allowed(it)) null else byHand(it)
        }
    }

    /** [confirm] runs only when the core asks for the owner's fresh confirmation: always to switch it on. */
    suspend fun setAutomatic(host: String, on: Boolean, confirm: suspend () -> Boolean) {
        val log = env.log()
        val shown = newest(host, log)
        if (shown.auto == on) return
        write(host, log, shown, confirm, env::sign) { if (it.auto == on) null else it.locked to on }
    }

    /** A person's unlock, under the confirmation they just gave: a statement that locks the host, or whose signer is
     * gone, is cleared first, and [grant] waits until the Station has that. */
    suspend fun unlock(host: String, grant: () -> Unit) {
        val log = env.log()
        write(host, log, newest(host, log), { true }, env::sign) {
            if (it.locked || it.signerGone) false to it.auto else null
        }
        grant()
    }

    /** Under a pairing's approval: a lock left on the host's id is cleared at [log], signed with the pairing's own [sign]. */
    suspend fun paired(host: String, log: MembershipLog, sign: suspend (SignRequest, MembershipLog, Boolean) -> ByteArray) {
        creds.remove(host)
        write(host, log, newest(host, log), { true }, sign) { if (it.locked) false to it.auto else null }
    }

    /** Tells the Station that [host] accepted an unlock, again only while the host has no link. A report that fails
     * changes nothing: the host's next automatic unlock asks a person. */
    suspend fun report(host: String, tries: Int = 1, everyMs: Long = REPORT_RETRY_MS) {
        repeat(tries) { attempt ->
            if (attempt > 0) delay(everyMs)
            try { return env.reportUnlocked(host) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (refused: MobileCustodyStationFailure) { if (refused.code != "host_not_connected") return }
            catch (_: Exception) { return }
        }
    }

    companion object {
        /** After a pairing, while its host confirms and connects. */
        const val PAIRED_REPORTS = 6
        const val REPORT_RETRY_MS = 10_000L

        const val UNCHANGED = "The lock wasn’t changed. Try again."

        fun unsupported() = Refused("unsupported", "Atem doesn’t support this yet.")
        fun ended() = Refused("request_ended", "This request has ended.")

        /** The page's code and sentence for a call that failed. */
        fun failure(error: Exception): Pair<String, String> =
            (error as? Refused)?.let { it.code to it.message.orEmpty() } ?: ("lock_unchanged" to UNCHANGED)

        /** `host_lock {id, lock}` (feature `host.creds`). */
        fun message(lock: MobileCredentialSigned): String = JSONObject().put("type", "session").put("data", JSONObject()
            .put("v", 1).put("op", "host_lock").put("id", UUID.randomUUID().toString()).put("lock", JSONObject(lock.wire))).toString()
    }
}

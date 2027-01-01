package build.agora.astation_mobile

import java.io.IOException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredCause
import uniffi.atem_client_ffi.CredConfirmation
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredState
import uniffi.atem_client_ffi.DefaultScope
import uniffi.atem_client_ffi.HostDefault
import uniffi.atem_client_ffi.HostTools
import uniffi.atem_client_ffi.LockState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/** A host's state and its lock statement, against an in-memory Station with the relay's counter rule and [HostLockStandIn]. */
class MobileHostLocksTest {
    private val scope = MobileCustody.Scope("owner", "ab".repeat(32), "mgr-1", "https://station.invalid")
    private val host = "dev-1"
    private val core = HostLockStandIn()
    private val station = Station()
    private val app = App()
    private var saved: ByteArray? = null
    private var failSaves = false
    private var custodian = custodian()
    private var locks = MobileHostLocks(scope, station, custodian, app, core)

    private fun custodian() = MobileCustodian(HostLockStandIn.ACCOUNT, scope.genesis, scope.device, MobileCustodyKeys.ENC,
        MobileCustodyKeyProvider(scope.device, ByteArray(65), ByteArray(32)) { throw UnsupportedOperationException() }, saved,
        { if (failSaves) throw IOException("The store didn't write.") else saved = it })

    /** The app is opened again, with what it saved. */
    private fun restart() {
        custodian = custodian()
        locks = MobileHostLocks(scope, station, custodian, app, core)
    }

    private inner class Station : MobileCustodyStationApi {
        var held: MobileCredentialSigned? = null
        var stores = 0
        /** Runs before a store is judged: what another device did meanwhile. */
        val meanwhile = ArrayDeque<() -> Unit>()
        /** How long a store takes. */
        var storing = 0L
        var failure: Exception? = null
        var readFailure: Exception? = null

        /** The Station sees a second copy of the host. */
        var copies = true

        val flags get() = core.parse(held!!.statement).let { Triple(it.counter.toInt(), it.locked, it.auto) }

        override suspend fun hostLock(genesis: String, host: String): MobileCredentialSigned? {
            readFailure?.let { throw it }
            return held
        }

        override suspend fun hostLink(genesis: String, host: String) = MobileHostLink(connected = true, "same", copies, held)

        override suspend fun storeHostLock(genesis: String, host: String, lock: MobileCredentialSigned): MobileHostLockStore {
            delay(storing)
            meanwhile.removeFirstOrNull()?.invoke()
            failure?.let { throw it }
            stores += 1
            val counter = core.parse(lock.statement).counter
            if (counter != (held?.let { core.parse(it.statement).counter } ?: 0uL) + 1uL) return MobileHostLockStore.Conflict(held)
            held = lock
            app.events += "stored"
            return MobileHostLockStore.Stored(counter)
        }

        override suspend fun challenge(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun copy(genesis: String, host: String, device: String, challenge: String, signature: ByteArray) =
            throw UnsupportedOperationException()
        override suspend fun unlockHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun credRequestHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun messageHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun taskHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun keyHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun unlocked(genesis: String, host: String, device: String, challenge: String, signature: ByteArray) =
            throw UnsupportedOperationException()
    }

    private inner class App : MobileHostLocks.Environment {
        val events = mutableListOf<String>()
        val signed = mutableListOf<SigningPurpose>()
        val sent = mutableListOf<CredSigned>()
        val reports = ArrayDeque<Exception?>()
        var reported = 0
        var stored = 0

        override suspend fun log() = MembershipLog(NoHandle)
        override suspend fun sign(request: SignRequest, log: MembershipLog, confirmed: Boolean): ByteArray {
            MobileCredentialSigner.validateHostLock(request, scope.device, confirmed)
            signed += request.purpose
            return core.sign(scope.device, request.input)
        }
        override fun send(host: String, lock: CredSigned) {
            // The counter is saved before the statement is acted on.
            assertEquals(core.parse(station.held!!.statement).counter, custodian.lockCounter(host))
            sent += lock
        }
        override suspend fun reportUnlocked(host: String) {
            reported += 1
            reports.removeFirstOrNull()?.let { throw it }
        }
        override fun stored() { stored += 1 }
        override fun wall() = 1_800_000_050_000
    }

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private inline fun <reified T : Throwable> refused(crossinline block: suspend () -> Unit): T =
        assertThrows(T::class.java) { runBlocking { block() } }

    private fun assertCode(code: String, block: suspend () -> Unit) =
        assertEquals(code, assertThrows(AtemException.Credential::class.java) { runBlocking { block() } }.code)

    private val routine = SigningPurpose.HOST_LOCK_ROUTINE
    private val fresh = SigningPurpose.HOST_LOCK

    // The contract

    @Test fun theStandInFollowsTheContractsVectors() {
        val log = MembershipLog(NoHandle)
        fun outcome(row: JSONObject, block: () -> JSONObject.() -> Unit) {
            val expect = row.getJSONObject("expect")
            core.frozen = row.getBoolean("frozen")
            try {
                val check = block()
                assertFalse(row.getString("name"), expect.has("class"))
                expect.check()
            } catch (error: AtemException.Credential) {
                assertEquals(row.getString("name"), expect.optString("class"), error.code)
            }
        }
        // The core's own id rule comes first there; the app never names such a host.
        val requests = HostLockVectors.list("requests").filter { MobileDeviceEnrollment.id(it.getString("host_id")) }
        assertTrue(requests.size > 80)
        for (row in requests) outcome(row) {
            val previous = row.optJSONObject("previous")?.let(HostLockVectors::signed)
            val request = core.next(log, row.getString("signer"), row.getString("host_id"), row.getBoolean("locked"), row.getBoolean("auto"),
                row.getString("time").toULong(), previous)
            return@outcome {
                val name = row.getString("name")
                assertEquals(name, getString("confirmation"), if (request.confirmation() == CredConfirmation.FRESH) "fresh" else "routine")
                assertEquals(name, getString("counter"), request.statement().counter.toString())
                assertArrayEquals(name, HostLockVectors.hex(getString("statement")), request.statementBytes())
                request.finish(HostLockVectors.hex(getString("signature")))
            }
        }
        val checks = HostLockVectors.list("verify_for_custodian")
        assertEquals(42, checks.size)
        for (row in checks) outcome(row) {
            core.verify(log, HostLockVectors.signed(row), row.getString("highest_seen").toULong())
            return@outcome { assertTrue(getBoolean("accepted")) }
        }
    }

    // The host's state

    private fun cred(state: LockState, vararg defaults: HostDefault) =
        CredState(state, 1_793_264_007_000uL, CredCause.MANAGER, "dev-phone", 3uL, defaults.toList(), null)

    @Test fun aStateIsWhatTheHostReports() {
        val first = cred(LockState.Locked, HostDefault("Agora", "Agora:Playground", DefaultScope.Group("p")))
        locks.heard(host, first)
        assertEquals(first, locks.cred(host))
        assertEquals(listOf(mapOf("host" to host, "ref" to "Agora:Playground", "group" to "p")), locks.defaults())
        assertEquals(listOf("locked", "manager", emptyList<String>()),
            listOf(MobileHostCred.state(first), MobileHostCred.cause(first), MobileHostCred.sessions(first)))

        val session = cred(LockState.Session(listOf("s-1")), HostDefault("Agora", "Agora:Billing", DefaultScope.Session("s-1")),
            HostDefault("Agora", "Agora:Astation dev", DefaultScope.Host))
        locks.heard(host, session)
        assertEquals("not the one an agent set for its session",
            listOf(mapOf("host" to host, "ref" to "Agora:Astation dev", "group" to null)), locks.defaults())
        assertEquals(listOf("session", listOf("s-1")), listOf(MobileHostCred.state(session), MobileHostCred.sessions(session)))
        assertNull(locks.cred("dev-2"))

        // A welcome without one: the last state isn't kept as a guess.
        locks.heard(host, null)
        assertNull(locks.cred(host))
        assertEquals(emptyList<Any>(), locks.defaults())
    }

    @Test fun aHostSaysWhichAgentToolsItReadAndLacks() {
        locks.heard(host, cred(LockState.Unlocked))
        assertEquals("nothing said, nothing shown", emptyMap<String, Any>(), locks.tools())
        locks.heard(host, cred(LockState.Unlocked).copy(tools = HostTools(3uL, listOf("dialf"))))
        assertEquals(mapOf(host to mapOf("version" to 3L, "missing" to listOf("dialf"))), locks.tools())
    }

    // Reading the statement

    @Test fun aHostWithNoStatementIsNotLockedByHandAndUnlocksByItself() = run {
        val newest = locks.newest(host)
        assertEquals(listOf<Any?>(null, 0uL, false, true), listOf(newest.signed, newest.counter, newest.locked, newest.auto))
        assertNull("nothing to save", saved)
    }

    @Test fun aCounterNeverGoesBackNotEvenAfterARestart() = run {
        station.held = core.signed(4, locked = false, auto = false)
        assertEquals(4uL, locks.newest(host).counter)
        assertEquals(4uL, custodian.lockCounter(host))
        restart()
        assertEquals("read back from the custodian's saved state", 4uL, custodian.lockCounter(host))
        assertEquals("the same statement again", 4uL, locks.newest(host).counter)

        station.held = core.signed(3, locked = false, auto = true)
        assertCode("counter_refused") { locks.newest(host) }
        assertCode("counter_refused") { locks.lock(host) }
        station.held = core.signed(3, locked = false, auto = true, signer = "mgr-old")
        assertCode("signer_not_manager") { locks.newest(host) }
        station.held = null
        refused<IOException> { locks.newest(host) }
        custodian.sawLock(host, 2uL)
        assertEquals(4uL, custodian.lockCounter(host))
        assertTrue(app.signed.isEmpty())
    }

    @Test fun aStatementForAnotherHostOrOneThatDoesntCheckIsRefused() = run {
        station.held = core.signed(1, locked = true, auto = true, host = "host-old")
        refused<IOException> { locks.newest(host) }
        val good = core.signed(1, locked = true, auto = true)
        station.held = MobileCredentialSigned(good.statement, core.signed(2, locked = true, auto = true).signature)
        assertCode("bad_signature") { locks.newest(host) }
        val gone = core.signed(1, locked = true, auto = true, signer = "mgr-old")
        station.held = MobileCredentialSigned(gone.statement, good.signature)
        assertCode("bad_signature") { locks.newest(host) }
        station.held = core.signed(1, locked = true, auto = true, signer = "mgr-new")
        assertCode("signer_unknown") { locks.newest(host) }
        assertEquals(0uL, custodian.lockCounter(host))
    }

    @Test fun aCounterThatCantBeSavedIsntActedOn() = run {
        station.held = core.signed(1, locked = true, auto = true)
        failSaves = true
        var granted = false
        refused<MobileCustodian.StorageUncertain> { locks.unlock(host) { granted = true } }
        assertFalse(granted)
        assertTrue(app.signed.isEmpty())
    }

    // Lock Host… and End Now

    @Test fun aLockByHandAsksNothingKeepsAutomaticAndGoesToTheHost() = run {
        locks.lock(host)
        assertEquals(Triple(1, true, true), station.flags)
        val sent = app.sent.single()
        assertArrayEquals(station.held!!.statement, sent.statement)
        assertArrayEquals(station.held!!.signature, sent.signature)

        locks.lock(host)
        assertEquals("a host that serves one session locks too", Triple(2, true, true), station.flags)
        station.held = core.signed(3, locked = false, auto = false)
        locks.lock(host)
        assertEquals(Triple(4, true, false), station.flags)
        assertEquals(listOf(routine, routine, routine), app.signed)
    }

    @Test fun aLockOverARemovedManagersStatementAlsoSwitchesAutomaticOff() = run {
        station.held = core.signed(1, locked = false, auto = true, signer = "mgr-old")
        assertTrue(locks.newest(host).signerGone)
        locks.lock(host)
        assertEquals(Triple(2, true, false), station.flags)
        assertEquals(listOf(routine), app.signed)
    }

    @Test fun aStoreThatFailsSendsTheHostNothing() = run {
        station.failure = MobileCustodyStationFailure(503, "lock_unavailable")
        refused<MobileCustodyStationFailure> { locks.lock(host) }
        assertTrue(app.sent.isEmpty())
        assertEquals(0uL, custodian.lockCounter(host))
        assertEquals("the pages have nothing to read again", 0, app.stored)
    }

    @Test fun aPageHasTheLastStatementWhileTheStationCantBeRead() = run {
        assertNull(locks.seen(host))
        station.held = core.signed(1, locked = false, auto = false)
        locks.newest(host)
        station.readFailure = IOException("offline")
        refused<IOException> { locks.newest(host) }
        assertEquals(false, locks.seen(host)?.auto)

        station.readFailure = null
        locks.lock(host)
        assertEquals(1, app.stored)
        assertEquals(2uL to true, locks.seen(host)?.let { it.counter to it.locked })
        // One that doesn't check never replaces it.
        station.held = core.signed(3, locked = false, auto = true, host = "dev-2")
        refused<IOException> { locks.newest(host) }
        assertEquals(2uL, locks.seen(host)?.counter)
    }

    // Conflicts

    @Test fun aRoutineConflictIsBuiltAgainOnceOnTheStationsStatement() = run {
        station.meanwhile += { station.held = core.signed(1, locked = false, auto = false) }
        locks.lock(host)
        assertEquals("on what the Station held", Triple(2, true, false), station.flags)
        assertEquals(2, station.stores)

        station.meanwhile += { station.held = core.signed(3, locked = false, auto = true) }
        station.meanwhile += { station.held = core.signed(4, locked = false, auto = true) }
        val refusal = refused<MobileCustodyStationFailure> { locks.lock(host) }
        assertEquals("lock_conflict", refusal.code)
        assertEquals("one retry", 4, station.stores)
        assertEquals("what it saw counts", 4uL, custodian.lockCounter(host))
        assertEquals(1, app.sent.size)
    }

    @Test fun aFreshConflictIsRetriedOnlyOnTheFlagsTheOwnerWasShown() = run {
        station.held = core.signed(1, locked = false, auto = false)
        station.meanwhile += { station.held = core.signed(2, locked = false, auto = false) }
        locks.setAutomatic(host, true) { true }
        assertEquals("the same flags", Triple(3, false, true), station.flags)
        assertEquals(listOf(fresh, fresh), app.signed)

        station.held = core.signed(4, locked = false, auto = false)
        station.meanwhile += { station.held = core.signed(5, locked = true, auto = false) }
        assertEquals("confirmation_required", refused<MobileDeviceIdentityFailure> { locks.setAutomatic(host, true) { true } }.reason)
        assertEquals("someone locked it meanwhile", Triple(5, true, false), station.flags)
        assertEquals("nothing was signed over that", 3, app.signed.size)
    }

    // Unlock Automatically

    @Test fun switchingAutomaticOffAsksNothing() = run {
        var asked = 0
        locks.setAutomatic(host, false) { asked += 1; true }
        assertEquals(Triple(1, false, false), station.flags)
        locks.setAutomatic(host, false) { asked += 1; true }
        assertEquals("already off", listOf(routine), app.signed)
        assertEquals(0, asked)
    }

    @Test fun switchingAutomaticOffOverARemovedManagersStatementNeedsTheOwner() = run {
        station.held = core.signed(1, locked = false, auto = true, signer = "mgr-old")
        assertEquals("confirmation_required", refused<MobileDeviceIdentityFailure> { locks.setAutomatic(host, false) { false } }.reason)
        assertTrue(app.signed.isEmpty())
        var asked = 0
        locks.setAutomatic(host, false) { asked += 1; true }
        assertEquals(Triple(2, false, false), station.flags)
        assertEquals(1 to listOf(fresh), asked to app.signed)
    }

    @Test fun switchingAutomaticOnNeedsTheOwner() = run {
        station.held = core.signed(1, locked = true, auto = false)
        assertEquals("confirmation_required", refused<MobileDeviceIdentityFailure> { locks.setAutomatic(host, true) { false } }.reason)
        assertTrue(app.signed.isEmpty())
        locks.setAutomatic(host, true) { true }
        assertEquals("the lock stays", Triple(2, true, true), station.flags)
        assertEquals(listOf(fresh), app.signed)
        locks.setAutomatic(host, true) { throw AssertionError("already on") }
        assertEquals(1, app.signed.size)
    }

    // Unlock by a person

    @Test fun anUnlockStoresTheClearingStatementBeforeTheGrant() = run {
        station.held = core.signed(1, locked = true, auto = false)
        locks.unlock(host) { app.events += "granted" }
        assertEquals(listOf("stored", "granted"), app.events)
        assertEquals("automatic as it was", Triple(2, false, false), station.flags)
        assertEquals(listOf(fresh), app.signed)

        locks.unlock(host) { app.events += "granted" }
        assertEquals("nothing to clear", listOf("stored", "granted", "granted"), app.events)
        assertEquals(1, app.signed.size)

        station.held = core.signed(3, locked = false, auto = true, signer = "mgr-old")
        locks.unlock(host) { app.events += "granted" }
        assertEquals("a statement nobody can check is replaced", Triple(4, false, true), station.flags)
    }

    /** The Mac keeps an `atem cred lock` at the Station while this phone's prompt for that host waits. */
    @Test fun aLockSetWhileThePromptWaitsIsClearedByTheSameApproval() = run {
        assertFalse(locks.newest(host).locked)
        station.held = core.signed(1, locked = true, auto = true)
        locks.unlock(host) { app.events += "granted" }
        assertEquals(listOf("stored", "granted"), app.events)
        assertEquals(Triple(2, false, true), station.flags)
        assertEquals(listOf(fresh), app.signed)
    }

    @Test fun anUnlockWaitsForTheLockThisPhoneIsSetting() = runBlocking {
        station.storing = 150
        val locking = launch { locks.lockByItself(host) }
        yield()
        locks.unlock(host) { app.events += "granted" }
        locking.join()
        assertEquals("the lock came first, and is cleared", listOf("stored", "stored", "granted"), app.events)
        assertEquals(Triple(2, false, true), station.flags)
    }

    @Test fun nothingIsGrantedWhenTheClearingStatementIsntStored() = run {
        station.held = core.signed(1, locked = true, auto = true)
        var granted = false
        station.failure = MobileCustodyStationFailure(503, "lock_unavailable")
        refused<MobileCustodyStationFailure> { locks.unlock(host) { granted = true } }
        station.failure = null
        station.meanwhile += { station.held = core.signed(2, locked = true, auto = false) }
        refused<MobileDeviceIdentityFailure> { locks.unlock(host) { granted = true } }
        station.held = core.signed(1, locked = true, auto = true)
        refused<AtemException.Credential> { locks.unlock(host) { granted = true } }
        assertFalse(granted)

        station.held = core.signed(3, locked = true, auto = true)
        station.meanwhile += { station.held = core.signed(4, locked = false, auto = true) }
        locks.unlock(host) { granted = true }
        assertTrue("another device cleared it first", granted)
        assertEquals(4, station.flags.first)
    }

    // Lock by itself

    @Test fun aSecondCopyLocksTheHostOnceAndNotAgainWhileItIsLocked() = run {
        assertTrue(locks.lockByItself(host, copy = true))
        assertEquals(Triple(1, true, true), station.flags)
        assertFalse(locks.lockByItself(host, copy = true))
        assertEquals(listOf(routine), app.signed)
    }

    @Test fun aHostUnlockedMeanwhileIsntLockedForItsSecondCopy() = run {
        station.held = core.signed(2, locked = false, auto = true)
        station.copies = false
        assertFalse("the mark is gone", locks.lockByItself(host, copy = true))
        assertTrue(app.signed.isEmpty())

        station.copies = true
        station.meanwhile += { station.held = core.signed(3, locked = false, auto = false) }
        val conflict = refused<MobileCustodyStationFailure> { locks.lockByItself(host, copy = true) }
        assertEquals("lock_conflict", conflict.code)
        assertEquals("one try", Triple(3, false, false), station.flags)
    }

    @Test fun aLockFromATerminalIsKeptOnlyWhileTheHostHasTheNewestStatement() = run {
        station.held = core.signed(2, locked = false, auto = true)
        assertFalse("a newer one is on its way to the host", locks.lockByItself(host) { it.counter == 1uL })
        assertTrue(app.signed.isEmpty())
        station.meanwhile += { station.held = core.signed(3, locked = false, auto = true) }
        refused<MobileCustodyStationFailure> { locks.lockByItself(host) { it.counter == 2uL } }
        assertEquals(Triple(3, false, true), station.flags)
        assertTrue(locks.lockByItself(host) { it.counter == 3uL })
        assertEquals(Triple(4, true, true), station.flags)
    }

    // Pairing and the report

    @Test fun pairingClearsAStoredLockWithItsOwnKey() = run {
        locks.heard(host, cred(LockState.Unlocked))
        station.held = core.signed(1, locked = true, auto = false)
        var asked = 0
        val sign: suspend (SignRequest, MembershipLog, Boolean) -> ByteArray = { request, _, confirmed ->
            assertTrue(confirmed)
            asked += 1
            core.sign("mgr-1", request.input)
        }
        locks.paired(host, MembershipLog(NoHandle), sign)
        assertEquals(Triple(2, false, false), station.flags)
        assertNull("the earlier pairing's state is gone", locks.cred(host))
        locks.paired(host, MembershipLog(NoHandle), sign)
        assertEquals("nothing to clear", 1, asked)
        assertTrue(app.signed.isEmpty())
    }

    @Test fun aReportTriesAgainOnlyWhileTheHostHasNoLink() = run {
        val absent = MobileCustodyStationFailure(409, "host_not_connected")
        app.reports.addAll(listOf(absent, absent, null))
        locks.report(host, MobileHostLocks.PAIRED_REPORTS, everyMs = 0)
        assertEquals(3, app.reported)
        app.reports.addAll(List(20) { absent })
        locks.report(host, MobileHostLocks.PAIRED_REPORTS, everyMs = 0)
        assertEquals("then it gives up", 3 + MobileHostLocks.PAIRED_REPORTS, app.reported)
        for (other in listOf(MobileCustodyStationFailure(503, "link_unavailable"), IOException("offline"))) {
            app.reports.clear()
            app.reports += other
            val before = app.reported
            locks.report(host, MobileHostLocks.PAIRED_REPORTS, everyMs = 0)
            assertEquals(before + 1, app.reported)
        }
        app.reports.clear()
        app.reports += absent
        val before = app.reported
        locks.report(host)
        assertEquals("a grant's report is made once", before + 1, app.reported)
    }

    // The page

    @Test fun aFailedCallReadsAsThePagesSentence() {
        assertEquals("already_unlocked" to "This host is already unlocked.", MobileHostLocks.failure(MobileHostLocks.alreadyUnlocked()))
        assertEquals("request_ended" to "This request has ended.", MobileHostLocks.failure(MobileHostLocks.ended()))
        assertEquals("lock_unchanged" to "The lock wasn’t changed. Try again.",
            MobileHostLocks.failure(MobileCustodyStationFailure(503, "lock_unavailable")))
    }
}

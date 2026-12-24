package build.agora.astation_mobile

import java.security.MessageDigest
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import kotlinx.coroutines.async
import uniffi.atem_client_ffi.KeyModeKind

/**
 * K rotation v2's rules on the JVM, from keys-v1.json's chain bodies and heads read without the core; the controller's
 * exchanges with the core run in MobileKeyControllerTest. Mirrors native-remote's RemoteKeyControllerTests.
 */
class MobileKeyRotationTest {
    private val root = JSONObject(javaClass.classLoader!!.getResourceAsStream("keys-v1.json")!!.bufferedReader().use { it.readText() })
    private val genesis = root.getJSONObject("inputs").getString("genesis_hash")
    private val bodies = (0 until root.getJSONArray("chain").length()).map {
        root.getJSONArray("chain").getJSONObject(it).getJSONObject("entry").getJSONObject("body")
    }
    private val kid1 = "b982533d"
    private val kid2 = "7a3c9e10"
    private val kid3 = "5d1f0c24"

    private fun strings(array: JSONArray) = (0 until array.length()).map(array::getString)

    /** Whether the list at [head] entries is due, its roles followed from the bodies. */
    private fun due(head: Int): Boolean {
        val prefix = bodies.take(head)
        return MobileKeyRotation.due(prefix) { index, device ->
            val roles = mutableMapOf<String, List<String>>()
            for (body in prefix.take(index)) {
                body.optJSONObject("member")?.let { roles[it.getString("device_id")] = strings(it.getJSONArray("roles")) }
                if (body.opt("action") == "set_roles") roles[body.getString("device_id")] = strings(body.getJSONArray("roles"))
                if (body.opt("action") == "remove") roles.remove(body.getString("device_id"))
            }
            "manage" in roles[device].orEmpty()
        }
    }

    private fun head(seq: Int): Pair<String?, Int> {
        val row = (0 until root.getJSONArray("heads").length()).map(root.getJSONArray("heads")::getJSONObject).single { it.getInt("seq") == seq }
        return (if (row.isNull("current_kid")) null else row.getString("current_kid")) to row.getJSONArray("listed").length()
    }

    private fun status(seq: Int, book: MobileKeyBook?, hosts: List<String>, due: Boolean, generation: ULong = 1uL) =
        head(seq).let { (current, listed) -> MobileKeyStatus.read(current, listed, book, hosts.associateWith { generation }, due) }

    private fun known(signer: String, mode: KeyModeKind, kid: String, tag: Int) =
        MobileKeyCustodian.KnownState("acct-test-1", signer, mode, kid, byteArrayOf(tag.toByte(), 1, 2), ByteArray(64) { tag.toByte() })

    @Test fun rotationIsDueAfterARemovalARemovedHostOrADemotionAfterTheNewestKBackup() {
        assertFalse("a removal before the first k_backup", due(7))
        assertFalse(due(8))
        assertTrue("dev-phone demoted", due(9))
        assertTrue("an add after it changes nothing", due(10))
        assertFalse("rotated", due(11))
        assertTrue("dev-laptop removed", due(12))
        assertTrue("host-b removed", due(16))
        assertFalse("another manager's newer k_backup: this one stops", due(17))
    }

    @Test fun aSetRolesKeepingManageOrDemotingANonManagerIsNotDue() {
        val base = bodies.take(8)
        fun roles(device: String, vararg names: String) = JSONObject().put("action", "set_roles").put("device_id", device)
            .put("roles", JSONArray(names.toList()))
        assertFalse(MobileKeyRotation.due(base + roles("dev-phone", "control", "manage")) { _, _ -> true })
        assertFalse(MobileKeyRotation.due(base + roles("dev-watch", "view")) { _, _ -> false })
        assertFalse("roles that don't read", MobileKeyRotation.due(base + JSONObject().put("action", "set_roles")
            .put("device_id", "dev-phone").put("roles", JSONArray(listOf(1)))) { _, _ -> true })
        assertTrue(MobileKeyRotation.due(base + roles("dev-phone", "view")) { _, device -> device == "dev-phone" })
    }

    @Test fun theNextKBackupKeepsKidsUpToTheNewestOnAndAtMostEight() {
        assertEquals(listOf("n", kid2), MobileKeyRotation.kids("n", listOf(kid2, kid1), setOf(kid2)))
        assertEquals(listOf("n", kid2, kid1), MobileKeyRotation.kids("n", listOf(kid2, kid1), setOf(kid1)))
        assertEquals(listOf("n", kid2, kid1), MobileKeyRotation.kids("n", listOf(kid2, kid1), emptySet()))
        val many = (0 until 12).map { "%08x".format(it) }
        assertEquals(listOf("n") + many.take(7), MobileKeyRotation.kids("n", many, emptySet()))
        assertEquals(listOf("n") + many.take(3), MobileKeyRotation.kids("n", many, setOf(many[2])))
        assertEquals("the new kid once", listOf("n", kid2), MobileKeyRotation.kids("n", listOf("n", kid2), emptySet()))
    }

    @Test fun theKidsTheNextKBackupLeavesOutArePrunedTrailingOnes() {
        assertEquals(listOf(kid1), MobileKeyRotation.pruned(listOf(kid2, kid1), MobileKeyRotation.kids("n", listOf(kid2, kid1), setOf(kid2))))
        assertEquals(emptyList<String>(), MobileKeyRotation.pruned(listOf(kid2, kid1), listOf("n", kid2, kid1)))
        val many = (0 until 12).map { "%08x".format(it) }
        assertEquals(many.drop(7), MobileKeyRotation.pruned(many, MobileKeyRotation.kids("n", many, emptySet())))
    }

    @Test fun onlyAShownRecoveryKeyForAnOlderKidIsOutOfDate() {
        assertFalse("never shown, so nothing was saved", MobileKeyRotation.recoveryKeyStale(null, kid2))
        assertFalse(MobileKeyRotation.recoveryKeyStale(kid2, kid2))
        assertFalse(MobileKeyRotation.recoveryKeyStale(kid1, null))
        assertTrue("a rotation, automatic or not", MobileKeyRotation.recoveryKeyStale(kid1, kid2))
    }

    /** Review fix (#397, Claude #1): a review the owner dismissed, or one whose context changed, records nothing. */
    @Test fun onlyAFinishedReviewRecordsTheShownRecoveryKey() = kotlinx.coroutines.runBlocking {
        val saved = mutableMapOf<String, String>()
        val shown = MobileRecoveryKeyShown(saved::get) { name, kid -> saved[name] = kid }
        shown.show("owner", kid1, current = { true }) { true }
        assertFalse(shown.stale("owner", kid1))
        assertTrue(shown.stale("owner", kid2))

        shown.show("owner", kid2, current = { true }) { false }
        assertTrue("dismissed: the older key is still the one saved", shown.stale("owner", kid2))
        shown.show("owner", kid2, current = { false }) { true }
        assertTrue("the account changed meanwhile", shown.stale("owner", kid2))
        assertFalse("per owner", shown.stale("other", kid2))
        shown.show("owner", kid2, current = { true }) { true }
        assertFalse(shown.stale("owner", kid2))
    }

    @Test fun statusReadsNoKeyRotatingDueAndFailed() {
        assertEquals(MobileKeyStatus.NoKey, status(7, null, listOf("host-a"), false))
        assertEquals(MobileKeyStatus.On(kid1), status(8, null, listOf("host-a"), false))
        val book = MobileKeyBook(genesis)
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 2), status(11, book, listOf("host-a", "host-b"), false))
        book.hostOn("host-a", kid2, 1uL)
        assertEquals(MobileKeyStatus.Rotating(kid2, 1, 2), status(11, book, listOf("host-a", "host-b"), false))
        assertEquals("a host paired again isn't counted under its old generation", MobileKeyStatus.Rotating(kid2, 0, 2),
            status(11, book, listOf("host-a", "host-b"), false, generation = 2uL))
        assertEquals("a host's claim alone isn't a verified on", MobileKeyStatus.Rotating(kid2, 1, 1), status(11, book, listOf("host-a"), false))
        book.verifiedOn(kid2, listOf(kid2, kid1))
        assertEquals(MobileKeyStatus.On(kid2), status(11, book, listOf("host-a"), false))
        assertEquals(MobileKeyStatus.RotationDue(kid2), status(12, book, listOf("host-a"), true))
        book.failure = "The Station is unavailable."
        assertEquals(MobileKeyStatus.RotationFailed(kid2, "The Station is unavailable."), status(12, book, listOf("host-a"), true))
        assertEquals("a failure shows only while the rotation is due", MobileKeyStatus.On(kid2), status(11, book, listOf("host-a"), false))
        book.waitingForKeys = true
        assertEquals("waiting for keys comes before a failure", MobileKeyStatus.WaitingForKeys(kid2), status(12, book, listOf("host-a"), true))
        assertEquals(MobileKeyStatus.On(kid2), status(11, book, listOf("host-a"), false))
        assertEquals(mapOf("state" to "waitingForKeys", "kid" to kid2), MobileKeyStatus.WaitingForKeys(kid2).presentation)
        assertEquals(mapOf("state" to "rotating", "kid" to kid2, "hostsOn" to 1, "hosts" to 3), MobileKeyStatus.Rotating(kid2, 1, 3).presentation)
        assertEquals(mapOf("state" to "none"), MobileKeyStatus.NoKey.presentation)
        assertEquals(mapOf("state" to "unavailable"), MobileKeyStatus.Unavailable.presentation)
        assertEquals(mapOf("state" to "on", "kid" to kid1), MobileKeyStatus.On(kid1).presentation)
        assertEquals(mapOf("state" to "rotationDue", "kid" to kid2), MobileKeyStatus.RotationDue(kid2).presentation)
        assertEquals(mapOf("state" to "failed", "kid" to kid2, "reason" to "x"), MobileKeyStatus.RotationFailed(kid2, "x").presentation)
    }

    @Test fun theBookKeepsListedStatesAndSurvivesARoundTrip() {
        val book = MobileKeyBook(genesis)
        val enabling = known("dev-mac", KeyModeKind.ENABLING, kid2, 1)
        val old = known("dev-mac", KeyModeKind.ON, kid1, 2)
        book.keep(old, listOf(kid1))
        book.stored = setOf(old.stateHash)
        book.keep(enabling, listOf(kid2, kid1))
        book.keep(enabling, listOf(kid2, kid1))
        assertEquals("kept once", listOf(old, enabling), book.states)
        assertEquals(enabling, book.own(KeyModeKind.ENABLING, kid2, "dev-mac"))
        assertNull(book.own(KeyModeKind.ENABLING, kid2, "dev-laptop"))
        book.keep(known("dev-laptop", KeyModeKind.ON, kid3, 3), listOf(kid3, kid2))
        assertEquals("a kid the list no longer names leaves with its stored hash", setOf(kid2, kid3), book.states.map { it.kid }.toSet())
        assertEquals(emptySet<String>(), book.stored)
        repeat(20) { book.keep(known("dev-mac", KeyModeKind.ENABLING, kid3, 10 + it), listOf(kid3)) }
        assertEquals("at most 16", 16, book.states.size)

        book.hostOn("host-a", kid2, 1uL)
        book.hostOn("host-b", kid2, 4uL)
        assertEquals(setOf("host-a", "host-b"), book.hostsOn(kid2, mapOf("host-a" to 1uL, "host-b" to 4uL)))
        assertEquals("only the current kid", emptySet<String>(), book.hostsOn(kid3, mapOf("host-a" to 1uL)))
        book.hostNotOn("host-b")
        assertEquals("its latest key_info isn't on", setOf("host-a"), book.hostsOn(kid2, mapOf("host-a" to 1uL, "host-b" to 4uL)))
        book.hostOn("host-b", kid2, 4uL)
        book.hostOn("host-a", kid3, 1uL)
        assertEquals("a new kid counts again", mapOf("host-a" to 1L), book.hostsOn)
        book.verifiedOn(kid2, listOf(kid3, kid2, kid1))
        assertEquals(setOf(kid1), book.retired)
        book.committed = kid3
        book.failure = "x"
        book.waitingForKeys = true
        val read = requireNotNull(MobileKeyBook.read(book.json()))
        assertTrue(read.waitingForKeys)
        assertEquals(book, read)
        assertEquals(book.states, read.states)
        assertEquals(book.states.map { it.stateHash }, read.states.map { it.stateHash })
        assertEquals(kid3, read.committed)
        assertNull("another build's book starts again", MobileKeyBook.read("{\"version\":2}"))
    }

    @Test fun rowsLeftShowWhileRotatingAndTheOwnersChoiceToLeaveThem() {
        val book = MobileKeyBook(genesis)
        book.hostRowsLeft("host-a", kid2, 37uL)
        book.hostRowsLeft("host-b", kid2, 5uL)
        assertEquals("the most any current host reports", MobileKeyStatus.Rotating(kid2, 0, 2, rowsLeft = 37uL),
            status(11, book, listOf("host-a", "host-b"), false))
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 1, rowsLeft = 5uL), status(11, book, listOf("host-b"), false))
        book.hostRowsLeft("host-a", kid2, 0uL)
        assertEquals("a report of none clears it", mapOf("host-b" to 5uL), book.rowsLeft)
        book.leaveRowsFor = kid2
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 2, rowsLeft = 5uL, leavingRows = true), status(11, book, listOf("host-a", "host-b"), false))
        val read = requireNotNull(MobileKeyBook.read(book.json()))
        assertEquals(book, read)
        assertEquals(mapOf("host-b" to 5uL), read.rowsLeft)
        assertEquals(kid2, read.leaveRowsFor)
        book.hostRowsLeft("host-a", kid3, 2uL)
        assertEquals("a new kid counts again", mapOf("host-a" to 2uL), book.rowsLeft)
        assertEquals("only the current kid's", MobileKeyStatus.Rotating(kid2, 0, 2, leavingRows = true),
            status(11, book, listOf("host-a", "host-b"), false))

        assertEquals(mapOf("state" to "rotating", "kid" to kid2, "hostsOn" to 0, "hosts" to 1, "rowsLeft" to 37L, "leavingRows" to true),
            MobileKeyStatus.Rotating(kid2, 0, 1, rowsLeft = 37uL, leavingRows = true).presentation)
        assertEquals(mapOf("state" to "rotating", "kid" to kid2, "hostsOn" to 0, "hosts" to 1),
            MobileKeyStatus.Rotating(kid2, 0, 1).presentation)
        assertEquals("what Flutter reads", 9_007_199_254_740_991L, MobileKeyStatus.Rotating(kid2, 0, 1, rowsLeft = ULong.MAX_VALUE).presentation["rowsLeft"])
    }

    @Test fun aBookSavedBeforeRowsLeftStillReads() {
        val saved = JSONObject(MobileKeyBook(genesis).json())
        for (key in listOf("rows_left", "rows_left_kid", "leave_rows_for")) saved.remove(key)
        val book = requireNotNull(MobileKeyBook.read(saved.toString()))
        assertNull(book.leaveRowsFor)
        assertEquals(0uL, book.rowsLeft(kid2, listOf("host-a")))
    }

    @Test fun onlyTheOwnersChoiceAsksTheStationToLeaveFieldsBehind() {
        val station = MobileCustodyStation("https://station.example/") { "token" }
        assertEquals("https://station.example/api/remote/v1/logs/$genesis/account-states/dev-mac",
            station.stateUrl(genesis, "dev-mac", leaveObsolete = false))
        assertEquals("https://station.example/api/remote/v1/logs/$genesis/account-states/dev-mac?leave_obsolete=true",
            station.stateUrl(genesis, "dev-mac", leaveObsolete = true))
    }

    @Test fun aMissingKeyWaitsAMinuteOnEveryPathAndACommitOrBusyRunnerRetriesAtOnce() = kotlinx.coroutines.runBlocking {
        var clock = 1_000L
        val runner = MobileKeyRotationRunner { clock }
        val stopped = mutableListOf<Throwable>()
        suspend fun run(wanted: Boolean = true, rotate: suspend () -> String? = { "k" }) =
            runner.run({ wanted }, { emptySet() }, { rotate() }, {}, { stopped += it })
        assertEquals(MobileKeyRotationRunner.Outcome.Rotated("k"), run())
        assertTrue(run().retryAtOnce)
        assertFalse("nothing wanted waits", run(wanted = false).retryAtOnce)
        val missing = run { throw MobileKeyRotationError.KeysMissing() }
        assertEquals(MobileKeyRotationRunner.Outcome.KeysMissing, missing)
        assertFalse(missing.retryAtOnce)
        assertTrue("recorded as a stop", stopped.single() is MobileKeyRotationError.KeysMissing)
        var tried = false
        assertEquals("every path waits", MobileKeyRotationRunner.Outcome.Skipped, run { tried = true; "k" })
        assertFalse(tried)
        clock += MobileKeyController.RETRY_DELAY
        assertEquals(MobileKeyRotationRunner.Outcome.Rotated("k"), run())
        assertEquals("another manager first is quiet", MobileKeyRotationRunner.Outcome.Quiet, run { throw MobileKeyRotationError.Superseded() })
        assertEquals(1, stopped.size)
        val failed = run { throw java.io.IOException("down") }
        assertEquals(MobileKeyRotationRunner.Outcome.Failed("This phone couldn't reach the Station."), failed)
        assertFalse(failed.retryAtOnce)
        val locked = run { throw MobileDeviceIdentityFailure("busy") }
        assertEquals("another account operation holds the lock", MobileKeyRotationRunner.Outcome.Busy, locked)
        assertTrue(locked.retryAtOnce)
        assertEquals("a held lock isn't a stop", 2, stopped.size)
        // A second ask while one runs is busy, and may try again at once.
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val first = async { run { gate.await(); "k2" } }
        kotlinx.coroutines.yield()
        val busy = run()
        assertEquals(MobileKeyRotationRunner.Outcome.Busy, busy)
        assertTrue(busy.retryAtOnce)
        gate.complete(Unit)
        assertEquals(MobileKeyRotationRunner.Outcome.Rotated("k2"), first.await())
    }

    @Test fun theOwnersOwnChangeSaysWhyItDidNotRotate() = kotlinx.coroutines.runBlocking {
        val runner = MobileKeyRotationRunner { 1_000L }
        var stop: Throwable? = null
        suspend fun change(rotate: suspend () -> String?): String? {
            stop = null
            return runner.run({ true }, { emptySet() }, { rotate() }, {}, { stop = it }).ownersNotice(stop)
        }
        assertNull("it rotated", change { "k" })
        assertEquals("Key change cancelled.", change { throw MobileDeviceIdentityFailure("confirmation_required") })
        assertEquals("This phone couldn't reach the Station.", change { throw java.io.IOException("down") })
        assertEquals("Another account change is in progress. Try again.", change { throw MobileDeviceIdentityFailure("busy") })
        assertEquals("The key didn't change. Try again.", change { throw MobileKeyRotationError.Superseded() })
        assertEquals("This phone doesn't have every account key.", change { throw MobileKeyRotationError.KeysMissing() })
        assertEquals("and while it waits out the missing key", "This phone doesn't have every account key.", change { "k" })
    }

    @Test fun theStationsStatesReadOnlyTheSpecsWire() {
        val statement = byteArrayOf(1, 2, 3)
        val signature = ByteArray(64) { 7 }
        fun b64(bytes: ByteArray) = Base64.getEncoder().encodeToString(bytes)
        val modes = mapOf(statement.toList() to KeyModeKind.ENABLING, byteArrayOf(9).toList() to KeyModeKind.ON)
        fun kept(text: String) = MobileKeyStateWire.parseKept(text) { modes[it.toList()] }
        val enabling = JSONObject().put("statement", b64(statement)).put("signature", b64(signature))
        val on = JSONObject().put("statement", b64(byteArrayOf(9))).put("signature", b64(signature))
        val both = kept(JSONObject().put("on", on).put("enabling", enabling).toString())
        assertEquals("enabling first", listOf(statement.toList(), listOf<Byte>(9)), both.map { it.statement.toList() })
        assertTrue(MobileKeyStateWire.same(both[0], both[0].copy()))
        fun refused(text: String) = try { kept(text); false } catch (_: java.io.IOException) { true }
        assertTrue("empty", refused("{}"))
        assertTrue("another field", refused(JSONObject().put("enabling", enabling).put("x", 1).toString()))
        assertTrue("a mode under the other name", refused(JSONObject().put("on", enabling).toString()))
        assertTrue("an extra field", refused(JSONObject().put("enabling", JSONObject(enabling.toString()).put("kid", "x")).toString()))
        assertTrue("unpadded", refused(JSONObject().put("enabling", JSONObject().put("statement", "AQID").put("signature",
            b64(signature).trimEnd('='))).toString()))
        assertTrue("url-safe", refused(JSONObject().put("enabling", JSONObject().put("statement", "-_8=").put("signature", b64(signature))).toString()))
        assertTrue("too long", refused(JSONObject().put("enabling", JSONObject().put("statement", b64(ByteArray(1025)))
            .put("signature", b64(signature))).toString()))
        assertTrue("not JSON", refused("nope"))
        assertEquals(MobileKeyStateStore.Superseded, MobileKeyStateWire.refusal("account_state_superseded"))
        assertEquals(MobileKeyStateStore.NotYet("migration_incomplete"), MobileKeyStateWire.refusal("migration_incomplete"))
        assertEquals(MobileKeyStateStore.NotYet("migration_not_started"), MobileKeyStateWire.refusal("migration_not_started"))
        assertEquals(MobileKeyStateStore.ListChanged, MobileKeyStateWire.refusal("account_state_changed"))
        assertNull(MobileKeyStateWire.refusal("invalid_account_state"))
    }

    @Test fun aPairingGrantsTheCurrentKidAndUnretiredOlderOnesItHolds() {
        assertEquals("before the first k_backup", emptyList<String>(), MobilePairingKeyItems.kids(null, emptyList(), setOf(kid1), emptySet()))
        assertEquals(listOf(kid1), MobilePairingKeyItems.kids(kid1, listOf(kid1), setOf(kid1, kid2), emptySet()))
        assertEquals(listOf(kid2, kid1), MobilePairingKeyItems.kids(kid2, listOf(kid2, kid1), setOf(kid1, kid2), emptySet()))
        assertEquals("a retired kid is never granted again", listOf(kid3, kid2),
            MobilePairingKeyItems.kids(kid3, listOf(kid3, kid2, kid1), setOf(kid1, kid2, kid3), setOf(kid1)))
        assertEquals("nothing without the current kid's key", emptyList<String>(),
            MobilePairingKeyItems.kids(kid3, listOf(kid3, kid2, kid1), setOf(kid1, kid2), emptySet()))
        assertEquals("a retired current kid is a failed rotation", emptyList<String>(),
            MobilePairingKeyItems.kids(kid1, listOf(kid1), setOf(kid1), setOf(kid1)))
        val many = (0 until 12).map { "%08x".format(it) }
        assertEquals(8, MobilePairingKeyItems.kids(many[0], many, many.toSet(), emptySet()).size)
    }

    @Test fun theEncryptionRecoveryKeyIsAek1WithItsKidAndChecksum() {
        val key = ByteArray(32) { it.toByte() }
        val kid = MobileKeyRotation.kid(key)
        assertEquals(MessageDigest.getInstance("SHA-256").digest(key).take(4).joinToString("") { "%02x".format(it) }, kid)
        val text = MobileKeyRotation.recoveryKeyText(kid, key)
        assertTrue(text.startsWith("AEK1-"))
        val groups = text.removePrefix("AEK1-").split("-")
        assertTrue(groups.dropLast(1).all { it.length == 4 } && groups.last().length in 1..4)
        val payload = base32Decode(groups.joinToString(""))
        assertEquals(41, payload.size)
        assertEquals(1, payload[0].toInt())
        assertEquals(kid, payload.copyOfRange(1, 5).joinToString("") { "%02x".format(it) })
        assertArrayEquals(key, payload.copyOfRange(5, 37))
        assertArrayEquals(MessageDigest.getInstance("SHA-256").digest(payload.copyOfRange(0, 37)).copyOf(4), payload.copyOfRange(37, 41))
        assertThrows(IllegalArgumentException::class.java) { MobileKeyRotation.recoveryKeyText("00000000", key) }
    }

    @Test fun rotationErrorsSayWhatThePhoneLacks() {
        assertEquals("This phone doesn't have every account key.", MobileKeyRotationError.KeysMissing().message)
        assertEquals("Another manager changed the key first.", MobileKeyRotationError.Superseded().message)
    }

    private fun base32Decode(text: String): ByteArray {
        val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        var buffer = 0
        var bits = 0
        val out = mutableListOf<Byte>()
        for (char in text) {
            buffer = (buffer shl 5) or alphabet.indexOf(char)
            bits += 5
            if (bits >= 8) {
                bits -= 8
                out += ((buffer ushr bits) and 255).toByte()
            }
        }
        return out.toByteArray()
    }
}

package build.agora.astation_mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.*

/**
 * A phone as a key custodian of K rotation v2, with Atem's key vectors (keys-v1.json and the `key_needed` part of
 * r9-vectors-push-hint.json) and the vectors' dev-mac keys as this phone's. Mirrors native-remote's
 * RemoteKeyControllerTests.
 */
@RunWith(AndroidJUnit4::class)
class MobileKeyControllerTest {
    private class FakeStation : MobileKeyStation {
        val stored = mutableListOf<KeySignedState>()
        /** Other managers' states by signer. */
        val others = mutableMapOf<String, KeySignedState>()
        var outcome: MobileKeyStateStore = MobileKeyStateStore.Stored
        var fails = false
        /** A signer whose states can't be read. */
        var unread: String? = null
        val reads = mutableListOf<String>()
        override suspend fun keyStates(genesis: String, signer: String): List<KeySignedState> {
            reads += signer
            if (signer == unread) throw java.io.IOException("unavailable")
            if (signer == "dev-mac") return stored.takeLast(1)
            return listOfNotNull(others[signer])
        }
        override suspend fun storeKeyState(state: KeySignedState, genesis: String, signer: String): MobileKeyStateStore {
            if (fails) throw java.io.IOException("unavailable")
            if (outcome == MobileKeyStateStore.Stored) stored += state
            return outcome
        }
    }

    private val v = KeyVectors(InstrumentationRegistry.getInstrumentation().context)
    private val kid1 = v.kid1
    private val kid2 = v.kid2
    private val kid3 = v.kid3
    private var head = 11
    private var wall = 1_793_264_500_000L
    private val provider by lazy { v.keys("dev-mac") }
    private val hintProvider by lazy {
        v.keys("dev-mac", CustodyVectors.hex(v.push.getJSONObject("recipient_secrets").getString("dev-mac")))
    }
    private var signatures = 0
    private var book: MobileKeyBook? = null
    private val station = FakeStation()
    private val sent = mutableListOf<Triple<String, String, MobileKeyController.Operation>>()
    private var ready = listOf("host-a")
    /** Each reseal's kid, with the signatures made before it. */
    private val resealed = mutableListOf<Pair<String, Int>>()
    private var reseals = true
    /** The kids and the most rows to delete of each look at the account's rows, and the rows nobody can seal. */
    private val rowPasses = mutableListOf<Pair<List<String>, Int>>()
    private var rowsLeft = 0
    private val reached = mutableListOf<String>()
    private val held by lazy { v.keys }
    private val scope = MobileCustody.Scope("owner", v.genesis, "dev-mac", "https://station.invalid")

    @Before fun loadNativeLibrary() = uniffiEnsureInitialized()

    private fun log(seq: Int? = null) = v.log(seq ?: head)

    private fun signer() = MobileKeySigner("dev-mac") { request -> signatures += 1; provider.signRaw(request.input) }

    private fun report(name: String): KeyMigrationReport {
        val rows = v.root.getJSONObject("migration_reports").getJSONArray("reports")
        val row = KeyVectors.objects(rows).single { it.getString("name") == name }
        return KeyMigrationReport(row.getString("kid"), row.getString("state_hash"), row.getLong("remaining").toULong(), row.getString("key_proof"))
    }

    private fun controller(work: CoroutineScope, kids: List<String>? = null): MobileKeyController {
        var count = 0
        return MobileKeyController(object : MobileKeyController.Environment {
            override fun scope() = scope
            override suspend fun log(): MembershipLog = this@MobileKeyControllerTest.log()
            override suspend fun keys(scope: MobileCustody.Scope) =
                (kids?.let { names -> held.filterKeys { it in names } } ?: held).mapValues { it.value.copyOf() }
            override fun readBook(scope: MobileCustody.Scope) = book?.copy()
            override fun writeBook(scope: MobileCustody.Scope, book: MobileKeyBook) { this@MobileKeyControllerTest.book = book.copy() }
            override suspend fun <T> withSigner(scope: MobileCustody.Scope, block: (MobileKeySigner) -> T) = block(signer())
            override suspend fun resealProjects(scope: MobileCustody.Scope, kid: String) {
                if (!reseals) throw MobileProjectReposFailure("unavailable")
                resealed += kid to signatures
            }
            override suspend fun resealRows(scope: MobileCustody.Scope, kids: List<String>, delete: Int): Int {
                rowPasses += kids to delete
                if (rowsLeft <= delete) rowsLeft = 0
                return rowsLeft
            }
            override fun station(scope: MobileCustody.Scope) = station
            override suspend fun hintKeys(scope: MobileCustody.Scope): AppKeyProvider = hintProvider
            override suspend fun <T> withHintKeys(keys: AppKeyProvider, block: () -> T) = block()
            override val encKeyId = MobileCustodyKeys.ENC
            override fun send(host: String, operation: MobileKeyController.Operation): String? {
                if (host !in ready) return null
                count += 1
                val id = "aaaaaaaa-0000-4000-8000-%012d".format(count)
                sent += Triple(host, id, operation)
                return id
            }
            override fun ready() = ready
            override fun reach(host: String) { reached += host }
            override fun wall() = wall
        }, work)
    }

    private fun info(re: String, held: List<String>, state: KeyCountingState? = null, need: KeyNeedKind? = null,
        migration: KeyMigrationReport? = null): KeyInfoMessage {
        val log = log()
        val current = keyCurrentKid(log)
        return KeyInfoMessage("bbbbbbbb-0000-4000-8000-000000000001", re, "host-a", v.hostPub, log.head(), current, false, held,
            if (current in held) null else current, state, need, 0uL, migration)
    }

    private fun result(re: String, state: KeyItemOutcome?, grants: List<KeyItemOutcome>) =
        KeyPutResultInfo("cccccccc-0000-4000-8000-000000000001", re,
            state?.let { KeyItemResult(it, if (it == KeyItemOutcome.PENDING) "locked" else null, null) },
            grants.map { KeyItemResult(it, null, null) })

    private suspend fun drain() = repeat(200) { yield() }

    private suspend fun settle(done: () -> Boolean) {
        repeat(200) { if (done()) return; delay(5) }
        assertTrue("the controller didn't settle", done())
    }

    private val lastGet: String? get() = sent.lastOrNull()?.takeIf { it.third is MobileKeyController.Operation.KeyGet }?.second
    private val lastIsPut: Boolean get() = sent.lastOrNull()?.third is MobileKeyController.Operation.KeyPut
    private val puts: Int get() = sent.count { it.third is MobileKeyController.Operation.KeyPut }

    private fun lastPut(): Triple<String, KeyStateFields?, List<KeyGrantFields>> {
        val last = sent.last()
        val put = last.third as? MobileKeyController.Operation.KeyPut ?: throw AssertionError("the last operation isn't a key_put")
        return Triple(last.second, put.state?.let { keyStateParse(it.statement) }, put.grants.map { keyGrantParse(it.statement) })
    }

    private suspend fun reply(keys: MobileKeyController, reply: MobileKeyCustodian.Reply) {
        keys.channelReply("host-a", reply)
        drain()
    }

    /** This phone's committed `enabling` for kid2 at head 11, already at the Station. */
    private suspend fun CoroutineScope.committedEnabling() {
        head = 11
        val keys = controller(this)
        keys.committed(kid2)
        settle { station.stored.size == 1 && sent.isNotEmpty() }
        assertEquals(KeyModeKind.ENABLING, keyStateParse(station.stored[0].statement).mode)
        sent.clear()
    }

    private fun hint(): String = CustodyVectors.json(v.push.getJSONArray("key_needed").get(0))

    // Hints, gets and puts

    @Test fun aHintAsksTheHostAndItsKeyInfoGetsTheCurrentGrantAndTheCommittedEnabling() = runBlocking<Unit> {
        committedEnabling()
        val keys = controller(this)
        wall = v.push.getLong("verifier_now")
        head = 6
        assertTrue("dev-mac's open hint for host-a", keys.receiveHint(hint()))
        assertFalse("a repeat", keys.receiveHint(hint()))
        val get = requireNotNull(lastGet)
        assertEquals(listOf("host-a"), sent.map { it.first })

        head = 11
        wall = 1_793_264_500_000L
        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid1), need = KeyNeedKind.GRANT)))
        val put = lastPut()
        assertEquals(KeyModeKind.ENABLING, put.second?.mode)
        assertEquals(kid2, put.second?.kid)
        assertEquals("host-a holds kid1", listOf(kid2), put.third.map { it.kid })
        assertArrayEquals(v.hostPub, put.third.first().devicePub)

        reply(keys, MobileKeyCustodian.Reply.Result(result(put.first, KeyItemOutcome.APPLIED, listOf(KeyItemOutcome.APPLIED))))
        val again = requireNotNull(lastGet) { "key_get again after every result" }
        reply(keys, MobileKeyCustodian.Reply.Info(info(again, listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING))))
        assertFalse("migrating: nothing more yet", lastIsPut)
        assertEquals("nothing new for the Station", 1, station.stored.size)
    }

    @Test fun onGoesToAHostOnlyAfterItsReportVerifiesAndAfterTheStationKeepsIt() = runBlocking<Unit> {
        committedEnabling()
        val keys = controller(this)
        // A controller's first channel opens its session on the work scope.
        keys.channelReady("host-a")
        settle { lastGet != null }
        var get = requireNotNull(lastGet)
        val signs = signatures

        val tampered = report("R1").copy(keyProof = "0".repeat(64))
        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, tampered)))
        assertEquals("a report that doesn't verify gets no on", signs, signatures)
        assertFalse(lastIsPut)

        keys.channelReady("host-a")
        get = requireNotNull(lastGet)
        station.outcome = MobileKeyStateStore.NotYet("migration_incomplete")
        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, report("R1"))))
        settle { book?.states?.size == 2 }
        drain()
        assertEquals("the Station refused it for now: no host gets on", 0, puts)
        assertFalse(book?.on?.contains(kid2) ?: true)

        station.outcome = MobileKeyStateStore.Stored
        wall += MobileKeyController.RETRY_DELAY
        keys.poll(emptyList())
        get = requireNotNull(lastGet) { "asked again after the wait" }
        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, report("R1"))))
        settle { lastIsPut }
        assertEquals(KeyModeKind.ON, lastPut().second?.mode)
        assertEquals(2, station.stored.size)
        assertEquals("stored before the put", KeyModeKind.ON, keyStateParse(station.stored[1].statement).mode)
        assertEquals(0, lastPut().third.size)
        assertTrue(book?.on?.contains(kid2) == true)

        reply(keys, MobileKeyCustodian.Reply.Result(result(lastPut().first, KeyItemOutcome.APPLIED, emptyList())))
        assertTrue("on kid2 retires kid1 for good", book?.retired?.contains(kid1) == true)
        assertEquals(setOf("host-a"), book?.hostsOn?.keys)
        assertEquals(MobileKeyStatus.On(kid2), keys.status(log(), listOf("host-a"), false))
    }

    @Test fun noOnIsSignedBeforeTheProjectsReposAreSealedAgain() = runBlocking<Unit> {
        committedEnabling()
        assertTrue("an enabling needs none", resealed.isEmpty())
        val keys = controller(this)
        reseals = false
        keys.channelReady("host-a")
        settle { lastGet != null }
        val signed = signatures
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, report("R1"))))
        assertFalse(lastIsPut)
        assertEquals("no on was signed", signed, signatures)
        assertEquals(1, station.stored.size)

        // Asked again after a minute, with the Station back.
        reseals = true
        wall += MobileKeyController.RETRY_DELAY
        sent.clear()
        keys.poll(emptyList())
        settle { lastGet != null }
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, report("R1"))))
        settle { lastIsPut }
        assertEquals(KeyModeKind.ON, lastPut().second?.mode)
        assertEquals("sealed again before the on was signed", listOf(kid2 to signed), resealed)
    }

    @Test fun aReportThatLeftRowsGetsNoOnUntilALaterOneLeavesNone() = runBlocking<Unit> {
        committedEnabling()
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        var get = requireNotNull(lastGet)
        val signs = signatures

        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid2), KeyCountingState(kid2, KeyModeKind.ENABLING), null, report("R3"))))
        drain()
        assertEquals("37 rows left: no on signed", signs, signatures)
        assertEquals(0, puts)
        assertEquals("no on for the Station", 1, station.stored.size)

        keys.channelReady("host-a")
        get = requireNotNull(lastGet)
        reply(keys, MobileKeyCustodian.Reply.Info(info(get, listOf(kid2), KeyCountingState(kid2, KeyModeKind.ENABLING),
            KeyNeedKind.ON, report("R1"))))
        settle { lastIsPut }
        assertEquals(KeyModeKind.ON, lastPut().second?.mode)
    }

    /** host-a's `key_info` with a migration report that checks and left nothing. */
    private suspend fun reportsNoneLeft(keys: MobileKeyController) = reply(keys, MobileKeyCustodian.Reply.Info(
        info(requireNotNull(lastGet), listOf(kid2), KeyCountingState(kid2, KeyModeKind.ENABLING), KeyNeedKind.ON, report("R1"))))

    @Test fun rowsNobodyCanSealHoldBackOnUntilTheOwnerDeletesThem() = runBlocking<Unit> {
        committedEnabling()
        assertTrue("an enabling needs none sealed", rowPasses.isEmpty())
        rowsLeft = 3
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        val signs = signatures
        // The host's own rows are done. These are ones it isn't sent.
        reportsNoneLeft(keys)
        assertEquals("no on was signed", signs, signatures)
        assertEquals(listOf(listOf(kid2, kid1) to 0), rowPasses)
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 1, rowsLeft = 3), keys.status(log(), listOf("host-a"), false))

        wall += MobileKeyController.RETRY_DELAY
        keys.poll(emptyList())
        settle { lastGet != null }
        reportsNoneLeft(keys)
        assertEquals("the account isn't read again every minute", 1, rowPasses.size)

        assertFalse("only the current kid", keys.deleteUnreadableRows(kid1, 3))
        assertFalse("more than the owner agreed to", keys.deleteUnreadableRows(kid2, 2))
        assertEquals(listOf(0, 2), rowPasses.map { it.second })
        assertTrue(keys.deleteUnreadableRows(kid2, 3))
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 1), keys.status(log(), listOf("host-a"), false))
        assertNotNull("every ready host is asked again", lastGet)
        reportsNoneLeft(keys)
        settle { lastIsPut }
        assertEquals(KeyModeKind.ON, lastPut().second?.mode)
    }

    @Test fun aHostThatLeftRowsHasThisPhoneSealWhatItCan() = runBlocking<Unit> {
        committedEnabling()
        rowsLeft = 37
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid2), KeyCountingState(kid2, KeyModeKind.ENABLING), null,
            report("R3"))))
        assertEquals(1, rowPasses.size)
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 1, rowsLeft = 37), keys.status(log(), listOf("host-a"), false))
    }

    @Test fun noKeyAnotherManagersOnRetiredSealsRowsAgain() = runBlocking<Unit> {
        committedEnabling()
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        // Its states may retire a key this phone still holds.
        station.unread = "dev-laptop"
        val signs = signatures
        reportsNoneLeft(keys)
        assertTrue("no row is touched while they can't be read", rowPasses.isEmpty())
        assertEquals(signs, signatures)

        // Retired by an `on` this phone checked before the list named another key.
        station.unread = null
        book = book!!.copy().apply { retired = setOf(kid1) }
        wall += MobileKeyController.RETRY_DELAY
        keys.poll(emptyList())
        settle { lastGet != null }
        reportsNoneLeft(keys)
        settle { lastIsPut }
        assertEquals("though the newest k_backup still lists it", listOf(listOf(kid2) to 0), rowPasses)
        assertEquals(listOf(kid2, kid1), keyListedKids(log()))
    }

    @Test fun aPendingItemIsNotPutAgainInTheSameExchangeAndABusyHostIsAskedAgainLater() = runBlocking<Unit> {
        committedEnabling()
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1))))
        val first = lastPut()
        assertEquals(listOf(kid2), first.third.map { it.kid })
        reply(keys, MobileKeyCustodian.Reply.Result(result(first.first, KeyItemOutcome.PENDING, listOf(KeyItemOutcome.PENDING))))
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1))))
        assertEquals("what waits on the host waits for its next hint", 1, puts)

        keys.channelReady("host-a")
        val get = requireNotNull(lastGet)
        assertTrue(keys.channelRefused("host-a", get, "busy"))
        val before = sent.size
        keys.poll(emptyList())
        drain()
        assertEquals("not before the wait", before, sent.size)
        wall += MobileKeyController.RETRY_DELAY
        keys.poll(emptyList())
        assertNotNull("a busy host is asked again", lastGet)
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1))))
        assertEquals("a new exchange puts again", listOf(kid2), lastPut().third.map { it.kid })
        assertFalse("another id isn't this phone's", keys.channelRefused("host-a", "not-sent", "busy"))
    }

    /** Each reply counts only on the channel of the host whose `key_get` or `key_put` it answers. */
    @Test fun aReplyCountsOnlyOnTheChannelOfTheHostWhoseOperationItAnswers() = runBlocking<Unit> {
        committedEnabling()
        ready = listOf("host-a", "host-b")
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        val getA = requireNotNull(lastGet)
        keys.channelReady("host-b")
        val getB = requireNotNull(lastGet)
        assertNotEquals(getA, getB)

        val asked = sent.size
        keys.channelReply("host-b", MobileKeyCustodian.Reply.Info(info(getA, listOf(kid1))))
        drain()
        assertEquals("host-a's key_get answered on host-b's channel is ignored", asked, sent.size)
        assertTrue(keys.busy("host-a"))
        assertTrue(keys.busy("host-b"))

        reply(keys, MobileKeyCustodian.Reply.Info(info(getA, listOf(kid1))))
        val put = lastPut()
        assertEquals(listOf(kid2), put.third.map { it.kid })
        val putting = sent.size
        keys.channelReply("host-b", MobileKeyCustodian.Reply.Result(result(put.first, KeyItemOutcome.APPLIED, listOf(KeyItemOutcome.APPLIED))))
        drain()
        assertEquals("host-a's key_put result on host-b's channel is ignored", putting, sent.size)
        assertTrue("host-a's put still waits", keys.busy("host-a"))

        reply(keys, MobileKeyCustodian.Reply.Result(result(put.first, KeyItemOutcome.APPLIED, listOf(KeyItemOutcome.APPLIED))))
        assertEquals("its own result ends host-a's put: key_get again", "host-a", sent.last().first)
        assertNotNull(lastGet)
        assertTrue("host-b still waits for its own key_info", keys.busy("host-b"))
    }

    @Test fun nothingIsSignedBeforeThisPhoneCommitsTheKBackup() = runBlocking<Unit> {
        head = 11
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        val signs = signatures
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), need = KeyNeedKind.STATE)))
        assertEquals("no enabling for a kid this phone didn't commit", signs, signatures)
        assertTrue(station.stored.isEmpty())
        assertNull(book?.committed)

        val gets = sent.size
        keys.committed(kid2)
        settle { station.stored.size == 1 && sent.size == gets + 1 }
        assertEquals(KeyModeKind.ENABLING, keyStateParse(station.stored[0].statement).mode)
        assertNotNull("every ready host is asked once the state is stored", lastGet)
    }

    @Test fun theFirstKeyGoesStraightToOn() = runBlocking<Unit> {
        head = 8
        val keys = controller(this)
        keys.committed(kid1)
        settle { station.stored.size == 1 }
        val state = keyStateParse(station.stored[0].statement)
        assertEquals("a one-kid k_backup goes straight to on", KeyModeKind.ON, state.mode)
        assertEquals(kid1, state.kid)
        settle { lastGet != null }
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), emptyList())))
        val put = lastPut()
        assertEquals(KeyModeKind.ON, put.second?.mode)
        assertEquals(listOf(kid1), put.third.map { it.kid })
        assertEquals("the stored on, not a second one", 1, station.stored.size)
        assertEquals(MobileKeyStatus.On(kid1), keys.status(log(), listOf("host-a"), false))
    }

    @Test fun theStationIsReachedBeforeAnyHostAndAnUnreachableOneIsTriedAgainAtThePoll() = runBlocking<Unit> {
        head = 11
        station.fails = true
        val keys = controller(this)
        keys.committed(kid2)
        drain()
        assertTrue("no host is asked before the Station keeps the enabling", sent.isEmpty())
        station.fails = false
        keys.poll(emptyList())
        settle { station.stored.size == 1 && lastGet != null }
        assertEquals("the same enabling, not a second signature", 1, book?.states?.size)
    }

    // Rotation

    /** dev-laptop, a P-256 manager at head 11: its `on` for kid2. */
    private fun laptopOn(): KeySignedState = keyStateRequest(log(11), "dev-laptop", KeyModeKind.ON, kid2).use { request ->
        val signature = v.keys("dev-laptop").signRaw(request.signingRequest("dev-laptop").input)
        (request.finish(signature) as KeySigned.State).state
    }

    @Test fun aHostsOnClaimRetiresNothingDurablyAndAManagersCheckedOnDoes() = runBlocking<Unit> {
        head = 11
        val keys = controller(this)
        keys.channelReady("host-a")
        settle { lastGet != null }
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ON))))
        assertEquals("a host's claim alone never retires kid1", emptySet<String>(), book?.retired.orEmpty())
        assertEquals(emptySet<String>(), book?.on.orEmpty())
        assertEquals("it counts for the status", setOf("host-a"), book?.hostsOn?.keys)
        keys.channelReady("host-a")
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ENABLING))))
        assertEquals("its latest key_info isn't on", emptySet<String>(), book?.hostsOn?.keys)
        keys.channelReady("host-a")
        reply(keys, MobileKeyCustodian.Reply.Info(info(requireNotNull(lastGet), listOf(kid1, kid2), KeyCountingState(kid2, KeyModeKind.ON))))
        assertEquals(mapOf("host-a" to log().host("host-a")!!.hostTrustGen.toLong()), book?.hostsOn)

        station.others["dev-desk"] = v.state("S7")
        station.others["dev-phone"] = v.state("S3")
        assertEquals("an Ed25519 manager's on and a demoted phone's state don't check", emptySet<String>(), keys.onKids())
        assertEquals(emptySet<String>(), book?.retired.orEmpty())

        station.others["dev-laptop"] = laptopOn()
        val on = keys.onKids()
        assertEquals(setOf(kid2), on)
        assertEquals("a current manager's checked on retires kid1", setOf(kid1), book?.retired)
        assertEquals(listOf("n", kid2), MobileKeyRotation.kids("n", listOf(kid2, kid1), on))
    }

    @Test fun aStopForAMissingKeyIsAWaitAndACommitClearsIt() = runBlocking<Unit> {
        val keys = controller(this)
        keys.rotationStopped(MobileKeyRotationError.KeysMissing())
        assertTrue(book!!.waitingForKeys)
        assertNull(book!!.failure)
        keys.rotationStopped(java.io.IOException("down"))
        assertFalse(book!!.waitingForKeys)
        assertEquals("This phone couldn't reach the Station.", book!!.failure)
        keys.rotationStopped(MobileKeyRotationError.KeysMissing())
        keys.markCommitted(kid2, scope)
        assertFalse(book!!.waitingForKeys)
        assertNull(book!!.failure)
    }

    @Test fun aSupersededEnablingReadsTheOnThatBeatItAndIsNotSignedAgain() = runBlocking<Unit> {
        head = 11
        station.outcome = MobileKeyStateStore.Superseded
        station.others["dev-laptop"] = laptopOn()
        val keys = controller(this)
        keys.committed(kid2)
        settle { book?.on?.contains(kid2) == true && lastGet != null }
        assertEquals("the checked on retires kid1", setOf(kid1), book?.retired)
        val signs = signatures
        station.outcome = MobileKeyStateStore.Stored
        keys.poll(emptyList())
        drain()
        assertEquals("an on for the current kid exists: no enabling is signed again", signs, signatures)
        assertTrue(station.stored.isEmpty())
    }

    @Test fun aSessionSendsThisPhonesStateAgainWhenTheStationNoLongerKeepsIt() = runBlocking<Unit> {
        committedEnabling()
        val kept = station.stored.toList()
        station.stored.clear()
        val keys = controller(this)
        keys.poll(emptyList())
        settle { station.stored.size == 1 }
        assertTrue("the same signed state, not a new one", MobileKeyStateWire.same(kept[0], station.stored[0]))
        assertTrue("dev-mac" in station.reads)
        keys.poll(emptyList())
        drain()
        assertEquals("read once a session", 1, station.stored.size)
    }

    // Pairing

    private fun opened(grant: KeyGrantWire): Pair<String, ByteArray> {
        val fields = keyGrantParse(grant.statement)
        assertEquals(listOf(v.account, "dev-mac", "host-a"), listOf(fields.account, fields.signer, fields.deviceId))
        return fields.kid to v.open(grant, keyGrantInfo(v.account, "host-a", v.hostPub, fields.kid))
    }

    private fun pair(seq: Int, keys: MobileKeyController, kids: List<String>? = null): Pair<KeySignedState?, List<KeyGrantWire>> {
        head = seq
        val holding = (kids?.let { names -> held.filterKeys { it in names } } ?: held).mapValues { it.value.copyOf() }
        return keys.pairingItems(log(), KeyHost("host-a", v.hostPub), holding, signer())
    }

    @Test fun aPairingBeforeTheFirstKBackupCarriesNoKeyItems() = runBlocking<Unit> {
        val items = pair(7, controller(this))
        assertNull(items.first)
        assertTrue(items.second.isEmpty())
    }

    @Test fun aOneKidPairingGrantsItWithTheOnTheStationKeeps() = runBlocking<Unit> {
        val keys = controller(this)
        val before = pair(8, keys)
        assertNull("no on at the Station yet", before.first)
        assertEquals(listOf(kid1), before.second.map(::opened).map { it.first })

        keys.committed(kid1)
        settle { station.stored.size == 1 }
        val items = pair(8, keys)
        val state = requireNotNull(items.first)
        assertTrue(MobileKeyStateWire.same(station.stored[0], state))
        assertEquals(KeyModeKind.ON, keyStateParse(state.statement).mode)
        val opened = items.second.map(::opened)
        assertEquals(listOf(kid1), opened.map { it.first })
        assertArrayEquals(held[kid1], opened.first().second)
    }

    @Test fun aPairingDuringARotationGrantsEveryUnretiredKidAndNoState() = runBlocking<Unit> {
        committedEnabling()
        val rotating = pair(11, controller(this))
        assertNull("an enabling only goes over the host's channel (R-19)", rotating.first)
        assertEquals(listOf(kid2, kid1), rotating.second.map(::opened).map { it.first })

        book?.retired = setOf(kid1)
        val later = pair(17, controller(this))
        assertNull(later.first)
        assertEquals("a retired kid is never granted again", listOf(kid3, kid2), later.second.map(::opened).map { it.first })

        val missing = pair(17, controller(this), kids = listOf(kid1, kid2))
        assertTrue("nothing without the current kid's key", missing.second.isEmpty())
    }

    @Test fun aHintedHostWithNoReadyChannelIsReachedAndAnsweredOnceItsChannelIsReady() = runBlocking<Unit> {
        committedEnabling()
        ready = emptyList()
        val keys = controller(this)
        wall = v.push.getLong("verifier_now")
        head = 6
        assertTrue(keys.receiveHint(hint()))
        assertEquals("no channel: open one", listOf("host-a"), reached)
        assertTrue(sent.isEmpty())
        assertEquals(setOf("host-a"), keys.needed)
        ready = listOf("host-a")
        keys.channelReady("host-a")
        assertNotNull(lastGet)
        assertTrue("the channel stays open for the reply", keys.busy("host-a"))
        keys.channelClosed("host-a")
        assertFalse(keys.busy("host-a"))
    }

    @Test fun rotationIsDueAfterARemovalARemovedHostOrADemotionAfterTheNewestKBackup() {
        val clock = v.clock
        assertFalse("a removal before the first k_backup", MobileKeyRotation.due(log(7), clock))
        assertFalse(MobileKeyRotation.due(log(8), clock))
        assertTrue("dev-phone demoted", MobileKeyRotation.due(log(9), clock))
        assertTrue("an add after it changes nothing", MobileKeyRotation.due(log(10), clock))
        assertFalse("rotated", MobileKeyRotation.due(log(11), clock))
        assertTrue("dev-laptop removed", MobileKeyRotation.due(log(12), clock))
        assertTrue("host-b removed", MobileKeyRotation.due(log(16), clock))
        assertFalse("another manager's newer k_backup: this one stops", MobileKeyRotation.due(log(17), clock))
    }

    @Test fun statusReadsTheListsKids() {
        assertEquals(MobileKeyStatus.NoKey, MobileKeyStatus.read(log(7), null, listOf("host-a"), false))
        assertEquals(MobileKeyStatus.On(kid1), MobileKeyStatus.read(log(8), null, listOf("host-a"), false))
        // host-b is in the list from K15 on; kid2 is still current there.
        assertEquals(MobileKeyStatus.Rotating(kid2, 0, 2), MobileKeyStatus.read(log(15), MobileKeyBook(v.genesis), listOf("host-a", "host-b"), false))
    }
}

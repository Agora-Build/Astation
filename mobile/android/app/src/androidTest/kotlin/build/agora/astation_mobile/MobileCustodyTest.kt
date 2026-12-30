package build.agora.astation_mobile

import android.content.Context
import android.util.Base64
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.IOException
import java.security.KeyStore
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.yield
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredAnswerOutcome
import uniffi.atem_client_ffi.CredCause
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredState
import uniffi.atem_client_ffi.CustodyFloor
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.HostLockRequest
import uniffi.atem_client_ffi.LockState
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.UnlockAsk
import uniffi.atem_client_ffi.UnlockAskedBy
import uniffi.atem_client_ffi.UnlockConfirmation
import uniffi.atem_client_ffi.UnlockDenied
import uniffi.atem_client_ffi.UnlockDeniedCode
import uniffi.atem_client_ffi.UnlockGrantRequest
import uniffi.atem_client_ffi.UnlockGrantWire
import uniffi.atem_client_ffi.UnlockHeldKid
import uniffi.atem_client_ffi.UnlockOutcome
import uniffi.atem_client_ffi.UnlockPlain
import uniffi.atem_client_ffi.UnlockStaleKey
import uniffi.atem_client_ffi.UnlockVerdict
import uniffi.atem_client_ffi.custodyParse
import uniffi.atem_client_ffi.hostLockParse
import uniffi.atem_client_ffi.signUnlockGrant
import uniffi.atem_client_ffi.uniffiEnsureInitialized
import uniffi.atem_client_ffi.unlockCheckGrant
import uniffi.atem_client_ffi.unlockGrantFromJson
import uniffi.atem_client_ffi.unlockGrantParse

/** The phone as custodian, against Atem's vectors: the reader, request checks, release logs and grant (as native-remote's
 * RemoteCustodianTests), then the flow through the app's own key provider and sealed store: one request per `unlock_id`,
 * hints fetched on the phone's own channel, the request window, retries, polling backoff, a store that fails, and a
 * removal's Retry and Cancel. As native-remote's RemotePhoneCustodyTests. */
@RunWith(AndroidJUnit4::class)
class MobileCustodyTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().context
    private val target: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private lateinit var vectors: CustodyVectors
    private lateinit var keys: VectorKeys
    private lateinit var identity: VectorIdentity
    private lateinit var store: Store
    private val station = Station()
    private var checkpoint: ByteArray? = null
    private var head = 7
    private var now = 1_793_264_160_000L
    private var scoped = true
    /** The list the phone reads. */
    private var list = { vectors.log(head, now) }
    private val linkSent = mutableListOf<Triple<String, String, UnlockAnswerBody>>()
    private val channels = mutableMapOf<String, Channel>()
    private val observers = mutableMapOf<String, (MobileCustody.ChannelEvent) -> Unit>()
    private var connects = 0
    /** What the owner was asked to open a channel for, and how many were opened with nobody asked, for an unlock. */
    private val asked = mutableListOf<String>()
    private var unasked = 0
    private var connectError: Exception? = null
    /** The owner's five-minute confirmation is live: a channel opens asking nothing. */
    private var confirmed = false
    private val authentications = mutableListOf<String>()
    private var authenticates = true
    private var whileAsked: (() -> Unit)? = null
    private var releasesOldKey = true
    private val oldKeys = mutableListOf<ULong>()
    private var front = true
    private val revoked = mutableListOf<Pair<String, ULong>>()
    private val revokeErrors = ArrayDeque<Exception>()
    private var pending: Pair<String, ULong>? = null
    private val cancelled = mutableListOf<String>()
    private val names = mapOf("host-a" to "Studio")
    /** The app's identity lock; and the identity's own file lock, busy from the [busyFrom]th open. */
    private val identityLock = Mutex()
    private var opens = 0
    private var busyFrom = Int.MAX_VALUE
    private var elapsed = 0L
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private val delays = mutableListOf<Long>()
    private val issuer = "https://auth.test-" + UUID.randomUUID() + ".invalid"
    private val storeAlias = "build.agora.astation.custody.store.test-" + UUID.randomUUID()

    private val first = "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"
    private val second = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
    private val third = "7c8d9e0f-1a2b-4c3d-9e4f-5a6b7c8d9e0f"
    private val asking = "ses-abcdefgh2345"

    private class Channel : MobileUnlockChannel {
        /** Every op sent, in order. */
        val sent = mutableListOf<String>()
        val gets = mutableListOf<String>()
        val answers = mutableListOf<Pair<String, UnlockAnswerBody>>()
        /** The ids of the `unlock_begin`s, the `cred_requests` and the `cred_answer`s sent. */
        val begins = mutableListOf<String>()
        val lists = mutableListOf<String>()
        val decisions = mutableListOf<Triple<String, String, CredAnswer>>()
        val locks = mutableListOf<CredSigned>()
        var closed = false
        override fun sendUnlockGet(unlockId: String, hinted: UnlockPlain): String? =
            id("unlock_get")?.let { gets += unlockId; "op-${gets.size}" }
        override fun sendUnlockAnswer(unlockId: String, body: UnlockAnswerBody): Boolean =
            id("unlock_answer") != null && answers.add(unlockId to body)
        override fun sendUnlockBegin() = id("unlock_begin")?.also { begins += it }
        override fun sendCredRequests() = id("cred_requests")?.also { lists += it }
        override fun sendCredAnswer(requestId: String, answer: CredAnswer) =
            id("cred_answer")?.also { decisions += Triple(it, requestId, answer) }
        override fun sendHostLock(lock: CredSigned) = id("host_lock") != null && locks.add(lock)
        private fun id(op: String) = if (closed) null else UUID.randomUUID().toString().also { sent += op }
        override fun close() { closed = true }
    }

    private class Station : MobileCustodyStationApi {
        val copies = mutableMapOf<String, String>()
        var copyError: Exception? = null
        var hints = listOf<String>()
        var hintsError: Exception? = null
        var hintCalls = 0
        val reads = mutableListOf<String>()
        override suspend fun challenge(genesis: String, device: String) = "CQ".repeat(22)
        override suspend fun copy(genesis: String, host: String, device: String, challenge: String, signature: ByteArray): String? {
            copyError?.let { throw it }
            reads += host
            return copies[host]
        }
        var lock: MobileCredentialSigned? = null
        var lockError: Exception? = null
        val reports = mutableListOf<String>()
        var network = "same"
        var secondCopy = false
        var linkError: Exception? = null
        override suspend fun hostLock(genesis: String, host: String) = lock
        override suspend fun hostLink(genesis: String, host: String): MobileHostLink {
            linkError?.let { throw it }
            return MobileHostLink(true, network, secondCopy, lock)
        }
        override suspend fun storeHostLock(genesis: String, host: String, lock: MobileCredentialSigned): MobileHostLockStore {
            lockError?.let { throw it }
            val counter = hostLockParse(lock.statement).counter
            if (counter != (this.lock?.let { hostLockParse(it.statement).counter } ?: 0uL) + 1uL) return MobileHostLockStore.Conflict(this.lock)
            this.lock = lock
            return MobileHostLockStore.Stored(counter)
        }
        override suspend fun unlocked(genesis: String, host: String, device: String, challenge: String, signature: ByteArray) {
            reports += host
        }
        var requestHints = listOf<String>()
        override suspend fun credRequestHints(genesis: String, device: String) = requestHints
        override suspend fun messageHints(genesis: String, device: String) = emptyList<String>()
        override suspend fun taskHints(genesis: String, device: String) = emptyList<String>()
        override suspend fun keyHints(genesis: String, device: String) = emptyList<String>()
        override suspend fun unlockHints(genesis: String, device: String): List<String> {
            hintCalls += 1
            hintsError?.let { throw it }
            return hints
        }
    }

    /** The app's sealed store, failing on demand. */
    private class Store(val sealed: MobileCustodyStore) : MobileCustody.Store {
        var failReads = false
        var failWrites = false
        var reads = 0
        override fun read(): ByteArray? {
            reads += 1
            if (failReads) throw IOException("The store didn't read.")
            return sealed.read()
        }
        override fun write(state: ByteArray) {
            if (failWrites) throw IOException("The store didn't write.")
            sealed.write(state)
        }
        fun saved() = sealed.read()?.let { JSONObject(String(it)) }
    }

    @Before fun setUp() {
        uniffiEnsureInitialized()
        vectors = CustodyVectors(context)
        keys = vectors.keys("dev-phone")
        identity = VectorIdentity(keys)
        store = Store(MobileCustodyStore(target, MobileCustodyStore.slot(issuer, scope()), storeAlias))
        station.copies["host-a"] = vectors.obj("e2-dev-phone")
    }

    @After fun removeTheTestStore() {
        target.getSharedPreferences(MobileCustodyStore.PREFERENCES, Context.MODE_PRIVATE).edit()
            .remove(MobileCustodyStore.slot(issuer, scope())).commit()
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(storeAlias)
    }

    private fun scope() = MobileCustody.Scope("owner", vectors.genesis, "dev-phone", "https://station.invalid")

    /** Runs the timers due within [ms], in order. */
    private fun advance(ms: Long) {
        val until = elapsed + ms
        while (true) {
            val next = timers.filter { it.first <= until }.minByOrNull { it.first } ?: break
            timers.remove(next)
            elapsed = next.first
            next.second()
        }
        elapsed = until
    }

    private fun CoroutineScope.subject(): MobileCustody {
        val scope = scope()
        return MobileCustody(object : MobileCustody.Environment {
            override fun scope() = if (scoped) scope else null
            override suspend fun log() = list()
            override suspend fun refreshLog() = list()
            override fun station(scope: MobileCustody.Scope) = station
            override suspend fun keys(scope: MobileCustody.Scope) = vectors.provider("dev-phone") {
                opens += 1
                if (opens >= busyFrom) throw MobileDeviceIdentityFailure("busy")
                identity
            }
            override fun store(scope: MobileCustody.Scope) = store
            // As the app: its identity lock, then the provider attached to an identity opened on first use.
            override suspend fun <T> withKeys(keys: MobileCustodyKeys, block: () -> T) =
                identityLock.withLock { (keys as MobileCustodyKeyProvider).attach(block) }
            override fun sendLink(link: String, unlockId: String, body: UnlockAnswerBody) = linkSent.add(Triple(link, unlockId, body))
            private fun open(host: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
                connects += 1
                connectError?.let { throw it }
                return Channel().also { channels[host] = it; observers[host] = events }
            }
            override suspend fun connect(host: String, reason: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
                asked += reason
                return open(host, events)
            }
            override suspend fun connectForUnlock(host: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
                unasked += 1
                return open(host, events)
            }
            override suspend fun connectQuietly(host: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
                if (!confirmed) throw MobileCustody.NeedsOwner()
                return open(host, events)
            }
            override fun hostName(host: String) = names[host]
            override fun session(host: String, id: String) =
                if (id == asking) MobileSessionName("Claude Code", "Astation", null) else null
            override suspend fun authenticate(reason: String): Boolean {
                authentications += reason
                whileAsked?.invoke()
                return authenticates
            }
            override suspend fun releaseOldKey(host: String, stale: UnlockStaleKey): Boolean { oldKeys += stale.days; return releasesOldKey }
            override fun inFront() = front
            override suspend fun signHostLock(scope: MobileCustody.Scope, request: SignRequest, log: MembershipLog,
                confirmed: Boolean): ByteArray {
                MobileCredentialSigner.validateHostLock(request, scope.device, confirmed)
                return keys.signRaw(request.input)
            }
            override suspend fun revoke(host: String, generation: ULong): Boolean {
                revoked += host to generation
                // As the app: no scope, no removal.
                if (!scoped) throw MobileDeviceIdentityFailure("context_changed")
                revokeErrors.removeFirstOrNull()?.let { throw it }
                return true
            }
            override suspend fun pendingRemoval() = pending
            override suspend fun cancelRemoval(host: String) { cancelled += host; pending = null }
            override fun changed() {}
            override fun after(delayMs: Long, work: () -> Unit) {
                delays += delayMs
                timers += elapsed + delayMs to work
            }
            override fun wall() = now
            override fun elapsed() = elapsed
        }, this)
    }

    private suspend fun MobileCustody.unlock(session: String? = null) = unlockHost("host-a", session, "Unlock Studio")

    /** What a page's call that does nothing says. */
    private suspend fun refusal(call: suspend () -> Unit) =
        MobileHostLocks.failure(requireNotNull(runCatching { call() }.exceptionOrNull()) as Exception).second

    private suspend fun settle(done: () -> Boolean) {
        repeat(5000) { if (done()) return; yield() }
        assertTrue("the custodian didn't settle", done())
    }

    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)

    private fun request(name: String, id: String): MobileCustodyLink.Request {
        val row = vectors.request(name)
        return requireNotNull(MobileCustodyLink.request(JSONObject().put("request", b64(row.statement))
            .put("signature", b64(row.signature)).put("unlock_id", id).put("ask", ask("auto"))))
    }

    /** Who asks for an unlock, as the host says beside the request. */
    private fun ask(by: String, session: String? = null, machine: JSONObject? = null) =
        JSONObject().put("by", by).put("session_id", session).put("machine", machine)

    private fun hints() = vectors.list("unlock_hints").map { CustodyVectors.json(it.get("object")) }

    private fun ready(features: List<String> = listOf("host.unlock"), cred: CredState? = null) =
        MobileCustody.ChannelEvent.Ready("Studio", features, cred)

    private fun session(op: String, fields: Map<String, Any>): MobileCustody.ChannelEvent {
        val data = JSONObject().put("v", 1).put("op", op).put("id", "aaaaaaaa-0000-4000-8000-0000000000d4")
        fields.forEach { (key, value) -> data.put(key, value) }
        return MobileCustody.ChannelEvent.Update(op, JSONObject().put("type", "session").put("data", data).toString())
    }

    private fun pending(name: String, ask: JSONObject = ask("auto"), id: String = first, re: String = "aaaaaaaa-0000-4000-8000-0000000000d3") =
        vectors.request(name).let {
            session("unlock_pending", mapOf("re" to re, "unlock_id" to id, "request" to b64(it.statement),
                "signature" to b64(it.signature), "ask" to ask))
        }

    /** host-a says something on this phone's own channel. */
    private fun hosts(event: MobileCustody.ChannelEvent) = observers.getValue("host-a")(event)

    /** The channel to host-a that the owner's [use] opens, once the host lists [features] on it. */
    private suspend fun CoroutineScope.owned(features: List<String> = listOf("host.unlock"), use: suspend () -> Unit): Pair<Channel, Job> {
        val before = asked.size
        val using = launch { use() }
        settle { asked.size > before }
        settle { channels["host-a"] != null }
        hosts(ready(features))
        return channels.getValue("host-a") to using
    }

    /** This phone's own channel to host-a, opened for a hint with nobody asked, with the host's request on it. */
    private suspend fun MobileCustody.fetched(ask: JSONObject): Channel {
        station.hints = listOf(hints()[1])
        poll()
        settle { channels["host-a"] != null }
        hosts(ready())
        hosts(pending("for-epoch-2", ask))
        return channels.getValue("host-a")
    }

    private fun denial(body: UnlockAnswerBody?) = (body as? UnlockAnswerBody.Denied)?.denied

    private fun linkJSON(index: Int) = linkSent[index].let { MobileCustodyLink.answer(it.third, it.second).getJSONObject("data") }

    // The reader, against the vectors

    private fun floor(value: JSONObject?) = value?.let { CustodyFloor(it.getLong("host_trust_gen").toULong(), it.getLong("epoch").toULong(),
        it.getString("body_hash")) }

    /** A saved checkpoint for [device], as the custodian writes it. */
    private fun saved(device: String, highWater: Long = 0, host: String? = null, floor: JSONObject? = null,
        releases: JSONArray = JSONArray()): ByteArray {
        val hosts = JSONObject()
        if (host != null) hosts.put(host, JSONObject().also { row -> floor?.let { row.put("floor", it) } }.put("releases", releases)
            .put("alarmed", JSONArray()))
        return JSONObject().put("version", 1).put("account", vectors.account).put("genesis", vectors.genesis).put("device", device)
            .put("high_water", highWater).put("hosts", hosts).toString().toByteArray()
    }

    private fun custodian(device: String, wall: Long, checkpoint: ByteArray? = null, provider: VectorKeys = vectors.keys(device),
        persist: (ByteArray) -> Unit = {}) = MobileCustodian(vectors.account, vectors.genesis, device, MobileCustodyKeys.ENC, provider,
            checkpoint, persist, { wall })

    /** Every read vector with its own reader and starting floor: the outcome, the key, and the floor left behind. */
    @Test fun everyReadVectorThroughTheReader() {
        val rows = vectors.list("reads")
        for (row in rows) {
            val name = row.getString("name")
            val reader = row.getString("reader")
            val expect = row.getJSONObject("expect")
            val objectJson = vectors.obj(row.getString("object"))
            val host = try { custodyParse(objectJson).body.rotation.hostId } catch (_: Exception) { null }
            val start = row.optJSONObject("floor")
            val subject = custodian(reader, row.getLong("custodian_now"),
                if (start != null && host != null) saved(reader, host = host, floor = start) else null)
            val code = expect.optString("outcome")
            when (val outcome = subject.read(objectJson, vectors.log(row.getInt("head")))) {
                is MobileCustodian.Read.Held -> {
                    assertEquals(name, "accepted", code)
                    assertArrayEquals(name, CustodyVectors.hex(expect.getString("storage_key")), outcome.held.storageKey)
                    assertEquals(name, host, outcome.held.body.rotation.hostId)
                }
                is MobileCustodian.Read.Fallback -> assertEquals(name, code, outcome.code)
                MobileCustodian.Read.ListBehind -> assertEquals(name, "list_behind", code)
                is MobileCustodian.Read.Refused -> assertEquals(name, code, outcome.code)
            }
            floor(expect.optJSONObject("floor_after"))?.let { assertEquals(name, it, subject.floor(requireNotNull(host))) }
        }
        assertEquals("every row, every reader", 50, rows.size)
        assertEquals(setOf("dev-mac", "dev-phone", "dev-ipad", "dev-desk"), rows.map { it.getString("reader") }.toSet())
    }

    @Test fun aStaleReadAnswersFromTheFloorsCopyAndAFaultIsReported() {
        var saved: ByteArray? = null
        val wall = 1_793_264_500_000L
        assertTrue(custodian("dev-mac", wall, persist = { saved = it }).read(vectors.obj("e2-dev-mac"), vectors.log(7)) is MobileCustodian.Read.Held)
        val stale = custodian("dev-mac", wall, saved).read(vectors.obj("e1-dev-mac"), vectors.log(7)) as MobileCustodian.Read.Fallback
        assertEquals("stale", stale.code)
        assertFalse(stale.hostFault)
        assertEquals("a lower copy falls back to the floor's", 2uL, stale.held?.body?.rotation?.epoch)
        assertArrayEquals(ByteArray(32) { 0xf2.toByte() }, stale.held?.storageKey)
        val fault = custodian("dev-mac", wall).read(vectors.obj("key-check-other"), vectors.log(6)) as MobileCustodian.Read.Fallback
        assertEquals("key_check_mismatch", fault.code)
        assertTrue("a signed copy that doesn't open is the host's fault", fault.hostFault)
        assertNull(fault.held)
    }

    @Test fun aKeyStoreFailureDecidesNothing() {
        val failing = vectors.keys("dev-mac").apply { openFails = true }
        val subject = custodian("dev-mac", 1_793_264_500_000, provider = failing)
        assertThrows(MobileCustodian.KeyStoreUnavailable::class.java) { subject.read(vectors.obj("e1-dev-mac"), vectors.log(6)) }
        assertNull(subject.floor("host-a"))
    }

    @Test fun theHighWaterClockNeverGoesBackAndIsStoredFirst() {
        var wall = 2_000L
        val stored = mutableListOf<Long>()
        val subject = MobileCustodian(vectors.account, vectors.genesis, "dev-mac", MobileCustodyKeys.ENC, vectors.keys("dev-mac"), null,
            { stored += JSONObject(String(it)).getLong("high_water") }, { wall })
        assertEquals(2_000uL, subject.now())
        wall = 1_000
        assertEquals(2_000uL, subject.nowMs())
        wall = 3_000
        assertEquals(3_000uL, subject.now())
        assertEquals(listOf(2_000L, 3_000L), stored)
        val failing = custodian("dev-mac", 5_000, persist = { throw IOException("full") })
        assertEquals("a clock that can't be stored releases nothing", (1uL shl 53) - 1uL, failing.nowMs())
        assertTrue(failing.storageUncertain)
    }

    @Test fun aCheckpointKeepsTheFloorAndTheClockAcrossLaunches() {
        val clock = 1_793_264_500_000L
        val reader = custodian("dev-phone", clock, persist = { checkpoint = it })
        assertTrue(reader.read(vectors.obj("e2-dev-phone"), vectors.log(7)) is MobileCustodian.Read.Held)
        val floor = requireNotNull(reader.floor("host-a"))
        assertEquals(2uL, floor.epoch)
        val reloaded = custodian("dev-phone", clock - 60_000, checkpoint, persist = { checkpoint = it })
        assertEquals("the floor survives", floor, reloaded.floor("host-a"))
        assertTrue("the clock never runs backwards", reloaded.now() >= clock.toULong())
        assertEquals("a lower copy reads as stale under the saved floor", "stale",
            (reloaded.read(vectors.obj("e1-dev-phone"), vectors.log(7)) as MobileCustodian.Read.Fallback).code)
        assertThrows(MobileCustodian.StorageUncertain::class.java) {
            MobileCustodian(vectors.account, "0".repeat(64), "dev-phone", MobileCustodyKeys.ENC, keys, checkpoint, {})
        }
    }

    /** Every request check the app's modes reach, with the stale-key path beyond W. */
    @Test fun requestChecksAndTheStaleKeyDecision() {
        val rows = vectors.list("request_checks").filter { it.getString("mode") != "auto" }
        for (row in rows) {
            val name = row.getString("name")
            val expect = row.getJSONObject("expect")
            val device = row.getString("custodian")
            val wall = row.getLong("custodian_wall")
            val high = row.getLong("custodian_high_water")
            val subject = custodian(device, wall, saved(device, high))
            val heldJson = vectors.obj(row.getString("held"))
            val held = MobileCustodian.Held(heldJson, ByteArray(32) { 0xf2.toByte() }, custodyParse(heldJson).body)
            val request = vectors.request(row.getString("request"))
            val log = vectors.log(row.getInt("head"), maxOf(wall, high))
            val outcome = subject.check(request.statement, request.signature, held, log)
            when (val code = expect.getString("outcome")) {
                "prompt" -> assertEquals(name, listOf(UnlockConfirmation.FRESH), (outcome as MobileCustodian.Check.Prompt).checked.confirmations())
                // Past W the app always takes the stale-key path: the owner is asked twice.
                "stale_key_prompt", "copy_too_old" -> {
                    val checked = (outcome as? MobileCustodian.Check.Prompt)?.checked ?: return fail("$name: $outcome")
                    assertEquals(name, listOf(UnlockConfirmation.FRESH, UnlockConfirmation.STALE_KEY), checked.confirmations())
                    val stale = (checked.verdict() as UnlockVerdict.StaleKeyPrompt).staleKey
                    if (expect.has("days")) {
                        assertEquals(name, expect.getLong("days").toULong(), stale.days)
                        assertEquals(name, expect.getString("host"), stale.host)
                        assertEquals(name, expect.getString("date"), stale.date)
                    }
                }
                else -> {
                    val denied = (outcome as? MobileCustodian.Check.Deny)?.denied ?: return fail("$name: $outcome")
                    assertEquals(name, code, denied.code.name.lowercase())
                    expect.optJSONObject("held")?.let {
                        assertEquals(name, UnlockHeldKid(it.getString("storage_kid"), it.getLong("epoch").toULong()), denied.held)
                    }
                }
            }
        }
        assertEquals(11, rows.size)
    }

    @Test fun releaseLogVectorsRaiseTheAlarmOnce() {
        for (row in vectors.list("release_logs")) {
            val name = row.getString("name")
            val expect = row.getJSONObject("expect")
            val subject = custodian("dev-mac", 1_793_264_500_000, saved("dev-mac", host = "host-a", releases = row.getJSONArray("log")))
            val copy = vectors.obj(row.getString("read"))
            val alarm = (subject.read(copy, vectors.log(7)) as MobileCustodian.Read.Held).alarm
            assertEquals(name, expect.getBoolean("alarm"), alarm != null)
            if (alarm == null) continue
            assertEquals(name, expect.getString("released"), alarm.released)
            assertEquals(name, expect.getString("text"), alarm.text)
            assertNull("$name: the alarm is raised once", (subject.read(copy, vectors.log(7)) as MobileCustodian.Read.Held).alarm)
        }
    }

    /** The grant built and signed by the custodian is the one the host accepts and opens. */
    @Test fun theGrantBuilderAgainstTheVectors() {
        val wall = 1_793_264_160_000L
        val mac = vectors.keys("dev-mac")
        val subject = custodian("dev-mac", wall, provider = mac)
        val log = vectors.log(7, wall)
        val held = (subject.read(vectors.obj("e2-dev-mac"), log) as MobileCustodian.Read.Held).held
        val request = vectors.request("for-epoch-2")
        val checked = (subject.check(request.statement, request.signature, held, log) as MobileCustodian.Check.Prompt).checked
        val grant = UnlockGrantRequest(log, checked, held.storageKey, subject.now(), "dev-mac")
        val signing = grant.signRequest()
        assertEquals(SigningPurpose.UNLOCK_GRANT, signing.purpose)
        assertTrue(signing.freshConfirmation)
        assertEquals("atem-unlock-grant-v2", signing.label)
        assertTrue(requireNotNull(signing.bodyJson).contains("\"confirmations\":[\"fresh\"]"))
        mac.approval.approve(signing)
        val wire = signUnlockGrant(mac, grant, listOf(UnlockConfirmation.FRESH), log, subject)
        assertEquals(1, mac.grants)
        val expected = unlockGrantParse(CustodyVectors.hex(vectors.named("grants", "by-dev-mac").getJSONObject("details").getString("statement")))
        val got = unlockGrantParse(wire.statement)
        assertEquals(listOf(expected.account, expected.signer, expected.deviceId, expected.storageKid, expected.requestHash),
            listOf(got.account, got.signer, got.deviceId, got.storageKid, got.requestHash))
        val opened = unlockCheckGrant(log, wire, request.statement, vectors.account, "host-a")
        val e = CustodyVectors.hex(vectors.key("E").getString("secret"))
        assertArrayEquals(ByteArray(32) { 0xf2.toByte() },
            opened.finishOpen(MobileHpke.open(e, opened.encappedKey(), opened.ciphertext(), opened.info(), ByteArray(0))))
        mac.approval.approve(signing)
        val calls = mac.signCalls
        assertThrows(Exception::class.java) {
            signUnlockGrant(mac, grant, listOf(UnlockConfirmation.FRESH, UnlockConfirmation.STALE_KEY), log, subject)
        }
        assertEquals("the provider isn't asked for confirmations the verdict didn't ask", calls, mac.signCalls)
        assertEquals(1, mac.grants)
    }

    /** Every grant check, as the host runs it: parse the wire, check it against the request, open it with E. */
    @Test fun everyGrantCheckVector() {
        val e = CustodyVectors.hex(vectors.key("E").getString("secret"))
        val rows = vectors.list("grant_checks")
        val wrong = mutableListOf<String>()
        for (row in rows) {
            val name = row.getString("name")
            val expect = row.getJSONObject("expect")
            val statement = vectors.request(row.getString("request")).statement
            val got = try {
                val wire = unlockGrantFromJson(CustodyVectors.json(vectors.named("grants", row.getString("grant")).get("wire")))
                val checked = unlockCheckGrant(vectors.log(row.getInt("host_head")), wire, statement, vectors.account, "host-a")
                val key = checked.finishOpen(MobileHpke.open(e, checked.encappedKey(), checked.ciphertext(), checked.info(), ByteArray(0)))
                assertArrayEquals(name, CustodyVectors.hex(expect.getString("storage_key")), key)
                "accepted"
            } catch (error: AtemException.Custody) { error.code }
            catch (error: AtemException) { "${error::class.simpleName}: ${error.message}" }
            if (got != expect.getString("outcome")) wrong += "$name: expected ${expect.getString("outcome")}, got $got"
        }
        assertTrue(wrong.joinToString("\n"), wrong.isEmpty())
        assertEquals(16, rows.size)
    }

    // The home link

    @Test fun everyLinkRequestWaitsAndItsAnswerEchoesItsUnlockId() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", second))
        custody.linkRequest("host-a", "link-1", request("other-host", third))
        settle { custody.requests.size == 2 && linkSent.size == 1 }
        assertEquals(listOf(first, second), custody.requests.map { it.unlockId })
        assertEquals(third, linkSent[0].second)
        assertEquals("an automatic refusal doesn't wait its turn", UnlockDeniedCode.NO_CUSTODY, denial(linkSent[0].third)?.code)

        authenticates = false
        assertEquals("The lock wasn’t changed. Try again.", refusal { custody.unlock() })
        assertEquals("a refused screen lock releases nothing", 1, linkSent.size)
        assertEquals(2, custody.requests.size)
        authenticates = true
        custody.unlock()
        assertEquals(listOf("Unlock Studio", "Unlock Studio"), authentications)
        assertTrue(oldKeys.isEmpty())
        settle { linkSent.size == 2 }
        assertEquals("link-1", linkSent[1].first)
        val wire = (linkSent[1].third as UnlockAnswerBody.Grant).grant
        unlockCheckGrant(vectors.log(7, now), wire, vectors.request("for-epoch-2").statement, vectors.account, "host-a")
        assertEquals(setOf("grant", "encapped_key", "ciphertext", "unlock_id"), linkJSON(1).keys().asSequence().toSet())
        assertEquals(first, linkJSON(1).getString("unlock_id"))
        assertTrue("the grant was logged before it left", store.saved().toString().contains("released_at"))

        assertEquals(listOf(second), custody.requests.map { it.unlockId })
        custody.denyHostUnlock("host-a", second)
        assertEquals(second, linkJSON(2).getString("unlock_id"))
        assertEquals("owner_denied", linkJSON(2).getString("code"))
        assertFalse(linkJSON(2).has("revoked"))
        assertTrue(custody.requests.isEmpty())
        assertTrue(revoked.isEmpty())
        assertEquals(1, identity.grants)
        assertTrue("the identity is closed after each use", identity.closed)
    }

    @Test fun anOldKeyAsksForReleaseOldKeyAfterTheScreenLock() = runBlocking<Unit> {
        now = 1_794_128_100_000
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("ten-days", first))
        settle { custody.requests.size == 1 }
        assertEquals("oldKey", (custody.hostLock("host-a")["request"] as Map<*, *>)["change"])
        releasesOldKey = false
        assertEquals("The lock wasn’t changed. Try again.", refusal { custody.unlock() })
        assertTrue("the screen lock alone releases nothing", linkSent.isEmpty() && custody.requests.size == 1)
        authenticates = false
        refusal { custody.unlock() }
        assertEquals("Release Old Key comes after the screen lock", listOf(10uL), oldKeys)
        authenticates = true
        releasesOldKey = true
        custody.unlock()
        settle { linkSent.isNotEmpty() }
        assertTrue("a grant after both confirmations", linkSent.first().third is UnlockAnswerBody.Grant)
        assertTrue(custody.requests.isEmpty())
    }

    // The host lock, through the packaged core

    @Test fun theCoresHostLockAnswersItsVectors() {
        val vectors = context.assets.open("host-lock/credentials-host-lock-v1.json").bufferedReader().use { JSONObject(it.readText()) }
        val list = context.assets.open("credentials-device-list-v1.json").bufferedReader().use { JSONObject(it.readText()) }
        val clock = list.getJSONObject("now")
        val log = MembershipLog.verify(list.getString("account_id"), list.getString("genesis_hash"), list.getJSONArray("entries").let { entries ->
            (0 until entries.length()).map { CustodyVectors.json(entries.get(it)) }
        }, HostClock(clock.getLong("wall_ms").toULong(), clock.getLong("mono_ms").toULong(), clock.getString("boot_id")))
        fun signed(row: JSONObject) = CredSigned(CustodyVectors.hex(row.getString("statement")), CustodyVectors.hex(row.getString("signature")))
        fun rows(name: String) = vectors.getJSONArray(name).let { rows -> (0 until rows.length()).map(rows::getJSONObject) }
            .filterNot { it.getBoolean("frozen") }
        val core = MobileHostLocks.Core()
        fun answer(row: JSONObject, work: () -> String) = assertEquals(row.getString("name"),
            row.getJSONObject("expect").let { if (it.has("class")) it.getString("class") else it.optString("confirmation", "accepted") },
            try { work() } catch (refused: AtemException.Credential) { refused.code })
        for (row in rows("verify_for_custodian")) answer(row) {
            core.verify(log, signed(row), row.getString("highest_seen").toULong())
            "accepted"
        }
        for (row in rows("requests")) answer(row) {
            val request = core.next(log, row.getString("signer"), row.getString("host_id"), row.getBoolean("locked"), row.getBoolean("auto"),
                row.getString("time").toULong(), if (row.isNull("previous")) null else signed(row.getJSONObject("previous")))
            MobileCredentialSigner.validateHostLock(request.signRequest(), row.getString("signer"), confirmed = true)
            request.confirmation().name.lowercase()
        }
    }

    private fun lock(locked: Boolean, auto: Boolean = true) {
        val request = HostLockRequest(vectors.log(head, now), "dev-phone", "host-a", locked, auto, now.toULong(), station.lock?.cred, "dev-phone")
        station.lock = MobileCredentialSigned(request.statementBytes(), request.finish(keys.signRaw(request.input())))
    }

    private fun HostLockRequest.input() = signRequest().input

    private fun held() = hostLockParse(requireNotNull(station.lock).statement).let { Triple(it.counter.toInt(), it.locked, it.auto) }

    private val agent = Channel()

    /** The app's agent channel to host-a comes up, or says a new lock state. */
    private suspend fun MobileCustody.agentUp(cred: CredState? = null) = agentEvent("host-a", agent, ready(listOf("host.creds"), cred))
    private suspend fun MobileCustody.says(state: LockState, cause: CredCause, lock: Int, by: String? = null) =
        agentEvent("host-a", agent, MobileCustody.ChannelEvent.Cred(CredState(state, 1uL, cause, by, lock.toULong(), emptyList(), null)))

    @Test fun aLockIsClearedUnderTheSameConfirmationBeforeTheGrant() = runBlocking<Unit> {
        lock(locked = true, auto = false)
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }

        station.lockError = IOException("offline")
        assertEquals("The lock wasn’t changed. Try again.", refusal { custody.unlock() })
        assertTrue("nothing is granted over a lock that stays", linkSent.isEmpty())
        assertEquals("the request waits for a new approval", listOf(first), custody.requests.map { it.unlockId })

        station.lockError = null
        custody.unlock()
        assertEquals("one confirmation each time", 2, authentications.size)
        assertEquals(Triple(2, false, false), held())
        settle { linkSent.size == 1 }
        assertTrue(linkSent.single().third is UnlockAnswerBody.Grant)
        assertTrue("reported only once the host says so", station.reports.isEmpty())
        custody.says(LockState.Unlocked, CredCause.GRANT, 2, by = "dev-phone")
        settle { station.reports.isNotEmpty() }
        custody.says(LockState.Unlocked, CredCause.GRANT, 2, by = "dev-phone")
        assertEquals(listOf("host-a"), station.reports)
    }

    @Test fun aLockFromATerminalIsKeptUnlessAnUnlockIsUnderWay() = runBlocking<Unit> {
        lock(locked = false)
        val custody = subject()
        custody.agentUp()
        custody.says(LockState.Locked, CredCause.COMMAND, 0)
        repeat(50) { yield() }
        assertEquals("a newer statement is on its way to the host", Triple(1, false, true), held())

        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        custody.says(LockState.Locked, CredCause.COMMAND, 1)
        repeat(50) { yield() }
        assertEquals(1, held().first)

        custody.denyHostUnlock("host-a", first)
        front = false
        custody.says(LockState.Locked, CredCause.COMMAND, 1)
        repeat(50) { yield() }
        assertEquals("nothing is signed from the background", 1, held().first)
        front = true
        custody.says(LockState.Locked, CredCause.COMMAND, 1)
        settle { held() == Triple(2, true, true) }
        assertEquals("the host hears of it over the open channel", listOf(2uL), agent.locks.map { hostLockParse(it.statement).counter })
        assertTrue(authentications.isEmpty())
    }

    @Test fun aSecondCopyLocksTheHostAndSaysWhy() = runBlocking<Unit> {
        val custody = subject()
        station.secondCopy = true
        custody.secondCopies(setOf("host-a"))
        settle { station.lock != null && custody.notices.isNotEmpty() }
        assertEquals("Another machine says it is this host.", custody.notices.single().text)
        assertEquals("its page says so too", true, custody.hostLock("host-a")["copied"])
        custody.secondCopies(setOf("host-a"))
        repeat(50) { yield() }
        assertEquals("once", Triple(1, true, true), held())
    }

    @Test fun aHostsPageReadsItsLockAndAnswersItsOpenRequest() = runBlocking<Unit> {
        val custody = subject()
        assertEquals("nothing says anything yet", emptyMap<String, Any>(), custody.hostLock("host-a"))
        custody.lockHost("host-a")
        custody.says(LockState.Locked, CredCause.MANAGER, 1, by = "dev-phone")
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        val page = custody.hostLock("host-a")
        assertEquals("locked", (page["state"] as Map<*, *>)["state"])
        assertEquals("dev-phone", (page["state"] as Map<*, *>)["by"])
        assertFalse("copied" in page)
        assertEquals(true, page["automatic"])
        assertEquals(mapOf("id" to first, "by" to "auto", "change" to "unchecked"), page["request"])

        assertEquals("This request has ended.", refusal { custody.denyHostUnlock("host-a", second) })
        custody.unlock()
        assertEquals(listOf("Unlock Studio"), authentications)
        assertEquals(Triple(2, false, true), held())
        settle { linkSent.size == 1 }
    }

    @Test fun aLostLinkClosesItsPromptsUnanswered() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        custody.linkLost("host-a", "link-1")
        assertTrue(custody.requests.isEmpty())
        assertEquals("This request has ended.", refusal { custody.denyHostUnlock("host-a", first) })
        assertTrue(linkSent.isEmpty())
    }

    @Test fun aRequestThatEndsWhileTheOwnerIsAskedSignsNothing() = runBlocking<Unit> {
        lock(locked = true)
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        whileAsked = { custody.linkLost("host-a", "link-1") }
        assertEquals("This request has ended.", refusal { custody.unlock() })
        assertEquals("the lock stays", Triple(1, true, true), held())
        assertTrue(linkSent.isEmpty())
    }

    @Test fun thePagesReadAgainWhenALockMayHaveChanged() = runBlocking<Unit> {
        val custody = subject()
        custody.hostLock("host-a")
        var last = custody.presentation()["lockRevision"] as Int
        suspend fun moves(why: String, change: suspend () -> Unit) {
            change()
            repeat(50) { yield() }
            val now = custody.presentation()["lockRevision"] as Int
            assertTrue(why, now > last)
            last = now
        }
        moves("the host's report") { custody.says(LockState.Unlocked, CredCause.GRANT, 0) }
        moves("a stored lock") { custody.lockHost("host-a") }
        custody.linkUp("host-a", "link-1")
        moves("a request") { custody.linkRequest("host-a", "link-1", request("for-epoch-2", first)) }
        moves("its answer") { custody.denyHostUnlock("host-a", first) }
        moves("a second copy") { custody.secondCopies(setOf("host-a")) }
        custody.says(LockState.Unlocked, CredCause.GRANT, 0)
        custody.hostLock("host-a")
        assertEquals("nothing new, and a read", last, custody.presentation()["lockRevision"])
    }

    // A host that asks by itself

    private fun machine(value: String = "ab".repeat(32)) = JSONObject().put("kind", "fingerprint").put("value", value)

    /** host-a was paired with its machine's proof. */
    private fun pairedWithItsMachine() {
        val (entries, copy) = vectors.paired(machine(), now)
        list = { vectors.log(entries, now) }
        station.copies["host-a"] = copy
    }

    @Test fun aStartedHostIsUnlockedOverThePhonesOwnChannelWithNobodyAsked() = runBlocking<Unit> {
        pairedWithItsMachine()
        lock(locked = false)
        val custody = subject()
        val channel = custody.fetched(ask("auto", machine = machine()))
        settle { channel.answers.isNotEmpty() }
        val (id, body) = channel.answers.single()
        assertEquals(first, id)
        val opened = unlockCheckGrant(list(), (body as UnlockAnswerBody.Grant).grant, vectors.request("for-epoch-2").statement,
            vectors.account, "host-a")
        assertArrayEquals(ByteArray(32) { 0xf2.toByte() }, opened.finishOpen(MobileHpke.open(
            CustodyVectors.hex(vectors.key("E").getString("secret")), opened.encappedKey(), opened.ciphertext(), opened.info(), ByteArray(0))))
        assertTrue(authentications.isEmpty() && custody.requests.isEmpty())
        assertTrue("the release was logged", store.saved().toString().contains("released_at"))
        assertEquals("the statement it rests on can't go back", 1uL, custodian("dev-phone", now, store.read()).lockCounter("host-a"))
        hosts(session("unlock_result", mapOf("re" to "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id" to first, "outcome" to "accepted")))
        settle { station.reports == listOf("host-a") }
        assertTrue(channel.closed)
    }

    @Test fun aConditionThatDoesntHoldAsksAPersonAndSaysWhich() = runBlocking<Unit> {
        pairedWithItsMachine()
        suspend fun asks(change: String, proof: JSONObject = machine()): Pair<MobileCustody, Channel> {
            channels.clear()
            val custody = subject()
            val channel = custody.fetched(ask("auto", machine = proof))
            settle { custody.requests.size == 1 }
            assertEquals(mapOf("id" to first, "by" to "auto", "change" to change), custody.hostLock("host-a")["request"])
            assertTrue(channel.closed && channel.sent == listOf("unlock_get") && authentications.isEmpty())
            return custody to channel
        }
        station.network = "changed"
        asks("network")
        station.network = "unknown"
        asks("unchecked")
        station.network = "same"
        asks("machine", machine("cd".repeat(32)))
        station.linkError = IOException("offline")
        asks("unchecked")
        station.linkError = null
        station.secondCopy = true
        asks("copy")
        settle { station.lock != null }
        assertEquals("the second copy locked the host", Triple(1, true, true), held())
        station.secondCopy = false
        val (custody, read) = asks("unchecked")
        assertTrue("nobody was asked to open a channel so far", asked.isEmpty())
        channels.clear()
        val (channel, unlocking) = owned(listOf("host.unlock", "host.creds")) { custody.unlock() }
        hosts(pending("for-epoch-2", ask("auto", machine = machine())))
        unlocking.join()
        settle { channel.answers.isNotEmpty() }
        assertTrue("a person's approval is what unlocks it", channel.answers.single().second is UnlockAnswerBody.Grant)
        assertEquals(listOf("Unlock Studio") to listOf("Unlock Studio"), authentications to asked)
        assertEquals("the host hears that the lock is cleared before the grant",
            listOf("unlock_get", "cred_requests", "host_lock", "unlock_answer"), channel.sent)
        assertEquals(listOf("unlock_get"), read.sent)
    }

    @Test fun theChannelForAnUnlockCarriesNothingElseAndIsLentToNobody() = runBlocking<Unit> {
        pairedWithItsMachine()
        val custody = subject()
        station.hints = listOf(hints()[1])
        custody.poll()
        settle { channels["host-a"] != null }
        val unlock = channels.getValue("host-a")
        val said = observers.getValue("host-a")
        val everything = listOf("host.unlock", "host.creds", "host.keys")
        said(ready(everything, CredState(LockState.Locked, 1uL, CredCause.MANAGER, "dev-phone", 1uL, emptyList(), null)))
        assertNull("what the host says of its lock isn't read there", custody.hostLock("host-a")["state"])
        assertEquals(1 to 0, unasked to asked.size)

        // What the owner does opens another, which they are asked for.
        channels.clear()
        connectError = MobileCustody.Declined()
        assertThrows(MobileCustody.Declined::class.java) { runBlocking { custody.withHost("host-a", "Read this") { } } }
        assertEquals(listOf("Read this"), asked)
        connectError = null
        val used = mutableListOf<MobileUnlockChannel>()
        val (own, using) = owned(everything) { custody.withHost("host-a", "Read this") { used += it } }
        using.join()
        assertSame(own, used.single())
        assertNotSame(own, unlock)

        // And the unlock goes on where it was read.
        said(pending("for-epoch-2", ask("auto", machine = machine())))
        settle { unlock.answers.isNotEmpty() }
        assertEquals(listOf("unlock_get", "unlock_answer"), unlock.sent)
        said(session("unlock_result", mapOf("re" to "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id" to first, "outcome" to "accepted")))
        assertTrue("closed once the unlock ended", unlock.closed)
        assertTrue(authentications.isEmpty())
    }

    @Test fun anUnlockThatEndsWhileTheOwnersChannelOpensSignsNothing() = runBlocking<Unit> {
        lock(locked = true)
        val custody = subject()
        custody.fetched(ask("person"))
        settle { custody.requests.size == 1 }
        val unlocking = async { refusal { custody.unlock() } }
        settle { asked.size == 1 }
        advance(MobileUnlockCustodian.WINDOW_MS)
        hosts(ready(listOf("host.unlock", "host.creds")))
        assertEquals("This request has ended.", unlocking.await())
        assertEquals("the lock stays", Triple(1, true, true), held())
        assertEquals(0, identity.grants)
    }

    @Test fun denyingAnUnlockThatWasReadWithNobodyAskedTakesTheOwnersConfirmation() = runBlocking<Unit> {
        val custody = subject()
        val read = custody.fetched(ask("person"))
        settle { custody.requests.size == 1 }
        assertTrue("a person is asked now", read.closed)
        connectError = MobileCustody.Declined()
        assertEquals("The lock wasn’t changed. Try again.", refusal { custody.denyHostUnlock("host-a", first) })
        assertEquals("it still waits", listOf(first), custody.requests.map { it.unlockId })
        custody.poll()
        repeat(50) { yield() }
        assertEquals("and isn't read again", 1, unasked)

        connectError = null
        channels.clear()
        val (channel, denying) = owned { custody.denyHostUnlock("host-a", first) }
        denying.join()
        assertTrue(custody.requests.isEmpty())
        hosts(pending("for-epoch-2", ask("person")))
        assertEquals(UnlockDeniedCode.OWNER_DENIED, denial(channel.answers.single().second)?.code)
        hosts(session("unlock_result", mapOf("re" to "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id" to first, "outcome" to "accepted")))
        assertTrue(channel.closed)
        custody.poll()
        repeat(50) { yield() }
        assertEquals("nothing opens a channel for a denied unlock", 1 to 2, unasked to asked.size)
    }

    @Test fun aRequestOnTheHomeLinkIsAnsweredByItselfOverAChannelThatAsksNothing() = runBlocking<Unit> {
        pairedWithItsMachine()
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        val channel = custody.fetched(ask("auto", machine = machine()))
        settle { channel.answers.isNotEmpty() }
        assertTrue(channel.answers.single().second is UnlockAnswerBody.Grant)
        assertEquals("both paths hear the one answer", listOf("link-1" to first), linkSent.map { it.first to it.second })
        assertTrue(custody.requests.isEmpty() && authentications.isEmpty() && asked.isEmpty())
        assertEquals(1, identity.grants)
    }

    // For one session, or until locked

    @Test fun aSessionsRequestIsApprovedForItAlone() = runBlocking<Unit> {
        val custody = subject()
        val read = custody.fetched(ask("session", asking))
        settle { custody.requests.size == 1 }
        assertEquals(mapOf("id" to first, "by" to "session",
            "session" to mapOf("id" to asking, "name" to "Claude Code in Astation")), custody.hostLock("host-a")["request"])
        assertEquals("This request has ended.", refusal { custody.unlock("ses-another") })
        assertTrue("nothing to ask the owner about", authentications.isEmpty())
        channels.clear()
        val (channel, unlocking) = owned { custody.unlock(asking) }
        hosts(pending("for-epoch-2", ask("session", asking)))
        unlocking.join()
        settle { channel.answers.isNotEmpty() }
        assertTrue(read.closed && read.answers.isEmpty())
        assertEquals(first, channel.answers.single().first)
        assertTrue(channel.answers.single().second is UnlockAnswerBody.Grant && channel.begins.isEmpty())
    }

    @Test fun untilLockedBeginsAnUnlockForTheWholeHostAndTheHostEndsTheSessions() = runBlocking<Unit> {
        val custody = subject()
        custody.fetched(ask("session", asking))
        settle { custody.requests.size == 1 }
        channels.clear()
        val (channel, unlocking) = owned { custody.unlock() }
        settle { channel.begins.size == 1 }
        hosts(pending("for-epoch-2", ask("person"), second, channel.begins.single()))
        unlocking.join()
        settle { channel.answers.isNotEmpty() }
        assertEquals(second, channel.answers.single().first)
        assertTrue(channel.answers.single().second is UnlockAnswerBody.Grant)
        assertEquals("one confirmation", listOf("Unlock Studio"), authentications)
        assertEquals(listOf(first), custody.requests.map { it.unlockId })
        hosts(MobileCustody.ChannelEvent.Cred(CredState(LockState.Unlocked, 1uL, CredCause.GRANT, "dev-phone", 0uL, emptyList(), null)))
        assertTrue(custody.requests.isEmpty())
        settle { station.reports == listOf("host-a") }
    }

    @Test fun unlockHostSaysWhenItCantReachTheHostOrTheHostIsAlreadyUnlocked() = runBlocking<Unit> {
        val custody = subject()
        connectError = IOException("offline")
        assertEquals("The lock wasn’t changed. Try again.", refusal { custody.unlock() })
        connectError = null
        val said = async { refusal { custody.unlock() } }
        settle { channels["host-a"] != null }
        hosts(ready())
        val channel = channels.getValue("host-a")
        settle { channel.begins.size == 1 }
        hosts(MobileCustody.ChannelEvent.Refused(channel.begins.single(), "stale_target"))
        assertEquals("This host is already unlocked.", said.await())
        assertTrue("nothing else needs it", channel.closed)
    }

    // What agents ask access for

    @Test fun anAccessRequestComesByHintAndFromTheHostsListAndIsAnsweredOverTheOpenChannel() = runBlocking<Unit> {
        val rows = context.assets.open("r9-vectors-push-hint.json").bufferedReader().use { JSONObject(it.readText()) }.getJSONArray("cred_requested")
        val hinted = (0 until rows.length()).map { CustodyVectors.json(rows.get(it)) }
        val custody = subject()
        suspend fun open() = custody.credRequests().map { it.request.requestId }
        // The Mac's two and this phone's.
        station.requestHints = hinted.take(3)
        custody.poll()
        val shown = custody.credRequests().single()
        assertEquals("host-a" to "FISH_AUDIO_DEMO_KEY", shown.host to shown.request.reference)
        assertEquals("Run the audio test" to asking, shown.request.why to shown.request.sessionId)

        custody.agentUp()
        fun listed(id: String, at: Long) = JSONObject().put("request_id", id).put("ref", "NPM_TOKEN").put("why", "Publish the test package")
            .put("created_at", at).put("expires_at", at + 86_400_000)
        custody.agentEvent("host-a", agent, session("cred_requests_result", mapOf("re" to agent.lists.single(),
            "requests" to JSONArray().put(listed(second, now)).put(listed(third, now + 1)))))
        assertEquals("the host's list is what counts", listOf(second, third), open())

        var written = 0
        val answering = async { custody.answerCredRequest("host-a", second, CredAnswer.GROUP) { written += 1 } }
        settle { agent.decisions.size == 1 }
        assertEquals("written before the host hears of it", 1, written)
        val (exchange, about, answer) = agent.decisions.single()
        assertEquals(second to CredAnswer.GROUP, about to answer)
        custody.agentEvent("host-a", agent, session("cred_answer_result", mapOf("re" to exchange, "request_id" to second, "outcome" to "recorded")))
        assertEquals(CredAnswerOutcome.RECORDED, answering.await())
        assertEquals(listOf(third), open())
        assertEquals("one that is over writes nothing", CredAnswerOutcome.ENDED,
            custody.answerCredRequest("host-a", second, CredAnswer.SESSION) { written += 1 })
        assertEquals(1 to 0, written to connects)
    }

    // Removals

    @Test fun aRemovalThatDoesntFinishOffersRetryAndCancel() = runBlocking<Unit> {
        pending = "host-a" to 1uL
        val custody = subject()
        custody.poll()
        @Suppress("UNCHECKED_CAST")
        val shown = (custody.presentation()["hostRemovals"] as List<Map<String, Any>>).single()
        assertEquals("Studio", shown["hostName"])
        assertEquals(true, shown["canCancel"])
        assertEquals(1L, shown["generation"])

        revokeErrors += listOf(MobileDeviceIdentityFailure("busy"), MobileDeviceIdentityFailure("confirmation_required"))
        pending = null
        custody.retryRemoval("host-a")
        assertTrue(custody.removals.isEmpty())
        settle { custody.removals.size == 1 }
        assertEquals(MobileCustody.Removal("host-a", 1uL, "Another account change is in progress.", false), custody.removals.single())
        custody.cancelRemoval("host-a")
        assertTrue("nothing saved to cancel", cancelled.isEmpty())

        pending = "host-a" to 1uL
        custody.retryRemoval("host-a")
        settle { custody.removals.size == 1 }
        assertEquals("The removal wasn't confirmed.", custody.removals.first().reason)
        custody.cancelRemoval("host-a")
        assertEquals(listOf("host-a"), cancelled)
        assertTrue(custody.removals.isEmpty())
        assertEquals(listOf("host-a" to 1uL, "host-a" to 1uL), revoked)
    }

    @Test fun aRemovalWhileTheScopeIsBrieflyGoneIsTriedAndStaysOfferedWithRetry() = runBlocking<Unit> {
        pending = "host-a" to 1uL
        val custody = subject()
        custody.poll()
        pending = null
        scoped = false
        custody.retryRemoval("host-a")
        settle { custody.removals.size == 1 }
        assertEquals("the removal was tried", listOf("host-a" to 1uL), revoked)
        assertEquals(MobileCustody.Removal("host-a", 1uL, "Removing the host didn't finish. Check the connection and retry.", false),
            custody.removals.single())
        scoped = true
        custody.retryRemoval("host-a")
        settle { revoked.size == 2 && custody.removals.isEmpty() }
    }

    @Test fun anEarlierSavedRemovalIsFinishedOrCancelledFirst() = runBlocking<Unit> {
        pending = "host-a" to 1uL
        val custody = subject()
        custody.poll()
        pending = "host-b" to 2uL
        revokeErrors += MobileDeviceIdentityFailure("decision_pending")
        custody.retryRemoval("host-a")
        settle { custody.removals.size == 2 }
        assertEquals(MobileCustody.Removal("host-b", 2uL, "Removing it didn't finish.", true), custody.removals.first())
        assertEquals("host-a", custody.removals.last().host)
        assertEquals("Removing host-b is still waiting: retry or cancel that first.", custody.removals.last().reason)
        assertFalse(custody.removals.last().canCancel)
    }

    @Test fun aSavedRemovalIsOfferedWhenCustodyStartsAndLaterPutsItAside() = runBlocking<Unit> {
        pending = "host-a" to 1uL
        val custody = subject()
        custody.poll()
        assertEquals(listOf(MobileCustody.Removal("host-a", 1uL, "Removing it didn't finish.", true)), custody.removals)
        custody.dismissRemoval("host-a")
        assertTrue(custody.removals.isEmpty())
        assertTrue("Later keeps the saved removal", cancelled.isEmpty())
    }

    // Hints and the phone's own channel

    @Test fun aHintFetchesTheUnlockOnThePhonesChannelAndTheAnswerGoesBackThere() = runBlocking<Unit> {
        val custody = subject()
        val hints = hints()
        station.hints = listOf(hints[0], hints[1])
        custody.poll()
        settle { connects == 1 && channels["host-a"] != null }
        val channel = channels.getValue("host-a")
        assertTrue("nothing goes out before the welcome", channel.gets.isEmpty())
        observers.getValue("host-a")(ready())
        assertEquals(listOf(first), channel.gets)
        custody.poll()
        assertEquals(1, connects)
        assertEquals("a repeated hint is fetched once", 1, channel.gets.size)

        observers.getValue("host-a")(pending("for-epoch-2"))
        settle { custody.requests.size == 1 }
        assertEquals(listOf("host-a"), station.reads)
        assertTrue("a person is asked now", channel.closed)
        channels.clear()
        val (own, unlocking) = owned { custody.unlock() }
        observers.getValue("host-a")(pending("for-epoch-2"))
        unlocking.join()
        settle { own.answers.isNotEmpty() }
        assertEquals(first, own.answers.last().first)
        assertTrue(own.answers.last().second is UnlockAnswerBody.Grant)
        assertTrue(linkSent.isEmpty() && channel.answers.isEmpty())

        observers.getValue("host-a")(session("unlock_result", mapOf("re" to "aaaaaaaa-0000-4000-8000-0000000000d3",
            "unlock_id" to first, "outcome" to "accepted")))
        assertTrue("the channel closes once nothing waits on it", own.closed)
        station.hints = listOf(hints[2])
        custody.poll()
        assertEquals(2, connects)
    }

    @Test fun aPendingRequestThatDoesntMatchItsHintIsIgnored() = runBlocking<Unit> {
        val custody = subject()
        station.hints = listOf(hints()[1])
        custody.poll()
        settle { channels["host-a"] != null }
        observers.getValue("host-a")(ready())
        observers.getValue("host-a")(pending("ten-days"))
        repeat(50) { yield() }
        assertTrue(custody.requests.isEmpty())
        assertTrue(station.reads.isEmpty())
    }

    @Test fun aLinkedHostIsLeftToItsLinkAndAHostWithoutUnlockClosesTheChannel() = runBlocking<Unit> {
        val linked = subject()
        linked.linkUp("host-a", "link-1")
        station.hints = listOf(hints()[1])
        linked.poll()
        repeat(50) { yield() }
        assertEquals("its request comes on the link", 0, connects)

        val other = subject()
        other.poll()
        settle { channels["host-a"] != null }
        observers.getValue("host-a")(ready(emptyList()))
        assertTrue(channels.getValue("host-a").closed)
        assertTrue(channels.getValue("host-a").gets.isEmpty())
    }

    @Test fun aChannelThatDoesntOpenWaitsItsTurn() = runBlocking<Unit> {
        station.hints = listOf(hints()[1])
        connectError = IOException("unavailable")
        val failing = subject()
        failing.poll()
        settle { connects == 1 }
        failing.poll()
        repeat(50) { yield() }
        assertEquals("tried again after its backoff", 1, connects)
        now += 10_000
        connectError = null
        failing.poll()
        settle { connects == 2 }
    }

    @Test fun leavingTheFrontClosesThePhonesChannelsAndTheirPrompts() = runBlocking<Unit> {
        val custody = subject()
        station.hints = listOf(hints()[1])
        custody.poll()
        settle { channels["host-a"] != null }
        observers.getValue("host-a")(ready())
        observers.getValue("host-a")(pending("for-epoch-2"))
        settle { custody.requests.size == 1 }
        custody.stopPolling()
        assertTrue(channels.getValue("host-a").closed)
        assertTrue(custody.requests.isEmpty())
        custody.poll()
        settle { connects == 2 }

        custody.stopPolling()
        assertTrue("one that is still to be read", channels.getValue("host-a").closed)
    }

    @Test fun aClosedChannelClosesItsPromptsAndTheNextPollOpensAnother() = runBlocking<Unit> {
        val custody = subject()
        val done = CompletableDeferred<Unit>()
        val (channel, using) = owned { custody.withHost("host-a", "Read this") { done.await() } }
        station.hints = listOf(hints()[1])
        custody.poll()
        assertEquals("the channel that is open reads it", listOf(first), channel.gets)
        hosts(pending("for-epoch-2"))
        settle { custody.requests.size == 1 }
        assertFalse(channel.closed)
        hosts(MobileCustody.ChannelEvent.Closed)
        assertTrue(custody.requests.isEmpty())
        custody.poll()
        settle { unasked == 1 }
        done.complete(Unit)
        using.join()
    }

    @Test fun aChannelThatClosesBeforeTheHostAnswersWaitsItsTurn() = runBlocking<Unit> {
        val custody = subject()
        station.hints = listOf(hints()[1])
        custody.poll()
        settle { channels["host-a"] != null }
        // The Station refused the upgrade: closed before the welcome.
        observers.getValue("host-a")(MobileCustody.ChannelEvent.Closed)
        custody.poll()
        repeat(50) { yield() }
        assertEquals("backed off", 1, connects)
        now += 10_000
        custody.poll()
        settle { connects == 2 }

        // Closed after the welcome, before `unlock_pending`: twice as long.
        observers.getValue("host-a")(ready())
        observers.getValue("host-a")(MobileCustody.ChannelEvent.Closed)
        now += 10_000
        custody.poll()
        repeat(50) { yield() }
        assertEquals(2, connects)
        now += 10_000
        custody.poll()
        settle { connects == 3 }

        // Once the host answered, a close is only a lost path.
        observers.getValue("host-a")(ready())
        observers.getValue("host-a")(pending("for-epoch-2"))
        observers.getValue("host-a")(MobileCustody.ChannelEvent.Closed)
        repeat(50) { yield() }
        assertTrue(custody.requests.isEmpty())
        custody.poll()
        settle { connects == 4 }
    }

    @Test fun anErrorAnswerToUnlockGetIsAskedAgainAfterABackoff() = runBlocking<Unit> {
        val custody = subject()
        station.hints = listOf(hints()[1])
        custody.poll()
        settle { channels["host-a"] != null }
        val channel = channels.getValue("host-a")
        observers.getValue("host-a")(ready())
        assertEquals(1, channel.gets.size)
        observers.getValue("host-a")(MobileCustody.ChannelEvent.Refused("op-9"))
        custody.poll()
        assertEquals("another operation's error changes nothing", 1, channel.gets.size)
        observers.getValue("host-a")(MobileCustody.ChannelEvent.Refused("op-1"))
        custody.poll()
        assertEquals("asked again only after its backoff", 1, channel.gets.size)
        now += 10_000
        custody.poll()
        assertEquals(listOf(first, first), channel.gets)
        custody.poll()
        assertEquals(2, channel.gets.size)
    }

    @Test fun pollingBacksOffWhileTheStationFailsAndOnlyForACustodian() = runBlocking<Unit> {
        val custody = subject()
        station.hintsError = IOException("unavailable")
        assertEquals(listOf(10_000L, 20_000L, 40_000L, 60_000L, 60_000L, 60_000L), (1..6).map { custody.poll() })
        station.hintsError = null
        assertEquals(5_000L, custody.poll())
        assertEquals(5_000L, custody.poll())

        head = 8
        val calls = station.hintCalls
        assertEquals(5_000L, subject().poll())
        assertEquals("a demoted phone doesn't ask", calls, station.hintCalls)
    }

    @Test fun aHintThatWontOpenIsShownOnceWithTheHostsIsolatedName() = runBlocking<Unit> {
        val custody = subject()
        keys.openFails = true
        station.hints = listOf(hints()[1])
        repeat(4) { custody.poll() }
        assertEquals(1, custody.notices.size)
        @Suppress("UNCHECKED_CAST")
        val notice = (custody.presentation()["custodyNotices"] as List<Map<String, Any>>).single()
        assertEquals("Can't Check \u2068Studio\u2069 (host-a)'s Unlock", notice["title"])
        custody.dismissNotice(custody.notices[0].id)
        assertTrue(custody.notices.isEmpty())
        keys.openFails = false
        custody.poll()
        settle { connects == 1 }
    }

    @Test fun signingOutClosesEverything() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        scoped = false
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", second))
        assertTrue(custody.requests.isEmpty())
        assertTrue("a prompt closed by sign-out answers nothing", linkSent.isEmpty())
    }

    // The identity, the store and the clock

    @Test fun aWriteWhileTheIdentityIsBusyStillPersistsAndTheReadRetries() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        // The read's signature opens the identity; the copy's opening finds it busy.
        busyFrom = opens + 2
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { 2_000L in delays }
        assertEquals("the clock was stored without the identity", now, store.saved()?.getLong("high_water"))
        assertTrue(custody.requests.isEmpty())
        busyFrom = Int.MAX_VALUE
        advance(2_000)
        settle { custody.requests.size == 1 }
        assertEquals("nothing was poisoned: the store was read once", 1, store.reads)
    }

    @Test fun aCheckThatUsesNoKeyDoesntWaitForTheIdentity() = runBlocking<Unit> {
        head = 8
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        identityLock.lock()
        try {
            custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
            settle { linkSent.size == 1 }
        } finally { identityLock.unlock() }
        assertEquals("a demoted phone refuses at once", UnlockDeniedCode.NOT_A_CUSTODIAN, denial(linkSent[0].third)?.code)
        assertEquals(now, store.saved()?.getLong("high_water"))
        assertEquals("no key was used", 0, opens)
    }

    @Test fun aFailedWritePoisonsTheCustodianUntilTheNextCurrentRebuildsItFromTheStore() = runBlocking<Unit> {
        pending = "host-a" to 1uL
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 && custody.removals.size == 1 }
        pending = null
        custody.denyHostUnlock("host-a", first)

        now += 1_000
        store.failWrites = true
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", second))
        settle { 2_000L in delays }
        assertTrue(custody.requests.isEmpty())

        store.failWrites = false
        store.failReads = true
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", second))
        assertEquals("the poisoned custodian is read again", 2, store.reads)
        assertTrue(custody.requests.isEmpty())

        store.failReads = false
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", second))
        settle { custody.requests.size == 1 }
        assertEquals(3, store.reads)
        assertEquals("the removal is still offered", listOf("host-a"), custody.removals.map { it.host })
        custody.unlock()
        settle { linkSent.size == 2 }
        assertTrue(linkSent[1].third is UnlockAnswerBody.Grant)
        assertTrue("the release was stored", store.saved().toString().contains("released_at"))
        custody.poll()
        assertEquals("a healthy custodian isn't read again", 3, store.reads)

        scoped = false
        custody.poll()
        assertTrue("signing out drops the offer", custody.removals.isEmpty())
    }

    @Test fun anUnlockThatEndsWhileTheIdentityIsBusyReleasesNothing() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        identityLock.lock()
        custody.unlock()
        repeat(50) { yield() }
        custody.linkLost("host-a", "link-1")
        identityLock.unlock()
        repeat(50) { yield() }
        assertEquals(0, identity.grants)
        assertFalse("nothing logged as released", store.saved().toString().contains("released_at"))
        assertTrue(linkSent.isEmpty())
    }

    @Test fun aPromptClosesAtTheWindowAndAnAnswerIsKeptForTenMinutes() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        advance(MobileUnlockCustodian.WINDOW_MS - 1)
        assertEquals(1, custody.requests.size)
        advance(1)
        assertTrue("the window closed it unanswered", custody.requests.isEmpty() && linkSent.isEmpty())
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        repeat(50) { yield() }
        assertTrue("a closed unlock isn't asked again while it's remembered", custody.requests.isEmpty())
        advance(MobileUnlockCustodian.MEMORY_MS)
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }

        custody.denyHostUnlock("host-a", first)
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        assertEquals("a resend gets the same answer", listOf("owner_denied", "owner_denied"), (0..1).map { linkJSON(it).getString("code") })
        advance(MobileUnlockCustodian.MEMORY_MS - 1)
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        assertEquals(3, linkSent.size)
        advance(1)
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        settle { custody.requests.size == 1 }
        assertEquals("forgotten after ten minutes: asked again", 3, linkSent.size)
    }

    @Test fun aFailingCheckRetriesWithBackoffAndIsShownOnce() = runBlocking<Unit> {
        val custody = subject()
        custody.linkUp("host-a", "link-1")
        station.copyError = IOException("The Station is unavailable.")
        custody.linkRequest("host-a", "link-1", request("for-epoch-2", first))
        for ((delay, next) in listOf(2_000L to 4_000L, 4_000L to 8_000L, 8_000L to 16_000L, 16_000L to 30_000L)) {
            settle { delay in delays }
            if (delay == 4_000L) assertTrue(custody.notices.isEmpty())
            advance(delay)
            settle { next in delays }
        }
        assertEquals("shown once, from the third failure", 1, custody.notices.size)
        assertTrue(custody.notices[0].title.startsWith("Can't Check"))
        station.copyError = null
        advance(30_000)
        settle { custody.requests.size == 1 }
        assertEquals(listOf(2_000L, 4_000L, 8_000L, 16_000L, 30_000L), delays.filter { it < MobileUnlockCustodian.WINDOW_MS })
    }

    @Test fun aResultOnAnotherHostsChannelChangesNothing() = runBlocking<Unit> {
        val custodian = custodian("dev-phone", now, provider = keys)
        val notices = mutableListOf<MobileUnlockCustodian.Notice>()
        var withdrawn = 0
        val flow = MobileUnlockCustodian(custodian, object : MobileUnlockCustodian.Environment {
            override suspend fun log() = vectors.log(head, now)
            override suspend fun refreshLog() = vectors.log(head, now)
            override suspend fun fetchCopy(host: String) = station.copies[host]
            override suspend fun link(host: String): MobileHostLink? = null
            override val keyId = "dev-phone"
            override suspend fun <T> withKeys(block: () -> T) = block()
            override fun sign(request: UnlockGrantRequest, confirmed: List<UnlockConfirmation>, log: MembershipLog): UnlockGrantWire =
                throw AssertionError("nothing is approved here")
            override fun present(prompt: MobileUnlockCustodian.Prompt, decide: (MobileUnlockCustodian.Decision) -> Unit) = { withdrawn += 1 }
            override fun send(path: MobileUnlockCustodian.Path, unlockId: String, body: UnlockAnswerBody) {}
            override fun revoke(host: String, generation: ULong) {}
            override fun notify(notice: MobileUnlockCustodian.Notice) { notices += notice }
            override fun after(delayMs: Long, work: () -> Unit) {}
            override fun elapsed() = 0L
        }, this)
        val row = vectors.request("for-epoch-2")
        flow.request(first, row.statement, row.signature, MobileUnlockCustodian.Path.Channel("host-a"), UnlockAsk(UnlockAskedBy.Person, null))
        settle { flow.isPrompting(first) }
        flow.result(first, UnlockOutcome.REFUSED, "host-b")
        flow.result(first, UnlockOutcome.ENDED, "host-b")
        assertTrue("another host's channel can't end it", flow.isPrompting(first))
        assertTrue(notices.isEmpty())
        assertEquals(0, withdrawn)
        flow.result(first, UnlockOutcome.ENDED, "host-a")
        assertFalse(flow.isPrompting(first))
        assertEquals(1, withdrawn)
    }

    // The link's messages

    @Test fun linkMessagesReadAndWriteTheirUnlockId() {
        fun read(request: String, ask: JSONObject?) = MobileCustodyLink.request(JSONObject().put("request", request).put("signature", "AA==")
            .put("unlock_id", "u").put("ask", ask))
        assertNull("no unlock_id", MobileCustodyLink.request(JSONObject().put("request", "AA==").put("signature", "AA==").put("ask", ask("auto"))))
        val unreadable = requireNotNull(read("%%", ask("auto")))
        assertEquals(0, unreadable.statement.size)
        assertEquals("u", unreadable.unlockId)
        assertEquals("only canonical base64 reads", 0, read("AA", ask("auto"))?.statement?.size)
        assertEquals(1, read("AA==", ask("auto"))?.statement?.size)
        val asked = requireNotNull(read("AA==", ask("session", asking))).ask
        assertEquals(UnlockAsk(UnlockAskedBy.Session(asking), null), asked)
        for (ask in listOf(null, ask("another"), ask("session"), ask("person", asking)))
            assertEquals("$ask", 0, read("AA==", ask)?.statement?.size)
        val denied = UnlockDenied(UnlockDeniedCode.STORAGE_KID_NOT_CURRENT, "another kid", true, UnlockHeldKid("4e5f6a7b", 1uL))
        val frame = MobileCustodyLink.answer(UnlockAnswerBody.Denied(denied), first)
        assertEquals("unlockDenied", frame.getString("type"))
        val data = frame.getJSONObject("data")
        assertEquals("storage_kid_not_current", data.getString("code"))
        assertTrue(data.getBoolean("revoked"))
        assertEquals("4e5f6a7b", data.getJSONObject("held").getString("storage_kid"))
        assertEquals(1, data.getJSONObject("held").getInt("epoch"))
        assertEquals(first, data.getString("unlock_id"))
    }
}

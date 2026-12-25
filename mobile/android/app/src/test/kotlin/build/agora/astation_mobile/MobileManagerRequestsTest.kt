package build.agora.astation_mobile

import com.google.crypto.tink.subtle.X25519
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

class MobileManagerRequestsTest {
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }
    private fun sha256(bytes: ByteArray) = hex(MessageDigest.getInstance("SHA-256").digest(bytes))
    private val genesis = "ab".repeat(32)
    private val head = "cd".repeat(32)
    private val station = "https://station.test"
    private val order = BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)

    /** relay-server's manager_requests_tests.rs and native-remote pin the same digests. */
    @Test fun reportSigningInputsMatchTheSharedVector() {
        val presence = MobileManagerCoding.input(MobileManagerReports.PRESENCE_LABEL, mapOf("station" to station,
            "account" to "account-test", "genesis" to genesis, "device" to "desk", "at" to 1_700_000_000_000L, "active" to true))
        val seen = MobileManagerCoding.input(MobileManagerReports.SEEN_LABEL, mapOf("station" to station, "account" to "account-test",
            "genesis" to genesis, "request" to head, "device" to "desk", "at" to 1_700_000_059_999L))
        assertEquals("b20d12619159032cd9987735e9dfc5233673c9919c1327b9627f71e5e6433789", sha256(presence))
        assertEquals("f872abb1339b8216f90c1bc04502b95e94af1d68de3fd0a0a7f2d6187ed11a91", sha256(seen))
        assertTrue(MobileManagerReports.isReportInput(presence))
        assertTrue(MobileManagerReports.isReportInput(seen))
        // A routine report signer can't sign a decision or any other object.
        val decision = MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, mapOf("request" to head, "signer" to "desk",
            "answer" to mapOf("action" to "approve", "opening" to MobileManagerCoding.text(ByteArray(32) { 1 }))))
        assertFalse(MobileManagerReports.isReportInput(decision))
        assertFalse(MobileManagerReports.isReportInput(MobileManagerReports.SEEN_LABEL.toByteArray()))
        assertFalse(MobileManagerReports.isReportInput(seen + ByteArray(4096)))
        assertFalse(MobileManagerReports.isReportInput(MobileManagerCoding.prefix(MobileManagerReports.SEEN_LABEL + "x")))
    }

    /** native-remote's RemoteManagerRequestRoutingTests pins the same opening. */
    @Test fun codeOpeningMatchesTheSharedVector() {
        val opening = MobileManagerRequest.opening("012345", MobileManagerCoding.text(ByteArray(32) { 0x22 }), station,
            "account-test", genesis, head, "tablet", "desk", ByteArray(32) { 0x11 })
        assertEquals("05c81f4d234fb82a336ab5739200f7ac6e3285a397fd6b4d6f7df40cf7d79a41", hex(opening))
        assertEquals("db281723ab080c110bc090093b740a9923c45bb805764336cd9f05686df5f0c3", MobileManagerRequest.commitment(opening))
        for (code in listOf("12345", "1234567", "12345a", "١٢٣٤٥٦")) {
            assertThrows(code, MobileManagerRequestFailure::class.java) {
                MobileManagerRequest.opening(code, MobileManagerCoding.text(ByteArray(32) { 0x22 }), station, "account-test",
                    genesis, head, "tablet", "desk", ByteArray(32) { 0x11 })
            }
        }
        assertThrows(MobileManagerRequestFailure::class.java) {
            MobileManagerRequest.opening("012345", MobileManagerCoding.text(ByteArray(32) { 0x22 }), station, "account-test",
                genesis, head, "tablet", "desk", ByteArray(32))
        }
    }

    @Test fun canonicalJsonSortsKeysAndEscapesLikeJcs() {
        assertEquals("""{"a":1,"b":{"c":"\"\\\b\f\n\r\t\u0001é😀","d":false},"z":null}""",
            MobileManagerCoding.jcs(mapOf("z" to null, "b" to mapOf("d" to false, "c" to "\"\\\b\u000c\n\r\t\u0001é😀"), "a" to 1)))
        assertThrows(IllegalArgumentException::class.java) { MobileManagerCoding.jcs(mapOf("a" to "\ud800")) }
        assertThrows(IllegalArgumentException::class.java) { MobileManagerCoding.jcs(mapOf("a" to 9_007_199_254_740_992L)) }
        assertNull(MobileManagerCoding.bytes(MobileManagerCoding.text(ByteArray(32)) + "=", 32))
        assertNull(MobileManagerCoding.bytes("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB", 32)) // non-canonical trailing bits
    }

    private class Device(val id: String, roles: List<String>, val status: MemberStatusKind = MemberStatusKind.ACTIVE) {
        val signing: KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val x25519: ByteArray = X25519.generatePrivateKey()
        val auth: ByteArray = (signing.public as ECPublicKey).w.let { byteArrayOf(4) + fixed(it.affineX) + fixed(it.affineY) }
        val enc: ByteArray = X25519.publicFromPrivate(x25519)
        var info = MemberInfo(id, "native", roles, status, null, PublicKeyData(KeyAlg.P256, auth),
            PublicKeyData(KeyAlg.X25519, enc), null, null, "{}")

        fun sign(input: ByteArray): ByteArray = MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run {
            initSign(signing.private); update(input); sign()
        })

        fun shared(peer: ByteArray): ByteArray = X25519.computeSharedSecret(x25519, peer)

        private companion object {
            fun fixed(value: BigInteger) = value.toByteArray().let {
                if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
            }
        }
    }

    private val desk = Device("desk", listOf("control", "manage", "view"))
    private val phone = Device("phone", listOf("manage", "view"))
    private val tablet = Device("tablet", listOf("control", "view"))
    private val created = 1_700_000_000_000L
    private val now = created + 1_000
    private val id = MobileManagerCoding.text(ByteArray(32) { 0x22 })
    private val code = "012345"

    private fun list(vararg devices: Device, head: String = this.head, account: String = "account-test") =
        MobileManagerList(account, genesis, head, false, devices.map { it.info })

    private val members = list(desk, phone, tablet)

    private fun body(name: String = "Hai's Tablet", created: Long = this.created, expires: Long = created + 300_000,
        commitments: Map<String, String>? = null, target: Device = tablet, station: String = this.station, id: String = this.id,
        head: String = this.head, account: String = "account-test") = MobileManagerRequestBody(station, account, genesis, head, id,
        target.id, name, created, expires, commitments ?: listOf(desk, phone).associate { manager ->
            manager.id to MobileManagerRequest.commitment(MobileManagerRequest.opening(code, id, station, account, genesis, head,
                target.id, manager.id, target.shared(manager.enc)))
        })

    private fun envelope(body: MobileManagerRequestBody = body(), signer: Device = tablet) =
        MobileManagerEnvelope(body, MobileManagerCoding.text(signer.sign(body.signingInput)))

    private fun review(request: MobileManagerEnvelope = envelope(), manager: String = "desk", list: MobileManagerList = members,
        at: Long = now) = MobileManagerReview.verify(request, id, station, manager, list, at)

    private fun reason(block: () -> Unit): String = try { block(); "none" } catch (failure: MobileManagerRequestFailure) { failure.reason }

    @Test fun aVerifiedRequestShowsItsOwnNameDeviceAndKeys() {
        val review = review()
        assertEquals("Hai's Tablet", review.name)
        assertEquals("tablet", review.target)
        assertEquals(MobileManagerCoding.text(tablet.auth), review.signingKey)
        assertEquals(MobileManagerCoding.text(tablet.enc), review.encryptionKey)
        assertEquals(created + 300_000, review.expires)
        assertEquals(review, review(review.envelope))
    }

    @Test fun requestVerificationRefusesAnythingNotSignedForThisListAndStation() {
        val good = envelope()
        val raw = MobileManagerCoding.bytes(good.sig, 64)!!
        val tampered = raw.copyOf().also { it[10] = (it[10].toInt() xor 1).toByte() }
        val s = BigInteger(1, raw.copyOfRange(32, 64))
        val high = raw.copyOfRange(0, 32) + (order - s).toByteArray().let { if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it }
        assertEquals(MobileManagerRequestFailure.INVALID, reason { review(good.copy(sig = MobileManagerCoding.text(tampered))) })
        assertEquals("the same signature with high S", MobileManagerRequestFailure.INVALID, reason { review(good.copy(sig = MobileManagerCoding.text(high))) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { review(envelope(signer = desk)) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { review(good.copy(body = good.body.copy(name = "Someone else"))) })

        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(station = "https://other.test"))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { MobileManagerReview.verify(good, id, "https://other.test", "desk", members, now) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(account = "account-other"))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(list = list(desk, phone, tablet, head = "ef".repeat(32))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason {
            MobileManagerReview.verify(good, MobileManagerCoding.text(ByteArray(32) { 3 }), station, "desk", members, now)
        })
        assertEquals("only a current manager reviews", MobileManagerRequestFailure.REVIEW, reason { review(manager = "tablet") })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(list = members.copy(frozen = true)) })

        val target = Device("tablet", listOf("manage", "view"))
        val managers = list(desk, phone, target)
        assertEquals("a manager can't be promoted", MobileManagerRequestFailure.INVALID, reason {
            MobileManagerReview.verify(envelope(body(target = target), target), id, station, "desk", managers, now)
        })
        tablet.info = tablet.info.copy(encKey = null)
        assertEquals(MobileManagerRequestFailure.INVALID, reason { review(good, list = list(desk, phone, tablet)) })
    }

    @Test fun commitmentsNameExactlyTheCurrentManagers() {
        val full = body().commitments
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(commitments = full - "phone"))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(commitments = full + ("tablet" to "0".repeat(64))))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(commitments = full + ("phone" to "AB".repeat(32))))) })
        // A request made before another manager was added.
        val later = Device("laptop", listOf("manage", "view"))
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(list = list(desk, phone, tablet, later)) })
        val removed = Device("phone", listOf("manage", "view"), MemberStatusKind.REMOVED)
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(list = list(desk, removed, tablet)) })
    }

    @Test fun requestTimesAreBoundedAndExpiryIsItsOwnFailure() {
        assertEquals(MobileManagerRequestFailure.EXPIRED, reason { review(at = created + 300_000) })
        assertEquals("none", reason { review(at = created + 299_999) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(at = created - 1) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(expires = created + 300_001))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { review(envelope(body(expires = created))) })
    }

    @Test fun requestNamesFollowStationsRules() {
        for (name in listOf("", " Tablet", "Tablet ", "Tab\u0007let", "Tab‮let", "Tab​let", "x".repeat(81), "é".repeat(41))) {
            assertEquals(name, MobileManagerRequestFailure.INVALID, reason { review(envelope(body(name = name))) })
        }
        for (name in listOf("x".repeat(80), "Hai's 📱", "é".repeat(40))) assertEquals(name, "none", reason { review(envelope(body(name = name))) })
    }

    @Test fun supplementaryFormatCharactersAreRejectedPerCodePoint() {
        // U+E0001 LANGUAGE TAG, U+E0020 and U+E007F tags, U+1D173 and U+1D17A musical format characters: all Cf.
        for (point in listOf("\uDB40\uDC01", "\uDB40\uDC20", "\uDB40\uDC7F", "\uD834\uDD73", "\uD834\uDD7A")) {
            val name = "Tab${point}let"
            assertEquals(name.codePointAt(3).toString(16), MobileManagerRequestFailure.INVALID, reason { review(envelope(body(name = name))) })
        }
        assertFalse("an unpaired surrogate", MobileManagerReview.validName("Tab\uD800let"))
        assertTrue("a supplementary symbol", MobileManagerReview.validName("Tablet \uD83C\uDDEF\uD83C\uDDF5"))
    }

    @Test fun anApprovalOpensOnlyThisManagersCommitmentWithTheRightCode() {
        val review = review()
        val decision = review.prepare(code, members, now, desk::shared)
        assertTrue(decision.approves)
        assertEquals(review.envelope.digest, decision.request)
        assertEquals(sha256(review.envelope.body.signingInput), decision.request)
        val opening = MobileManagerCoding.bytes(decision.opening!!, 32)!!
        assertEquals(review.envelope.body.commitments["desk"], MobileManagerRequest.commitment(opening))
        assertEquals("""{"answer":{"action":"approve","opening":"${decision.opening}"},"request":"${decision.request}","signer":"desk"}""",
            MobileManagerCoding.jcs(decision.body()))
        assertArrayEquals(MobileManagerCoding.enc(listOf("astation-manager-decision-v1".toByteArray(),
            MobileManagerCoding.jcs(decision.body()).toByteArray())), decision.signingInput)
        assertFalse(MobileManagerReports.isReportInput(decision.signingInput))

        assertEquals(MobileManagerRequestFailure.WRONG_CODE, reason { review.prepare("012346", members, now, desk::shared) })
        assertEquals("another device's secret", MobileManagerRequestFailure.WRONG_CODE, reason { review.prepare(code, members, now, phone::shared) })
        assertEquals(MobileManagerRequestFailure.EXPIRED, reason { review.prepare(code, members, created + 300_000, desk::shared) })

        val deny = review.prepare(null, members, now, { throw AssertionError("a denial needs no secret") })
        assertFalse(deny.approves)
        assertEquals("""{"answer":{"action":"deny"},"request":"${deny.request}","signer":"desk"}""", MobileManagerCoding.jcs(deny.body()))

        val signed = decision.signed(desk.sign(decision.signingInput), members)
        MobileManagerRequest.verify(PublicKeyData(KeyAlg.P256, desk.auth), signed.sig, decision.signingInput)
        assertThrows("a stale or substituted key", MobileManagerRequestFailure::class.java) {
            decision.signed(phone.sign(decision.signingInput), members)
        }
    }

    private fun record(request: MobileManagerEnvelope, decision: MobileManagerSignedDecision?) =
        JSONObject(MobileManagerCoding.jcs(mapOf("request" to request.json(), "decision" to decision?.json())))

    private fun decision(request: MobileManagerEnvelope, signer: Device, action: String, opening: String? = null,
        digest: String = request.digest): MobileManagerSignedDecision {
        val unsigned = MobileManagerSignedDecision(digest, signer.id, action, opening, "")
        val input = MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, unsigned.body())
        return unsigned.copy(sig = MobileManagerCoding.text(signer.sign(input)))
    }

    @Test fun aRecordResolvesOnlyAVerifiedDecisionForThisRequest() {
        val request = envelope()
        val opening = review().prepare(code, members, now, desk::shared).opening!!
        fun resolve(decision: MobileManagerSignedDecision?, list: MobileManagerList = members) =
            MobileManagerRecord.parse(record(request, decision)).resolution(list)
        assertNull(resolve(null))
        assertEquals(MobileManagerResolution.APPROVED, resolve(decision(request, desk, "approve", opening)))
        assertEquals(MobileManagerResolution.DENIED, resolve(decision(request, phone, "deny")))
        assertEquals(MobileManagerResolution.CANCELLED, resolve(decision(request, tablet, "cancel")))

        for (bad in listOf(decision(request, phone, "approve", opening), decision(request, tablet, "deny"),
            decision(request, desk, "cancel"), decision(request, desk, "approve", MobileManagerCoding.text(ByteArray(32))),
            decision(request, desk, "approve"), decision(request, desk, "deny", opening), decision(request, desk, "close"),
            decision(request, desk, "deny", digest = "00".repeat(32)), decision(request, desk, "deny").copy(signer = "phone"))) {
            assertEquals(bad.toString(), MobileManagerRequestFailure.INVALID, reason { resolve(bad) })
        }
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { resolve(null, list(desk, phone, tablet, head = "ef".repeat(32))) })
    }

    @Test fun recordsAreParsedStrictly() {
        val request = envelope()
        val good = record(request, null)
        assertEquals(request, MobileManagerRecord.parse(good).request)
        val extra = JSONObject(good.toString()).put("routing", JSONObject())
        val missing = JSONObject(good.toString()).apply { remove("decision") }
        val bodyField = JSONObject(good.toString()).apply { getJSONObject("request").getJSONObject("body").put("roles", "manage") }
        val stringTime = JSONObject(good.toString()).apply { getJSONObject("request").getJSONObject("body").put("created", "1") }
        val nullOpening = record(request, decision(request, desk, "deny")).apply {
            getJSONObject("decision").getJSONObject("body").getJSONObject("answer").put("opening", JSONObject.NULL)
        }
        for (bad in listOf(extra, missing, bodyField, stringTime, nullOpening, JSONObject(good.toString()).put("decision", "approve"))) {
            assertEquals(bad.toString(), MobileManagerRequestFailure.INVALID, reason { MobileManagerRecord.parse(bad) })
        }
    }

    @Test fun phonesJudgeTheScheduleAgainstStationsClock() {
        val schedule = MobileManagerSchedule(desktop = created, mobile = created + 60_000)
        assertTrue(schedule.due(desktop = true, now = created))
        assertFalse(schedule.due(desktop = false, now = created + 59_999))
        assertEquals(1L, schedule.wait(desktop = false, now = created + 59_999))
        assertTrue(schedule.due(desktop = false, now = created + 60_000))
        assertNull(schedule.wait(desktop = false, now = created + 60_000))
        // Seen by a manager at 59.999 s: Station stops scheduling it for phones.
        val seen = MobileManagerSchedule(desktop = created, mobile = null)
        assertFalse(seen.due(desktop = false, now = created + 600_000))
        assertNull(seen.wait(desktop = false, now = created))
    }

    private fun inbox(stationNow: Long, vararg rows: Pair<MobileManagerReview, MobileManagerSchedule>) =
        MobileManagerInbox(stationNow, rows.map { it.first }, false, rows.associate { it.first.id to it.second })

    @Test fun thePollerShowsDueRequestsAndWakesWhenTheNextFallsDue() {
        val due = review()
        val laterId = MobileManagerCoding.text(ByteArray(32) { 0x33 })
        val later = MobileManagerReview.verify(envelope(body(id = laterId, target = tablet)), laterId, station, "desk", members, now)
        val stationNow = created + 2_000
        // The device clock is far ahead; only Station's `now` decides.
        val plan = MobileManagerRequestPoller.plan(inbox(stationNow, due to MobileManagerSchedule(created, created),
            later to MobileManagerSchedule(created, stationNow + 3_000)))
        assertEquals(listOf(MobileManagerNotice(due.id, "Hai's Tablet", "tablet", created + 300_000)), plan.due)
        assertEquals(3_000L, plan.delay)
        assertEquals(mapOf("id" to due.id, "name" to "Hai's Tablet", "device" to "tablet", "expires" to created + 300_000),
            plan.due.single().presentation())

        assertEquals(10_000L, MobileManagerRequestPoller.plan(inbox(stationNow, later to MobileManagerSchedule(created, stationNow + 59_000))).delay)
        assertEquals(500L, MobileManagerRequestPoller.plan(inbox(stationNow, later to MobileManagerSchedule(created, stationNow + 1))).delay)
        val seen = MobileManagerRequestPoller.plan(inbox(stationNow, later to MobileManagerSchedule(created, null)))
        assertEquals(emptyList<MobileManagerNotice>(), seen.due)
        assertEquals(10_000L, seen.delay)
        assertEquals(listOf(20_000L, 40_000L, 60_000L, 60_000L), (1..4).map(MobileManagerRequestPoller::backoff))
    }

    @Test fun thePollerPublishesOnlyWhenTheDueSetChanges() = runBlocking {
        var reply: () -> MobileManagerInbox = { inbox(created + 1_000) }
        var changes = 0
        val poller = MobileManagerRequestPoller({ reply() }) { changes++ }
        val review = review()
        assertEquals(10_000L, poller.poll())
        assertEquals(0, changes)
        reply = { inbox(created + 59_999, review to MobileManagerSchedule(created, created + 60_000)) }
        assertEquals(1L.coerceAtLeast(500L), poller.poll())
        assertEquals(0, changes)
        reply = { inbox(created + 60_000, review to MobileManagerSchedule(created, created + 60_000)) }
        poller.poll()
        assertEquals(1, changes)
        assertEquals(listOf(review.id), poller.due.map { it.id })
        poller.poll()
        assertEquals("the same set again", 1, changes)

        reply = { throw java.io.IOException("offline") }
        assertEquals(20_000L, poller.poll())
        assertEquals(40_000L, poller.poll())
        assertEquals("a failure keeps the cards", listOf(review.id), poller.due.map { it.id })
        reply = { inbox(created + 70_000) }
        assertEquals(10_000L, poller.poll())
        assertEquals("decided elsewhere: the card closes", 2, changes)
        assertTrue(poller.due.isEmpty())

        reply = { inbox(created + 60_000, review to MobileManagerSchedule(created, created)) }
        poller.poll()
        assertTrue(poller.clear())
        assertFalse(poller.clear())
        assertTrue(poller.due.isEmpty())
    }

    @Test fun anInFlightPollAfterClearIsDropped() = runBlocking {
        val review = review()
        lateinit var poller: MobileManagerRequestPoller
        poller = MobileManagerRequestPoller({
            poller.clear()
            inbox(created + 60_000, review to MobileManagerSchedule(created, created))
        }) { fail("a paused phone shows no card") }
        assertEquals(10_000L, poller.poll())
        assertTrue(poller.due.isEmpty())
    }

    private class FakeStation(val routes: (String, String, JSONObject?) -> Pair<Int, String>) {
        val calls = mutableListOf<Triple<String, String, JSONObject?>>()
        val logs = mutableListOf<String>()
        val client = MobileManagerRequestStation("https://station.test", { logs += it }) { method, path, body ->
            calls += Triple(method, path, body)
            routes(method, path, body).let { (status, text) -> status to JSONObject(text) }
        }
    }

    private val prefix = "/api/remote/v1/logs/$genesis/manager-requests"

    @Test fun theInboxShowsOnlyVerifiedOpenRequestsWithStationsSchedule() = runBlocking {
        val open = envelope()
        val decidedId = MobileManagerCoding.text(ByteArray(32) { 0x44 })
        val decided = envelope(body(id = decidedId))
        val expiredId = MobileManagerCoding.text(ByteArray(32) { 0x55 })
        val goneId = MobileManagerCoding.text(ByteArray(32) { 0x66 })
        fun row(id: String, mobile: Long?) = mapOf("id" to id, "target" to "tablet", "name" to "spoofed", "created" to created,
            "expires" to created + 300_000, "notify" to mapOf("desktop" to created, "mobile" to mobile))
        val station = FakeStation { method, path, _ ->
            assertEquals("GET", method)
            when (path) {
                prefix -> 200 to MobileManagerCoding.jcs(mapOf("now" to now, "recently_expired" to false, "requests" to listOf(
                    row(id, created + 60_000), row(decidedId, null), row(expiredId, created), row(goneId, created))))
                "$prefix/$id" -> 200 to record(open, null).toString()
                "$prefix/$decidedId" -> 200 to record(decided, decision(decided, tablet, "cancel")).toString()
                "$prefix/$expiredId" -> 410 to """{"error":{"code":"manager_request_expired"}}"""
                "$prefix/$goneId" -> 404 to """{"error":{"code":"manager_request_not_found"}}"""
                else -> throw AssertionError(path)
            }
        }
        val inbox = station.client.inbox(members, "desk") {}
        assertEquals(now, inbox.now)
        assertEquals(listOf("Hai's Tablet"), inbox.requests.map { it.name })
        assertTrue(inbox.recentlyExpired)
        assertEquals(MobileManagerSchedule(created, created + 60_000), inbox.schedule[id])
        assertEquals(listOf(id), inbox.due(desktop = true).map { it.id })
        assertEquals(emptyList<String>(), inbox.due(desktop = false).map { it.id })
        assertEquals(59_000L, inbox.nextDue(desktop = false))
        assertFalse(inbox.behind)
        for (listing in listOf("""{"now":1,"requests":[{"id":"x","notify":{"desktop":1,"mobile":1}}]}""",
            """{"now":1,"requests":[{"id":"$id"}]}""", """{"now":"1","requests":[]}""",
            """{"now":1,"requests":[{"id":"$id","notify":{"desktop":1,"mobile":1}},{"id":"$id","notify":{"desktop":1,"mobile":1}}]}""")) {
            val bad = FakeStation { _, _, _ -> 200 to listing }
            assertEquals(listing, MobileManagerRequestFailure.INVALID, reason { runBlocking { bad.client.inbox(members, "desk") {} } })
        }
    }

    @Test fun aDecisionLostOnTheWayIsReadBackAndStationErrorsMap() = runBlocking {
        val request = envelope()
        val review = review(request)
        val decision = review.prepare(code, members, now, desk::shared)
        val signature = desk.sign(decision.signingInput)
        val signed = decision.signed(signature, members)
        var lost = true
        val station = FakeStation { method, path, body ->
            assertEquals("$prefix/$id", path)
            when (method) {
                "POST" -> {
                    assertEquals(MobileManagerCoding.jcs(signed.json()), MobileManagerCoding.jcs(mapOf(
                        "body" to mapOf("request" to body!!.getJSONObject("body").getString("request"), "signer" to "desk",
                            "answer" to mapOf("action" to "approve", "opening" to decision.opening)), "sig" to body.getString("sig"))))
                    if (lost) 502 to "{}" else 200 to record(request, signed).toString()
                }
                else -> 200 to record(request, signed).toString()
            }
        }
        assertEquals(MobileManagerResolution.APPROVED, station.client.submit(decision, signature, members))
        assertEquals(listOf("POST", "GET"), station.calls.map { it.first })
        lost = false
        assertEquals(MobileManagerResolution.APPROVED, station.client.submit(decision, signature, members))

        val denied = FakeStation { method, _, _ ->
            if (method == "POST") 409 to """{"error":{"code":"manager_request_changed"}}"""
            else 200 to record(request, decision(request, phone, "deny")).toString()
        }
        assertEquals("another manager won", MobileManagerResolution.DENIED, denied.client.submit(decision, signature, members))

        for ((status, code, expected) in listOf(Triple(404, "manager_request_not_found", MobileManagerRequestFailure.NOT_FOUND),
            Triple(409, "manager_request_changed", MobileManagerRequestFailure.CHANGED),
            Triple(410, "manager_request_expired", MobileManagerRequestFailure.EXPIRED),
            Triple(429, "manager_request_limit", MobileManagerRequestFailure.LIMIT),
            Triple(400, "invalid_manager_request", MobileManagerRequestFailure.INVALID),
            Triple(400, "manager_clock_skew", MobileManagerRequestFailure.CLOCK),
            Triple(409, "device_enrollment_conflict", MobileManagerRequestFailure.UNAVAILABLE),
            Triple(500, "manager_request_not_found", MobileManagerRequestFailure.UNAVAILABLE))) {
            val failing = FakeStation { _, _, _ -> status to """{"error":{"code":"$code"}}""" }
            assertEquals("$status $code", expected, reason { runBlocking { failing.client.result(review, members) } })
        }
    }

    @Test fun seenIsSignedByTheManagersKeyAndClosedRequestsAreNotErrors() = runBlocking {
        val review = review()
        var status = 200
        val station = FakeStation { method, path, body ->
            assertEquals("POST", method)
            assertEquals("$prefix/$id/seen", path)
            val seen = body!!.getJSONObject("body")
            assertEquals(setOf("station", "account", "genesis", "request", "device", "at"), seen.keys().asSequence().toSet())
            assertEquals(review.envelope.digest, seen.getString("request"))
            assertEquals("desk", seen.getString("device"))
            assertEquals(now, seen.getLong("at"))
            val input = MobileManagerCoding.input(MobileManagerReports.SEEN_LABEL, mapOf("station" to seen.getString("station"),
                "account" to seen.getString("account"), "genesis" to seen.getString("genesis"), "request" to seen.getString("request"),
                "device" to seen.getString("device"), "at" to seen.getLong("at")))
            MobileManagerRequest.verify(PublicKeyData(KeyAlg.P256, desk.auth), body.getString("sig"), input)
            when (status) {
                200 -> 200 to """{"seen":$now}"""
                409 -> 409 to """{"error":{"code":"manager_request_changed"}}"""
                410 -> 410 to """{"error":{"code":"manager_request_expired"}}"""
                else -> 400 to """{"error":{"code":"manager_clock_skew"}}"""
            }
        }
        val sign = { input: ByteArray -> assertTrue(MobileManagerReports.isReportInput(input)); desk.sign(input) }
        station.client.seen(review, members, now, sign)
        status = 409
        station.client.seen(review, members, now, sign)
        status = 410
        station.client.seen(review, members, now, sign)
        status = 400
        assertEquals(MobileManagerRequestFailure.CLOCK, reason { runBlocking { station.client.seen(review, members, now, sign) } })
        assertEquals(4, station.calls.size)
        assertEquals("another key never leaves the device", MobileManagerRequestFailure.INVALID,
            reason { runBlocking { station.client.seen(review, members, now, phone::sign) } })
        assertEquals(4, station.calls.size)
    }

    private fun requestId(byte: Int) = MobileManagerCoding.text(ByteArray(32) { byte.toByte() })

    private fun listing(stationNow: Long, vararg ids: String) = MobileManagerCoding.jcs(mapOf("now" to stationNow,
        "requests" to ids.map { mapOf("id" to it, "notify" to mapOf("desktop" to created, "mobile" to created)) }))

    @Test fun oneBadRowHidesOnlyItselfAndIsLoggedWithoutNamesOrIds() = runBlocking {
        val good = envelope()
        val tamperedId = requestId(0x71)
        val unparseableId = requestId(0x72)
        val refusedId = requestId(0x73)
        val newerId = requestId(0x74)
        val tampered = envelope(body(id = tamperedId)).let { it.copy(body = it.body.copy(name = "Forged Name")) }
        val newer = envelope(body(id = newerId, head = "ef".repeat(32)))
        val station = FakeStation { _, path, _ ->
            when (path) {
                prefix -> 200 to listing(now, id, tamperedId, unparseableId, refusedId, newerId)
                "$prefix/$id" -> 200 to record(good, null).toString()
                "$prefix/$tamperedId" -> 200 to record(tampered, null).toString()
                "$prefix/$unparseableId" -> 200 to record(envelope(body(id = unparseableId)), null).put("routing", JSONObject()).toString()
                "$prefix/$refusedId" -> 400 to """{"error":{"code":"invalid_manager_request"}}"""
                "$prefix/$newerId" -> 200 to record(newer, null).toString()
                else -> throw AssertionError(path)
            }
        }
        val inbox = station.client.inbox(members, "desk") {}
        assertEquals(listOf(id), inbox.requests.map { it.id })
        assertTrue("a request made after the list moved asks for another read", inbox.behind)
        assertEquals(4, station.logs.size)
        for (line in station.logs) for (secret in listOf("Forged", "Hai", "tablet", tamperedId, unparseableId, refusedId, newerId)) {
            assertFalse(line, secret in line)
        }

        // Station failing on one row fails the inbox, so the cards already shown stay.
        for ((status, code, expected) in listOf(Triple(503, "unavailable", MobileManagerRequestFailure.UNAVAILABLE),
            Triple(429, "manager_request_limit", MobileManagerRequestFailure.LIMIT))) {
            val failing = FakeStation { _, path, _ ->
                if (path == prefix) 200 to listing(now, id, tamperedId) else status to """{"error":{"code":"$code"}}"""
            }
            assertEquals(code, expected, reason { runBlocking { failing.client.inbox(members, "desk") {} } })
        }
    }

    @Test fun requestTimesAreJudgedByTheListingsNowNotTheDeviceClock() {
        // `created` is in 2023, so this machine's clock is years past every expiry: only the listing's `now` counts.
        assertTrue(System.currentTimeMillis() > created + 300_000)
        fun at(stationNow: Long): FakeStation = FakeStation { _, path, _ ->
            if (path == prefix) 200 to listing(stationNow, id) else 200 to record(envelope(), null).toString()
        }
        val open = at(created + 299_999)
        runBlocking { open.client.inbox(members, "desk") {} }.let { inbox ->
            assertEquals(listOf(id), inbox.requests.map { it.id })
            assertFalse(inbox.recentlyExpired)
            assertEquals(created + 299_999, inbox.now)
        }
        runBlocking { at(created + 300_000).client.inbox(members, "desk") {} }.let { inbox ->
            assertTrue(inbox.requests.isEmpty())
            assertTrue(inbox.recentlyExpired)
        }
        val early = at(created - 1)
        assertTrue("created after Station's now", runBlocking { early.client.inbox(members, "desk") {} }.requests.isEmpty())
        assertEquals(listOf("Skipped a manager request: ${MobileManagerRequestFailure.REVIEW}"), early.logs)
    }

    @Test fun anInboxNamingAnotherHeadIsReadOnceMore() = runBlocking {
        var reads = 0
        val behind = MobileManagerInbox(now, emptyList(), false, emptyMap(), behind = true)
        assertSame(behind, MobileManagerRequestStation.latest { reads++; behind })
        assertEquals("once more, then what verifies is shown", 2, reads)
        reads = 0
        MobileManagerRequestStation.latest { reads++; inbox(now) }
        assertEquals(1, reads)
    }

    @Test fun aDueCardStaysUntilTheRequestClosesEvenAfterASeen() = runBlocking {
        val review = review()
        var reply = inbox(created + 60_000, review to MobileManagerSchedule(created, created + 60_000))
        var changes = 0
        val poller = MobileManagerRequestPoller({ reply }) { changes++ }
        poller.poll()
        assertEquals(listOf(review.id), poller.due.map { it.id })
        // Seen on a manager after it fell due: Station keeps `mobile`, and the phone keeps the card.
        reply = inbox(created + 90_000, review to MobileManagerSchedule(created, created + 60_000))
        poller.poll()
        assertEquals(listOf(review.id), poller.due.map { it.id })
        assertEquals(1, changes)
        reply = inbox(created + 95_000)
        poller.poll()
        assertTrue(poller.due.isEmpty())
    }

    @Test fun oneOwnerConfirmationCoversTheRoleEntryFor25SecondsAndItsSignatureFor30() = runBlocking {
        val confirmed = HostClock(created.toULong(), 5_000uL, "boot-1")
        fun at(ms: Long, boot: String = "boot-1") = HostClock((created + ms).toULong(), (5_000 + ms).toULong(), boot)
        var asked = 0
        suspend fun confirm(time: HostClock, reusing: HostClock? = confirmed, answer: Boolean = true) =
            MobileOwnerConfirmation.confirm(reusing, { time }) { asked++; answer }

        assertSame("the original confirmation, not the time it was reused", confirmed, confirm(at(24_999)))
        assertEquals(0, asked)
        assertEquals("26 s later the owner is asked again", at(26_000), confirm(at(26_000)))
        assertEquals(1, asked)
        assertEquals(at(25_000), confirm(at(25_000)))
        assertEquals(at(1_000, "boot-2"), confirm(at(1_000, "boot-2")))
        assertEquals(HostClock(created.toULong(), 4_000uL, "boot-1"), confirm(HostClock(created.toULong(), 4_000uL, "boot-1")))
        assertEquals(at(0), confirm(at(0), reusing = null))
        assertEquals(5, asked)
        assertEquals("confirmation_required", try { confirm(at(26_000), answer = false); "none" }
            catch (failure: MobileDeviceIdentityFailure) { failure.reason })

        assertTrue(MobileOwnerConfirmation.signable(confirmed, at(29_999)))
        assertFalse(MobileOwnerConfirmation.signable(confirmed, at(30_000)))
        assertFalse(MobileOwnerConfirmation.signable(confirmed, at(1_000, "boot-2")))
        assertFalse(MobileOwnerConfirmation.signable(confirmed, HostClock(created.toULong(), 4_999uL, "boot-1")))
    }

    @Test fun aPromotionKeepsEveryRoleTheMemberHolds() {
        val promotion = MobileManagerPromotion(genesis, head, "tablet", listOf("control", "view"))
        assertEquals(listOf("control", "manage", "view"), promotion.keeping(listOf("control", "view")))
        assertEquals(listOf("control", "custom", "manage", "view"),
            MobileManagerPromotion(genesis, head, "tablet", listOf("custom", "view")).keeping(listOf("custom", "view")))
        assertThrows("a role gained since the review", IllegalArgumentException::class.java) {
            MobileManagerPromotion(genesis, head, "tablet", listOf("view")).keeping(listOf("custom", "view"))
        }
        fun entry(vararg roles: String) = JSONObject().put("action", "set_roles").put("device_id", "tablet").put("roles", JSONArray(roles.toList()))
        assertTrue(promotion.matches(entry("control", "manage", "view"), true))
        assertFalse("a saved entry that drops control", promotion.matches(entry("manage", "view"), true))
    }

    @Test fun anAccessChangeSetsEveryRoleAtOnceAndNeverManage() {
        fun entry(vararg roles: String, device: String = "tablet") =
            JSONObject().put("action", "set_roles").put("device_id", device).put("roles", JSONArray(roles.toList()))
        fun row(vararg roles: String) = MobileTrustedDevice(genesis, head, "tablet", roles.toList())
        for (manager in listOf(row("control", "manage", "view"), row("manage", "view"))) {
            assertTrue(manager.matches(entry("view"), false))
            assertTrue(manager.matches(entry("control", "view"), true))
            assertFalse(manager.matches(entry("control", "view"), false))
            for (allow in listOf(true, false)) for (roles in listOf(arrayOf("control", "manage", "view"), arrayOf("manage", "view")))
                assertFalse("manage stays only by leaving the device alone", manager.matches(entry(*roles), allow))
        }
        assertTrue(row("control", "view").matches(entry("view"), false))
        assertTrue(row("view").matches(entry("control", "view"), true))
        assertFalse("nothing changes", row("control", "view").matches(entry("control", "view"), true))
        assertFalse("nothing changes", row("view").matches(entry("view"), false))
        assertFalse(row("control", "view").matches(entry("view", device = "laptop"), false))
    }

    private val pendingId = requestId(0x5a)
    private val pending = MobileManagerPendingPromotion(pendingId, "phone-a", "Ana's Phone")

    @Test fun aSavedApprovalFinishesOnlyAsItsOwnApprovedWinAtTheCurrentHead() {
        val request = envelope()
        val saved = MobileManagerPendingPromotion(id, "tablet", "Hai's Tablet")
        val approve = decision(request, desk, "approve", review().prepare(code, members, now, desk::shared).opening!!)
        fun judge(decision: MobileManagerSignedDecision?, list: MobileManagerList = members, promotion: MobileManagerPendingPromotion = saved) =
            promotion.judge(MobileManagerRecord(request, decision), station, list)
        assertEquals(MobileManagerPendingPromotion.State.APPROVED, judge(approve))
        assertEquals(MobileManagerPendingPromotion.State.OPEN, judge(null))
        assertEquals(MobileManagerPendingPromotion.State.LOST, judge(decision(request, phone, "deny")))
        assertEquals("the list moved", MobileManagerPendingPromotion.State.LOST, judge(approve, list(desk, phone, tablet, head = "ef".repeat(32))))
        assertEquals("saved for another device", MobileManagerPendingPromotion.State.LOST, judge(approve, promotion = saved.copy(device = "laptop")))
        assertEquals("saved under another name", MobileManagerPendingPromotion.State.LOST, judge(approve, promotion = saved.copy(name = "Other")))
        assertEquals(MobileManagerPendingPromotion.State.LOST, saved.judge(null, station, members))
        val promoted = Device("tablet", listOf("control", "manage", "view"))
        assertEquals(MobileManagerPendingPromotion.State.PROMOTED, saved.judge(null, station, list(desk, phone, promoted)))

        val state = JSONObject().put(MobileManagerPendingPromotion.KEY, pending.json())
        assertEquals(pending, MobileManagerPendingPromotion.saved(state))
        assertEquals("another request is blocked by the saved one", pending, MobileManagerPendingPromotion.blocking(state, id))
        assertNull(MobileManagerPendingPromotion.blocking(state, pendingId))
        assertNull(MobileManagerPendingPromotion.blocking(JSONObject(), id))
    }

    @Test fun anApprovalThatWonWithoutItsRoleIsFinishedOnlyByAnApprovingOwnerAtItsHead() {
        val review = review()
        val approved = MobileManagerResolution.APPROVED
        assertTrue("approving again publishes the role", review.owesRole(approved, approving = true, list = members))
        val promoted = list(desk, phone, Device("tablet", listOf("control", "manage", "view")))
        assertFalse("the list already names it a manager", review.owesRole(approved, approving = true, list = promoted))
        assertFalse(review.owesRole(approved, approving = false, list = promoted))
        assertFalse(review.owesRole(MobileManagerResolution.DENIED, approving = true, list = members))
        assertFalse(review.owesRole(MobileManagerResolution.CANCELLED, approving = false, list = members))
        fun unfinished(approving: Boolean, list: MobileManagerList) = try { review.owesRole(approved, approving, list); null }
            catch (failure: MobileManagerApprovalUnfinished) { failure }
        assertEquals("a denial never publishes the role", true, unfinished(false, members)?.denied)
        assertEquals("Hai's Tablet", unfinished(false, members)?.name)
        assertEquals("the list moved since the request", false, unfinished(true, list(desk, phone, tablet, head = "ef".repeat(32)))?.denied)
    }

    /** The reviewer and its dialogs, recording what the owner is shown. */
    private inner class Review(var choice: MobileManagerReviewFlow.Owed) : MobileManagerReviewFlow.Reviewer, MobileManagerReviewFlow.Ui {
        val events = mutableListOf<String>()
        var saved: MobileManagerOwed? = null
        var requests = listOf(review())
        var decisions = 0
        var remaining = -1L
        var answer: MobileManagerReviewFlow.Answer = MobileManagerReviewFlow.Answer.Approve(code)
        var outcome: (MobileManagerReview) -> MobileManagerResolution = { MobileManagerResolution.APPROVED }
        var handing: (String) -> MobileHandoffOutcome = { MobileHandoffOutcome.SENT }
        val handedOff = mutableListOf<String>()
        var fills = 0

        override suspend fun owed() = saved
        override suspend fun publish(promotion: MobileManagerPendingPromotion) { events += "publish ${promotion.device}"; saved = null }
        override suspend fun discard(promotion: MobileManagerPendingPromotion) { events += "discard ${promotion.device}"; saved = null }
        override suspend fun inbox() = MobileManagerInbox(now, requests, false, emptyMap())
        override suspend fun seen(review: MobileManagerReview) {}
        override suspend fun handOff(target: String): MobileHandoffOutcome { handedOff += target; return handing(target) }
        override suspend fun fillHandoffs() { fills++ }
        override suspend fun decide(review: MobileManagerReview, code: String?): MobileManagerResolution {
            decisions++
            return outcome(review).also { events += "decided ${review.target}"; requests = emptyList() }
        }

        override suspend fun ask(title: String, message: String, accept: String): Boolean { events += "ask $title"; return false }
        override suspend fun inform(title: String, message: String) { events += "$title: $message" }
        override suspend fun pick(pending: List<MobileManagerReview>): String? { events += "pick"; return null }
        override suspend fun enter(review: MobileManagerReview, notice: String?, remaining: Long): MobileManagerReviewFlow.Answer {
            events += "enter ${review.target}" + (notice?.let { " / $it" } ?: "")
            this.remaining = remaining
            return answer
        }
        override suspend fun owed(promotion: MobileManagerPendingPromotion): MobileManagerReviewFlow.Owed {
            events += "owed ${promotion.name} (${promotion.device})"
            return choice
        }

        suspend fun run() = MobileManagerReviewFlow(this, this, { true }, { 0L }).run(null)
    }

    /** Approving the tablet while an approval for Ana's Phone is still owed. */
    private fun blocked(choice: MobileManagerReviewFlow.Owed) = Review(choice).apply {
        var first = true
        outcome = {
            if (first) {
                first = false
                saved = MobileManagerOwed(pending, approved = true)
                throw MobileManagerPromotionPending(pending)
            }
            MobileManagerResolution.APPROVED
        }
    }

    @Test fun aStaleApprovalIsShownByItsOwnDeviceAndFinishedBeforeTheNextRequest() = runBlocking {
        val review = blocked(MobileManagerReviewFlow.Owed.PUBLISH)
        review.run()
        assertEquals(listOf("enter tablet", "owed Ana's Phone (phone-a)", "publish phone-a"), review.events.take(3))
        assertEquals("Manager added: Ana's Phone takes the account keys by itself while Astation is open on it.", review.events[3])
        assertEquals(listOf("enter tablet / Enter the code again to approve Hai's Tablet.", "decided tablet"), review.events.subList(4, 6))
        assertEquals("Manager added: Hai's Tablet takes the account keys by itself while Astation is open on it.", review.events[6])
        assertEquals(listOf("phone-a", "tablet"), review.handedOff)
        assertEquals(2, review.decisions)
        assertFalse("the tablet is never reported approved before its own decision",
            review.events.take(5).any { "Hai's Tablet" in it && "Manager added" in it })
        assertEquals("Station's clock", created + 300_000 - now, review.remaining)
    }

    @Test fun aStaleApprovalCanBeDiscardedBeforeTheNextRequest() = runBlocking {
        val review = blocked(MobileManagerReviewFlow.Owed.DISCARD)
        review.run()
        assertEquals(listOf("enter tablet", "owed Ana's Phone (phone-a)", "discard phone-a",
            "Approval discarded: On Ana's Phone, request manager access again.",
            "enter tablet / Enter the code again to approve Hai's Tablet.", "decided tablet"), review.events.take(6))
    }

    @Test fun aStaleApprovalLeftOwedKeepsTheNextRequestUndecided() = runBlocking {
        val review = blocked(MobileManagerReviewFlow.Owed.BACK)
        review.run()
        assertEquals(listOf("enter tablet", "owed Ana's Phone (phone-a)", "pick"), review.events)
        assertEquals(1, review.decisions)
    }

    @Test fun anApprovalOwedAtOpeningIsSettledFirstAndALostOneIsNamed() = runBlocking {
        val owed = Review(MobileManagerReviewFlow.Owed.PUBLISH).apply { saved = MobileManagerOwed(pending, approved = true); requests = emptyList() }
        owed.run()
        assertEquals("owed Ana's Phone (phone-a)", owed.events.first())
        assertEquals("publish phone-a", owed.events[1])
        val lost = Review(MobileManagerReviewFlow.Owed.PUBLISH).apply { saved = MobileManagerOwed(pending, approved = false); requests = emptyList() }
        lost.run()
        assertEquals(listOf("Manager setup: The approval for Ana's Phone (phone-a) couldn't be finished. On that device, " +
            "request manager access again.", "ask No pending requests"), lost.events)
    }

    @Test fun onlyADeviceTheListNamesAManagerIsReportedAdded() = runBlocking {
        val deny = MobileManagerReviewFlow.Answer.Deny
        val already = Review(MobileManagerReviewFlow.Owed.BACK).apply { answer = deny }
        already.run()
        assertEquals(listOf("enter tablet", "decided tablet",
            "Already a manager: Hai's Tablet is already a manager of this account, so it wasn't denied.",
            "ask No pending requests"), already.events)
        fun unfinished(denied: Boolean) = Review(MobileManagerReviewFlow.Owed.BACK).apply {
            if (denied) answer = deny
            outcome = { requests = emptyList(); throw MobileManagerApprovalUnfinished(it.name, denied) }
        }
        val lost = unfinished(denied = true).apply { run() }
        assertEquals(listOf("enter tablet", "Already approved: Hai's Tablet was already approved, so it wasn't denied. It " +
            "can't manage this account until its manager access is added.", "ask No pending requests"), lost.events)
        val moved = unfinished(denied = false).apply { run() }
        assertEquals(listOf("enter tablet", "Manager setup: The approval for Hai's Tablet (tablet) couldn't be finished, so it " +
            "can't manage this account yet. On that device, request manager access again.", "ask No pending requests"), moved.events)
    }

    @Test fun anApprovalHandsOffTheKeysAndSaysWhenItCouldNot() = runBlocking {
        val sent = Review(MobileManagerReviewFlow.Owed.BACK).apply { handing = { MobileHandoffOutcome.PRESENT } }
        sent.run()
        assertEquals(1, sent.fills)
        assertEquals(listOf("enter tablet", "decided tablet",
            "Manager added: Hai's Tablet takes the account keys by itself while Astation is open on it.", "ask No pending requests"), sent.events)
        val missing = Review(MobileManagerReviewFlow.Owed.BACK).apply { handing = { MobileHandoffOutcome.NO_KEYS } }
        missing.run()
        assertEquals("Manager added: Hai's Tablet is now a manager, but this phone doesn't hold the current account keys. " +
            "Open Review Manager Requests on another manager to send them.", missing.events[2])
        val failed = Review(MobileManagerReviewFlow.Owed.BACK).apply {
            handing = { throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE) }
        }
        failed.run()
        assertEquals("Manager added: Hai's Tablet is now a manager, but its account keys weren't sent. Open Review Manager " +
            "Requests again to send them.", failed.events[2])
        val denied = Review(MobileManagerReviewFlow.Owed.BACK).apply {
            answer = MobileManagerReviewFlow.Answer.Deny
            outcome = { MobileManagerResolution.DENIED }
        }
        denied.run()
        assertEquals("a denial hands nothing off", emptyList<String>(), denied.handedOff)
    }

    @Test fun aFailedGapFillStillOpensTheRequests() = runBlocking {
        val dialogs = Review(MobileManagerReviewFlow.Owed.BACK)
        val failing = object : MobileManagerReviewFlow.Reviewer by dialogs {
            override suspend fun fillHandoffs() { dialogs.events += "fill"; throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE) }
        }
        MobileManagerReviewFlow(failing, dialogs, { true }, { 0L }).run(null)
        assertEquals(listOf("fill", "enter tablet", "decided tablet"), dialogs.events.take(3))
    }

    @Test fun theReviewerTimesCodesByStationsClock() = runBlocking {
        val dialogs = Review(MobileManagerReviewFlow.Owed.BACK)
        val expired = object : MobileManagerReviewFlow.Reviewer by dialogs {
            override suspend fun inbox() = MobileManagerInbox(created + 300_000, dialogs.requests, false, emptyMap())
        }
        MobileManagerReviewFlow(expired, dialogs, { true }, { 0L }).run(null)
        assertEquals(listOf("ask Request expired"), dialogs.events)
    }
}

package build.agora.astation_mobile

import com.google.crypto.tink.subtle.X25519
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

class MobileManagerOffersTest {
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }
    private fun sha256(bytes: ByteArray) = hex(MessageDigest.getInstance("SHA-256").digest(bytes))
    private val genesis = "ab".repeat(32)
    private val head = "cd".repeat(32)
    private val station = "https://station.test"
    private val order = BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)
    private val created = 1_700_000_000_000L
    private val now = created + 1_000
    private val id = MobileManagerCoding.text(ByteArray(32) { 7 })

    /** relay-server's manager_offers_tests.rs pins the same digests. */
    @Test fun offerAndAnswerSigningInputsMatchTheSharedVector() {
        val offer = MobileManagerOfferBody(station, "account-test", genesis, head, id, "desk", "tablet", "Truck", created, created + 300_000)
        assertEquals("167ad1f9ef029fcd144a61434c38710dd7ad30f358d92d8be2477574c4e8ee1a", offer.digest)
        assertEquals(offer.digest, sha256(offer.signingInput))
        val answer = MobileManagerOfferDecision("ef".repeat(32), "tablet", "accept", "")
        assertEquals("5b2693e54e7ba687a288e2a7e2114609027a0150efb4978029aa55396c60fe88", sha256(answer.signingInput))
        // Offers and their answers are signed under their own labels, never a request's or a report's.
        assertFalse(MobileManagerReports.isReportInput(offer.signingInput))
        assertFalse(MobileManagerReports.isReportInput(answer.signingInput))
    }

    private class Device(val id: String, roles: List<String>, status: MemberStatusKind = MemberStatusKind.ACTIVE) {
        val signing: KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val auth: ByteArray = (signing.public as ECPublicKey).w.let { byteArrayOf(4) + fixed(it.affineX) + fixed(it.affineY) }
        val info = MemberInfo(id, "native", roles, status, null, PublicKeyData(KeyAlg.P256, auth),
            PublicKeyData(KeyAlg.X25519, X25519.publicFromPrivate(X25519.generatePrivateKey())), null, null, "{}")

        fun sign(input: ByteArray): ByteArray = MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run {
            initSign(signing.private); update(input); sign()
        })

        companion object {
            fun fixed(value: BigInteger) = value.toByteArray().let {
                if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
            }
        }
    }

    private val desk = Device("desk", listOf("control", "manage", "view"))
    private val phone = Device("phone", listOf("manage", "view"))
    private val tablet = Device("tablet", listOf("control", "view"))
    private val laptop = Device("laptop", listOf("view"))

    private fun list(vararg devices: Device, head: String = this.head, frozen: Boolean = false) =
        MobileManagerList("account-test", genesis, head, frozen, devices.map { it.info })

    private val members = list(desk, phone, tablet, laptop)

    private fun body(manager: Device = desk, target: String = "tablet", name: String = "Truck", created: Long = this.created,
        expires: Long = created + 300_000, station: String = this.station, account: String = "account-test",
        genesis: String = this.genesis, head: String = this.head, id: String = this.id) =
        MobileManagerOfferBody(station, account, genesis, head, id, manager.id, target, name, created, expires)

    private fun offer(body: MobileManagerOfferBody = body(), signer: Device = desk) =
        MobileManagerOfferEnvelope(body, MobileManagerCoding.text(MobileManagerRequest.normalize(signer.sign(body.signingInput))))

    private fun review(offer: MobileManagerOfferEnvelope = offer(), device: String = "tablet", list: MobileManagerList = members,
        at: Long = now, station: String = this.station) = MobileManagerOfferReview.verify(offer, station, device, list, at)

    private fun reason(block: () -> Unit): String = try { block(); "none" } catch (failure: MobileManagerRequestFailure) { failure.reason }

    private fun answer(offer: MobileManagerOfferEnvelope, signer: Device, action: String): MobileManagerOfferDecision {
        val unsigned = MobileManagerOfferDecision(offer.digest, signer.id, action, "")
        return unsigned.copy(sig = MobileManagerCoding.text(MobileManagerRequest.normalize(signer.sign(unsigned.signingInput))))
    }

    @Test fun aVerifiedOfferShowsItsManagerAndDeadline() {
        val review = review()
        assertEquals("Truck", review.name)
        assertEquals("desk", review.manager)
        assertEquals(created + 300_000, review.expires)
        assertEquals("Truck offers to make this phone a manager of your account.",
            MobileManagerOfferState.message(MobileManagerOfferState.Open(review, now)))
    }

    @Test fun verificationRefusesOffersNotMadeForThisDeviceListAndStation() {
        val good = offer()
        assertEquals("none", reason { review(good) })
        for ((label, refused) in listOf(
            "station" to { review(offer(body(station = "https://other.test"))) },
            "selected station" to { review(good, station = "https://other.test") },
            "account" to { review(offer(body(account = "account-other"))) },
            "genesis" to { review(offer(body(genesis = "ef".repeat(32)))) },
            "head" to { review(good, list = list(desk, phone, tablet, laptop, head = "ef".repeat(32))) },
            "frozen" to { review(good, list = list(desk, phone, tablet, laptop, frozen = true)) },
            "another device" to { review(offer(body(target = "laptop"))) },
            "read by another device" to { review(good, device = "laptop") },
            "signed by a viewer" to { review(offer(body(manager = laptop), signer = laptop)) },
            "made in the future" to { review(offer(body(created = now + 1))) },
            "lifetime" to { review(offer(body(expires = created + 300_001))) },
            "no lifetime" to { review(offer(body(expires = created))) },
            "id" to { review(offer(body(id = MobileManagerCoding.text(ByteArray(31))))) },
        )) assertEquals(label, MobileManagerRequestFailure.REVIEW, reason { refused() })
        val promoted = Device("tablet", listOf("control", "manage", "view"))
        assertEquals("a manager already", MobileManagerRequestFailure.REVIEW, reason { review(good, list = list(desk, phone, promoted)) })
        val removed = Device("desk", listOf("control", "manage", "view"), MemberStatusKind.REMOVED)
        assertEquals("a removed manager", MobileManagerRequestFailure.REVIEW, reason { review(good, list = list(removed, phone, tablet)) })
        assertEquals("expired by Station's clock", MobileManagerRequestFailure.EXPIRED, reason { review(at = created + 300_000) })
        assertEquals("none", reason { review(at = created + 299_999) })
    }

    @Test fun onlyTheNamedManagersSignatureOverTheExactOfferVerifies() {
        val good = offer()
        val raw = MobileManagerCoding.bytes(good.sig, 64)!!
        val tampered = raw.copyOf().also { it[10] = (it[10].toInt() xor 1).toByte() }
        val s = BigInteger(1, raw.copyOfRange(32, 64))
        val high = raw.copyOfRange(0, 32) + Device.fixed(order - s)
        assertEquals(MobileManagerRequestFailure.INVALID, reason { review(good.copy(sig = MobileManagerCoding.text(tampered))) })
        assertEquals("high S", MobileManagerRequestFailure.INVALID, reason { review(good.copy(sig = MobileManagerCoding.text(high))) })
        assertEquals("another manager's key", MobileManagerRequestFailure.INVALID, reason { review(offer(signer = phone)) })
        assertEquals("changed name", MobileManagerRequestFailure.INVALID, reason { review(good.copy(body = good.body.copy(name = "Genie"))) })
        for (name in listOf("", " Truck", "Tru​ck", "x".repeat(81))) {
            assertEquals(name, MobileManagerRequestFailure.INVALID, reason { review(offer(body(name = name))) })
        }
    }

    @Test fun anAnswerNamesTheOfferAndIsSignedByThisDevice() {
        val review = review()
        val draft = review.prepare(accept = true, station, members, now)
        val expected = MobileManagerCoding.input(MobileManagerOffer.DECISION_LABEL,
            mapOf("offer" to review.envelope.digest, "signer" to "tablet", "answer" to mapOf("action" to "accept")))
        assertArrayEquals(expected, draft.signingInput)
        // A high-S signature is normalized before it leaves the device, and checked against this device's listed key.
        val raw = tablet.sign(draft.signingInput)
        val s = BigInteger(1, raw.copyOfRange(32, 64))
        val high = raw.copyOfRange(0, 32) + Device.fixed(if (s > order.shiftRight(1)) s else order - s)
        val signed = draft.signed(high, members)
        assertEquals(MobileManagerCoding.text(MobileManagerRequest.normalize(raw)), signed.sig)
        assertEquals(MobileManagerRequestFailure.INVALID, reason { draft.signed(laptop.sign(draft.signingInput), members) })
        assertEquals("decline", review.prepare(accept = false, station, members, now).action)
        // The offer is checked again when answering.
        assertEquals(MobileManagerRequestFailure.EXPIRED, reason { review.prepare(true, station, members, created + 300_000) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason {
            review.prepare(true, station, list(desk, phone, tablet, laptop, head = "ef".repeat(32)), now)
        })
    }

    @Test fun theWinningAnswerResolvesTheOffer() {
        val o = offer()
        fun resolve(decision: MobileManagerOfferDecision?) = MobileManagerOfferRecord(o, decision).resolution(members)
        assertNull(resolve(null))
        assertEquals(MobileManagerOfferOutcome.ACCEPTED, resolve(answer(o, tablet, "accept")))
        assertEquals(MobileManagerOfferOutcome.DECLINED, resolve(answer(o, tablet, "decline")))
        assertEquals(MobileManagerOfferOutcome.WITHDRAWN, resolve(answer(o, phone, "cancel")))
        assertEquals(MobileManagerOfferOutcome.WITHDRAWN, resolve(answer(o, desk, "cancel")))
        for ((label, refused) in listOf(
            "another device accepts" to answer(o, laptop, "accept"),
            "a manager accepts for it" to answer(o, desk, "accept"),
            "the device cancels" to answer(o, tablet, "cancel"),
            "a viewer cancels" to answer(o, laptop, "cancel"),
            "always allow" to answer(o, tablet, "always_allow"),
            "another offer" to answer(offer(body(id = MobileManagerCoding.text(ByteArray(32) { 9 }))), tablet, "accept"),
            "forged signature" to answer(o, tablet, "accept").copy(sig = answer(o, laptop, "accept").sig),
        )) assertEquals(label, MobileManagerRequestFailure.INVALID, reason { resolve(refused) })
    }

    @Test fun recordsAndSavedAnswersRoundTripStrictly() {
        val o = offer()
        val decision = answer(o, tablet, "accept")
        val record = JSONObject(MobileManagerCoding.jcs(mapOf("offer" to o.json(), "decision" to decision.json())))
        val parsed = MobileManagerOfferRecord.parse(record)
        assertEquals(o, parsed.offer)
        assertEquals(decision, parsed.decision)
        assertNull(MobileManagerOfferRecord.parse(JSONObject().put("offer", JSONObject(MobileManagerCoding.jcs(o.json())))
            .put("decision", JSONObject.NULL)).decision)
        assertThrows(MobileManagerRequestFailure::class.java) { MobileManagerOfferRecord.parse(JSONObject(record.toString()).put("extra", 1)) }
        val extra = JSONObject(MobileManagerCoding.jcs(decision.json())).also { it.getJSONObject("body").getJSONObject("answer").put("opening", "x") }
        assertThrows(MobileManagerRequestFailure::class.java) { MobileManagerOfferDecision.parse(extra) }
        val saved = MobileManagerOfferAnswer(o, decision)
        assertEquals(saved, MobileManagerOfferAnswer.saved(JSONObject().put(MobileManagerOffer.KEY, saved.json())))
        assertNull(MobileManagerOfferAnswer.saved(JSONObject()))
    }

    @Test fun aSavedAnswerIsJudgedAgainstTheListAndStation() {
        val o = offer()
        val accepted = MobileManagerOfferAnswer(o, answer(o, tablet, "accept"))
        val record = MobileManagerOfferRecord(o, accepted.decision)
        val moved = list(desk, phone, tablet, laptop, head = "ef".repeat(32))
        fun judge(record: MobileManagerOfferRecord?, closed: String? = null, list: MobileManagerList = members) =
            MobileManagerOfferState.judge(accepted, record, closed, list, "tablet")
        assertEquals("Accepted. Waiting for Truck to finish. Keep Astation open there.",
            MobileManagerOfferState.message(judge(record)))
        // The role entry follows the offer's head; another head without the role ends it.
        assertSame(MobileManagerOfferState.Changed, judge(record, list = moved))
        val manager = MobileManagerList("account-test", genesis, "ef".repeat(32), false,
            listOf(desk.info, phone.info, tablet.info.copy(roles = listOf("control", "manage", "view"))))
        assertSame(MobileManagerOfferState.Manager, judge(record, list = manager))
        assertSame(MobileManagerOfferState.Manager, judge(null, MobileManagerRequestFailure.NOT_FOUND, manager))
        assertSame(MobileManagerOfferState.Expired, judge(null, MobileManagerRequestFailure.EXPIRED))
        assertSame(MobileManagerOfferState.Expired, judge(null, MobileManagerRequestFailure.NOT_FOUND))
        assertSame(MobileManagerOfferState.Changed, judge(null, MobileManagerRequestFailure.NOT_FOUND, moved))
        assertSame(MobileManagerOfferState.Changed, judge(null, MobileManagerRequestFailure.CHANGED))
        assertSame(MobileManagerOfferState.Declined, judge(MobileManagerOfferRecord(o, answer(o, tablet, "decline"))))
        val cancelled = MobileManagerOfferRecord(o, answer(o, desk, "cancel"))
        assertSame(MobileManagerOfferState.Withdrawn, judge(cancelled))
        // The cancelling manager has since been removed: the moved list ends the offer rather than failing for good.
        val removed = desk.info.copy(status = MemberStatusKind.REMOVED)
        val after = MobileManagerList("account-test", genesis, "ef".repeat(32), false, listOf(removed, phone.info, tablet.info))
        assertSame(MobileManagerOfferState.Changed, judge(cancelled, list = after))
        assertEquals(MobileManagerRequestFailure.INVALID, reason { judge(MobileManagerOfferRecord(o, answer(o, laptop, "cancel"))) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { judge(MobileManagerOfferRecord(offer(body(name = "Genie")), null)) })
        for ((state, text) in listOf(
            MobileManagerOfferState.None to "No manager offers. Ask a manager to offer this phone manager access.",
            MobileManagerOfferState.Declined to "You declined the offer.",
            MobileManagerOfferState.Withdrawn to "The offer was withdrawn.",
            MobileManagerOfferState.Expired to "The offer expired. Ask for a new one.",
            MobileManagerOfferState.Changed to "The device list changed. Ask for a new offer.",
            MobileManagerOfferState.Manager to "This phone is now a manager.",
        )) assertEquals(text, MobileManagerOfferState.message(state))
    }

    private class FakeStation(val reply: (String, String, JSONObject?) -> Pair<Int, JSONObject>) {
        val calls = mutableListOf<String>()
        val logs = mutableListOf<String>()
        val client = MobileManagerOfferStation("https://station.test", { logs += it }) { method, path, body ->
            calls += "$method $path"
            reply(method, path, body)
        }
    }

    private fun error(code: String) = JSONObject().put("error", JSONObject().put("code", code))

    @Test fun theListingShowsOnlyAVerifiedOfferToThisDevice() = runBlocking {
        val good = offer()
        val other = offer(body(target = "laptop", id = MobileManagerCoding.text(ByteArray(32) { 3 })))
        val forged = offer(body(id = MobileManagerCoding.text(ByteArray(32) { 4 })), signer = laptop)
        val rows = JSONArray().put(JSONObject("{}")).put(JSONObject(MobileManagerCoding.jcs(forged.json())))
            .put(JSONObject(MobileManagerCoding.jcs(other.json()))).put(JSONObject(MobileManagerCoding.jcs(good.json())))
        val station = FakeStation { _, _, _ -> 200 to JSONObject().put("now", now).put("offers", rows) }
        val open = station.client.open(members, "tablet") {}
        assertEquals(review(good), open?.review)
        assertEquals(now, open?.now)
        assertEquals(listOf("GET /api/remote/v1/logs/$genesis/manager-offers"), station.calls)
        // Two bad rows were skipped by reason only; the offer to another device wasn't judged here.
        assertEquals(listOf("Skipped a manager offer: invalid", "Skipped a manager offer: invalid"), station.logs)
        val empty = FakeStation { _, _, _ -> 200 to JSONObject().put("now", now).put("offers", JSONArray()) }
        assertNull(empty.client.open(members, "tablet") {})
        val down = FakeStation { _, _, _ -> 503 to error("recovery_storage_unavailable") }
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, reason { runBlocking { down.client.open(members, "tablet") {} } })
    }

    @Test fun aLostReplyIsReadBackAndAnotherAnswerThatWonIsReported() = runBlocking {
        val o = offer()
        val mine = MobileManagerOfferAnswer(o, answer(o, tablet, "accept"))
        fun receipt(decision: MobileManagerOfferDecision?) =
            JSONObject(MobileManagerCoding.jcs(mapOf("offer" to o.json(), "decision" to decision?.json())))
        val path = "/api/remote/v1/logs/$genesis/manager-offers/$id"
        // The POST committed but its reply was lost.
        var posted: JSONObject? = null
        val lost = FakeStation { method, _, body ->
            if (method == "POST") { posted = body; throw java.io.IOException("reset") }
            200 to receipt(mine.decision)
        }
        assertEquals(mine.decision, lost.client.send(mine).decision)
        assertEquals(listOf("POST $path", "GET $path"), lost.calls)
        assertEquals(mine.decision, MobileManagerOfferDecision.parse(posted!!))
        // A manager withdrew it first.
        val cancel = answer(o, desk, "cancel")
        val withdrawn = FakeStation { method, _, _ -> if (method == "POST") 409 to error("manager_offer_changed") else 200 to receipt(cancel) }
        val record = withdrawn.client.send(mine)
        assertEquals(MobileManagerOfferOutcome.WITHDRAWN, record.resolution(members))
        // Expired before the answer arrived: the failure says so.
        val expired = FakeStation { _, _, _ -> 410 to error("manager_offer_expired") }
        assertEquals(MobileManagerRequestFailure.EXPIRED, reason { runBlocking { expired.client.send(mine) } })
        val gone = FakeStation { _, _, _ -> 404 to error("manager_offer_not_found") }
        assertEquals(MobileManagerRequestFailure.NOT_FOUND, reason { runBlocking { gone.client.record(genesis, id) } })
        val bad = FakeStation { _, _, _ -> 400 to error("invalid_manager_offer") }
        assertEquals(MobileManagerRequestFailure.INVALID, reason { runBlocking { bad.client.record(genesis, id) } })
        val foreign = MobileManagerOfferAnswer(offer(body(station = "https://other.test")), mine.decision)
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { runBlocking { lost.client.send(foreign) } })
    }

    /** A null state is a failed check. */
    private inner class Flow(var states: MutableList<MobileManagerOfferState?>) : MobileManagerOfferFlow.Target, MobileManagerOfferFlow.Ui {
        val shown = mutableListOf<String>()
        val prompts = mutableListOf<String>()
        val answers = mutableListOf<Boolean>()
        var choices = mutableListOf(MobileManagerOfferFlow.Choice.ACCEPT)
        var answerWith: () -> MobileManagerOfferState = { MobileManagerOfferState.Accepted("Truck") }
        var clock = 0L
        var stalls = false
        var waits = 0
        var closeWaiting = false
        var closedDuringCheck = false
        var onStatus: () -> Unit = {}

        override suspend fun status(): MobileManagerOfferState {
            onStatus()
            return states.removeAt(0) ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        }
        override suspend fun answer(review: MobileManagerOfferReview, accept: Boolean, now: Long): MobileManagerOfferState {
            answers += accept
            return answerWith()
        }
        override suspend fun show(message: String, again: Boolean): Boolean {
            shown += message
            prompts += message
            return again && states.isNotEmpty()
        }
        override suspend fun waiting(message: String): Boolean {
            shown += message
            waits++
            return !closeWaiting && states.isNotEmpty()
        }
        override fun waitingClosed() = closedDuringCheck
        override suspend fun offer(message: String, review: MobileManagerOfferReview, remaining: Long): MobileManagerOfferFlow.Choice {
            shown += message
            if (stalls) delay(remaining + 1_000)
            return choices.removeAt(0)
        }
        suspend fun run() = MobileManagerOfferFlow(this, this) { clock }.run()
    }

    @Test fun acceptingAnOfferWaitsForTheManagerThenContinuesIntoSetup() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val flow = Flow(mutableListOf(open, MobileManagerOfferState.Manager))
        assertTrue(flow.run())
        assertEquals(listOf(true), flow.answers)
        assertEquals(listOf("Truck offers to make this phone a manager of your account.",
            "Accepted. Waiting for Truck to finish. Keep Astation open there."), flow.shown)
    }

    @Test fun anUnconfirmedAcceptanceShowsTheOfferAgainAndADeclineNeedsNoPrompt() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val flow = Flow(mutableListOf(open, open))
        flow.choices = mutableListOf(MobileManagerOfferFlow.Choice.ACCEPT, MobileManagerOfferFlow.Choice.DECLINE)
        var first = true
        flow.answerWith = {
            if (first) { first = false; throw MobileDeviceIdentityFailure("confirmation_required") }
            MobileManagerOfferState.Declined
        }
        assertFalse(flow.run())
        assertEquals(listOf(true, false), flow.answers)
        assertEquals("You declined the offer.", flow.shown.last())
    }

    @Test fun anOfferLeftOpenPastItsDeadlineShowsAsExpired() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), created + 299_990)
        val flow = Flow(mutableListOf(open))
        flow.stalls = true
        flow.run()
        assertTrue(flow.answers.isEmpty())
        assertEquals("The offer expired. Ask for a new one.", flow.shown.last())
    }

    @Test fun anAnswerThatFailsSaysSoAndLostListsCanBeRetried() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val flow = Flow(mutableListOf(open))
        flow.answerWith = { throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE) }
        flow.run()
        assertEquals(MobileManagerOfferFlow.NOT_SENT, flow.shown.last())
        val changed = Flow(mutableListOf(open))
        changed.answerWith = { throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED) }
        changed.run()
        assertEquals("The device list changed. Ask for a new offer.", changed.shown.last())
    }

    @Test fun anAcceptedOfferChecksAgainOnItsOwnUntilTheRoleArrives() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val accepted = MobileManagerOfferState.Accepted("Truck")
        // A failed check while waiting keeps waiting rather than asking to check again.
        val flow = Flow(mutableListOf(open, accepted, null, accepted, MobileManagerOfferState.Manager))
        assertTrue(flow.run())
        assertEquals(4, flow.waits)
        assertTrue(flow.prompts.isEmpty())
        assertEquals(listOf("Truck offers to make this phone a manager of your account.") +
            List(4) { "Accepted. Waiting for Truck to finish. Keep Astation open there." }, flow.shown)
    }

    @Test fun closingWhileACheckRunsIgnoresWhatItFinds() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val accepted = MobileManagerOfferState.Accepted("Truck")
        for (found in listOf(MobileManagerOfferState.Manager, MobileManagerOfferState.Expired)) {
            val flow = Flow(mutableListOf(open, accepted, found))
            var checks = 0
            flow.onStatus = { if (++checks == 3) flow.closedDuringCheck = true }
            assertFalse(flow.run())
            assertTrue(flow.prompts.isEmpty())
            assertEquals(2, flow.waits)
        }
    }

    @Test fun closingWhileWaitingOrAnOfferEndingStopsTheChecks() = runBlocking {
        val open = MobileManagerOfferState.Open(review(), now)
        val closed = Flow(mutableListOf(open, MobileManagerOfferState.Manager))
        closed.closeWaiting = true
        assertFalse(closed.run())
        assertEquals(1, closed.waits)
        val ended = Flow(mutableListOf(open, MobileManagerOfferState.Changed))
        assertFalse(ended.run())
        assertEquals(1, ended.waits)
        assertEquals("The device list changed. Ask for a new offer.", ended.prompts.single())
    }

    /** Station's manager-offer routes for the offering manager: the first valid answer wins. */
    private inner class MadeStation {
        var stored: MobileManagerOfferRecord? = null
        var expired = false
        var changed = false
        var down = false
        var requestOpen = false
        val calls = mutableListOf<String>()
        val posted = mutableListOf<MobileManagerOfferDecision>()
        val client = MobileManagerOfferStation(station, {}) { method, _, body -> handle(method, body) }

        private fun handle(method: String, body: JSONObject?): Pair<Int, JSONObject> {
            calls += method
            if (down) return 503 to error("recovery_storage_unavailable")
            val record = stored
            when (method) {
                "PUT" -> if (requestOpen) return 409 to error("manager_request_open")
                    else if (record == null) stored = MobileManagerOfferRecord(MobileManagerOfferEnvelope.parse(body!!), null)
                "POST" -> {
                    record ?: return 404 to error("manager_offer_not_found")
                    val decision = MobileManagerOfferDecision.parse(body!!).also { posted += it }
                    when {
                        record.decision != null -> if (record.decision != decision) return 409 to error("manager_offer_changed")
                        expired -> return 410 to error("manager_offer_expired")
                        changed -> return 409 to error("manager_offer_changed")
                        else -> stored = MobileManagerOfferRecord(record.offer, decision)
                    }
                }
                else -> {
                    record ?: return 404 to error("manager_offer_not_found")
                    if (record.decision == null && expired) return 410 to error("manager_offer_expired")
                    if (record.decision == null && changed) return 409 to error("manager_offer_changed")
                }
            }
            val now = requireNotNull(stored)
            return 200 to JSONObject(MobileManagerCoding.jcs(mapOf("offer" to now.offer.json(), "decision" to now.decision?.json())))
        }

        fun answer(action: String, signer: Device = tablet) {
            val record = requireNotNull(stored)
            stored = MobileManagerOfferRecord(record.offer, answer(record.offer, signer, action))
        }
    }

    /** The phone's offer to the tablet, with a stand-in for its signed role entry (the native SDK signs the real one). */
    private val made = MobileManagerOfferMade(offer(body(manager = phone, name = "Pixel")), "{}", "ee".repeat(32), 8)
    private val promoted = MobileManagerList("account-test", genesis, "ef".repeat(32), false,
        listOf(desk.info, phone.info, tablet.info.copy(roles = listOf("control", "manage", "view")), laptop.info))

    private inner class Settling(var journal: MobileManagerOfferMade? = made, val station: MadeStation = MadeStation()) {
        val appended = mutableListOf<MobileManagerOfferMade>()
        var after = promoted
        var saves = 0

        suspend fun settle(withdraw: Boolean = false, list: MobileManagerList = members, at: Long = now) =
            MobileManagerOfferMaking.settle(requireNotNull(journal), list, station.client, "phone", withdraw, at,
                cancel = { phone.sign(it.signingInput) }, save = { saves++; journal = it },
                append = { appended += it; after })
    }

    private fun progress(state: MobileManagerOfferProgress.State, expires: Long? = null) =
        MobileManagerOfferProgress(state, "tablet", expires)

    @Test fun anOfferWaitsThenItsRoleIsSentOnlyAfterTheDeviceAccepts() = runBlocking {
        val run = Settling()
        run.station.client.create(made.offer)
        assertEquals(progress(MobileManagerOfferProgress.State.WAITING, made.offer.body.expires), run.settle())
        assertTrue(run.appended.isEmpty())
        assertEquals(made, run.journal)
        assertEquals(0, run.saves)
        run.station.answer("accept")
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), run.settle())
        assertEquals(listOf(made.copy(accepted = true)), run.appended)
        assertEquals("kept until the new manager's handoff is answered", made.copy(accepted = true), run.journal)
        assertEquals(mapOf("state" to "added", "device" to "tablet"), progress(MobileManagerOfferProgress.State.ADDED).presentation())
    }

    /** Review fix (#384, Codex): an app killed before the handoff still has the offer, so checking it sends the keys. */
    @Test fun anAddedManagersOfferStaysUntilItsHandoffIsAnswered() = runBlocking {
        val run = Settling(made.copy(accepted = true))
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), run.settle(list = promoted))
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), run.settle(list = promoted))
        assertTrue("nothing is sent again", run.appended.isEmpty())
        assertTrue(run.station.calls.isEmpty())
        assertEquals(made.copy(accepted = true), run.journal)
        assertTrue(MobileManagerOfferMaking.finishes(run.journal, "tablet"))
        assertFalse("another device's offer", MobileManagerOfferMaking.finishes(run.journal, "laptop"))
        assertFalse("an open offer isn't finished by a handoff", MobileManagerOfferMaking.finishes(made, "tablet"))
        assertFalse(MobileManagerOfferMaking.finishes(null, "tablet"))
    }

    @Test fun anAcceptedOfferFinishesAfterARestartWithoutStationOrAMovedListDiscardsIt() = runBlocking {
        val restarted = Settling(made.copy(accepted = true))
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), restarted.settle())
        assertTrue(restarted.station.calls.isEmpty())
        assertEquals(1, restarted.appended.size)
        // Another change took the offer's head before the role was added: the entry can't apply.
        val moved = Settling(made.copy(accepted = true))
        assertEquals(progress(MobileManagerOfferProgress.State.CHANGED), moved.settle(list = list(desk, phone, tablet, laptop, head = "ef".repeat(32))))
        assertTrue(moved.appended.isEmpty())
        assertNull(moved.journal)
        // Someone else added the role first: nothing is sent and the offer counts as done.
        val already = Settling(made.copy(accepted = true))
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), already.settle(list = promoted))
        assertTrue(already.appended.isEmpty())
        // The append lost its slot: the refreshed list without the role says so.
        val lost = Settling(made.copy(accepted = true)).apply { after = members }
        assertEquals(progress(MobileManagerOfferProgress.State.CHANGED), lost.settle())
    }

    @Test fun declinedOrWithdrawnOffersAreDiscardedUnsent() = runBlocking {
        for ((action, signer, state) in listOf(Triple("decline", tablet, MobileManagerOfferProgress.State.DECLINED),
                Triple("cancel", desk, MobileManagerOfferProgress.State.WITHDRAWN))) {
            val run = Settling()
            run.station.client.create(made.offer)
            run.station.answer(action, signer)
            assertEquals(progress(state), run.settle())
            assertNull(run.journal)
            assertTrue(run.appended.isEmpty())
        }
    }

    @Test fun withdrawingSignsACancelAndAnAcceptanceThatWonFirstStillFinishes() = runBlocking {
        val run = Settling()
        run.station.client.create(made.offer)
        assertEquals(progress(MobileManagerOfferProgress.State.WITHDRAWN), run.settle(withdraw = true))
        val cancel = run.station.posted.single()
        assertEquals("phone" to "cancel", cancel.signer to cancel.action)
        assertEquals(MobileManagerOfferOutcome.WITHDRAWN, MobileManagerOfferRecord(made.offer, cancel).resolution(members))
        assertNull(run.journal)
        val late = Settling()
        late.station.client.create(made.offer)
        late.station.answer("accept")
        assertEquals(progress(MobileManagerOfferProgress.State.ADDED), late.settle(withdraw = true))
        assertEquals(listOf("PUT", "GET"), late.station.calls)
    }

    @Test fun stationsDeadlineAndAMovedListEndTheOfferAndAFailedReadKeepsIt() = runBlocking {
        val expired = Settling().apply { station.client.create(made.offer); station.expired = true }
        assertEquals(progress(MobileManagerOfferProgress.State.EXPIRED), expired.settle())
        assertNull(expired.journal)
        val changed = Settling().apply { station.client.create(made.offer); station.changed = true }
        assertEquals(progress(MobileManagerOfferProgress.State.CHANGED), changed.settle(withdraw = true))
        assertNull(changed.journal)
        val down = Settling().apply { station.down = true }
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, reason { runBlocking { down.settle() } })
        assertEquals(made, down.journal)
        assertEquals(0, down.saves)
    }

    @Test fun anOfferStationNeverStoredIsSentAgainWhileItCanBeAnswered() = runBlocking {
        val lost = Settling()
        assertEquals(progress(MobileManagerOfferProgress.State.WAITING, made.offer.body.expires), lost.settle())
        assertEquals(listOf("GET", "PUT"), lost.station.calls)
        assertEquals(made.offer, lost.station.stored?.offer)
        val late = Settling()
        assertEquals(progress(MobileManagerOfferProgress.State.EXPIRED), late.settle(at = made.offer.body.expires))
        assertEquals(listOf("GET"), late.station.calls)
    }

    @Test fun aResendRefusedBesideTheDevicesOwnRequestEndsTheOffer() = runBlocking {
        val run = Settling().apply { station.requestOpen = true }
        assertEquals(MobileManagerRequestFailure.REQUEST_OPEN, reason { runBlocking { run.settle() } })
        assertEquals(listOf("GET", "PUT"), run.station.calls)
        assertNull(run.journal)
    }

    @Test fun theSavedOfferRoundTripsAndBlocksOnlyItsOwnHead() {
        val state = JSONObject().put(MobileManagerOfferMade.KEY, made.json())
        assertEquals(made, MobileManagerOfferMade.saved(state, "phone", station))
        assertNull(MobileManagerOfferMade.saved(JSONObject(), "phone", station))
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileManagerOfferMade.saved(state, "desk", station) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileManagerOfferMade.saved(state, "phone", "https://other.test") })
        assertTrue(made.blocks(head))
        assertFalse(made.blocks("ef".repeat(32)))
        assertEquals(7uL, made.request.expected.seq)
        assertEquals(head, made.request.expected.hash)
    }

    @Test fun anOfferBesideTheDevicesOwnRequestIsRefused() = runBlocking {
        val station = FakeStation { _, _, _ -> 409 to error("manager_request_open") }
        assertEquals(MobileManagerRequestFailure.REQUEST_OPEN, reason { runBlocking { station.client.create(made.offer) } })
        val limit = FakeStation { _, _, _ -> 429 to error("manager_offer_limit") }
        assertEquals(MobileManagerRequestFailure.LIMIT, reason { runBlocking { limit.client.create(made.offer) } })
    }
}

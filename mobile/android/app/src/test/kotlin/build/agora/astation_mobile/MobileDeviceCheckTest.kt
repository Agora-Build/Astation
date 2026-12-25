package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.ReportSignerKind
import uniffi.atem_client_ffi.VerifiedReport
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.VerifierRequirement

/**
 * The automatic device check on the JVM: what is remembered, the rule, the Station's answer and the round. The core
 * and the Station need a device, so each test stands in for them with what [MobileDeviceCheck] takes as parameters.
 */
class MobileDeviceCheckTest {
    private val genesis = "ab".repeat(32)
    private val head = LogHead(7uL, "12".repeat(32))
    private val phone = "phone-1"
    private val mac = "mac-1"
    private val tablet = "tablet-1"
    private val studio = "atem-studio"
    private val linux = "atem-linux"
    private val required = VerifierRequirement("project_set", 3u)
    private val reads = VerifierInventory(3u, listOf("project_remove", "project_set"))
    private val old = VerifierInventory(2u, listOf("project_set"))
    private val check = MobileDeviceCheck(genesis, phone, mapOf(studio to 4L, linux to 1L), mapOf(mac to "aa", tablet to "bb"))

    private fun MobileDeviceCheck.hears(state: JSONObject, host: String, trust: Long, answer: VerifierInventory?) =
        remember(state, MobileDeviceCheck.hostSlot(host, trust), answer)
    private fun member(id: String, key: String) = "member $id $key"

    /** A state in which every verifier but this phone confirms [required]. */
    private fun confirmed() = JSONObject().also {
        check.hears(it, studio, 4, reads)
        check.hears(it, linux, 1, reads)
        check.remember(it, member(mac, "aa"), reads)
        check.remember(it, member(tablet, "bb"), reads)
    }

    private fun reason(blocked: MobileDeviceCheckBlocked?) = blocked?.let { it.reason to it.id }

    @Test fun aNewerAnswerReplacesTheRememberedOneAlsoWhenItSaysLessOrNothing() {
        val state = JSONObject()
        assertNull(check.host(state, studio))
        assertTrue(check.hears(state, studio, 4, reads))
        assertEquals(reads, check.host(state, studio))
        assertFalse("the same answer writes nothing", check.hears(state, studio, 4, reads))
        assertTrue(check.hears(state, studio, 4, old))
        assertEquals(old, check.host(state, studio))
        assertTrue("a welcome with no verifier", check.hears(state, studio, 4, null))
        assertNull(check.host(state, studio))
        assertFalse(check.hears(state, studio, 4, null))
        assertTrue(check.remember(state, member(mac, "aa"), reads))
        assertEquals(reads, check.member(state, mac))
        assertNull(check.member(state, tablet))
    }

    @Test fun onlyAnAnswerInTheContractsShapeIsKept() {
        val state = JSONObject()
        for (answer in listOf(VerifierInventory(0u, listOf("project_set")), VerifierInventory(3u, emptyList()),
            VerifierInventory(3u, listOf("project_set", "project_remove")), VerifierInventory(3u, listOf("project_set", "project_set")),
            VerifierInventory(3u, listOf("Project")))) {
            check.hears(state, studio, 4, answer)
            assertNull(answer.toString(), check.host(state, studio))
        }
    }

    @Test fun answersOfWhatLeftTheListAreForgotten() {
        val state = confirmed()
        // The Studio was paired again, the Linux host and the tablet were removed, the Mac has a new key.
        val next = MobileDeviceCheck(genesis, phone, mapOf(studio to 5L), mapOf(mac to "cc"))
        assertNull(next.host(state, studio))
        assertNull(next.member(state, mac))
        assertFalse("an answer under the old trust generation isn't kept", next.hears(JSONObject(), studio, 4, reads))
        assertTrue(next.hears(state, studio, 5, reads))
        assertEquals(setOf(MobileDeviceCheck.hostSlot(studio, 5)),
            state.getJSONObject(MobileDeviceCheck.KEY).getJSONObject("answers").keys().asSequence().toSet())
        // Another list starts with nothing.
        val other = MobileDeviceCheck("cd".repeat(32), phone, mapOf(studio to 5L), emptyMap())
        assertNull(other.host(state, studio))
        assertTrue(other.hears(state, studio, 5, old))
        assertEquals(old, other.host(state, studio))
        assertNull(next.host(state, studio))
    }

    @Test fun everyHostAndDeviceMustConfirmTheChange() {
        val state = confirmed()
        assertNull(check.hostBlocker(state, required))
        assertNull(check.deviceBlocker(state, required, reads))
        assertEquals(emptyList<String>(), check.asking(state, required))
        assertEquals(emptyList<String>(), check.reaching(state, required))
        // An answer for an older version, or one without the action, doesn't confirm.
        check.hears(state, studio, 4, old)
        assertEquals(MobileDeviceCheckBlocked.Reason.HOST_OLD to studio, reason(check.hostBlocker(state, required)))
        assertEquals("a save reaches a host whose answer is too old", listOf(studio), check.reaching(state, required))
        check.hears(state, studio, 4, VerifierInventory(3u, listOf("project_remove")))
        assertEquals(MobileDeviceCheckBlocked.Reason.HOST_OLD to studio, reason(check.hostBlocker(state, required)))
        // A host with no answer is named before one whose answer is too old.
        check.hears(state, linux, 1, null)
        assertEquals(MobileDeviceCheckBlocked.Reason.HOST_SILENT to linux, reason(check.hostBlocker(state, required)))
    }

    @Test fun devicesBlockInOrderAndThisPhoneAnswersForItself() {
        val state = confirmed()
        assertEquals("this phone's own app is too old",
            MobileDeviceCheckBlocked.Reason.DEVICE_OLD to phone, reason(check.deviceBlocker(state, required, old)))
        check.remember(state, member(tablet, "bb"), old)
        assertEquals(MobileDeviceCheckBlocked.Reason.DEVICE_OLD to tablet, reason(check.deviceBlocker(state, required, reads)))
        assertEquals(listOf(tablet), check.asking(state, required))
        assertEquals("the background round asks only those with no answer", emptyList<String>(), check.asking(state))
        // Two app copies answering are named after a silent and a too-old device.
        assertEquals(MobileDeviceCheckBlocked.Reason.DEVICE_OLD to tablet,
            reason(check.deviceBlocker(state, required, reads, setOf(mac))))
        check.remember(state, member(tablet, "bb"), reads)
        assertEquals(MobileDeviceCheckBlocked.Reason.DEVICE_COPIES to mac,
            reason(check.deviceBlocker(state, required, reads, setOf(mac))))
        check.remember(state, member(mac, "aa"), null)
        assertEquals(MobileDeviceCheckBlocked.Reason.DEVICE_SILENT to mac, reason(check.deviceBlocker(state, required, reads)))
        assertEquals(listOf(mac), check.asking(state))
    }

    @Test fun theSentencesAreTheDesigns() {
        fun sentence(reason: MobileDeviceCheckBlocked.Reason) = MobileDeviceCheckBlocked(reason, "id").sentence("Studio")
        assertEquals("Studio hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account.",
            sentence(MobileDeviceCheckBlocked.Reason.HOST_SILENT))
        assertEquals("Studio needs a newer Atem for this change. Update Atem on it, or remove it from the account.",
            sentence(MobileDeviceCheckBlocked.Reason.HOST_OLD))
        assertEquals("Studio hasn’t confirmed it can read this change. Open Astation on it, or remove it from the account.",
            sentence(MobileDeviceCheckBlocked.Reason.DEVICE_SILENT))
        assertEquals("Studio needs a newer Astation for this change. Update Astation on it, or remove it from the account.",
            sentence(MobileDeviceCheckBlocked.Reason.DEVICE_OLD))
        assertEquals("Your Studio answered from two app copies. Open Astation on it and try again, or remove it.",
            sentence(MobileDeviceCheckBlocked.Reason.DEVICE_COPIES))
        assertEquals("The Station didn’t answer. Try again.", sentence(MobileDeviceCheckBlocked.Reason.STATION))
        assertTrue(MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.HOST_OLD).host)
        assertFalse(MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.DEVICE_SILENT).host)
    }

    private val origin = "https://station.example"
    private val account = "account-1"

    private fun server(answer: VerifierInventory? = reads, lease: Any? = 20_000) = JSONObject().put("id", "replica").apply {
        if (answer != null) put("verifier", JSONObject().put("version", answer.version.toLong()).put("actions", JSONArray(answer.actions)))
        if (lease != null) put("authorization_ms_left", lease)
    }

    private fun station(vararg servers: JSONObject) = JSONObject().put("origin", origin).put("roster_generation", "g")
        .put("account_id", account).put("genesis_hash", genesis)
        .put("head", JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)).put("replicas", JSONArray(servers.toList()))

    private fun lease(reply: JSONObject) = check.stationLease(reply, origin, account, head, required, 1_000)

    @Test fun theStationAnswersForEveryServerUntilItsFirstLeaseEnds() {
        assertEquals(6_000L, lease(station(server(), server(lease = 5_000))))
    }

    @Test fun aStationThatDoesNotConfirmDidNotAnswer() {
        for (reply in listOf(
            station(),
            station(server(), server(answer = null)),
            station(server(), server(answer = old)),
            station(server(lease = null)),
            station(server(lease = 0)),
            station(server(lease = 30_001)),
            station(server()).put("origin", "https://other.example"),
            station(server()).put("account_id", "account-2"),
            station(server()).put("genesis_hash", "cd".repeat(32)),
            station(server()).put("head", JSONObject().put("seq", 8).put("hash", head.hash)),
            JSONObject(),
        )) {
            val blocked = assertThrows(reply.toString(), MobileDeviceCheckBlocked::class.java) { lease(reply) }
            assertEquals(MobileDeviceCheckBlocked.Reason.STATION, blocked.reason)
        }
    }

    /** The Station and the core of one round: what each device's app copies report, and when. */
    private inner class Round {
        var mono = 50_000L
        val calls = mutableListOf<String>()
        /** The reports the Station holds for a device from a time on: process to answer, or null for one the core refuses. */
        val reports = mutableMapOf<String, List<Triple<Long, String, VerifiedReport?>>>()
        private val nonces = mutableMapOf<String, String>()

        fun report(process: String, answer: VerifierInventory = reads, at: LogHead = head, atHead: Boolean = true) =
            VerifiedReport("member", ReportSignerKind.NATIVE, MobileDeviceCheck.SLOT, process, 1uL, at, atHead, answer, 0uL)

        fun now() = HostClock((1_700_000_000_000 + mono).toULong(), mono.toULong(), "boot")

        fun ask(vararg asked: String) = runBlocking {
            check.ask(asked.toList(), head, ::now,
                post = { path, body ->
                    if (body != null) {
                        calls += "mint"
                        assertEquals("verifier-reports", path)
                        assertEquals(head.hash, body.getJSONObject("expected").getString("hash"))
                        assertEquals(head.seq.toLong(), body.getJSONObject("expected").getLong("seq"))
                        JSONObject()
                    } else {
                        val member = nonces.getValue(path.removePrefix("verifier-reports/"))
                        calls += "read $member ${mono - 50_000}"
                        val held = reports[member].orEmpty().filter { it.first <= mono - 50_000 }
                        JSONObject().put("reports", JSONArray(held.map { JSONObject().put("process", it.second) }))
                    }
                },
                mint = { member, at ->
                    assertEquals(now().wallMs, at)
                    nonces["nonce-$member"] = member
                    JSONObject().put("nonce", "nonce-$member").toString()
                },
                verify = { report, challenge, at ->
                    assertEquals(now().wallMs, at)
                    val member = nonces.getValue(JSONObject(challenge).getString("nonce"))
                    val process = JSONObject(report).getString("process")
                    requireNotNull(reports.getValue(member).first { it.second == process }.third)
                },
                wait = { mono += it })
        }
    }

    @Test fun aRoundStopsOnceEveryDeviceAnswered() {
        val round = Round()
        round.reports[mac] = listOf(Triple(0L, "p1", round.report("p1")))
        round.reports[tablet] = listOf(Triple(6_000L, "p2", round.report("p2", old)))
        val heard = round.ask(mac, tablet)
        assertEquals(mapOf(member(mac, "aa") to reads, member(tablet, "bb") to old), heard.answers)
        assertEquals(emptySet<String>(), heard.copies)
        assertEquals(listOf("mint", "mint", "read $mac 5000", "read $tablet 5000", "read $tablet 10000"), round.calls)
    }

    @Test fun aSilentDeviceIsReadThreeTimes() {
        val round = Round()
        val heard = round.ask(mac)
        assertTrue(heard.answers.isEmpty() && heard.copies.isEmpty())
        assertEquals(listOf("mint", "read $mac 5000", "read $mac 10000", "read $mac 15000"), round.calls)
    }

    @Test fun twoAppCopiesLeaveTheDeviceWithNoAnswer() {
        val round = Round()
        // A second copy counts also when its report is for another head.
        round.reports[mac] = listOf(Triple(0L, "p1", round.report("p1")),
            Triple(0L, "p2", round.report("p2", at = LogHead(6uL, "34".repeat(32)), atHead = false)))
        round.reports[tablet] = listOf(Triple(0L, "p3", round.report("p3")), Triple(0L, "p3", round.report("p3")))
        val heard = round.ask(mac, tablet)
        assertEquals(mapOf(member(tablet, "bb") to reads), heard.answers)
        assertEquals(setOf(mac), heard.copies)
        assertEquals(listOf("mint", "mint", "read $mac 5000", "read $tablet 5000"), round.calls)
    }

    @Test fun onlyAReportTheCoreVerifiedAtTheHeadCounts() {
        val round = Round()
        round.reports[mac] = listOf(Triple(0L, "p1", null))
        round.reports[tablet] = listOf(Triple(0L, "p2", round.report("p2", at = LogHead(6uL, "34".repeat(32)))))
        assertTrue(round.ask(mac, tablet).answers.isEmpty())
        round.reports[tablet] = listOf(Triple(0L, "p2", round.report("p2", atHead = false)))
        assertTrue(round.ask(tablet).answers.isEmpty())
        round.reports[tablet] = listOf(Triple(0L, "p2", round.report("p2", VerifierInventory(3u, listOf("b", "a")))))
        assertTrue(round.ask(tablet).answers.isEmpty())
    }

    @Test fun aReplyAfterTheChallengeEndedIsDropped() {
        val late = Round()
        late.reports[mac] = listOf(Triple(0L, "p1", late.report("p1")))
        val heard = runBlocking {
            check.ask(listOf(mac), head, late::now, post = { _, body ->
                // The Station's reply to the first read takes the rest of the challenge's 30 s.
                if (body == null) late.mono += 25_000
                JSONObject().put("reports", JSONArray(listOf(JSONObject().put("process", "p1"))))
            }, mint = { _, _ -> JSONObject().put("nonce", "n").toString() },
                verify = { _, _, _ -> fail("a late report isn't read"); late.report("p1") }, wait = { late.mono += it })
        }
        assertTrue(heard.answers.isEmpty() && heard.copies.isEmpty())
    }
}

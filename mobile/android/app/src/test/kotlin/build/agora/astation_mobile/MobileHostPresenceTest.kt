package build.agora.astation_mobile

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileHostPresenceTest {
    @Test fun statusFollowsTheSessionThenPresence() {
        data class Case(val open: Boolean, val opening: Boolean, val failed: Boolean, val present: Boolean?, val status: MobileHostStatus?)
        for (case in listOf(
            Case(true, false, false, false, MobileHostStatus.CONNECTED),
            Case(true, true, true, false, MobileHostStatus.CONNECTED),
            Case(false, true, true, false, MobileHostStatus.CONNECTING),
            Case(false, true, false, true, MobileHostStatus.CONNECTING),
            Case(false, false, true, true, MobileHostStatus.DISCONNECTED),
            Case(false, false, false, true, MobileHostStatus.AVAILABLE),
            Case(false, false, true, false, MobileHostStatus.OFFLINE),
            Case(false, false, false, false, MobileHostStatus.OFFLINE),
            Case(true, false, false, null, MobileHostStatus.CONNECTED),
            Case(false, true, false, null, MobileHostStatus.CONNECTING),
            Case(false, false, true, null, null),
            Case(false, false, false, null, null),
        )) {
            assertEquals(case.toString(), case.status, MobileHostStatus.of(case.open, case.opening, case.failed, case.present))
        }
        assertEquals(listOf("connected", "connecting", "disconnected", "available", "offline"), MobileHostStatus.entries.map { it.wire })
    }

    @Test fun whoAddedAHostIsItsNewestAddHosts() {
        fun paired(host: String, by: String, machine: String?) = JSONObject().put("action", "add_host").put("signer", by)
            .put("host", JSONObject().put("host_id", host).apply { machine?.let { put("machine", JSONObject().put("kind", it)) } })
        val removed = JSONObject().put("action", "remove_host").put("signer", "dev-mac").put("host_id", "atem-truck")
        assertEquals(mapOf("atem-truck" to MobileAddedHost("dev-phone", "secure_enclave"), "atem-genie" to MobileAddedHost("dev-mac", null)),
            MobileAddedHost.read(listOf(paired("atem-truck", "dev-mac", "fingerprint"), paired("atem-genie", "dev-mac", null), removed,
                paired("atem-truck", "dev-phone", "secure_enclave"))))
    }

    @Test fun parseAcceptsOnlyTheExactSortedReply() {
        fun answer(connected: String, copies: String) =
            MobileHostPresence.parse(JSONObject("""{"connected":$connected,"copies":$copies}"""))
        fun parse(connected: String, copies: String = "[]") = answer(connected, copies).connected
        assertEquals(emptySet<String>(), parse("[]"))
        assertEquals(setOf("Brents-Stati-491a943f", "Genie-0fed436-b744b8c3", "genie-preview"),
            parse("""["Brents-Stati-491a943f","Genie-0fed436-b744b8c3","genie-preview"]""", """["Genie-0fed436-b744b8c3"]"""))
        assertEquals(setOf("A", "B", "a"), parse("""["A","B","a"]"""))
        assertEquals("a second copy isn't a connection", MobileHostPresence.Answer(emptySet(), setOf("Genie-0fed436-b744b8c3")),
            answer("[]", """["Genie-0fed436-b744b8c3"]"""))
        val long = "a".repeat(129)
        for (list in listOf("""["b","a"]""", """["a","a"]""", """["B","a","A"]""", """["a",1]""", "[null]", """[""]""",
            """[["a"]]""", "\"a\"", "null", "{}", """["$long"]""")) {
            for ((connected, copies) in listOf(list to "[]", "[]" to list)) {
                try { parse(connected, copies); fail("accepted $connected, $copies") } catch (_: Exception) {}
            }
        }
        for (body in listOf("""{"connected":[]}""", """{"copies":[]}""", """{"connected":[],"copies":[],"live":[]}""", "{}")) {
            try { MobileHostPresence.parse(JSONObject(body)); fail("accepted $body") } catch (_: Exception) {}
        }
    }

    @Test fun anAnswerLastsSixtySecondsFromItsAskThroughFailedPolls() = runBlocking {
        var time = 1_000_000L
        val replies = mutableListOf(setOf("genie"))
        var reads = 0
        var changes = 0
        val presence = MobileHostPresence(read = {
            reads++
            time += 400
            if (replies.isEmpty()) throw MobileLoginFailure("unavailable")
            replies.removeAt(0)
        }, now = { time }, changed = { changes++ })

        assertNull("no answer yet: unknown, not absent", presence.present("genie"))
        var delay = presence.poll()
        assertEquals(true, presence.present("genie"))
        assertEquals(false, presence.present("truck"))
        assertEquals(1, changes)
        assertEquals(14_600L, delay)

        time += 5_000
        delay = presence.poll()
        assertEquals("a poll under 15 s after the last ask doesn't ask", 1, reads)
        assertEquals(9_600L, delay)

        for ((at, wait) in listOf(1_020_000L to 14_600L, 1_050_000L to 9_600L)) {
            time = at
            delay = presence.poll()
            assertEquals("a failed poll keeps the answer", true, presence.present("genie"))
            assertEquals("the poller wakes when the answer asked at 1_000_000 lapses", wait, delay)
        }
        assertEquals(3, reads)
        assertEquals(1, changes)
        time += delay
        assertEquals(1_060_000L, time)
        assertEquals("after failed asks, a lapsed answer leaves no host present", false, presence.present("genie"))
        delay = presence.poll()
        assertEquals("waking for the lapse doesn't ask early", 3, reads)
        assertEquals("the lapse is announced", 2, changes)
        assertEquals(5_000L, delay)
    }

    @Test fun onlyAChangeInTheHostsPresentIsAnnounced() = runBlocking {
        var time = 0L
        val replies = mutableListOf(setOf("a", "b"), setOf("b", "a"), setOf("b"), emptySet(), emptySet())
        var changes = 0
        val presence = MobileHostPresence(read = { replies.removeAt(0) }, now = { time }, changed = { changes++ })
        val counts = mutableListOf<Int>()
        repeat(5) {
            presence.poll()
            counts.add(changes)
            time += MobileHostPresence.POLL_MS
        }
        assertEquals(listOf(1, 1, 2, 3, 3), counts)
        assertEquals(false, presence.present("b"))
    }

    @Test fun aFailedFirstAskIsAnnouncedAsNoHostPresent() = runBlocking {
        var changes = 0
        val presence = MobileHostPresence(read = { throw MobileLoginFailure("unavailable") }, now = { 0L },
            changed = { changes++ })
        assertNull(presence.present("genie"))
        presence.poll()
        assertEquals(false, presence.present("genie"))
        assertEquals("unknown to absent is a change, though no host was present either way", 1, changes)
    }

    @Test fun aLapsedAnswerAfterASuccessfulAskIsUnknownUntilTheNextAnswer() = runBlocking {
        var time = 0L
        val replies = mutableListOf(setOf("genie"), setOf("genie"))
        var changes = 0
        val presence = MobileHostPresence(read = { replies.removeAt(0) }, now = { time }, changed = { changes++ })
        presence.poll()
        assertEquals(true, presence.present("genie"))
        // The list closed and polling stopped; it reopens after the answer lapsed.
        time += MobileHostPresence.ANSWER_MS
        assertNull("a list reopened later shows no status, not Offline", presence.present("genie"))
        assertNull(presence.present("truck"))
        presence.poll()
        assertEquals(true, presence.present("genie"))
        assertEquals(false, presence.present("truck"))
        assertEquals("known, unknown at the lapse, known again", 3, changes)
    }

    @Test fun anEmptyAnswerNeverWakesThePollerEarly() = runBlocking {
        var time = 0L
        val presence = MobileHostPresence(read = { emptySet() }, now = { time }, changed = {})
        assertEquals(MobileHostPresence.POLL_MS, presence.poll())
        time += 59_900
        assertEquals(MobileHostPresence.POLL_MS, presence.poll())
    }

    @Test fun aStoppedAskKeepsItsAnswer() = runBlocking {
        var time = 0L
        var changes = 0
        val reply = CompletableDeferred<Set<String>>()
        val presence = MobileHostPresence(read = { reply.await() }, now = { time }, changed = { changes++ })
        val polling = launch { presence.poll() }
        yield()
        polling.cancel()
        assertEquals(MobileHostPresence.POLL_MS, presence.poll())
        reply.complete(setOf("genie"))
        polling.join()
        assertEquals(true, presence.present("genie"))
        assertEquals(1, changes)
        time += 1_000
        assertEquals(MobileHostPresence.POLL_MS - 1_000, presence.poll())
    }
}

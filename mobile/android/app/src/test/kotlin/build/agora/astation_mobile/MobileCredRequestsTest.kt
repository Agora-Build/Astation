package build.agora.astation_mobile

import java.io.IOException
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredAnswerOutcome
import uniffi.atem_client_ffi.CredAnswerResult
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredRequestsResult
import uniffi.atem_client_ffi.StationLock
import uniffi.atem_client_ffi.UnlockAsk
import uniffi.atem_client_ffi.UnlockAskedBy
import build.agora.astation_mobile.MobileUnlockCustodian.Change

/** Agents' requests for access, from a stand-in channel: the core's sends and readers need a device. */
class MobileCredRequestsTest {
    private val host = "genie-1"
    private var wall = 1_800_000_000_000L

    private inner class Channel : MobileCredChannel {
        val asked = mutableListOf<String>()
        val answers = mutableListOf<Pair<String, CredAnswer>>()
        var open = true
        override fun sendCredRequests() = if (!open) null else "list-${asked.size}".also { asked += it }
        override fun sendCredAnswer(requestId: String, answer: CredAnswer) =
            if (!open) null else "answer-${answers.size}".also { answers += requestId to answer }
    }

    private val channel = Channel()
    private val channels = mutableMapOf<String, MobileCredChannel>(host to channel)
    private var changed = 0
    private val settled = mutableListOf<String>()
    private val lists = mutableMapOf<String, List<CredRequest>>()
    private val requests = MobileCredRequests(object : MobileCredRequests.Environment {
        override fun channel(host: String) = channels[host]
        override fun changed() { changed += 1 }
        override fun settled(host: String) { settled += host }
        override fun wall() = wall
    }, readList = { re -> CredRequestsResult("r", re, lists[re] ?: throw IOException("unreadable")) }, readAnswer = { text ->
        text.split(" ").let { (re, outcome) -> CredAnswerResult("r", re, "q-1", CredAnswerOutcome.valueOf(outcome)) }
    })

    private fun request(id: String, at: Long = wall, session: String? = "ses-1", reference: String = "NPM_TOKEN", expires: Long = at + 86_400_000) =
        CredRequest(id, reference, "Publish the test package", session, "p-1", "github.com/agora-build/astation", at.toULong(), expires.toULong())

    /** [host] answers the latest `cred_requests` with [rows]. */
    private fun answered(vararg rows: CredRequest) {
        val re = channel.asked.last()
        lists[re] = rows.toList()
        requests.receive("cred_requests_result", re)
    }

    private fun ids() = requests.open.map { it.request.requestId }

    // The agent channels

    @Test fun everyConnectedHostKeepsItsChannelUntilThatVeryOneCloses() {
        fun ready(vararg features: String) = MobileCustody.ChannelEvent.Ready("Studio", features.toList())
        val closed = MobileCustody.ChannelEvent.Closed
        val channels = MobileAgentChannels()
        val truck = Channel()
        channels.heard(host, channel, ready("host.creds"))
        channels.heard("truck-1", truck, ready("host.creds"))
        assertEquals(listOf(host, "truck-1"), channels.hosts)
        assertSame(channel, channels[host])
        assertSame(truck, channels["truck-1"])

        val newer = Channel()
        channels.heard(host, newer, ready("host.creds"))
        channels.heard(host, channel, closed)
        assertSame("the older one's close comes late", newer, channels[host])
        channels.heard(host, newer, closed)
        assertNull(channels[host])
        assertSame("another host's stays", truck, channels["truck-1"])
        channels.heard("truck-1", Channel(), ready())
        assertTrue("one that takes no requests is none", channels.hosts.isEmpty())
    }

    // What is asked

    @Test fun aHostsListReplacesWhatWasKnownOfIt() {
        requests.ask(host)
        assertTrue(requests.asking(host))
        answered(request("q-2", wall + 1), request("q-1"))
        assertEquals("oldest first", listOf("q-1", "q-2"), ids())
        assertFalse(requests.asking(host))
        assertEquals(1 to listOf(host), changed to settled)

        requests.ask(host)
        answered(request("q-1"), request("q-2", wall + 1))
        assertEquals("another order is a change, the same list isn't", 2, changed)
        requests.ask(host)
        answered(request("q-1"), request("q-2", wall + 1))
        assertEquals(2, changed)

        requests.ask(host)
        answered(request("q-2", wall + 1))
        assertEquals("one it no longer lists is over", listOf("q-2"), ids())
    }

    @Test fun anAnswerNobodyAskedForOrThatDoesntReadChangesNothing() {
        lists["list-9"] = listOf(request("q-1"))
        requests.receive("cred_requests_result", "list-9")
        assertTrue(ids().isEmpty())
        requests.ask(host)
        requests.receive("cred_requests_result", "unreadable")
        assertTrue(requests.asking(host))
        requests.refused("list-0", "busy")
        assertFalse(requests.asking(host))
        assertEquals("its channel isn't needed for that any more", listOf(host), settled)
        requests.ask(host)
        wall += MobileCredRequests.ANSWER_MS
        assertFalse("nor for one that never came", requests.asking(host))
    }

    @Test fun anOpenHintShowsItsRequestAndAsksTheHostAndAResolvedOneClosesIt() {
        requests.hinted(MobileCredRequestHint(host, "q-1", request("q-1")))
        assertEquals(listOf("q-1"), ids())
        assertEquals("the host's list is what counts", 1, channel.asked.size)
        requests.hinted(MobileCredRequestHint("truck-1", "q-3", request("q-3")))
        assertEquals("a host with no channel shows it too", setOf("q-1", "q-3"), ids().toSet())
        requests.hinted(MobileCredRequestHint(host, "q-1", null))
        assertEquals(listOf("q-3"), ids())
        assertEquals(1, channel.asked.size)
        answered()
        assertEquals("another host's stays", listOf("q-3"), ids())
    }

    @Test fun aRequestPastItsEndIsntShown() {
        requests.ask(host)
        answered(request("q-1", expires = wall + 1000))
        assertNotNull(requests.find(host, "q-1"))
        assertNull(requests.find("truck-1", "q-1"))
        wall += 1000
        assertTrue(ids().isEmpty())
        assertNull(requests.find(host, "q-1"))
    }

    // The answer

    private fun answer(answer: CredAnswer = CredAnswer.PROJECT, host: () -> Unit) = runBlocking {
        val sent = async { runCatching { requests.answer(this@MobileCredRequestsTest.host, "q-1", answer, channel) } }
        yield()
        host()
        sent.await()
    }

    private fun reason(result: Result<*>) = (result.exceptionOrNull() as? HostWorkRefused)?.reason

    @Test fun anAnswerClosesTheRequestWhetherOrNotItCameInTime() {
        for (outcome in CredAnswerOutcome.entries) {
            requests.ask(host)
            answered(request("q-1"), request("q-2"))
            val result = answer { requests.receive("cred_answer_result", "answer-${channel.answers.size - 1} $outcome") }
            assertEquals(outcome, result.getOrThrow())
            assertEquals(listOf("q-2"), ids())
        }
        assertEquals(List(2) { "q-1" to CredAnswer.PROJECT }, channel.answers)
        assertEquals("recorded" to "ended", MobileCredRequests.outcome(CredAnswerOutcome.RECORDED) to MobileCredRequests.outcome(CredAnswerOutcome.ENDED))
    }

    @Test fun aBusyHostIsAnsweredAgain() = runBlocking {
        requests.ask(host)
        answered(request("q-1"))
        val sent = async { requests.answer(host, "q-1", CredAnswer.DENIED, channel) }
        yield()
        requests.refused("answer-0", "busy")
        while (channel.answers.size < 2) yield()
        assertEquals("the card stays meanwhile", listOf("q-1"), ids())
        requests.receive("cred_answer_result", "answer-1 RECORDED")
        assertEquals(CredAnswerOutcome.RECORDED, sent.await())
        assertEquals("the same answer", List(2) { "q-1" to CredAnswer.DENIED }, channel.answers)
    }

    @Test fun anAnswerThatDidntGoKeepsTheRequest() {
        requests.ask(host)
        answered(request("q-1"))
        assertEquals("unknown_request", reason(answer { requests.refused("answer-0", "unknown_request") }))
        assertEquals(MobileCredRequests.UNANSWERED, reason(answer { requests.closed(channel) }))
        channel.open = false
        assertEquals(MobileCredRequests.UNSENT, reason(answer {}))
        assertEquals(listOf("q-1"), ids())
    }

    @Test fun theAnswersAreDartsNames() {
        assertEquals(listOf(CredAnswer.SESSION, CredAnswer.REPO, CredAnswer.PROJECT, CredAnswer.HOST, CredAnswer.GLOBAL, CredAnswer.DENIED),
            listOf("session", "repo", "project", "host", "global", "denied").map(MobileCredRequests::answer))
        assertNull(MobileCredRequests.answer("everyone"))
        assertNull(MobileCredRequests.answer(null))
    }

    // The gateway's rows

    private val chat = MobileSessionName("Claude Code", "Astation", "p-1")

    @Test fun aRowIsWhatTheDartSideReads() {
        val open = MobileCredRequests.Open(host, request("q-1"))
        assertEquals(mapOf("id" to "q-1", "kind" to "credential", "ref" to "NPM_TOKEN", "why" to "Publish the test package", "host" to host,
            "expiresAt" to wall + 86_400_000, "session" to "ses-1", "project" to "p-1", "repo" to "github.com/agora-build/astation",
            "agent" to "Claude Code", "workspace" to "Astation"), MobileAgentRequests.row(open, chat))
        val terminal = CredRequest("q-2", "Agora:Playground", "Try it", null, null, null, wall.toULong(), (wall + 1).toULong())
        assertEquals("nothing about it isn't said", mapOf("id" to "q-2", "kind" to "connection", "ref" to "Agora:Playground", "why" to "Try it",
            "host" to host, "expiresAt" to wall + 1), MobileAgentRequests.row(MobileCredRequests.Open(host, terminal), null))
        assertEquals(mapOf("id" to "m-1", "kind" to "need", "why" to "A Docker Hub token", "host" to host, "session" to "ses-1",
            "agent" to "Claude Code", "workspace" to "Astation"),
            MobileAgentRequests.row(host, MobileAgentNeeds.Need("m-1", "ses-1", null, wall, "A Docker Hub token"), chat))
        assertEquals(mapOf("id" to "$host ses-1 NPM_TOKEN", "name" to "NPM_TOKEN", "host" to host, "agent" to "Codex"),
            MobileAgentRequests.row(MobileCredentialStore.SessionAccess(host, "ses-1", "NPM_TOKEN"), MobileSessionName(MobileAgentRequests.agent("codex"), "a", null)))
    }

    @Test fun aFailureSaysWhatDidntGo() {
        fun failure(error: Exception, replying: Boolean = false) = MobileAgentRequests.failure(error, replying)
        assertEquals("request_unavailable" to "The answer wasn’t sent. Try again.", failure(HostWorkRefused("busy")))
        assertEquals("request_unavailable" to "The reply wasn’t sent. Try again.", failure(IOException("offline"), replying = true))
        assertEquals("request_unavailable" to "The agent’s session has ended.",
            failure(AgentRequestRefused("The agent’s session has ended."), replying = true))
        assertEquals("context_changed" to "Review the request again.", failure(MobileDeviceIdentityFailure("context_changed")))
        assertEquals("a refused write says why", "This change needs the owner's confirmation. Nothing was changed.", failure(MobileCredentialFailure(
            MobileCredentialFailure.REFUSED, "This change needs the owner's confirmation. Nothing was changed.")).second)
    }

    // What the Station says for an automatic unlock

    private fun link(connected: Boolean = true, network: String = "same", copies: Boolean = false, lock: MobileCredentialSigned? = null) =
        MobileHostLink(connected, network, copies, lock)

    @Test fun theStationsWordIsTheAutomaticUnlocksEvidence() {
        val good = link().evidence(4uL)
        assertEquals(listOf<Any>(true, true, true, 4uL, StationLock.HasNone),
            listOf(good.ownChannel, good.sameNetwork, good.onlyLink, good.highestSeen, good.lock))
        for (bad in listOf(link(connected = false), link(network = "changed"), link(network = "unknown")))
            assertEquals(false to true, bad.evidence(0uL).let { it.sameNetwork to it.onlyLink })
        assertFalse(link(copies = true).evidence(0uL).onlyLink)
        val lock = MobileCredentialSigned(byteArrayOf(1), byteArrayOf(2))
        assertArrayEquals(byteArrayOf(1), (link(lock = lock).evidence(0uL).lock as StationLock.Statement).signed.statement)
    }

    @Test fun aConditionThatFailedIsThePagesReason() {
        assertEquals(Change.NETWORK, Change.of(3, link(network = "changed")))
        assertEquals("another link matters more", Change.COPY, Change.of(3, link(network = "changed", copies = true)))
        assertEquals("the Station doesn't know", Change.UNCHECKED, Change.of(3, link(network = "unknown")))
        assertEquals(Change.UNCHECKED, Change.of(3, link(connected = false, network = "changed")))
        assertEquals(listOf(Change.UNCHECKED, Change.UNCHECKED, Change.MACHINE, Change.OLD_KEY), listOf(1, 2, 4, 5).map { Change.of(it, link()) })
    }

    @Test fun aHomeLinksRequestSaysWhoAsks() {
        fun ask(json: String) = MobileCustodyLink.request(JSONObject("""{"unlock_id":"11111111-1111-4111-8111-111111111111",
            "request":"AQ==","signature":"Ag==","ask":$json}"""))
        val session = requireNotNull(ask("""{"by":"session","session_id":"ses-1"}"""))
        assertEquals(UnlockAskedBy.Session("ses-1"), session.ask.by)
        assertArrayEquals(byteArrayOf(1), session.statement)
        assertEquals(UnlockAsk(UnlockAskedBy.Person, null), ask("""{"by":"person"}""")?.ask)
        assertEquals("its proof counts only on this phone's own channel", UnlockAsk(UnlockAskedBy.Auto, null),
            ask("""{"by":"auto","machine":{"kind":"fingerprint","value":"${"ab".repeat(32)}"}}""")?.ask)
        for (bad in listOf("null", "{}", """{"by":"owner"}""", """{"by":"session"}""", """{"by":"person","session_id":"ses-1"}"""))
            assertEquals("$bad is refused as one that doesn't read", 0, ask(bad)?.statement?.size)
    }
}

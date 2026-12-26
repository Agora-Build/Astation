package build.agora.astation_mobile

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.itemRequestCheck
import uniffi.atem_client_ffi.itemTargetSession
import uniffi.atem_client_ffi.uniffiEnsureInitialized

/** What agents ask for, through the packaged core: the hints of access requests against Atem's vectors, and the reply to
 * an agent's need as a host reads it. */
@RunWith(AndroidJUnit4::class)
class MobileAgentRequestsDeviceTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().context
    private lateinit var root: JSONObject
    private lateinit var vectors: CustodyVectors
    private lateinit var rows: List<String>

    @Before fun setUp() {
        uniffiEnsureInitialized()
        root = context.assets.open("r9-vectors-push-hint.json").bufferedReader().use { JSONObject(it.readText()) }
        vectors = CustodyVectors(context)
        rows = root.getJSONArray("cred_requested").let { hints -> (0 until hints.length()).map { CustodyVectors.json(hints.get(it)) } }
    }

    private inner class Reader(device: String = "dev-phone") {
        private val hints = MobileCredRequestHints(device, MobileCustodyKeys.ENC, vectors.keys(device))
        fun receive(json: String, now: Long = root.getLong("verifier_now")) = hints.receive(json, vectors.log(7, now), now.toULong())
    }

    @Test fun anOpenHintShowsItsRequestToItsDeviceOnceAndTheResolvedOneIsLast() {
        val phone = Reader()
        assertNull("the Mac's", phone.receive(rows[0]))
        val hint = requireNotNull(phone.receive(rows[1]))
        val plain = JSONObject(root.getJSONArray("cred_requested_details").getJSONObject(1).getString("plain_jcs"))
        val request = requireNotNull(hint.request)
        assertEquals("host-a" to plain.getString("request_id"), hint.host to hint.requestId)
        assertEquals(listOf("request_id", "ref", "why", "session_id", "repo").map(plain::getString),
            listOf(request.requestId, request.reference, request.why, request.sessionId, request.repo))
        assertNull(request.projectId)
        assertEquals(plain.getLong("created_at") to plain.getLong("expires_at"), request.createdAt.toLong() to request.expiresAt.toLong())
        assertNull("the same bytes again", phone.receive(rows[1]))
        val over = requireNotNull(phone.receive(rows[3]))
        assertEquals(hint.requestId to null, over.requestId to over.request)
        assertNull("an open after it", phone.receive(rows[1]))

        val late = Reader()
        assertNull(requireNotNull(late.receive(rows[3])).request)
        assertNull("in either order", late.receive(rows[1]))
        assertNotNull("another request is its own", Reader("dev-mac").run { receive(rows[3]); receive(rows[2]) })
    }

    @Test fun everyInvalidHintIsRefusedForItsReason() {
        val invalid = root.getJSONArray("cred_requested_invalid").let { cases -> (0 until cases.length()).map(cases::getJSONObject) }
        assertTrue(invalid.isNotEmpty())
        for (row in invalid) {
            val reader = Reader()
            val book = row.getJSONArray("book")
            for (index in 0 until book.length()) assertNotNull(reader.receive(rows[book.getInt(index)]))
            val read = runCatching { reader.receive(CustodyVectors.json(row.get("hint")), row.getLong("now")) }
            val outcome = when (val error = read.exceptionOrNull()) {
                null -> "accepted"
                is AtemException.Push -> error.code
                else -> "unopened"
            }
            // An open one keeps the seal of other times: it verifies, and doesn't open.
            assertTrue("${row.getString("name")}: $outcome", outcome == row.getString("client") ||
                (outcome == "unopened" && row.getString("client") in setOf("accepted", "bad_sealed")))
        }
    }

    @Test fun aReplyIsAMessageTheHostReads() = runBlocking<Unit> {
        val info = WelcomeInfo("member:dev-phone", "native", listOf("manage"), 1uL, listOf("host.messages"), "acct-test-1", "host-a", 1uL,
            "a", "c", "r", 1uL, 1uL, LogHead(7uL, "0".repeat(64)), emptyList(), "ch", null, null, null, null, "{}")
        val sent = mutableListOf<String>()
        val items = MobileHostItems({ request ->
            sent += info.messagePublish("11111111-1111-4111-8111-111111111111", (request as MobileHostItems.Request.Publish).message)
            Outgoing("11111111-1111-4111-8111-111111111111", ByteArray(0))
        }, {}, MobileHostTasks("host-a", { emptySet() }, {}), false)
        val target = JSONObject(itemTargetSession(info.accountId, info.atemDeviceId, info.hostTrustGen, "ses-abcdefgh2345",
            "11111111-1111-4111-8111-111111111111"))
        val reply = async { runCatching { items.reply("need", info.principal, target, "Use the GitHub registry instead") } }
        yield()
        itemRequestCheck(sent.single())
        items.disconnect()
        assertEquals("disconnected", (reply.await().exceptionOrNull() as HostWorkRefused).reason)
    }
}

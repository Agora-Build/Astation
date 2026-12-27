package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Collections
import kotlin.concurrent.thread
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The Station's credential routes on the JVM (the cases of native-remote's RemoteCredentialHTTPTests), and the host lock's,
 * against a loopback socket. */
class MobileCredentialHTTPTest {
    private val genesis = "ab".repeat(32)
    private val scope = "cd".repeat(32)
    private val nameHmac = "ef".repeat(32)
    private val statement = MobileCredentialWire.text("statement".toByteArray())
    private val signature = MobileCredentialWire.text(ByteArray(64) { 7 })
    private val signed get() = JSONObject().put("statement", statement).put("signature", signature)

    private class Call(val method: String, val target: String, val headers: Map<String, String>, val body: ByteArray)

    /** A loopback Station that gives each request [answer]'s status and body, and keeps the requests it got. */
    private class Station(private val answer: (Call) -> Pair<Int, String>) : AutoCloseable {
        private val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        val origin = "ws://127.0.0.1:${server.localPort}/ws"
        val calls: MutableList<Call> = Collections.synchronizedList(mutableListOf())
        private val serving = thread {
            while (!server.isClosed) try {
                server.accept().use { socket ->
                    val input = socket.getInputStream()
                    val (method, target) = line(input).split(' ')
                    val headers = generateSequence { line(input).takeIf(String::isNotEmpty) }
                        .associate { it.substringBefore(':').lowercase() to it.substringAfter(':').trim() }
                    val call = Call(method, target, headers, input.readNBytes(headers["content-length"]?.toInt() ?: 0))
                    calls += call
                    val (status, text) = answer(call)
                    val body = text.toByteArray()
                    socket.getOutputStream().write(
                        "HTTP/1.1 $status Answer\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n".toByteArray() + body)
                }
            } catch (_: IOException) {}
        }

        private fun line(input: InputStream): String {
            val bytes = ByteArrayOutputStream()
            while (true) {
                val byte = input.read()
                if (byte < 0 || byte == '\n'.code) break
                if (byte != '\r'.code) bytes.write(byte)
            }
            return bytes.toString()
        }

        override fun close() {
            server.close()
            serving.join()
        }
    }

    private fun http(station: Station, token: String = "test-account-token") = MobileCredentialHTTP(station.origin) { token }

    private fun failure(block: suspend () -> Unit) = assertThrows(MobileCredentialStationFailure::class.java) { runBlocking { block() } }

    @Test fun stateReadsTheManagerRouteWithTheAccountToken() {
        Station { 200 to JSONObject().put("v", 1).put("directory", signed).put("manifests", JSONObject().put(scope, signed)).toString() }.use { station ->
            val state = runBlocking { http(station).state(genesis) }
            assertEquals("statement", state.directory?.statement?.let(::String))
            assertEquals(64, state.directory?.signature?.size)
            assertEquals(setOf(scope), state.manifests.keys)

            val call = station.calls.single()
            assertEquals("GET", call.method)
            assertEquals("/api/remote/v1/logs/$genesis/cred", call.target)
            assertEquals("Bearer test-account-token", call.headers["authorization"])
        }
        // No credentials yet.
        Station { 200 to """{"v":1,"directory":null,"manifests":{}}""" }.use { station ->
            val state = runBlocking { http(station).state(genesis) }
            assertNull(state.directory)
            assertTrue(state.manifests.isEmpty())
        }
    }

    @Test fun strictParsingRefusesWhatTheStationNeverSends() {
        val short = MobileCredentialWire.text(ByteArray(63) { 7 })
        val bad = listOf(
            """{"v":1,"directory":null,"manifests":{},"extra":1}""",
            """{"v":2,"directory":null,"manifests":{}}""",
            """{"v":1,"directory":{"statement":"$statement","signature":"$short"},"manifests":{}}""",
            """{"v":1,"directory":{"statement":"$statement","signature":"$signature","x":1},"manifests":{}}""",
            """{"v":1,"directory":{"statement":"$statement\n","signature":"$signature"},"manifests":{}}""",
            """{"v":1,"directory":null,"manifests":{"NOT-HEX":$signed}}""",
            """{"v":1,"directory":null}""",
            "not json",
        )
        for (body in bad) Station { 200 to body }.use { station ->
            assertEquals(body, MobileCredentialStationFailure.INVALID_RESPONSE, failure { http(station).state(genesis) }.reason)
        }
    }

    @Test fun rowsAskForValuesAndRefuseNamesNotAskedFor() {
        val row = JSONObject().put("row", signed).put("value", "c1.v").put("name", "c1.n")
        var rows = JSONObject().put(nameHmac, row)
        Station { 200 to JSONObject().put("v", 1).put("rows", rows).toString() }.use { station ->
            val served = runBlocking { http(station).rows(genesis, scope, listOf(nameHmac)) }
            assertEquals(setOf(nameHmac), served.keys)
            assertEquals("c1.v", served.getValue(nameHmac).value)
            assertEquals("c1.n", served.getValue(nameHmac).name)

            val call = station.calls.single()
            assertEquals("POST", call.method)
            assertEquals("/api/remote/v1/logs/$genesis/cred/read", call.target)
            val body = JSONObject(String(call.body))
            assertEquals(setOf("v", "form", "scope", "names"), MobileCredentialWire.names(body))
            assertEquals("values", body.getString("form"))
            assertEquals(scope, body.getString("scope"))
            assertEquals(JSONArray().put(nameHmac).toString(), body.getJSONArray("names").toString())

            rows = JSONObject().put(nameHmac, row).put("00".repeat(32), row)
            assertEquals("a row not asked for", MobileCredentialStationFailure.INVALID_RESPONSE,
                failure { http(station).rows(genesis, scope, listOf(nameHmac)) }.reason)
            rows = JSONObject().put(nameHmac, JSONObject().put("row", signed).put("name", "c1.n"))
            assertEquals("a row with no value", MobileCredentialStationFailure.INVALID_RESPONSE,
                failure { http(station).rows(genesis, scope, listOf(nameHmac)) }.reason)

            // Nothing is sent for a read the Station would refuse.
            val sent = station.calls.size
            for (names in listOf(listOf(nameHmac, nameHmac), emptyList(), listOf("EF".repeat(32)), List(65) { "%064x".format(it) })) {
                assertThrows(IllegalArgumentException::class.java) { runBlocking { http(station).rows(genesis, scope, names) } }
            }
            assertThrows(IllegalArgumentException::class.java) { runBlocking { http(station).rows("12".repeat(31), scope, listOf(nameHmac)) } }
            assertEquals(sent, station.calls.size)
        }
    }

    @Test fun statusesMapToWhatTheCustodianActsOn() {
        for ((status, reason, detail) in listOf(
            Triple(401, MobileCredentialStationFailure.UNAUTHORIZED, ""),
            Triple(404, MobileCredentialStationFailure.NOT_FOUND, ""),
            Triple(409, MobileCredentialStationFailure.CONFLICT, "the directory moved on"),
            Triple(413, MobileCredentialStationFailure.TOO_LARGE, ""),
            Triple(422, MobileCredentialStationFailure.REJECTED, "directory: bad signature"),
            Triple(429, MobileCredentialStationFailure.RATE_LIMITED, ""),
            Triple(503, MobileCredentialStationFailure.UNAVAILABLE, ""),
            Triple(400, MobileCredentialStationFailure.REFUSED, "invalid"),
        )) {
            // The Station's words are shown plainly: no control or format characters.
            val words = JSONObject().put("error", "e").put("detail", detail.ifEmpty { "x" } + "\u202e\u0007").toString()
            Station { status to words }.use { station ->
                val failed = failure { http(station).commit(genesis, "{}".toByteArray()) }
                assertEquals("$status", reason, failed.reason)
                assertEquals("$status", detail, failed.detail)
                assertEquals("$status", 400.takeIf { it == status }, failed.status)
                assertEquals("/api/remote/v1/logs/$genesis/cred/commit", station.calls.single().target)
                assertEquals("{}", String(station.calls.single().body))
            }
        }
        val hash = "34".repeat(32)
        Station { 200 to """{"v":1,"counter":7,"hash":"$hash"}""" }.use { station ->
            assertEquals(MobileCredentialFloorRecord(7uL, hash), runBlocking { http(station).commit(genesis, "{}".toByteArray()) })
            // More than the Station takes in one commit is never sent.
            val large = ByteArray(MobileCredentialWire.MAX_COMMIT + 1)
            assertEquals(MobileCredentialStationFailure.TOO_LARGE, failure { http(station).commit(genesis, large) }.reason)
            assertEquals(MobileCredentialStationFailure.TOO_LARGE, failure { http(station).grants(genesis, large) }.reason)
            assertEquals(1, station.calls.size)
        }
        val closed = Station { 200 to "{}" }.also { it.close() }
        assertEquals(MobileCredentialStationFailure.UNAVAILABLE, failure { http(closed).state(genesis) }.reason)
    }

    @Test fun onlyHTTPSOrLoopbackStationsAndNoCredentialsInTheURL() {
        for (url in listOf("http://station.example", "https://user:pass@station.example", "ftp://station.example", "ws://station.example/ws",
            "not a url")) {
            val refused = assertThrows(url, MobileCredentialStationFailure::class.java) { MobileCredentialHTTP(url) { "t" } }
            assertEquals(url, MobileCredentialStationFailure.INSECURE_URL, refused.reason)
        }
        for (url in listOf("https://station.example", "wss://station.example/ws", "http://127.0.0.1:8080", "ws://localhost:3000")) {
            MobileCredentialHTTP(url) { "t" }
        }
    }

    @Test fun nothingIsSentWithoutAnAccountToken() {
        Station { 200 to """{"v":1,"directory":null,"manifests":{}}""" }.use { station ->
            for (token in listOf("", "two words")) {
                assertEquals(MobileCredentialStationFailure.UNAUTHORIZED, failure { http(station, token).state(genesis) }.reason)
            }
            assertTrue(station.calls.isEmpty())
        }
    }

    @Test fun fetchLogAndDevicesParseTheirEntries() {
        val key = MobileCredentialWire.text(ByteArray(32) { 1 })
        val device = JSONObject().put("host_trust_gen", 2).put("certificate", signed).put("host_channel_pub", key).put("nonce_a", key)
            .put("nonce_s", key).put("uploaded_at", 5)
        val fetch = JSONObject().put("seq", 9).put("device_id", "dev-1").put("scope", scope).put("name", nameHmac).put("version", 3)
            .put("first_at", 10).put("last_at", 20).put("count", 2)
        Station { call ->
            200 to when {
                call.target.contains("/cred/fetches") -> JSONObject().put("v", 1).put("next", 9).put("fetches", JSONArray().put(fetch))
                call.method == "PUT" -> JSONObject().put("v", 1).put("device", device)
                call.target.endsWith("/cred/grants") -> JSONObject().put("v", 1)
                else -> JSONObject().put("v", 1).put("devices", JSONObject().put("dev-1", device))
            }.toString()
        }.use { station ->
            val page = runBlocking { http(station).fetches(genesis, 4uL) }
            assertEquals(9uL, page.next)
            assertEquals(listOf(MobileCredentialFetch(9uL, "dev-1", scope, nameHmac, 3uL, 10uL, 20uL, 2uL)), page.entries)
            assertEquals("/api/remote/v1/logs/$genesis/cred/fetches?after=4", station.calls.last().target)
            runBlocking { http(station).fetches(genesis, null) }
            assertEquals("/api/remote/v1/logs/$genesis/cred/fetches", station.calls.last().target)

            val devices = runBlocking { http(station).devices(genesis) }
            assertEquals(setOf("dev-1"), devices.keys)
            assertEquals(2uL, devices.getValue("dev-1").hostTrustGen)
            assertEquals("/api/remote/v1/logs/$genesis/cred/devices", station.calls.last().target)

            // A certificate goes up as the manager made it, to its device's own path.
            val certificate = devices.getValue("dev-1")
            runBlocking { http(station).putDevice(genesis, "dev-1", certificate.uploadBody()) }
            val put = station.calls.last()
            assertEquals("PUT", put.method)
            assertEquals("/api/remote/v1/logs/$genesis/cred/devices/dev-1", put.target)
            val sent = JSONObject(String(put.body))
            assertEquals(setOf("v", "certificate", "host_channel_pub", "nonce_a", "nonce_s"), MobileCredentialWire.names(sent))
            assertEquals(signed.toString(), sent.getJSONObject("certificate").toString())
            assertEquals(key, sent.getString("nonce_s"))
            val calls = station.calls.size
            for (name in listOf("dev-1/../dev-2", "..", "dev 1")) {
                assertThrows(name, IllegalArgumentException::class.java) { runBlocking { http(station).putDevice(genesis, name, certificate.uploadBody()) } }
            }
            assertEquals(calls, station.calls.size)

            runBlocking { http(station).grants(genesis, """{"grants":[],"v":1}""".toByteArray()) }
            assertEquals("POST", station.calls.last().method)
            assertEquals("/api/remote/v1/logs/$genesis/cred/grants", station.calls.last().target)
        }
    }

    // The host lock (designs/projects/host-lock-station.md)

    private val lock = MobileCredentialSigned("statement".toByteArray(), ByteArray(64) { 7 })
    private val lockRoute = "/api/remote/v1/logs/$genesis/hosts/dev-1/lock"

    private fun <T> custody(answer: (Call) -> Pair<Int, String>, block: suspend (MobileCustodyStation) -> T): Pair<Result<T>, List<Call>> =
        Station(answer).use { station ->
            val custody = MobileCustodyStation(station.origin.replace("ws://", "http://").removeSuffix("/ws")) { "test-account-token" }
            runBlocking { runCatching { block(custody) } } to station.calls.toList()
        }

    @Test fun aHostsLockIsReadAndStoredOnItsRoute() {
        val (read, reads) = custody({ 200 to JSONObject().put("lock", signed).toString() }) { it.hostLock(genesis, "dev-1") }
        assertEquals("statement", String(requireNotNull(read.getOrThrow()).statement))
        assertEquals("GET $lockRoute", "${reads.single().method} ${reads.single().target}")
        assertEquals("Bearer test-account-token", reads.single().headers["authorization"])
        assertNull(custody({ 200 to """{"lock":null}""" }) { it.hostLock(genesis, "dev-1") }.first.getOrThrow())

        val (stored, stores) = custody({ 200 to """{"counter":3}""" }) { it.storeHostLock(genesis, "dev-1", lock) }
        assertEquals(MobileHostLockStore.Stored(3uL), stored.getOrThrow())
        assertEquals("PUT $lockRoute", "${stores.single().method} ${stores.single().target}")
        val sent = MobileCredentialSigned.parse(JSONObject(String(stores.single().body)))
        assertArrayEquals(lock.statement, sent.statement)
        assertArrayEquals(lock.signature, sent.signature)
    }

    @Test fun aLockConflictCarriesWhatTheStationHolds() {
        val conflict = """{"error":{"code":"lock_conflict"},"lock":"""
        val held = custody({ 409 to "$conflict$signed}" }) { it.storeHostLock(genesis, "dev-1", lock) }.first.getOrThrow()
        assertEquals("statement", String(requireNotNull((held as MobileHostLockStore.Conflict).lock).statement))
        val none = custody({ 409 to "${conflict}null}" }) { it.storeHostLock(genesis, "dev-1", lock) }.first.getOrThrow()
        assertNull((none as MobileHostLockStore.Conflict).lock)

        for ((status, body) in listOf(409 to """{"error":{"code":"lock_conflict"}}""", 409 to """{"error":{"code":"other"},"lock":null}""",
            403 to """{"error":{"code":"lock_refused"}}""", 503 to """{"error":{"code":"lock_unavailable"}}""", 200 to "{}",
            200 to """{"counter":"3"}""", 200 to """{"counter":3,"lock":null}""")) {
            assertTrue(body, custody({ status to body }) { it.storeHostLock(genesis, "dev-1", lock) }.first.isFailure)
        }
        for (body in listOf("{}", """{"lock":"x"}""", """{"lock":{"statement":"c3Q="}}""", """{"lock":null,"copies":false}"""))
            assertTrue(body, custody({ 200 to body }) { it.hostLock(genesis, "dev-1") }.first.isFailure)
    }

    @Test fun anUnlockIsReportedWithTheChallengesProofAndNoBody() {
        val challenge = "C".repeat(43)
        val signature = ByteArray(64) { 0xfb.toByte() }
        val (reported, calls) = custody({ 204 to "" }) { it.unlocked(genesis, "dev-1", "dev-phone", challenge, signature) }
        reported.getOrThrow()
        val call = calls.single()
        assertEquals("POST /api/remote/v1/logs/$genesis/hosts/dev-1/custody/dev-phone/unlocked", "${call.method} ${call.target}")
        assertEquals(0, call.body.size)
        assertEquals(challenge, call.headers["astation-custody-challenge"])
        assertEquals("the proof is base64url without padding", java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(signature),
            call.headers["astation-custody-signature"])

        val absent = custody({ 409 to """{"error":{"code":"host_not_connected"}}""" }) {
            it.unlocked(genesis, "dev-1", "dev-phone", challenge, signature)
        }.first.exceptionOrNull()
        assertEquals("host_not_connected", (absent as MobileCustodyStationFailure).code)
        assertTrue("only 204 says it", custody({ 200 to "{}" }) {
            it.unlocked(genesis, "dev-1", "dev-phone", challenge, signature)
        }.first.isFailure)
    }
}

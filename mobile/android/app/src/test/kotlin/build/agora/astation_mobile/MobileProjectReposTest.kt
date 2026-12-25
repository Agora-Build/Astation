package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Collections
import kotlin.concurrent.thread
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ProjectInfo
import uniffi.atem_client_ffi.ProjectReposData

/**
 * The repos document's two Station calls on the JVM (the cases of native-remote's RemoteProjectReposTests), against a
 * loopback socket. The core's document work needs a device, so [Core] stands in for it.
 */
class MobileProjectReposTest {
    private val project = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val other = "7b1e2c3d-4f5a-4b6c-8d7e-9f0a1b2c3d4e"
    private val genesis = "12".repeat(32)
    private val device = "dev-phone"
    private val time = 1_798_761_600_000L
    private val key = AccountKey("0123abcd", ByteArray(32) { 0x55 })
    private val spare = AccountKey("4567cdef", ByteArray(32) { 0x66 })
    private val repos = listOf("github.com/agora-build/atem", "github.com/agora-build/astation")
    private val core = Core()
    private val built = core.build(project, repos)
    private val sealed = core.seal(key.kid, key.k, built.document).toByteArray()
    private val signature = ByteArray(64) { 1 }
    private val signed = mutableListOf<ByteArray>()

    /**
     * Stands in for the core. A document is its project and its sorted repos, one a line; a sealed text is `e1.`, the
     * kid, the key and the document. A refusal is the core's own error.
     */
    private class Core {
        /** Each open's kid, key and project. */
        val opened = mutableListOf<Triple<String, String, String>>()
        /** Each accept's hash and project. */
        val accepted = mutableListOf<Pair<String, String>>()

        fun read(document: ByteArray): ProjectReposData {
            val lines = String(document).lines()
            return ProjectReposData(lines.first(), lines.drop(1), document, MobileManagerCoding.hex(MobileManagerCoding.sha256(document)))
        }

        fun build(project: String, repos: List<String>): ProjectReposData {
            if (repos.isEmpty()) throw AtemException.Repos("malformed", "")
            return read((listOf(project) + repos.sorted()).joinToString("\n").toByteArray())
        }

        fun seal(kid: String, key: ByteArray, document: ByteArray) = "e1.$kid.${MobileManagerCoding.hex(key)}.${String(document)}"

        fun kid(text: String) = Regex("e1\\.([0-9a-f]{8})\\..*", RegexOption.DOT_MATCHES_ALL).matchEntire(text)?.groupValues?.get(1)
            ?: throw AtemException.Field("malformed", "")

        fun open(kid: String, key: ByteArray, project: String, text: String): ByteArray {
            opened += Triple(kid, MobileManagerCoding.hex(key), project)
            val parts = text.split('.', limit = 4)
            if (parts[1] != kid || parts[2] != MobileManagerCoding.hex(key)) throw AtemException.Field("auth_failed", "")
            return parts[3].toByteArray()
        }

        fun accept(document: ByteArray, reposHash: String, project: String): ProjectReposData {
            accepted += reposHash to project
            val read = read(document)
            if (read.reposHash != reposHash) throw AtemException.Repos("digest_mismatch", "")
            if (read.projectId != project) throw AtemException.Repos("wrong_project", "")
            return read
        }
    }

    private class Call(val method: String, val target: String, val headers: Map<String, String>, val body: ByteArray)

    /** A loopback Station that gives each request [answer]'s status and body, and keeps the requests it got. */
    private class Station(private val answer: (Call) -> Pair<Int, ByteArray>) : AutoCloseable {
        private val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        val origin = "http://127.0.0.1:${server.localPort}"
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
                    val (status, body) = answer(call)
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

        val methods get() = calls.map { it.method }

        override fun close() {
            server.close()
            serving.join()
        }
    }

    private fun client(station: Station, token: String = "synthetic-test-token") = MobileProjectRepos(station.origin, { token },
        core::build, core::seal, core::kid, core::open, core::accept, core::read)

    private fun sign(input: ByteArray): ByteArray {
        signed += input
        return signature
    }

    private fun target(reposHash: String) = "/api/project-repos/$reposHash?id=dev-phone&genesis=$genesis"

    private fun read(station: Station, project: String = this.project, reposHash: String = built.reposHash,
        keys: List<AccountKey> = listOf(key), device: String = this.device) =
        runBlocking { client(station).read(project, reposHash, keys, genesis, device) }

    private fun reseal(station: Station, reposHash: String = built.reposHash) =
        runBlocking { client(station).reseal(project, reposHash, listOf(key, spare), spare, genesis, device, time, ::sign) }

    private fun failure(block: () -> Unit) = assertThrows(MobileProjectReposFailure::class.java) { block() }

    @Test fun aSaveSendsOneSignedPutOfTheSealedDocument() {
        Station { 204 to ByteArray(0) }.use { station ->
            val hash = runBlocking { client(station).save(project, repos, key, genesis, device, time, ::sign) }
            assertEquals("the hash of the document it stored", built.reposHash, hash)

            val call = station.calls.single()
            assertEquals("PUT", call.method)
            assertEquals(target(hash), call.target)
            assertEquals("Bearer synthetic-test-token", call.headers["authorization"])
            assertEquals("text/plain; charset=utf-8", call.headers["content-type"])
            assertEquals("the document sealed under the key", String(sealed), String(call.body))

            // The device signed the path and the body as the Station received them.
            assertEquals(listOf(MobileManagerCoding.hex(MobileRowsRequest.input(device, genesis, "PUT", call.target, call.body, time))),
                signed.map(MobileManagerCoding::hex))
            assertEquals("1798761600000", call.headers["astation-device-time"])
            assertEquals(MobileManagerCoding.text(signature), call.headers["astation-device-signature"])
        }
    }

    @Test fun aReadOpensTheCopyWithTheKeyItNamesAndAcceptsIt() {
        Station { 200 to sealed }.use { station ->
            assertEquals(repos.sorted(), read(station, keys = listOf(spare, key)))

            val call = station.calls.single()
            assertEquals("GET", call.method)
            assertEquals(target(built.reposHash), call.target)
            assertEquals("Bearer synthetic-test-token", call.headers["authorization"])
            assertNull("the Station asks none of a read", call.headers["astation-device-signature"])
            assertNull(call.headers["astation-device-time"])
            assertEquals(0, call.body.size)
        }
        assertEquals(listOf(Triple(key.kid, MobileManagerCoding.hex(key.k), project)), core.opened)
        assertEquals(listOf(built.reposHash to project), core.accepted)
        assertTrue(signed.isEmpty())
    }

    @Test fun aCopyIsAcceptedAgainstTheHashAndTheProjectAskedFor() {
        Station { 200 to sealed }.use { station ->
            val digest = "ab".repeat(32)
            var refusal = assertThrows(AtemException.Repos::class.java) { read(station, reposHash = digest) }
            assertEquals("not the document asked for", "digest_mismatch", refusal.code)
            refusal = assertThrows(AtemException.Repos::class.java) { read(station, project = other) }
            assertEquals("wrong_project", refusal.code)
            assertEquals(listOf(digest to project, built.reposHash to other), core.accepted)
            assertEquals(listOf(project, other), core.opened.map { it.third })
        }
    }

    @Test fun aCopyUnderAKeyTheCallerDoesntHoldNamesItsKid() {
        Station { 200 to sealed }.use { station ->
            val missing = failure { read(station, keys = listOf(spare)) }
            assertEquals("missing_key", missing.reason)
            assertEquals("0123abcd", missing.kid)
        }
        assertTrue(core.opened.isEmpty())
    }

    @Test fun eachStationAnswerToAReadIsItsOwnResult() {
        Station { 404 to """{"error":"repos document not found"}""".toByteArray() }.use { station ->
            assertNull("the Station keeps no copy", read(station))
        }
        val unavailable = """{"error":"temporarily unavailable"}""".toByteArray()
        val large = core.seal(key.kid, key.k, core.build(project, listOf("r".repeat(MobileProjectRepos.MAXIMUM_SEALED))).document)
        for ((status, body, reason) in listOf(
            Triple(401, """{"error":"account login required"}""".toByteArray(), "unauthorized"),
            Triple(403, """{"error":"this login's device list doesn't name this device"}""".toByteArray(), "refused"),
            Triple(500, unavailable, "unavailable"),
            Triple(503, unavailable, "unavailable"),
            Triple(200, "not a sealed text".toByteArray(), "invalid_response"),
            Triple(200, sealed + 0xff.toByte(), "invalid_response"),
            Triple(200, large.toByteArray(), "invalid_response"),
            Triple(201, sealed, "invalid_response"),
        )) Station { status to body }.use { station ->
            val failed = failure { read(station) }
            assertEquals("$status", reason, failed.reason)
            assertEquals("$status", 403.takeIf { it == status }, failed.status)
            assertEquals(listOf("GET"), station.methods)
        }
        assertTrue("nothing over the limit is opened", core.opened.isEmpty())

        val closed = Station { 200 to sealed }.also { it.close() }
        assertEquals("unavailable", failure { read(closed) }.reason)
    }

    @Test fun aCopyAtTheSizeLimitIsRead() {
        val room = MobileProjectRepos.MAXIMUM_SEALED - core.seal(key.kid, key.k, core.build(project, listOf("")).document).length
        val full = core.build(project, listOf("r".repeat(room)))
        val text = core.seal(key.kid, key.k, full.document)
        assertEquals(MobileProjectRepos.MAXIMUM_SEALED, text.length)
        Station { 200 to text.toByteArray() }.use { station ->
            assertEquals(full.repos, read(station, reposHash = full.reposHash))
        }
    }

    @Test fun aSaveMapsTheStationsRefusals() {
        for ((status, reason) in listOf(403 to "refused", 413 to "refused", 401 to "unauthorized", 500 to "unavailable",
            200 to "invalid_response")) Station { status to """{"error":"words"}""".toByteArray() }.use { station ->
            val failed = failure { runBlocking { client(station).save(project, repos, key, genesis, device, time, ::sign) } }
            assertEquals("$status", reason, failed.reason)
            assertEquals("$status", status.takeIf { reason == "refused" }, failed.status)
        }
    }

    @Test fun nothingIsSentForAnInputTheChecksRefuse() {
        Station { 204 to ByteArray(0) }.use { station ->
            // A hash or device id that would change the signed path.
            assertThrows(IllegalArgumentException::class.java) { read(station, reposHash = "AB".repeat(32)) }
            assertThrows(IllegalArgumentException::class.java) { read(station, device = "dev-phone&id=dev-mac") }
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { client(station).reseal(project, built.reposHash, listOf(key), spare, "12".repeat(31), device, time, ::sign) }
            }

            val refusal = assertThrows(AtemException.Repos::class.java) {
                runBlocking { client(station).save(project, emptyList(), key, genesis, device, time, ::sign) }
            }
            assertEquals("the core refuses an empty list", "malformed", refusal.code)

            for (token in listOf("", "two words")) {
                val failed = failure { runBlocking { client(station, token).read(project, built.reposHash, listOf(key), genesis, device) } }
                assertEquals("unauthorized", failed.reason)
            }
            assertTrue(station.calls.isEmpty())
            assertTrue(signed.isEmpty())
        }
    }

    /** Before a new account key goes on: the same bytes under the new key, at the same digest. */
    @Test fun aResealStoresTheSameDocumentUnderTheNewKey() {
        Station { if (it.method == "GET") 200 to sealed else 204 to ByteArray(0) }.use { station ->
            assertTrue(reseal(station))
            assertEquals(listOf("GET", "PUT"), station.methods)
            assertEquals(listOf(target(built.reposHash), target(built.reposHash)), station.calls.map { it.target })
            val put = station.calls.last()
            assertEquals("the same document, sealed under the new key", core.seal(spare.kid, spare.k, built.document), String(put.body))
            assertEquals(listOf(MobileManagerCoding.hex(MobileRowsRequest.input(device, genesis, "PUT", put.target, put.body, time))),
                signed.map(MobileManagerCoding::hex))
            assertEquals(MobileManagerCoding.text(signature), put.headers["astation-device-signature"])
            assertNull(station.calls.first().headers["astation-device-signature"])
            assertEquals(listOf(built.reposHash to project), core.accepted)
        }
    }

    /** The `on` waits for every live project's document, so one that isn't stored ends it. */
    @Test fun everyLiveProjectsDocumentIsSealedAgainOrTheResealFails() {
        val second = core.build(other, repos)
        val stored = mapOf(target(built.reposHash) to sealed, target(second.reposHash) to core.seal(key.kid, key.k, second.document).toByteArray())
        val projects = listOf(ProjectInfo(project, "Astation", "astation-dev", listOf("dev-1"), true, built.reposHash),
            ProjectInfo("9d2f6b1c-0a3e-4c5d-8b7a-6f1e2d3c4b5a", "No repos", "no-repos", emptyList(), false, null),
            ProjectInfo(other, "Atem", "atem", emptyList(), false, second.reposHash))
        fun all(station: Station) = runBlocking {
            client(station).resealAll(projects, listOf(key, spare), spare, genesis, device, { time }, ::sign)
        }
        Station { if (it.method == "GET") 200 to stored.getValue(it.target) else 204 to ByteArray(0) }.use { station ->
            all(station)
            assertEquals(listOf("GET", "PUT", "GET", "PUT"), station.methods)
            assertEquals(listOf(built, second).map { core.seal(spare.kid, spare.k, it.document) },
                station.calls.filter { it.method == "PUT" }.map { String(it.body) })
        }
        Station { if (it.method == "GET") 200 to stored.getValue(it.target) else 503 to ByteArray(0) }.use { station ->
            assertEquals("unavailable", failure { all(station) }.reason)
        }
        Station { if (it.method == "PUT") 204 to ByteArray(0) else stored[it.target]?.takeIf { _ -> it.target == target(built.reposHash) }
            ?.let { copy -> 200 to copy } ?: (404 to ByteArray(0)) }.use { station ->
            assertEquals("the Station holds no copy", 404, failure { all(station) }.status)
        }
    }

    @Test fun aResealStoresNothingWithoutAnAcceptedCopy() {
        // No copy: nothing to seal again, and nothing is sent after the read.
        Station { 404 to ByteArray(0) }.use { station ->
            assertFalse(reseal(station))
            assertEquals(listOf("GET"), station.methods)
        }
        // A copy that isn't the one the hash names is never stored again.
        Station { if (it.method == "GET") 200 to sealed else 204 to ByteArray(0) }.use { station ->
            val refusal = assertThrows(AtemException.Repos::class.java) { reseal(station, reposHash = "ab".repeat(32)) }
            assertEquals("digest_mismatch", refusal.code)
            assertEquals(listOf("GET"), station.methods)
        }
        assertTrue(signed.isEmpty())
    }
}

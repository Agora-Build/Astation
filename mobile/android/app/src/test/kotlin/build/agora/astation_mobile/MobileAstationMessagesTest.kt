package build.agora.astation_mobile

import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import kotlin.concurrent.thread
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

/**
 * The `astation_message` hints on the JVM: the Station call, and the custody poll's read of them with [receive] standing
 * in for the reader. The reader (the core's verification, opening and book) and the poll around the read need a device.
 */
class MobileAstationMessagesTest {
    private val genesis = "ab".repeat(32)
    private val station = Station()
    private val hinted = mutableListOf<MobileAstationMessage>()
    private val taken = mutableSetOf<String>()

    private class Station : MobileCustodyStationApi {
        var texts = listOf<String>()
        var failure: Exception? = null
        val asked = mutableListOf<Pair<String, String>>()
        override suspend fun challenge(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun copy(genesis: String, host: String, device: String, challenge: String, signature: ByteArray) =
            throw UnsupportedOperationException()
        override suspend fun unlockHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun keyHints(genesis: String, device: String) = throw UnsupportedOperationException()
        override suspend fun hostLock(genesis: String, host: String) = throw UnsupportedOperationException()
        override suspend fun storeHostLock(genesis: String, host: String, lock: MobileCredentialSigned) = throw UnsupportedOperationException()
        override suspend fun unlocked(genesis: String, host: String, device: String, challenge: String, signature: ByteArray) =
            throw UnsupportedOperationException()
        override suspend fun messageHints(genesis: String, device: String): List<String> {
            asked += genesis to device
            failure?.let { throw it }
            return texts
        }
    }

    private fun member(vararg roles: String, status: MemberStatusKind = MemberStatusKind.ACTIVE, auth: KeyAlg = KeyAlg.P256) =
        MemberInfo("dev-phone", "native", roles.toList(), status, null, PublicKeyData(auth, ByteArray(0)),
            PublicKeyData(KeyAlg.X25519, ByteArray(32)), null, null, "{}")

    private fun message(id: String) = MobileAstationMessage("acct-test-1", "host-a", 1uL, id, null, "I need a Docker Hub token",
        1_793_264_004_000uL)

    /** As the reader answers: a message for a hint's first copy, null for a repeat, a refusal for one that doesn't check. */
    private fun receive(json: String): MobileAstationMessage? {
        require(json != "unsigned")
        return if (taken.add(json)) message(json) else null
    }

    private fun poll(member: MemberInfo?) = runBlocking {
        MobileCustody.readMessageHints(station, genesis, member, ::receive) { hinted += it }
    }

    @Test fun messageHintsAreReadFromTheirRoute() {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
            server.soTimeout = 2_000
            var request: String? = null
            val serving = thread {
                server.accept().use { socket ->
                    val lines = socket.getInputStream().bufferedReader()
                    request = lines.readLine()
                    while (!lines.readLine().isNullOrEmpty()) {}
                    val body = """{"hints":["{\"body\":{}}"]}"""
                    socket.getOutputStream().write(
                        "HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
                }
            }
            val read = runBlocking {
                MobileCustodyStation("http://127.0.0.1:${server.localPort}") { "token" }.messageHints(genesis, "dev-phone")
            }
            serving.join()
            assertEquals("GET /api/remote/v1/logs/$genesis/message-hints/dev-phone HTTP/1.1", request)
            assertEquals(listOf("""{"body":{}}"""), read)
        }
    }

    @Test fun aManagersPollHandsOverEachNewMessageOnce() {
        station.texts = listOf("m1", "m2")
        poll(member("control", "manage"))
        assertEquals(listOf(message("m1"), message("m2")), hinted)
        station.texts = listOf("m1", "m2", "m3")
        poll(member("control", "manage"))
        assertEquals("the repeats aren't handed over again", listOf(message("m1"), message("m2"), message("m3")), hinted)
        assertEquals(listOf(genesis to "dev-phone", genesis to "dev-phone"), station.asked)
    }

    @Test fun aManagerThatIsNoCustodianReadsThemAndAMemberWithoutManageDoesntAsk() {
        station.texts = listOf("m1")
        // The core's `NOT_P256` standing: a manager, never a custodian.
        poll(member("manage", auth = KeyAlg.ED25519))
        assertEquals(1, station.asked.size)
        assertEquals(listOf(message("m1")), hinted)

        station.texts = listOf("m2")
        for (other in listOf(member("control"), member("view"), member("manage", status = MemberStatusKind.PENDING),
            member("manage", status = MemberStatusKind.REMOVED), null)) poll(other)
        assertEquals("only a member in effect holding manage asks", 1, station.asked.size)
        assertEquals(1, hinted.size)
    }

    @Test fun aFailingReadLeavesThePollGoing() {
        station.failure = IOException("unavailable")
        poll(member("manage"))
        assertEquals(1, station.asked.size)
        assertTrue(hinted.isEmpty())

        station.failure = null
        station.texts = listOf("unsigned", "m1")
        poll(member("manage"))
        assertEquals("a refused hint doesn't stop the ones after it", listOf(message("m1")), hinted)

        station.failure = CancellationException("the app left the front")
        assertThrows(CancellationException::class.java) { poll(member("manage")) }
    }
}

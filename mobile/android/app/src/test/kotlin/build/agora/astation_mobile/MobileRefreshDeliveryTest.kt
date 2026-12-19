package build.agora.astation_mobile

import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketTimeoutException
import java.net.URL
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test

// Runs on the JVM's HttpURLConnection; the device's stack follows the same connect-then-write contract.
class MobileRefreshDeliveryTest {
    private val body = "grant_type=refresh_token&refresh_token=one-use".toByteArray()
    private fun post(port: Int) = (URL("http://127.0.0.1:$port/token").openConnection() as HttpURLConnection).apply {
        requestMethod = "POST"; doOutput = true; connectTimeout = 2_000; setFixedLengthStreamingMode(body.size)
    }

    @Test fun refusedConnectionNeverSentTheRefreshCredential() {
        val port = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { it.localPort }
        assertThrows(MobileRequestNotSent::class.java) { connectBeforeSpending(post(port)) }
    }

    @Test fun connectingSendsNoCredentialBeforeTheBodyIsWritten() {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
            server.soTimeout = 2_000
            val connection = post(server.localPort)
            connectBeforeSpending(connection)
            server.accept().use { socket ->
                socket.soTimeout = 300
                val received = ByteArray(4096)
                var count = 0
                try {
                    while (count < received.size) {
                        val read = socket.getInputStream().read(received, count, received.size - count)
                        if (read < 0) break
                        count += read
                    }
                } catch (_: SocketTimeoutException) {}
                assertFalse(String(received, 0, count).contains("refresh_token"))
            }
            connection.disconnect()
        }
    }
}

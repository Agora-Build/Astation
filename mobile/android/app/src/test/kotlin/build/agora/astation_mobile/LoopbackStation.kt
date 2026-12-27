package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Collections
import kotlin.concurrent.thread

/** A loopback Station that gives each request [answer]'s status and body, and keeps the requests it got. */
internal class LoopbackStation(private val answer: (Call) -> Pair<Int, ByteArray>) : AutoCloseable {
    class Call(val method: String, val target: String, val headers: Map<String, String>, val body: ByteArray)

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

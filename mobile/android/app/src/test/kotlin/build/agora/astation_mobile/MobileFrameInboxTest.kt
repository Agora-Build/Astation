package build.agora.astation_mobile

import java.io.IOException
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class MobileFrameInboxTest {
    @Test fun `a chat's whole history arrives while the app is busy`() = runBlocking {
        val inbox = MobileFrameInbox()
        val refused = AtomicReference<Throwable>()
        val socket = thread { runCatching { repeat(60) { inbox.put(byteArrayOf(it.toByte())) } }.onFailure(refused::set) }
        delay(100)
        withTimeout(5_000) { repeat(60) { assertArrayEquals(byteArrayOf(it.toByte()), inbox.take()) } }
        socket.join(1_000)
        assertNull(refused.get())
    }

    @Test fun `closing releases a socket that waits`() {
        val inbox = MobileFrameInbox()
        val refused = AtomicReference<Throwable>()
        val socket = thread { runCatching { repeat(60) { inbox.put(byteArrayOf(0)) } }.onFailure(refused::set) }
        Thread.sleep(100)
        inbox.close()
        socket.join(1_000)
        assertTrue(refused.get() is IllegalStateException)
    }

    @Test fun `what arrived before the end is still read`() = runBlocking {
        val inbox = MobileFrameInbox()
        inbox.put(byteArrayOf(1))
        inbox.end(IOException("Station channel closed"))
        assertArrayEquals(byteArrayOf(1), inbox.take())
        assertEquals("Station channel closed", assertThrows(IOException::class.java) { runBlocking { inbox.take() } }.message)
    }
}

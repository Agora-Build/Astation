package build.agora.astation_mobile

import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** How long the hosts' links stay once Astation is left, with a discussion and without one. */
class MobileLingerTest {
    private class Chat : MobileTalkChat {
        override var context = MobileTalkContext("Claude", "Portal", null, "Genie", "Ready", emptyList())
        override var hasNews = false
        override var approvals = emptySet<String>()
        override fun send(text: String) = "message"
        override fun delivery(message: String) = MobileTalkDelivery.Sending
    }

    private inner class Phone(scope: CoroutineScope) {
        var time = 0L
        var front = true
        var closed = 0
        var ended = 0
        val said = mutableListOf<Any?>()
        val voice = MadeUpVoice()
        private val app = object : MobileDiscussion.App {
            override suspend fun open(target: Map<*, *>, allowed: Boolean) = null
            override fun chat(target: Map<*, *>, about: Map<*, *>) = MobileDiscussion.Chat(target, Chat(), MadeUpCanvas())
            override fun switched(chat: String) {}
            override fun ended() { ended++; linger.begin() }
        }
        val discussion: MobileDiscussion = MobileDiscussion(noClock, app)
        val linger = MobileLinger(scope, { time }, { front || discussion.isRunning }, { closed++ }, time = 40)

        init {
            discussion.onListen(null, object : EventChannel.EventSink {
                override fun success(event: Any?) { said += (event as Map<*, *>)["why"] }
                override fun error(code: String?, message: String?, details: Any?) {}
                override fun endOfStream() {}
            })
        }
        fun talk() {
            val link = MadeUpLink()
            discussion.start(1, app.chat(emptyMap<String, Any>(), emptyMap<String, Any>()), emptyList<Any>(), voice, MadeUpPictures(), link, "en")
            link.heard(MadeUpLink.started)
        }
        fun leave() { front = false; linger.begin() }
        fun comeBack() { linger.stop(); front = true }
    }

    private fun onPhone(test: suspend Phone.() -> Unit) = runBlocking { coroutineScope { Phone(this).test() } }

    @Test fun withoutADiscussionTheyGoAfterAWhile() = onPhone {
        leave()
        assertTrue(linger.runs)
        assertEquals(0, closed)
        delay(80)
        assertFalse(linger.runs)
        assertEquals(1, closed)
        comeBack()
        assertEquals(1, closed)
    }

    @Test fun aQuickLookAtAnotherAppInterruptsNothing() = onPhone {
        leave()
        comeBack()
        delay(80)
        assertEquals(0, closed)
        // Its timer stood still, as Android has it.
        leave()
        time += 40
        comeBack()
        assertEquals(1, closed)
        assertFalse(linger.runs)
    }

    @Test fun aDiscussionKeepsThemAndTheWhileBeginsWithItsEnd() = onPhone {
        talk()
        leave()
        assertFalse(linger.runs)
        time += 1_200_000
        delay(80)
        assertTrue(discussion.isRunning)
        assertEquals(0, closed)
        comeBack()
        assertTrue(discussion.isRunning)
        assertEquals(0, closed)

        leave()
        discussion.end("The discussion ended because it was quiet.")
        assertEquals(1, ended)
        assertTrue(linger.runs)
        assertEquals(0, closed)
        delay(80)
        assertEquals(1, closed)
    }

    /** The notification's End, and Astation swept away. */
    @Test fun anEndOfTheOwnersSaysNoReason() = onPhone {
        talk()
        leave()
        val end: (String) -> Unit = discussion::end
        end("")
        assertFalse(discussion.isRunning)
        assertEquals("", said.last())
        assertEquals("leave", voice.did.last())
        end("")
        assertEquals(1, ended)
        linger.stop()
    }

    @Test fun oneThatEndsInFrontBeginsNothing() = onPhone {
        talk()
        discussion.end()
        assertFalse(linger.runs)
        assertEquals(1, ended)
    }
}

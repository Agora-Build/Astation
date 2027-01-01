package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import org.junit.Assert.*
import org.junit.Test

/** A discussion that goes from chat to chat, between the voice AI and Flutter. */
class MobileDiscussionTest {
    private fun target(session: String) = mapOf("account" to "me", "host" to "genie", "trustGeneration" to 1L, "session" to session,
        "processGeneration" to "process-$session")
    private fun row(session: String) = mapOf("target" to target(session), "chat" to session, "about" to "Claude on Genie")
    private fun names(session: String) = MobileChatTarget("genie", 1, session, "process-$session")

    private val later = Later()
    private val link = MadeUpLink()
    private val asked = mutableListOf<Pair<Any?, Boolean>>()
    private val switched = mutableListOf<String>()
    private val made = mutableMapOf<Any?, MadeUpChat>()
    private var ended = 0
    private var answer: suspend (Map<*, *>) -> Map<*, *>? = { emptyMap<String, Any>() }
    private val app = object : MobileDiscussion.App {
        override suspend fun open(target: Map<*, *>, allowed: Boolean): Map<*, *>? { asked += target["session"] to allowed; return answer(target) }
        override fun chat(target: Map<*, *>, about: Map<*, *>): MobileDiscussion.Chat {
            assertNull("the same chat is the same object again", made[target["session"]])
            val chat = MadeUpChat().apply { context = context.copy(chat = target["session"] as String) }
            made[target["session"]] = chat
            return MobileDiscussion.Chat(target, chat, MadeUpCanvas())
        }
        override fun switched(chat: String) { switched += chat }
        override fun ended() { ended++ }
    }
    private val discussion = MobileDiscussion(CoroutineScope(later), app)
    private val shown = mutableListOf<Map<*, *>>()

    private fun start() {
        discussion.onListen(null, object : EventChannel.EventSink {
            override fun success(event: Any?) { shown += event as Map<*, *> }
            override fun error(code: String?, message: String?, details: Any?) {}
            override fun endOfStream() {}
        })
        discussion.start(1, app.chat(target("Portal"), emptyMap<String, Any>()), listOf("Portal", "Atem", "Vox").map(::row), MadeUpVoice(), MadeUpPictures(), link, "en")
        link.heard(MadeUpLink.started)
    }
    private fun call(tool: Tool): Outcome? {
        val calls = link.results.size
        link.heard(MobileTalkReply.Call("call", tool))
        later.settle()
        return link.results.drop(calls).firstOrNull()
    }

    @Test fun itGoesFromChatToChat() {
        start()
        assertEquals(listOf("Atem", "Vox"), discussion.others.map { it.chat })
        assertEquals(listOf("Atem", "Vox"), (link.sent[0] as MobileTalkRequest.Start).names)
        assertTrue(discussion.discusses(names("Portal")))
        assertFalse(discussion.discusses(names("Atem")))
        assertEquals("a sixth host closes another one", names("Portal").host, discussion.host)

        assertTrue(call(Tool.SwitchChat("Atem")) is Outcome.Switched)
        assertEquals(listOf<Pair<Any?, Boolean>>("Atem" to false), asked)
        assertEquals(listOf("Portal", "Vox"), discussion.others.map { it.chat })
        assertTrue(discussion.discusses(names("Atem")))
        assertTrue("its answers are waited for", discussion.discusses(names("Portal")))
        assertEquals(listOf("Atem"), switched)

        discussion.switchTo(target("Portal"))
        later.settle()
        assertEquals(listOf("Atem", "Portal"), switched)
        discussion.end()
        assertEquals(target("Portal"), shown.last()["target"])
        assertEquals(1, ended)
        assertFalse(discussion.discusses(names("Portal")))
        assertNull(discussion.host)
    }

    @Test fun flutterSaysNo() {
        start()
        answer = { null }
        assertEquals(Outcome.Error("The user has to press Allow for Atem first. News tells you when they did."), call(Tool.SwitchChat("Atem")))
        assertFalse(discussion.discusses(names("Atem")))
        assertEquals(emptyList<String>(), switched)
        answer = { emptyMap<String, Any>() }
        discussion.allowChat(true)
        later.settle()
        assertEquals("Atem" to true, asked.last())
        assertEquals(listOf("Atem"), switched)

        answer = { throw AgentRequestRefused("Vox couldn’t be opened. Try again.") }
        assertEquals(Outcome.Error("Vox couldn’t be opened. Try again."), call(Tool.SwitchChat("Vox")))
        // Something of the app's own isn't for the owner.
        answer = { error("Failed requirement.") }
        assertEquals(Outcome.Error("Vox couldn’t be opened. Try again."), call(Tool.SwitchChat("Vox")))
        assertEquals(listOf("Atem"), switched)
    }

    @Test fun onlyTheNewestSwitchCounts() {
        start()
        val slow = CompletableDeferred<Unit>()
        answer = { target -> if (target["session"] == "Atem") slow.await(); emptyMap<String, Any>() }
        assertNull(call(Tool.SwitchChat("Atem")))
        call(Tool.SwitchChat("Vox"))
        slow.complete(Unit)
        later.settle()
        assertEquals(listOf("Vox"), switched)
        assertFalse(discussion.discusses(names("Atem")))
        assertEquals(listOf("Portal", "Atem"), discussion.others.map { it.chat })
    }

    @Test fun oneThatEndsMeanwhile() {
        start()
        val slow = CompletableDeferred<Unit>()
        answer = { slow.await(); emptyMap<String, Any>() }
        call(Tool.SwitchChat("Atem"))
        discussion.end()
        slow.complete(Unit)
        later.settle()
        assertEquals(emptyList<String>(), switched)
        assertEquals(target("Portal"), shown.last()["target"])
    }

    @Test fun agentsComeAndGo() {
        start()
        discussion.tellAgents(listOf("Portal", "Vox").map(::row))
        assertEquals(Outcome.Error("No other chat has this name. There are: Vox, Claude on Genie"), call(Tool.SwitchChat("Atem")))
        discussion.switchTo(target("Atem"))
        later.settle()
        assertEquals(emptyList<Pair<Any?, Boolean>>(), asked)
    }
}

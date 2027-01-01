package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalkReply.Tool
import build.agora.astation_mobile.MobileTalkRequest.Outcome
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.nio.ByteBuffer
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredSigned

/** A discussion about an agent's real chat: what it reads there, and what becomes of its messages. */
class MobileAgentTalkChatTest {
    private val target = MobileChatTarget("genie", 3, "ses-aaaaaaaaaaaa", "11111111-1111-4111-8111-111111111111")
    private var now = 1_000_000L
    private var connected = true

    /** The host's connection, as the workspace has it. */
    private inner class Host : MobileTalkHost {
        var activity = "ready"
        var approvals = emptySet<String>()
        var chat = open()
        val records = mutableMapOf<String, MobilePromptJournal.Record>()
        private var sequence = 0L

        fun open(): MobileAgentChat {
            sequence = 0
            return MobileAgentChat(target.session, target.process, JSONObject(), {}, { now }, MobileChatFileRows { null }, sender::arrived)
        }
        private fun event(op: String, more: JSONObject = JSONObject()) {
            more.put("v", 1).put("op", op).put("agentId", target.session).put("conversationId", chat.conversation)
                .put("generation", target.process).put("sequence", sequence++)
            assertTrue(op, chat.receive(JSONObject().put("type", "agentChat").put("data", more).toString()))
        }
        /** The newest page, with these messages. */
        fun opens(vararg messages: () -> Unit) {
            event("opened")
            messages.forEach { it() }
            event("history_end", JSONObject().put("page", JSONObject().put("selector", "newest").put("count", messages.size).put("end", true)))
        }
        fun says(id: String, role: String, text: String, request: String? = null, at: Any = 60_000, history: Boolean = false,
            turn: String = "turn-1", command: Boolean? = null, vararg more: JSONObject) = event("message", JSONObject().put("messageId", id).put("role", role).put("createdAt", at)
                .put("history", history).put("requestId", request).put("turnId", turn).put("command", command)
                .put("parts", JSONArray(listOf(JSONObject().put("kind", "text").put("markdown", text)) + more)))

        override val host = target.host
        override val attachment = "attachment-1"
        override fun runs(target: MobileChatTarget) = true
        override fun works(target: MobileChatTarget) = activity == "working"
        override fun openFile(target: MobileChatTarget, file: MobileChatFile) = null
        override fun putFile(target: MobileChatTarget, id: String, offset: Long, piece: ByteArray) = null
        override fun dropFile(target: MobileChatTarget, id: String) {}
        override fun getFile(target: MobileChatTarget, id: String, offset: Long): String? = null
        override fun submit(target: MobileChatTarget, request: String, text: String, files: List<String>, takeover: Boolean) = true
        override fun run(target: MobileChatTarget, request: String, text: String, command: CredSigned, takeover: MobileController?) = true
        override fun request(id: String) = records[id]
        override fun canSend(target: MobileChatTarget) = true
        override fun activity(target: MobileChatTarget) = activity
        override fun chat(target: MobileChatTarget) = chat
        override fun approvals(target: MobileChatTarget) = approvals
        override fun menuOpen(target: MobileChatTarget) = chat.menuOpen
        override fun controls(target: MobileChatTarget): Boolean? = null
        override fun controller(target: MobileChatTarget) = null
        override fun takeControl(target: MobileChatTarget, takeover: Boolean) {}
        override fun closeMenu(target: MobileChatTarget): String? = null
        override fun kept(request: String) = null
        override fun openChat(target: MobileChatTarget) = null
        override fun askBack(target: MobileChatTarget, request: String) = false

        fun became(status: String, detail: String? = null) {
            val request = sender.messages.first().request
            records[request] = MobilePromptJournal.Record(request, target.session, target.process, "digest", status, detail)
            sender.advance(this)
        }
    }

    private val sender = MobileChatFileSender(98_304, { now },
        MobileChatFileFetcher(MobileChatPictures(File(""), { null }), 98_304, { now }) { _, _ -> }, { _, _ -> }, {}, {})
    private val host = Host()
    private val link = MadeUpLink()
    private val names = MobileTalkContext("Codex", "Website", "Agora-Build/Portal", "Genie", "", emptyList())
    private val chat = MobileAgentTalkChat(target, names, sender, { now }) { host.takeIf { connected } }
    private val talk = MobileTalk(chat, MadeUpCanvas(), alone, MadeUpVoice(), link, noClock, { now })

    private fun start() {
        talk.start("en-US")
        link.heard(MadeUpLink.started)
        link.sent.clear()
    }
    private fun pass(seconds: Int) = repeat(seconds) { now += 1_000; talk.tick() }
    private val known get() = link.sent.filterIsInstance<MobileTalkRequest.Context>().map { it.about }

    @Test fun aDiscussionsMessageGoesThroughTheChat() {
        start()
        host.opens({ host.says("m1", "assistant", "The checks passed.", history = true) })
        pass(2)
        // The chat came after the discussion's start.
        assertTrue(known.single(), "The checks passed." in known.single())

        link.heard(MobileTalkReply.Call("a", Tool.AskAgent("Is a restore tested?")))
        val waiting = sender.messages.single()
        assertEquals("Is a restore tested?", waiting.text)
        assertTrue(sender.isDiscussed(waiting.request))
        assertEquals("the host hasn't answered", emptyList<Outcome>(), link.results)
        host.became("completed")
        talk.refresh()
        assertEquals(listOf(Outcome.Asked), link.results)
        assertEquals(emptyList<MobileChatFileSender.Message>(), sender.messages)
        assertTrue("the chat still marks it", sender.isDiscussed(waiting.request))
        assertFalse(sender.isDiscussed(null))

        host.says("m2", "user", "Is a restore tested?", waiting.request)
        host.activity = "working"
        host.says("m3", "assistant", "Let me look.")
        pass(3)
        assertEquals("the turn still runs", emptyList<String>(), link.told)
        host.activity = "ready"
        pass(1)
        // The turn's end is known before its last message.
        host.says("m4", "assistant", "Not yet.")
        pass(1)
        assertEquals(emptyList<String>(), link.told)
        pass(1)
        assertEquals(listOf("[Codex answered] Not yet."), link.told)
        assertTrue("the chat comes before the news", "Not yet." in (link.sent[link.sent.size - 2] as MobileTalkRequest.Context).about)

        host.approvals = setOf("88888888-8888-4888-8888-888888888888")
        talk.refresh()
        assertEquals("[Codex waits for an approval on the card.]", link.told.last())

        // Cancelled where it waits.
        link.heard(MobileTalkReply.Call("b", Tool.AskAgent("And the phones?")))
        assertNull("a message the host may have can't be cancelled", sender.cancel(sender.messages.first().id, host))
        host.became("rejected")
        talk.refresh()
        assertEquals(Outcome.Error("The host refused this message."), link.results.last())
        assertEquals("And the phones?", sender.cancel(sender.messages.first().id, host)?.text)
        talk.refresh()
        assertEquals("[The user cancelled the message to Codex.]", link.told.last())
    }

    @Test fun whatADiscussionReads() {
        host.opens({ host.says("m1", "user", "<system-reminder>\nnote\n</system-reminder>\nTest a restore", at = "2026-12-30T08:46:30.250Z", history = true) },
            { host.says("m2", "assistant", "", at = "2026-12-30T10:46:00+02:00", history = true, more = arrayOf(
                JSONObject().put("kind", "tool").put("name", "Bash").put("summary", "npm test"),
                JSONObject().put("kind", "approval").put("tool", "Bash").put("summary", "npm test --token=secret"))) },
            { host.says("m3", "user", "!env", at = 0, history = true, command = true,
                more = arrayOf(JSONObject().put("kind", "output").put("id", "output").put("text", "TOKEN=secret"))) })
        val context = chat.context
        assertEquals(listOf(MobileTalkContext.Message(false, 1_798_620_390_000, "Test a restore"),
            MobileTalkContext.Message(true, 1_798_620_360_000, "", listOf(MobileTalkContext.Tool("Bash", "npm test")))), context.messages)
        assertEquals("Ready", context.status)
        host.approvals = setOf("88888888-8888-4888-8888-888888888888")
        assertEquals("Waiting for an approval", chat.context.status)
        connected = false
        assertEquals("Stopped", chat.context.status)
        assertEquals("This chat can’t be sent to right now.", assertThrows(AgentRequestRefused::class.java) { chat.send("text") }.message)
    }

    @Test fun aStoppedTurnAndANewConnection() {
        host.opens()
        start()
        val message = chat.send("Test a restore")
        val request = sender.messages.single().request
        host.became("completed", "delivered while busy")
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(message))
        // The connection was lost, and the chat is read again.
        connected = false
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(message))
        connected = true
        host.chat = host.open()
        host.opens({ host.says("m1", "user", "Test a restore", request, history = true) })
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(message))
        now += 9_000
        assertEquals("it may still say something", MobileTalkDelivery.Delivered, chat.delivery(message))
        now += 1_000
        assertEquals("stopped before it said anything", MobileTalkDelivery.Done(""), chat.delivery(message))
        sender.clear()
        assertEquals("another account", MobileTalkDelivery.Withdrawn, chat.delivery(message))
    }

    @Test fun theAnswerIsItsOwnTurns() {
        host.opens()
        fun asks(text: String, turn: String): String {
            val message = chat.send(text)
            val request = sender.messages.single().request
            host.became("completed")
            host.says(text, "user", text, request, turn = turn)
            return message
        }
        val restore = asks("Is a restore tested?", "turn-1")
        host.says("m2", "assistant", "Not yet.")
        // Another prompt was asked and answered before the app looked.
        host.says("m3", "user", "And the docs?", "another", turn = "turn-2")
        host.says("m4", "assistant", "Up to date.", turn = "turn-2")
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(restore))
        now += 1_000
        assertEquals(MobileTalkDelivery.Done("Not yet."), chat.delivery(restore))

        val midTurn = asks("And the phones?", "turn-3")
        host.says("m6", "assistant", "All three.", turn = "turn-2")
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(midTurn))
        now += 1_000
        assertEquals("sent into a running turn", MobileTalkDelivery.Done("All three."), chat.delivery(midTurn))

        val stopped = asks("And the tablet?", "turn-4")
        host.says("m8", "user", "Go on", "third", turn = "turn-5")
        host.says("m9", "assistant", "Going on.", turn = "turn-5")
        assertEquals(MobileTalkDelivery.Delivered, chat.delivery(stopped))
        now += 1_000
        assertEquals("a later prompt's answer isn't its own", MobileTalkDelivery.Delivered, chat.delivery(stopped))
        now += 9_000
        assertEquals(MobileTalkDelivery.Done(""), chat.delivery(stopped))
    }

    /** What Flutter answers on the canvas's channel, or null for an error. */
    private class Flutter(var files: List<String>?) : BinaryMessenger {
        val asked = mutableListOf<Pair<String, Any?>>()
        override fun send(channel: String, message: ByteBuffer?) = send(channel, message, null)
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            val codec = StandardMethodCodec.INSTANCE
            val call = codec.decodeMethodCall(message!!.apply { flip() })
            asked += call.method to call.arguments
            val reply = when (call.method) {
                "see" -> codec.encodeSuccessEnvelope("{}")
                "finish" -> codec.encodeSuccessEnvelope(listOf(6, 1))
                "files" -> files?.let(codec::encodeSuccessEnvelope) ?: codec.encodeErrorEnvelope("files", "Open Astation to send the canvas.", null)
                else -> codec.encodeSuccessEnvelope(null)
            }
            callback?.reply(reply.apply { flip() })
        }
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}
    }

    @Test fun theCanvasGoesWithADiscussionsMessage() = runBlocking {
        host.opens()
        val files = listOf("Canvas.png", "Canvas.json").associateWith { MobileChatFile("id-$it", File(it), it, 3, "digest", "image/png") }
        val flutter = Flutter(files.keys.toList())
        val target = mapOf("session" to "ses-aaaaaaaaaaaa")
        val canvas = MobileFlutterCanvas(MethodChannel(flutter, "canvas"), target) { text, names -> chat.send(text, names.map(files::getValue)) }
        val message = canvas.send("Add this drawing.")
        assertEquals(message, sender.messages.single().id)
        assertEquals(files.values.toList(), sender.messages.single().files)
        assertTrue(sender.messages.single().discussed)

        var seen: String? = null
        var counts = 0 to 0
        canvas.see { seen = it }
        canvas.draw("[]")
        canvas.finish { drawn, leftOut -> counts = drawn to leftOut }
        assertEquals("{}" to (6 to 1), seen to counts)
        val chat = mapOf("target" to target)
        assertEquals(listOf("files" to chat, "see" to chat, "draw" to chat + ("changes" to "[]"), "finish" to chat), flutter.asked)

        flutter.files = null
        val refusal = try { canvas.send("Again"); null } catch (refused: AgentRequestRefused) { refused.message }
        assertEquals("Open Astation to send the canvas.", refusal)
        assertEquals(1, sender.messages.size)
    }

    @Test fun flutterMarksItsMessages() {
        host.opens()
        val message = chat.send("Test a restore")
        assertEquals(true, MobileChatFileRows { null }.row(sender.messages.single(), reached = true)["discussed"])
        val request = sender.messages.single().request
        host.says("m1", "user", "Test a restore", request)
        host.says("m2", "user", "Typed by the user", "another")
        assertEquals(request, sender.discussed[message])
        val rows = host.chat.snapshot(emptyMap(), history = false, sender::isDiscussed)["messages"] as List<*>
        assertEquals(listOf(true, false), rows.map { (it as Map<*, *>)["discussed"] })
    }
}

package build.agora.astation_mobile

import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CommandMessage

/** What Flutter hears of the CMD tabs. */
class MobileCommandsTest {
    private val events = mutableListOf<Map<*, *>>()
    private val asked = mutableListOf<Pair<String?, MobileCommands.Names>>()
    private val link = FakeCommandLink()
    private val s = "ses-1"

    private val last get() = events.last()
    private val page get() = last["page"] as Map<*, *>
    private val runs get() = (page["runs"] as List<*>).map { it as Map<*, *> }
    private fun host(id: String) = (last["hosts"] as Map<*, *>)[id] as Map<*, *>

    private fun test(body: suspend CoroutineScope.(MobileCommands) -> Unit) = runBlocking {
        val commands = MobileCommands(this, { 1_000_000L }, { null }) { _, question, names ->
            asked += question.run?.text to names
            "signature".toByteArray()
        }
        commands.onListen(null, object : EventChannel.EventSink {
            override fun success(event: Any?) { events += event as Map<*, *> }
            override fun error(code: String?, message: String?, details: Any?) = Unit
            override fun endOfStream() = Unit
        })
        body(commands)
        coroutineContext.cancelChildren()
    }

    private fun MobileCommands.connect(on: Boolean) {
        host("genie").connected(link, "runtime-1", offered = true, manages = true)
        host("genie").receive(CommandMessage.Commands(null, on))
    }

    private suspend fun settle() = delay(80)

    @Test fun theSwitchAndItsQuestion() = test { commands ->
        assertEquals(mapOf("hosts" to emptyMap<String, Any>(), "question" to null, "answer" to null, "page" to null), last)
        commands.connect(on = false)
        assertEquals("changes come together, a moment later", 1, events.size)
        settle()
        assertEquals(2, events.size)
        assertEquals(mapOf("on" to false, "ready" to true, "manages" to true, "changing" to false, "note" to null), host("genie"))

        commands.ask("genie", null)
        val question = last["question"] as Map<*, *>
        assertEquals("genie" to null, question["host"] to question["text"])
        commands.confirm("genie", "another", MobileCommands.Names("Genie", ""))
        assertTrue(asked.isEmpty())
        commands.confirm("genie", question["id"] as String, MobileCommands.Names("Genie", ""))
        settle()
        assertEquals(listOf(null to MobileCommands.Names("Genie", "")), asked)
        assertNull(last["question"])
        assertEquals(true, host("genie")["changing"])
    }

    @Test fun aCommandFromTheBoxToItsOutput() = test { commands ->
        commands.connect(on = true)
        commands.show("genie", s, "Genie")
        commands.host("genie").receive(CommandMessage.CommandRuns(link.last, s, emptyList()))
        commands.type("genie", s, "make", 3)
        settle()
        assertEquals(listOf("make", 3, true, null, false), listOf("draft", "typed", "canRun", "hint", "sending").map { page[it] })
        commands.ask("genie", s)
        val question = last["question"] as Map<*, *>
        assertEquals("make" to "1 line. Scroll to read all of it.", question["text"] to question["length"])
        commands.confirm("genie", question["id"] as String, MobileCommands.Names("Genie", "Portal"))
        settle()
        assertEquals(listOf<Any?>("make" to MobileCommands.Names("Genie", "Portal")), asked)
        assertEquals(listOf("make", true), listOf("draft", "sending").map { page[it] })

        commands.host("genie").receive(CommandMessage.Command(link.last, s, commandRun(link.run, "make", size = 4)))
        settle()
        assertEquals(listOf("", false, "One command runs at a time."), listOf("draft", "sending", "hint").map { page[it] })
        assertEquals("Running · 0:00", runs.single()["state"])
        assertFalse("output" in runs.single())
        commands.host("genie").appeared(link.run, s)
        commands.host("genie").receive(CommandMessage.CommandText(link.last, link.run, 0uL, "all\n", 4uL))
        settle()
        assertEquals(mapOf("head" to "all\n", "gap" to null, "tail" to ""), runs.single()["output"])
        assertEquals(true, runs.single()["read"])
        val count = events.size
        delay(1050)
        assertEquals("its time counts on", count + 1, events.size)
        assertFalse("the output only when there is more", "output" in runs.single())
        commands.show("genie", s, "Genie")
        settle()
        assertTrue("and for a page that opens again", "output" in runs.single())
    }

    @Test fun aChatHearsWhatCameOfItsCommand() = test { commands ->
        commands.connect(on = true)
        val given = mutableListOf<String>()
        fun chat(text: String) = MobileSessionCommands.Chat(s, text, "Genie", "Claude", hasFiles = false, controls = true, isReady = true) { said, _, _ ->
            given.add(said)
        }
        assertEquals("Write a command after the !.", commands.askInChat("genie", chat("!")))
        assertNull(last["question"])
        assertNull(last["answer"])
        assertNull(commands.askInChat("genie", chat("!ls")))
        val question = last["question"] as Map<*, *>
        assertEquals("genie" to "!ls", question["host"] to question["text"])
        assertEquals(mapOf("id" to question["id"], "sent" to false, "why" to null), last["answer"])
        commands.confirm("genie", question["id"] as String, MobileCommands.Names("Genie", "Portal"))
        settle()
        assertNull(last["question"])
        assertEquals(mapOf("id" to question["id"], "sent" to true, "why" to null), last["answer"])
        assertEquals(listOf("!ls"), given)

        assertNull(commands.askInChat("genie", chat("!pwd")))
        commands.host("genie").disconnected()
        settle()
        assertEquals("The connection was lost before this ran.", (last["answer"] as Map<*, *>)["why"])
        commands.forget()
        assertNull(last["answer"])
    }

    @Test fun afterSigningOutNothingIsLeft() = test { commands ->
        commands.connect(on = true)
        commands.show("genie", s, "Genie")
        commands.type("genie", s, "secret", 1)
        val old = commands.host("genie")
        commands.forget()
        assertEquals(mapOf("hosts" to emptyMap<String, Any>(), "question" to null, "answer" to null, "page" to null), last)
        old.receive(CommandMessage.Commands(null, true))
        settle()
        assertEquals(emptyMap<String, Any>(), last["hosts"])
        assertEquals("", commands.host("genie").page(s).draft)
    }
}

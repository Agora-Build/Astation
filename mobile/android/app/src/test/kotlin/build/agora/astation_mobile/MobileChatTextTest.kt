package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** With the cases of `FramedTaskTests` and `PromptNoteTests`. */
class MobileChatTextTest {
    private fun users(text: String) = MobileChatText.written(byUser = true, text)
    private val vector = JSONObject(javaClass.getResource("/host-work-prompt-framing-v1.json")!!.readText())

    @Test fun eachRenderedTaskShowsItsSendersWords() {
        val prompts = vector.getJSONArray("prompts")
        var tasks = 0
        for (item in (0 until prompts.length()).map(prompts::getJSONObject)) {
            val input = item.getJSONObject("input")
            val rendered = item.getString("rendered")
            val isTask = input.getJSONObject("header").getString("kind") == "task"
            if (isTask) tasks++
            assertEquals(item.getString("name"), (if (isTask) input.getString("text") else rendered).trim(), users(rendered))
        }
        assertEquals(8, tasks)
    }

    @Test fun onlyTheBarAtemAddedIsDropped() {
        val tag = "[atem 7QK2-M9XD-4TPA]"
        fun framed(line: String) = "$tag Atem task 3f2a6c1e-8b7d-4c2a-9e1f-0a1b2c3d4e5f / workflow 9c1e0b7d-2a3b-4c5d-8e6f-7a8b9c0d1e2f " +
            "from local, route r\n$tag begin prompt (1 bytes)\n$line\n$tag end prompt"
        val exact = setOf("a guessed tag ends the block", "an earlier tag of the same session", "upper case", "mixed case",
            "leading spaces", "a leading tab")
        val escapes = vector.getJSONArray("escape")
        for (item in (0 until escapes.length()).map(escapes::getJSONObject)) {
            val (name, escaped, text) = listOf("name", "escaped", "text").map(item::getString)
            if ('\n' in escaped || '\n' in text) continue
            val shown = users(framed(escaped))
            // A look-alike this simple fold misses keeps its bar; nothing else changes.
            assertTrue(name, shown == text.trim() || shown == escaped.trim())
            if (name in exact) assertEquals(name, text.trim(), shown)
        }
    }

    @Test fun onlyWhatSomebodyWroteStays() {
        val done = "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n<summary>Done</summary>\n</task-notification>"
        for ((text, words) in listOf(
            "Is it done?" to "Is it done?",
            "Why does <system-reminder> show up?" to "Why does <system-reminder> show up?",
            "<system-reminder>\n[NOT USER INPUT]\n$done\n</system-reminder>" to "",
            "<system-reminder>\ncut short by Atem" to "",
            "[Image: original 1080x2460, displayed at 878x2000. Multiply by 1.23.]" to "",
            "\n<pasted_content id=\"4d50\">\nPasted\n</pasted_content id=\"4d50\">\n" to "Pasted",
            "$done\n$done\nIs it done?" to "Is it done?",
            "Is it done?\n<system-reminder>\nnote\n</system-reminder>" to "Is it done?",
            "Why does this crash?\n<command-palette open />\nTell me" to "Why does this crash?\n<command-palette open />\nTell me",
            // What was run in the agent's terminal, and what it printed.
            "<bash-input> echo '&lt;' && ls</bash-input>" to "",
            "\n<bash-stdout>Started.\n</bash-stdout><bash-stderr>\nno disk\n</bash-stderr>" to "",
            "<bash-stdout>cut short by Atem" to "",
            "<bash-input>ls</bash-input>\nIs it done?" to "Is it done?",
            "What is <bash-input>ls</bash-input>?" to "What is <bash-input>ls</bash-input>?",
        )) assertEquals(text, words, users(text))
        assertEquals("the agent's own words stay as they are", done, MobileChatText.written(byUser = false, "$done\n"))
    }

    @Test fun tagsThatNeverCloseDontHoldUpTheChat() {
        val started = System.nanoTime()
        users("<bash-stdout>\n".repeat(25_000))
        users("<system-reminder\n".repeat(15_000))
        assertTrue(System.nanoTime() - started < 2_000_000_000)
    }

    @Test
    fun `what the agent draws on the canvas is no text`() {
        fun agents(text: String) = MobileChatText.written(byUser = false, text)
        val block = "```canvas\n{\"do\":\"add\"}\n```"
        assertEquals("Here:\n\nBetter?", agents("Here:\n\n$block\n\nBetter?"))
        assertEquals("One.\n\nTwo.", agents("One.\r\n$block\n$block\nTwo."))
        assertEquals("Drew on the canvas", agents(block))
        assertEquals("it still writes it", "Here:", agents("Here:\n```canvas\n{\"do\":"))
        for (kept in listOf("Look:\n```json\n{\"canvas\": 1}\n```", "The canvas is ready.", "````md\n$block\n````", "Use ```canvas``` here."))
            assertEquals(kept, agents(kept))
        assertEquals("a person's own words stay as they are", block, users(block))
    }
}

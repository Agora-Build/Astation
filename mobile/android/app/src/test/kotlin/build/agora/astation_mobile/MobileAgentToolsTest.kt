package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredAgentTools
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredToolsCode
import uniffi.atem_client_ffi.CredToolsKind
import uniffi.atem_client_ffi.CredToolsRefusal

private val global = MobileCredentialScope.global
private val group = MobileCredentialScope.group("3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3")
private val host = MobileCredentialScope.host("dev-1")

private fun places(vararg scopes: CredScope) = scopes.map { checkNotNull(MobileConnectionPlace.of(it)) }

/** The Agent Tools page's store on the JVM, as native-remote's RemoteAgentToolsTests. */
class MobileAgentToolsTest {
    private val account = Account()
    private val store = account.store

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private suspend fun entries() = (store.agentTools()["entries"] as List<*>).map { it as Map<*, *> }
    private suspend fun entry(id: String) = entries().first { it["id"] == id }
    private suspend fun revision() = (store.agentTools()["revision"] as String).ifEmpty { null }

    /** A change as the page saves it: the whole list, based on a read of it. */
    private suspend fun save(change: (List<MobileAgentTool>) -> List<MobileAgentTool>) =
        store.saveAgentTools(change(entries().map { checkNotNull(MobileAgentTool.parse(it)) }), revision())

    private suspend fun set(id: String, change: (MobileAgentTool) -> MobileAgentTool) =
        save { list -> list.map { if (it.id == id) change(it) else it } }

    private suspend fun stored(): CredAgentTools = checkNotNull(account.custodian.toolsRead().tools)

    private suspend fun value(name: String) = store.save(MobileScopedChange(MobileScopedChange.Op.ADD,
        MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = name, scope = MobileConnectionPlace("global", null)), value = "npm-1"))

    private val gh = MobileAgentTool("my-0123456789ab", CredToolsKind.TOOL, true, places(global, group), " GitHub command line ", "gh",
        "For issues and pull requests,\nuse gh.\n\n  Start with gh --help. ")

    @Test fun withNothingSavedTheBuiltInOnesShowWithTheirDefaults() = run {
        val read = store.agentTools()
        assertEquals(listOf<Any?>("", 0L, false), listOf(read["revision"], read["version"], read["needsUpdate"]))
        assertEquals(listOf("review", "files", "memory", "dialf"), entries().map { it["id"] })
        assertEquals(mapOf("id" to "dialf", "kind" to "tool", "builtIn" to true, "textChanged" to false, "on" to false,
            "places" to listOf(mapOf("scope" to "global")), "name" to "dialf", "command" to "dialf", "text" to "Make calls with dialf."),
            entry("dialf"))
        assertFalse("Atem writes it for each agent", "text" in entry("memory"))
    }

    @Test fun aTickIsSavedWithNothingButItsTickAndTheOwnerIsNotAsked() = run {
        value("NPM_TOKEN")
        val asked = account.asked
        set("dialf") { it.copy(on = true) }
        assertEquals("a tick asks nothing", asked, account.asked)
        val row = stored()
        assertEquals(listOf("files", "memory", "dialf"), row.tools.map { it.id })
        assertEquals(listOf("review"), row.rules.map { it.id })
        assertTrue((row.tools + row.rules).all { it.name == null && it.command == null && it.text == null })
        assertEquals(1L, store.agentTools()["version"])
        assertEquals(true, entry("dialf")["on"])
        assertEquals("the host's to read", CredContent.Tools(row), account.hostRead(global, "atem.tools"))
        assertEquals("no credential's name", listOf("NPM_TOKEN v1"), account.rows(global))
        assertEquals(listOf("NPM_TOKEN"), store.items { "" }.map { it.name })

        val commits = account.commits
        save { it }
        assertEquals("the same again writes nothing", commits, account.commits)
        set("dialf") { it.copy(on = false) }
        assertEquals("counted on from the stored row", 2L, store.agentTools()["version"])
        set("dialf") { it.copy(places = places(host, group)) }
        assertEquals(places(host, group).map { it.json() }, entry("dialf")["places"])
        assertEquals(asked, account.asked)
    }

    @Test fun anOwnToolIsAddedWithTheOwnerAndRemovedWithout() = run {
        save { it + gh }
        assertEquals(1, account.asked)
        assertEquals("Save the agent tools.", account.signer.summaries.last().title)
        assertEquals(mapOf("id" to gh.id, "kind" to "tool", "builtIn" to false, "textChanged" to false, "on" to true,
            "places" to places(global, group).map { it.json() }, "name" to "GitHub command line", "command" to "gh",
            "text" to "For issues and pull requests, use gh. Start with gh --help."), entries().last())

        save { it + MobileAgentTool("", CredToolsKind.RULE, true, places(global), "One agent merges", text = "Cafe\u0301 merges.") }
        assertEquals(listOf("Review on a web page", "One agent merges"), entries().map { it["name"] }.take(2))
        val rule = entries()[1]
        assertTrue(Regex("my-[0-9a-f]{12}").matches(rule["id"] as String))
        assertEquals("Caf\u00e9 merges.", rule["text"])
        assertEquals(2, account.asked)

        save { list -> list.filterNot { it.id.startsWith("my-") } }
        assertEquals(listOf("review", "files", "memory", "dialf"), entries().map { it["id"] })
        assertEquals("removing asks nothing", 2, account.asked)
    }

    @Test fun changedWordsOfABuiltInOneAndBackToItsOwn() = run {
        val original = entry("files")["text"] as String
        set("files") { it.copy(text = "Show files in the browser.") }
        assertEquals(1, account.asked)
        assertEquals(listOf<Any?>("Show files in the browser.", true), listOf(entry("files")["text"], entry("files")["textChanged"]))
        set("dialf") { it.copy(on = true) }
        assertEquals("they stay beside another's tick", "Show files in the browser.", entry("files")["text"])
        set("files") { it.copy(text = original) }
        assertEquals(false, entry("files")["textChanged"])
        assertEquals("the core's own words ask nothing", 1, account.asked)
        assertTrue("so a newer core can improve them", stored().tools.all { it.text == null })
        // As the page gives the original back.
        set("files") { it.copy(text = "Mine.") }
        set("files") { it.copy(text = null) }
        assertEquals(original, entry("files")["text"])
        // Atem writes memory's words for each agent, whatever a page sends.
        set("memory") { it.copy(text = "Remember everything.") }
        assertFalse("text" in entry("memory"))
    }

    @Test fun whatTheCoreRefusesIsNotSigned() = run {
        fun refusal(change: (List<MobileAgentTool>) -> List<MobileAgentTool>) =
            assertThrows(MobileToolsRefusal::class.java) { run { save(change) } }.details
        assertEquals(mapOf("code" to "command", "kind" to "tool", "index" to 3), refusal { it + gh.copy(command = "/usr/bin/gh") })
        assertEquals(mapOf("code" to "scopes", "kind" to "rule", "index" to 0),
            refusal { list -> list.map { if (it.id == "review") it.copy(places = emptyList()) else it } })
        assertEquals("id_twice", refusal { it + gh + gh }["code"])
        assertEquals(mapOf("code" to "total", "kind" to null, "index" to null),
            MobileToolsRefusal(CredToolsRefusal(CredToolsCode.TOTAL, null, null)).details)
        assertEquals(listOf(0, 0), listOf(account.commits, account.asked))
    }

    @Test fun aSaveOnAStaleReadThrowsAndWritesNothing() = run {
        val read = entries().map { checkNotNull(MobileAgentTool.parse(it)) }
        val revision = revision()
        value("NPM_TOKEN")
        assertThrows(MobileCredentialStaleRevision::class.java) {
            run { store.saveAgentTools(read.map { it.copy(on = true) }, revision) }
        }
        assertEquals(1, account.commits)
    }

    @Test fun aRowThatANewerAppWroteIsNotWrittenOver() = run {
        set("dialf") { it.copy(on = true) }
        account.core.newerTools = true
        assertEquals(mapOf("revision" to "1", "version" to 1L, "needsUpdate" to true, "entries" to emptyList<Any>()), store.agentTools())
        val refusal = assertThrows(MobileCredentialFailure::class.java) {
            run { store.saveAgentTools(listOf(MobileAgentTool("files", CredToolsKind.TOOL, true, places(global))), "1") }
        }
        assertEquals(MobileCredentialStore.UNAVAILABLE to "Update Astation to see and change these.", MobileCredentialStore.failure(refusal, true))
        assertEquals(1, account.commits)
        value("NPM_TOKEN")
        assertEquals("the credentials still read", listOf("NPM_TOKEN"), store.items { "" }.map { it.name })
    }

    @Test fun thePagesJSON() {
        val json = mapOf("id" to "my-gh", "kind" to "tool", "on" to true, "places" to listOf(mapOf("scope" to "host", "id" to "dev-1")),
            "name" to "GitHub", "command" to "gh", "text" to "Use gh.")
        val tool = MobileAgentTool("my-gh", CredToolsKind.TOOL, true, places(host), "GitHub", "gh", "Use gh.")
        assertEquals(tool, MobileAgentTool.parse(json))
        assertEquals("a built-in one's tick", MobileAgentTool("files", CredToolsKind.TOOL, false, places(global)),
            MobileAgentTool.parse(mapOf("id" to "files", "kind" to "tool", "on" to false, "places" to listOf(mapOf("scope" to "global")))))
        for (wrong in listOf<Any?>(null, "files", json - "id", json - "on", json - "places", json + ("kind" to "other"), json + ("text" to 1)))
            assertNull(MobileAgentTool.parse(wrong))
    }
}

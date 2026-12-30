package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredMcpCode
import uniffi.atem_client_ffi.CredMcpRefusal
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredPasted
import uniffi.atem_client_ffi.CredPastedServer
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredScope

private const val groupId = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
private val global = MobileCredentialScope.global
private val group = MobileCredentialScope.group(groupId)
private val host = MobileCredentialScope.host("dev-1")

private fun places(vararg scopes: CredScope) = scopes.map { checkNotNull(MobileConnectionPlace.of(it)) }
private fun header(name: String, value: String? = null) = MobileMcpKey(MobileMcpKey.Kind.HEADER, name, value)
private fun variable(name: String, value: String? = null) = MobileMcpKey(MobileMcpKey.Kind.VARIABLE, name, value)
private fun query(value: String? = null) = MobileMcpKey(MobileMcpKey.Kind.QUERY, "", value)

/** The MCP servers' store on the JVM, as native-remote's RemoteMcpServersTests. */
class MobileMcpServersTest {
    private val account = Account()
    private val store = account.store

    private val github = MobileMcpServer(null, "GitHub", true, places(global), "https://api.example.com/mcp/",
        keys = listOf(header("Authorization", "Bearer example-1")))
    private val database = MobileMcpServer(null, "Database", true, places(group), command = "npx", args = listOf("-y", "@example/db", "two words"),
        keys = listOf(variable("DB_URL", "example-db"), variable("API_KEY", "")))
    private val headers = """{"Authorization":"Bearer example-1"}"""

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private suspend fun revision() = store.mcpServers().second
    private suspend fun servers() = store.mcpServers().first
    private suspend fun save(server: MobileMcpServer) = store.saveMcpServer(server, revision())

    /** The saved server with a change, as a page saves it. */
    private suspend fun change(name: String, change: (MobileMcpServer) -> MobileMcpServer) =
        store.mcpServers().let { (servers, revision) -> store.saveMcpServer(change(servers.first { it.name == name }), revision) }

    private fun row(scope: CredScope, reference: String) = account.hostRead(scope, reference) as CredContent.Connection?
    private fun secrets(scope: CredScope, reference: String) = row(scope, reference)?.secretFields?.associate { it.name to it.value }

    private suspend fun approve(reference: String, answer: CredAnswer, session: String? = null) = store.approve(
        CredRequest("6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f", reference, "Read issues", session, groupId, null, 1_800_000_000_000uL,
            1_800_086_400_000uL), "dev-1", answer, { null }) { fail("an MCP server's key is nobody else's to give"); MobileAgoraKey("", "") }

    private fun failure(reason: String, block: suspend () -> Unit) =
        assertEquals(reason, assertThrows(MobileCredentialFailure::class.java) { run(block) }.reason)

    @Test fun aWebAddressIsSavedWithItsKeyWhichNoReadGives() = run {
        save(github)
        assertEquals(listOf(1, 1), listOf(account.commits, account.asked))
        assertEquals("Save MCP server GitHub for every host.", account.signer.summaries.last().title)
        assertEquals(listOf(github.copy(ref = "MCP:GitHub", keys = listOf(header("Authorization")))) to "1", store.mcpServers())
        assertEquals(mapOf("ref" to "MCP:GitHub", "name" to "GitHub", "on" to true, "places" to listOf(mapOf("scope" to "global")),
            "url" to "https://api.example.com/mcp/", "args" to emptyList<String>(),
            "keys" to listOf(mapOf("kind" to "header", "name" to "Authorization"))), servers().single().json())
        assertEquals(CredContent.Connection(listOf(CredField("url", "https://api.example.com/mcp/")), listOf(CredField("headers", headers)),
            emptyList()), row(global, "MCP:GitHub"))
        assertEquals(CredNamesList(listOf(CredListEntry("MCP:GitHub", null, "", listOf(global))), emptyList()), account.names())
        assertEquals("not one of the Credentials page's values", emptyList<Any>(), store.items { "" })
    }

    @Test fun aCommandIsSavedWithItsArgumentsAndVariables() = run {
        save(database)
        assertEquals(listOf(database.copy(ref = "MCP:Database", keys = listOf(variable("API_KEY"), variable("DB_URL")))), servers())
        assertEquals(CredContent.Connection(listOf(CredField("args", """["-y","@example/db","two words"]"""), CredField("command", "npx")),
            listOf(CredField("env", """{"DB_URL":"example-db","API_KEY":""}""")), emptyList()), row(group, "MCP:Database"))
    }

    @Test fun aKeyThatIsNotTypedKeepsItsValueAndOneLeftOutGoes() = run {
        save(github)
        change("GitHub") { it.copy(url = "https://mcp.example.com/", keys = it.keys + header("X-Team", "red")) }
        assertEquals(listOf(CredField("url", "https://mcp.example.com/")), row(global, "MCP:GitHub")?.publicFields)
        assertEquals(mapOf("headers" to """{"Authorization":"Bearer example-1","X-Team":"red"}"""), secrets(global, "MCP:GitHub"))
        change("GitHub") { it.copy(keys = listOf(header("X-Team"))) }
        assertEquals(mapOf("headers" to """{"X-Team":"red"}"""), secrets(global, "MCP:GitHub"))
        change("GitHub") { it.copy(keys = emptyList()) }
        assertEquals(emptyMap<String, String>(), secrets(global, "MCP:GitHub"))

        val commits = account.commits
        failure(MobileCredentialFailure.INVALID_VALUE) { change("GitHub") { it.copy(keys = listOf(header("X-New"))) } }
        assertEquals("one that was never stored needs a value", commits, account.commits)
    }

    @Test fun whatStandsAfterTheQuestionMarkIsAKey() = run {
        save(MobileMcpServer(null, "Search", true, places(global), "https://example.com/mcp?key=example-1&team=a"))
        assertEquals("https://example.com/mcp", servers().single().url)
        assertEquals(listOf(query()), servers().single().keys)
        fun stored() = secrets(global, "MCP:Search")?.get("query")
        assertEquals("key=example-1&team=a", stored())
        change("Search") { it.copy(url = "https://example.com/v2") }
        assertEquals("it stays while its row does", "key=example-1&team=a", stored())
        change("Search") { it.copy(url = "https://example.com/v2?key=example-2") }
        assertEquals("a typed one takes its place", "key=example-2", stored())
        store.changeMcpKey("MCP:Search", MobileMcpKey.Kind.QUERY, "", "key=example-3", revision())
        assertEquals("key=example-3", stored())
        change("Search") { it.copy(keys = emptyList()) }
        assertNull(stored())
        assertEquals("https://example.com/v2", servers().single().url)
    }

    @Test fun aTickAsksNothingAndTheRowsStay() = run {
        save(github)
        change("GitHub") { it.copy(places = places(global, group)) }
        val asked = account.asked
        val names = account.names()
        change("GitHub") { it.copy(on = false) }
        for (scope in listOf(global, group)) {
            assertEquals(CredField("off", "1"), row(scope, "MCP:GitHub")?.publicFields?.first())
            assertEquals(mapOf("headers" to headers), secrets(scope, "MCP:GitHub"))
        }
        assertFalse(servers().single().on)
        change("GitHub") { it.copy(on = true) }
        assertTrue(servers().single().on)
        assertEquals(asked, account.asked)
        assertEquals(names, account.names())
        val commits = account.commits
        change("GitHub") { it }
        assertEquals("the same again writes nothing", commits, account.commits)
    }

    @Test fun aTickKeepsTheTextThatAnotherAppWrote() = run {
        save(database)
        account.custodian.apply(listOf(MobileCredentialChange.Put(group, "MCP:Database", CredContent.Connection(
            listOf(CredField("command", "npx"), CredField("args", """[ "-y", "@example\/db" ]""")),
            listOf(CredField("env", """{ "B": "2", "A": "1" }""")), emptyList()))))
        val asked = account.asked
        change("Database") { it.copy(on = false) }
        assertEquals(mapOf("env" to """{ "B": "2", "A": "1" }"""), secrets(group, "MCP:Database"))
        assertTrue(CredField("args", """[ "-y", "@example\/db" ]""") in row(group, "MCP:Database")!!.publicFields)
        assertEquals(asked, account.asked)
    }

    @Test fun aPlaceIsAddedAndRemovedWithTheSameContent() = run {
        save(github)
        change("GitHub") { it.copy(places = places(group, host)) }
        assertEquals(2, account.asked)
        assertNull(row(global, "MCP:GitHub"))
        for (scope in listOf(group, host)) assertEquals(mapOf("headers" to headers), secrets(scope, "MCP:GitHub"))
        change("GitHub") { it.copy(places = places(host)) }
        assertNull(row(group, "MCP:GitHub"))
        assertEquals(places(host), servers().single().places)
        val commits = account.commits
        failure(MobileCredentialFailure.NO_SCOPE) { change("GitHub") { it.copy(places = emptyList()) } }
        assertEquals(commits, account.commits)
    }

    @Test fun aNewNameTakesTheRowsWithIt() = run {
        save(github)
        save(database)
        change("GitHub") { it.copy(name = "GitHub work") }
        assertNull(row(global, "MCP:GitHub"))
        assertEquals(mapOf("headers" to headers), secrets(global, "MCP:GitHub work"))
        assertEquals("it keeps its place in the list", listOf("GitHub work", "Database"), servers().map { it.name })
        // Only its capitals: one name to Atem, so the row stays and is written with them.
        change("GitHub work") { it.copy(name = "Github Work") }
        assertEquals(listOf("Github Work", "Database"), servers().map { it.name })
        assertEquals(listOf("MCP:Github Work v2"), account.rows(global))
    }

    @Test fun whatIsRefusedIsNotSigned() = run {
        fun refusal(server: MobileMcpServer) = assertThrows(MobileMcpRefusal::class.java) { run { save(server) } }.details
        fun details(code: String, member: String? = null, name: String? = null) = mapOf("code" to code, "member" to member, "name" to name)
        assertEquals(details("name"), refusal(github.copy(name = "a.b")))
        assertEquals(details("url", "url"), refusal(github.copy(url = "ftp://example.com")))
        assertEquals(details("headers", "headers", "not a header"), refusal(github.copy(keys = listOf(header("not a header", "1")))))
        assertEquals(details("member", "headers"), refusal(github.copy(url = null, command = "npx")))
        assertEquals(listOf(0, 0), listOf(account.commits, account.asked))

        save(github.copy(name = "git hub"))
        assertEquals("agents would see one name", details("name_twice"), refusal(github.copy(name = "Git_Hub")))
        save(database)
        assertEquals("name_twice", assertThrows(MobileMcpRefusal::class.java) {
            run { change("Database") { it.copy(name = "GIT-HUB") } }
        }.code)
        assertEquals(2, account.commits)
    }

    @Test fun aKeyChangesEverywhereAndKeepsTheOthers() = run {
        save(database)
        change("Database") { it.copy(places = places(group, host)) }
        val old = revision()
        store.changeMcpKey("mcp:database", MobileMcpKey.Kind.VARIABLE, "DB_URL", "line 1\nline 2", old)
        assertEquals(3, account.asked)
        for (scope in listOf(group, host))
            assertEquals(mapOf("env" to """{"API_KEY":"","DB_URL":"line 1\nline 2"}"""), secrets(scope, "MCP:Database"))
        failure(MobileCredentialFailure.NOT_FOUND) { store.changeMcpKey("MCP:Database", MobileMcpKey.Kind.VARIABLE, "OTHER", "1", revision()) }
        assertThrows(MobileCredentialStaleRevision::class.java) {
            run { store.changeMcpKey("MCP:Database", MobileMcpKey.Kind.VARIABLE, "DB_URL", "1", old) }
        }
    }

    @Test fun oneSessionsRowsKeepTheirSessionsAndGoWithTheServer() = run {
        val session = "ses-abcdefghij23"
        save(github.copy(places = places(group)))
        approve("MCP:GitHub", CredAnswer.SESSION, session)
        assertEquals(listOf(session), row(host, "MCP:GitHub")?.sessions)
        assertEquals(listOf(MobileCredentialStore.SessionAccess("dev-1", session, "MCP:GitHub")), store.sessionAccesses())

        val asked = account.asked
        change("GitHub") { it.copy(on = false) }
        assertEquals(asked, account.asked)
        assertEquals(listOf(listOf(session), CredField("off", "1")), row(host, "MCP:GitHub")?.let { listOf(it.sessions, it.publicFields.first()) })
        change("GitHub") { it.copy(on = true, name = "GitHub work") }
        assertNull(row(host, "MCP:GitHub"))
        assertEquals(listOf(session), row(host, "MCP:GitHub work")?.sessions)

        // Once the host is ticked, the row is every session's.
        change("GitHub work") { it.copy(places = places(group, host)) }
        assertEquals(emptyList<String>(), row(host, "MCP:GitHub work")?.sessions)
        change("GitHub work") { it.copy(places = places(group)) }
        approve("MCP:GitHub work", CredAnswer.SESSION, session)
        store.deleteMcpServer("MCP:GitHub work", revision())
        assertEquals(listOf(null, null), listOf(row(host, "MCP:GitHub work"), row(group, "MCP:GitHub work")))
        assertEquals(CredNamesList(emptyList(), emptyList()), account.names())
    }

    @Test fun anApprovalCopiesTheRowsToOneMorePlace() = run {
        save(github.copy(places = places(group)))
        approve("mcp:github", CredAnswer.HOST)
        assertEquals(places(group, host), servers().single().places)
        assertEquals(mapOf("headers" to headers), secrets(host, "MCP:GitHub"))
        failure(MobileCredentialFailure.NOT_FOUND) { approve("MCP:Gone", CredAnswer.HOST) }
    }

    @Test fun deletingTakesTheRowsAndTheEntry() = run {
        save(github)
        save(database)
        val old = revision()
        store.deleteMcpServer("MCP:GitHub", old)
        assertNull(row(global, "MCP:GitHub"))
        assertEquals("Delete MCP server GitHub from every host.", account.signer.summaries.last().title)
        assertEquals(listOf("Database"), servers().map { it.name })
        assertThrows(MobileCredentialStaleRevision::class.java) { run { store.deleteMcpServer("MCP:Database", old) } }
        failure(MobileCredentialFailure.NOT_FOUND) { store.deleteMcpServer("Agora:Dev", revision()) }
    }

    @Test fun aSaveOnAStaleReadThrowsAndWritesNothing() = run {
        val old = revision()
        save(database)
        assertThrows(MobileCredentialStaleRevision::class.java) { run { store.saveMcpServer(github, old) } }
        assertEquals(1, account.commits)
    }

    /** Agora's projects, saved as its part of the page does, know nothing of the MCP servers. */
    @Test fun anAgoraSaveLeavesTheServersAlone() = run {
        save(github)
        account.custodian.apply(listOf(MobileCredentialChange.Names(CredNamesList(account.names().entries,
            listOf(CredListDefault("MCP", "MCP:GitHub", null))))))
        val agora = MobileAccountConnection("agora", "Agora Console", "Agora", only = setOf("app-1"),
            items = listOf(MobileAccountConnection.Item("app-1", "Dev")))
        for (places in listOf(places(global), places(global, group), emptyList())) {
            val names = if (places.isEmpty()) MobileConnectionNames(emptyList(), emptyList()) else MobileConnectionNames(
                listOf(MobileConnectionNames.Entry("Agora:Dev", "", places)), listOf(MobileConnectionNames.Default("Agora", "Agora:Dev", null)))
            store.save(listOf(agora), names, store.read(agora).second) { MobileAgoraKey(it, "00112233445566778899aabbccddeeff") }
            assertEquals(names.entries.map { it.ref } + "MCP:GitHub", account.names().entries.map { it.reference })
            assertTrue(account.names().defaults.any { it.reference == "MCP:GitHub" })
            assertEquals(mapOf("headers" to headers), secrets(global, "MCP:GitHub"))
        }
        assertEquals(0, store.update(listOf(agora)) { MobileAgoraKey(it, "") })
        assertEquals(listOf("GitHub"), servers().map { it.name })
    }

    @Test fun aServerWhosePlacesAllWentIsLeftOutOfTheList() {
        val left = account.custodian.removing(listOf(group), CredNamesList(listOf(
            CredListEntry("MCP:GitHub", null, "", listOf(group)), CredListEntry("MCP:Database", null, "", listOf(group, global)),
            CredListEntry("Agora:Dev", null, "", listOf(group))), listOf(CredListDefault("MCP", "MCP:GitHub", null))))
        assertEquals(listOf("MCP:Database" to listOf(global), "Agora:Dev" to emptyList()), left.entries.map { it.reference to it.scopes })
        assertEquals(emptyList<Any>(), left.defaults)
    }

    @Test fun pastedSettingsAreReadForTheForm() {
        account.core.pasted["settings"] = CredPasted(listOf(
            CredPastedServer("github", null, listOf(CredField("url", "https://example.com/mcp")),
                listOf(CredField("headers", headers), CredField("query", "team=a")), null),
            CredPastedServer("a.b", CredMcpCode.NAME, listOf(CredField("command", "npx"), CredField("args", """["-y"]""")),
                listOf(CredField("env", """{"ROOT":"/srv"}""")), null),
            CredPastedServer("later", null, emptyList(), emptyList(), CredMcpRefusal(CredMcpCode.PLACEHOLDER, "env", "API_KEY"))), null)
        account.core.pasted["not JSON"] = CredPasted(emptyList(), CredMcpRefusal(CredMcpCode.JSON, null, null))
        assertEquals(mapOf("servers" to listOf(
            mapOf("name" to "github", "nameRefusal" to null, "url" to "https://example.com/mcp", "command" to null, "args" to emptyList<String>(),
                "keys" to listOf(mapOf("kind" to "header", "name" to "Authorization", "value" to "Bearer example-1"),
                    mapOf("kind" to "query", "name" to "", "value" to "team=a")), "refusal" to null),
            mapOf("name" to "a.b", "nameRefusal" to "name", "url" to null, "command" to "npx", "args" to listOf("-y"),
                "keys" to listOf(mapOf("kind" to "variable", "name" to "ROOT", "value" to "/srv")), "refusal" to null),
            mapOf("name" to "later", "nameRefusal" to null, "url" to null, "command" to null, "args" to emptyList<String>(),
                "keys" to emptyList<Any>(), "refusal" to mapOf("code" to "placeholder", "member" to "env", "name" to "API_KEY"))),
            "refusal" to null), account.core.mcpPasted("settings"))
        assertEquals(mapOf("servers" to emptyList<Any>(), "refusal" to mapOf("code" to "json", "member" to null, "name" to null)),
            account.core.mcpPasted("not JSON"))
    }

    @Test fun thePagesJSON() {
        val json = mapOf("name" to "GitHub", "on" to true, "places" to listOf(mapOf("scope" to "global")), "url" to "https://example.com/mcp",
            "args" to emptyList<String>(), "keys" to listOf(mapOf("kind" to "header", "name" to "Authorization", "value" to "Bearer example-1"),
                mapOf("kind" to "query", "name" to "")))
        val server = MobileMcpServer(null, "GitHub", true, places(global), "https://example.com/mcp",
            keys = listOf(header("Authorization", "Bearer example-1"), query()))
        assertEquals(server, MobileMcpServer.parse(json))
        assertEquals(json, server.json())
        assertFalse("never the value", server.toString().contains("example-1"))
        for (wrong in listOf<Any?>(null, "GitHub", json - "name", json - "keys", json + ("url" to 1), json + ("args" to listOf(1)),
            json + ("keys" to listOf(mapOf("kind" to "other", "name" to "a"))))) assertNull(MobileMcpServer.parse(wrong))
    }

    @Test fun aServerIsNamedByItsName() {
        assertEquals(listOf("GitHub", null, null), listOf("mcp:GitHub", "Agora:MCP:x", "MCP").map(MobileMcpServer::name))
        assertEquals(listOf("MCP server GitHub", "Agora:Dev", "NPM_TOKEN"),
            listOf("MCP:GitHub", "Agora:Dev", "NPM_TOKEN").map(MobileMcpServer::label))
    }
}

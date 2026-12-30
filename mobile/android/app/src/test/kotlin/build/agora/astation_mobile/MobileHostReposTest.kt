package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The repos the hosts name, and how often a host is asked. The core's rule for a key is stood in for. */
class MobileHostReposTest {
    private val truck = "dev-truck"
    private val genie = "atem-genie"
    private val atem = "github.com/agora-build/atem"
    private val vox = "github.com/agora-build/vox"
    private var pauses = 0
    private val repos = MobileHostRepos({ if (it.startsWith("local:")) null else it.lowercase() }) { pauses++ }

    private fun page(workspaces: List<String>, repos: List<String> = emptyList()): JSONObject {
        fun rows(names: List<String>) = JSONArray(names.map { JSONObject().put("repo", it) })
        return JSONObject().put("kind", "workspaces").put("repos", rows(repos)).put("workspaces", rows(workspaces))
    }

    /** Asks [host], which answers each time as [answers] says, and tells how often it was asked. */
    private fun ask(host: String, vararg answers: () -> JSONObject): Int = runBlocking {
        var asked = 0
        repos.ask(host) { repos.keep(host, answers[minOf(asked++, answers.lastIndex)]()) }
        asked
    }

    @Test fun aHostsReposAreItsWorkspaces() {
        repos.keep(truck, page(listOf("github.com/Agora-Build/Atem", atem, "github.com/Agora-Build/Vox", "local:Scratch"),
            listOf("github.com/Agora-Build/Dialf")))
        assertEquals("no folder without a remote, and none it only may clone",
            mapOf(atem to "github.com/Agora-Build/Atem", vox to "github.com/Agora-Build/Vox"), repos.names)
        repos.keep(genie, page(listOf("github.com/AGORA-Build/atem", vox)))
        assertEquals("the lesser of two spellings", mapOf(atem to "github.com/AGORA-Build/atem", vox to "github.com/Agora-Build/Vox"),
            repos.names)
        repos.keep(genie, page(emptyList()))
        assertEquals("its newest answer counts", "github.com/Agora-Build/Atem", repos.names[atem])
    }

    @Test fun anAgentsRepoIsItsFoldersOnItsHost() {
        repos.keep(truck, page(listOf("github.com/Agora-Build/Atem", vox)))
        assertEquals("github.com/Agora-Build/Atem", repos.repo("atem", truck))
        assertNull("another folder", repos.repo("scratch", truck))
        assertNull("another host", repos.repo("atem", genie))
        repos.keep(genie, page(listOf("github.com/Agora-Build/Atem", "gitlab.com/somebody/atem")))
        assertNull("either of two", repos.repo("atem", genie))
    }

    @Test fun aHostIsAskedUntilItAnsweredOnce() {
        assertEquals(1, ask(truck, { page(listOf(atem)) }))
        assertEquals("not at its next connection", 0, ask(truck, { page(emptyList()) }))
        assertEquals("another host is", 1, ask(genie, { page(listOf(vox)) }))
        assertEquals(setOf(atem, vox), repos.names.keys)
    }

    @Test fun anAnswerTheOwnerGotCounts() {
        repos.keep(truck, page(listOf(atem)))
        assertEquals(0, ask(truck, { page(emptyList()) }))
        // One that comes while the host is still busy too.
        assertEquals(1, ask(genie, { repos.keep(genie, page(listOf(vox))); throw HostWorkRefused("busy") }))
        assertEquals(setOf(atem, vox), repos.names.keys)
    }

    @Test fun aBusyHostIsAskedAgainButNotForever() {
        assertEquals(3, ask(truck, { error("its profiles aren't here yet") }, { throw HostWorkRefused("busy") }, { page(listOf(atem)) }))
        assertEquals(2, pauses)
        assertEquals(setOf(atem), repos.names.keys)
        assertEquals(45, ask(genie, { throw HostWorkRefused("busy") }))
        assertEquals("its next connection asks", 1, ask(genie, { page(listOf(vox)) }))
    }

    @Test fun aRefusalIsLeftAtThatQuietly() {
        assertEquals(1, ask(truck, { throw HostWorkRefused("forbidden") }))
        assertEquals(emptyMap<String, String>(), repos.names)
        assertThrows(CancellationException::class.java) { ask(truck, { throw CancellationException() }) }
        assertEquals(1, ask(truck, { page(listOf(atem)) }))
    }
}

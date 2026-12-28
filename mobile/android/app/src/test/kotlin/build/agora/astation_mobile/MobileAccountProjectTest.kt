package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.ProjectInfo

/**
 * The Projects page's read and save on the JVM. The device list, the hosts and the Station need a device, so each
 * test stands in for them with what [MobileProjectSaving] and [MobileProjectsPage] take as parameters.
 */
class MobileAccountProjectTest {
    private val id = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val other = "7b1e2c3d-4f5a-4b6c-8d7e-9f0a1b2c3d4e"
    private val mac = "atem-mac"
    private val linux = "atem-linux"
    private val head = "12".repeat(32)
    private val kept = "ab".repeat(32)
    private val stored = "cd".repeat(32)
    private val repos = listOf("github.com/agora-build/atem", "github.com/Agora-Build/Astation")
    private val page = mapOf("id" to id, "name" to "Atem", "address" to "atem", "hosts" to listOf(mac, linux),
        "messaging" to true, "repos" to repos)
    private val project = requireNotNull(MobileAccountProject.parse(page))

    private fun key(host: String) = MobileHostMessagingKey(host, 1uL, "key-of-$host", "signature-of-$host")

    /** The device list, the hosts and the Station of one save, with each step it took in order. */
    private inner class Account(var list: MobileProjectList) {
        val steps = mutableListOf<String>()
        val documents = mutableMapOf<String, List<String>>()
        var signed: ProjectInfo? = null
        var projectsAfterKeys: List<ProjectInfo>? = null

        val saving = MobileProjectSaving(
            list = { list },
            askKeys = { hosts -> steps += "ask " + hosts.joinToString(); hosts.map(::key) },
            setKey = { key ->
                steps += "host_enc_key ${key.host}"
                list = list.copy(head = "34".repeat(32), keys = list.keys + key.host,
                    projects = projectsAfterKeys ?: list.projects)
            },
            readRepos = { _, hash -> steps += "read $hash"; documents[hash]?.let(MobileProjectRepos::names) },
            saveRepos = { _, saved -> steps += "store"; documents[stored] = saved; stored },
            setProject = { steps += "project_set"; signed = it },
        )

        fun save(project: MobileAccountProject, revision: String = head) = runBlocking { saving.save(project, revision) }
    }

    @Test fun readsThePagesProjectAndNothingElse() {
        assertEquals(MobileAccountProject(id, "Atem", "atem", listOf(mac, linux), true, repos), project)
        assertEquals(page, project.json())
        assertNull(MobileAccountProject.parse(null))
        assertNull(MobileAccountProject.parse("Atem"))
        for (name in page.keys) assertNull(name, MobileAccountProject.parse(page - name))
        assertNull(MobileAccountProject.parse(page + ("name" to "")))
        assertNull(MobileAccountProject.parse(page + ("messaging" to "true")))
        assertNull(MobileAccountProject.parse(page + ("hosts" to listOf(mac, 7))))
        assertNull(MobileAccountProject.parse(page + ("hosts" to listOf(mac, mac))))
        assertNull(MobileAccountProject.parse(page + ("repos" to "github.com/agora-build/atem")))
    }

    @Test fun theEntryNamesTheReposDocumentOnlyWithRepos() {
        assertEquals(ProjectInfo(id, "Atem", "atem", listOf(linux, mac), true, kept), project.info(kept))
        assertEquals(ProjectInfo(id, "Atem", "atem", listOf(linux, mac), true, null), project.copy(repos = emptyList()).info(null))
        assertThrows(IllegalArgumentException::class.java) { project.info(null) }
        assertThrows(IllegalArgumentException::class.java) { project.copy(repos = emptyList()).info(kept) }
    }

    private fun body(reposHash: String? = kept) = JSONObject().put("action", "project_set").put("project",
        JSONObject().put("id", id).put("name", "Atem").put("address", "atem").put("hosts", JSONArray(listOf(linux, mac)))
            .put("messaging", true).apply { if (reposHash != null) put("repos_hash", reposHash) })

    @Test fun readsASignedProjectSet() {
        assertEquals(project.info(kept), MobileProjectSet.read(body()))
        assertEquals(project.copy(repos = emptyList()).info(null), MobileProjectSet.read(body(null)))
        assertThrows(Exception::class.java) { MobileProjectSet.read(body().put("action", "project_remove")) }
        assertThrows(Exception::class.java) { MobileProjectSet.read(body().apply { getJSONObject("project").put("owner", "x") }) }
        assertThrows(Exception::class.java) { MobileProjectSet.read(body().apply { getJSONObject("project").remove("hosts") }) }
        assertThrows(Exception::class.java) { MobileProjectSet.read(body().apply { getJSONObject("project").put("messaging", "true") }) }
    }

    @Test fun aSavedProjectSetIsTheSameChangeOnlyForTheSameProject() {
        val review = MobileProjectSet("56".repeat(32), head, project.info(kept))
        assertTrue(review.matches(body(), true))
        assertFalse(review.matches(body(), false))
        assertFalse(review.matches(body(stored), true))
        assertFalse(review.matches(body(null), true))
        assertFalse(review.matches(JSONObject().put("action", "remove_host").put("host_id", mac), true))
    }

    @Test fun aSavedProjectRemoveIsTheSameChangeOnlyForTheSameProject() {
        val review = MobileProjectRemoval("56".repeat(32), head, id)
        val entry = JSONObject().put("action", "project_remove").put("project_id", id)
        assertTrue(review.matches(entry, true))
        assertFalse(review.matches(entry, false))
        assertFalse(review.matches(JSONObject().put("action", "project_remove").put("project_id", other), true))
        assertFalse(review.matches(body(), true))
    }

    @Test fun aSavedFirstKeyIsTheSameChangeOnlyForTheSameKey() {
        val review = MobileHostKeyReview("56".repeat(32), head, key(mac))
        assertFalse(review.matches(body(), true))
        assertFalse(review.matches(JSONObject().put("action", "host_enc_key").put("retire_previous", true), true))
        assertFalse(review.matches(JSONObject().put("action", "host_enc_key"), false))
    }

    @Test fun thePageReadsEachProjectWithItsRepos() = runBlocking {
        val bare = ProjectInfo(other, "Notes", "notes", listOf(mac), false, null)
        val read = mutableListOf<Pair<String, String>>()
        val portal = "github.com/agora-build/portal"
        val atem = "github.com/agora-build/atem"
        val astation = "github.com/agora-build/astation"
        val seen = mapOf(portal to "github.com/Agora-Build/Portal", atem to "github.com/Agora-Build/Atem")
        val answer = MobileProjectsPage.read(MobileProjectList(head, listOf(project.info(kept), bare), setOf(mac, linux)), true,
            repoLabels = { seen }) { project, hash ->
            read += project to hash
            MobileProjectRepos.names(repos)
        }
        assertEquals(listOf(id to kept), read)
        assertEquals(mapOf(
            "projects" to listOf(project.copy(hosts = listOf(linux, mac), repos = listOf(astation, atem)).json(),
                mapOf("id" to other, "name" to "Notes", "address" to "notes", "hosts" to listOf(mac), "messaging" to false,
                    "repos" to emptyList<String>())),
            "keys" to listOf(linux, mac), "repos" to listOf(atem, portal),
            "names" to seen + (astation to "github.com/Agora-Build/Astation"), "revision" to head), answer)
    }

    @Test fun thePageReadsWithoutTheHostsRepos() = runBlocking {
        val answer = MobileProjectsPage.read(MobileProjectList(head, emptyList(), emptySet()), true,
            repoLabels = { throw MobileRowsFailure(MobileRowsFailure.UNAVAILABLE) }) { _, _ -> null }
        assertEquals(mapOf("projects" to emptyList<Any>(), "keys" to emptyList<String>(), "repos" to emptyList<String>(),
            "names" to emptyMap<String, String>(), "revision" to head), answer)
    }

    @Test fun aProjectWhoseReposDocumentIsGoneFailsTheRead() {
        val failure = assertThrows(MobileProjectReposFailure::class.java) {
            runBlocking {
                MobileProjectsPage.read(MobileProjectList(head, listOf(project.info(kept)), emptySet()), true, { emptyMap() }) { _, _ -> null }
            }
        }
        assertEquals(MobileProjectsPage.UNAVAILABLE to "The Station didn’t give a project’s repos.",
            MobileProjectsPage.failure(failure, saving = false))
    }

    @Test fun onlyAManagersReadFailsWithoutTheNewestAccountKey() {
        fun read(manages: Boolean) = runBlocking {
            MobileProjectsPage.read(MobileProjectList(head, listOf(project.info(kept)), emptySet()), manages, { emptyMap() }) { _, _ ->
                throw MobileProjectReposFailure("missing_key", kid = "k2")
            }
        }
        val shown = (read(manages = false)["projects"] as List<*>).single() as Map<*, *>
        assertEquals("Atem", shown["name"])
        assertTrue("repos" in shown && shown["repos"] == null)
        assertThrows(MobileProjectReposFailure::class.java) { read(manages = true) }
    }

    @Test fun aSaveBasedOnAnOlderListSignsNothing() {
        val account = Account(MobileProjectList("99".repeat(32), emptyList(), emptySet()))
        assertThrows(MobileProjectStale::class.java) { account.save(project) }
        assertEquals(emptyList<String>(), account.steps)
        assertNull(account.signed)
    }

    @Test fun aNewProjectGetsItsHostsKeysThenItsDocumentThenItsEntry() {
        val account = Account(MobileProjectList(head, emptyList(), setOf(mac)))
        account.save(project)
        assertEquals(listOf("ask $linux", "host_enc_key $linux", "store", "project_set"), account.steps)
        assertEquals(project.info(stored), account.signed)
        assertEquals(repos, account.documents[stored])
    }

    @Test fun keysAreAskedOnlyForMessagingAndOnlyOfHostsWithNone() {
        val quiet = Account(MobileProjectList(head, emptyList(), emptySet()))
        quiet.save(project.copy(messaging = false, repos = emptyList()))
        assertEquals(listOf("project_set"), quiet.steps)
        assertEquals(ProjectInfo(id, "Atem", "atem", listOf(linux, mac), false, null), quiet.signed)

        val listed = Account(MobileProjectList(head, emptyList(), setOf(mac, linux)))
        listed.save(project.copy(repos = emptyList()))
        assertEquals(listOf("project_set"), listed.steps)

        val none = Account(MobileProjectList(head, emptyList(), emptySet()))
        none.save(project.copy(repos = emptyList()))
        assertEquals(listOf("ask $mac, $linux", "host_enc_key $mac", "host_enc_key $linux", "project_set"), none.steps)
    }

    @Test fun aHostThatGivesNoKeyEndsTheSave() {
        val account = Account(MobileProjectList(head, emptyList(), emptySet()))
        val saving = MobileProjectSaving({ account.list }, { throw MobileDeviceIdentityFailure("unconfirmed_hosts") },
            { fail("signed a key no host gave") }, { _, _ -> null }, { _, _ -> fail("stored a document"); stored },
            { fail("signed the project") })
        val failure = assertThrows(MobileDeviceIdentityFailure::class.java) { runBlocking { saving.save(project, head) } }
        assertEquals(MobileProjectsPage.UNAVAILABLE to "Check that every paired host is online and supports this change.",
            MobileProjectsPage.failure(failure, saving = true))
    }

    @Test fun unchangedReposKeepTheirDocument() {
        val account = Account(MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux)))
        account.documents[kept] = repos.reversed()
        account.save(project.copy(name = "Atem CLI"))
        assertEquals(listOf("read $kept", "project_set"), account.steps)
        assertEquals(project.copy(name = "Atem CLI").info(kept), account.signed)
    }

    @Test fun changedReposGetANewDocument() {
        val account = Account(MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux)))
        account.documents[kept] = repos
        account.save(project.copy(repos = repos.take(1)))
        assertEquals(listOf("read $kept", "store", "project_set"), account.steps)
        assertEquals(project.copy(repos = repos.take(1)).info(stored), account.signed)

        val respelled = Account(MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux)))
        respelled.documents[kept] = repos.map { it.lowercase() }
        respelled.save(project)
        assertEquals("the same repos, spelled as Git does", repos, respelled.documents[stored])

        val emptied = Account(MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux)))
        emptied.save(project.copy(repos = emptyList()))
        assertEquals(listOf("project_set"), emptied.steps)
        assertNull(emptied.signed?.reposHash)
    }

    @Test fun aSaveTheListHoldsAlreadySignsNothing() {
        // The first try's answer was lost, and its entry is on the list by now.
        val landed = Account(MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux)))
        landed.documents[kept] = repos
        assertFalse(landed.save(project))
        assertEquals(listOf("read $kept"), landed.steps)
        assertNull(landed.signed)

        // Changed before it was sent again: the project is saved as it is now.
        assertTrue(landed.save(project.copy(name = "Astation 2")))
        assertEquals("Astation 2", landed.signed?.name)
    }

    @Test fun projectsChangedWhileTheKeysWereSignedEndTheSave() {
        val account = Account(MobileProjectList(head, emptyList(), setOf(mac)))
        account.projectsAfterKeys = listOf(ProjectInfo(other, "Notes", "notes", listOf(mac), false, null))
        assertThrows(MobileProjectStale::class.java) { account.save(project.copy(repos = emptyList())) }
        assertEquals(listOf("ask $linux", "host_enc_key $linux"), account.steps)
        assertNull(account.signed)
    }

    /** The device list and the Station of one Delete Project, with each step it took in order. */
    private inner class Removal(var list: MobileProjectList = MobileProjectList(head, listOf(project.info(kept)), setOf(mac, linux))) {
        val steps = mutableListOf<String>()
        var confirmed = true
        var moving: () -> Unit = {}

        fun remove(keep: Boolean, revision: String = head) = runBlocking {
            MobileProjectRemoving(list = { list }, confirm = { steps += "ask"; confirmed }, moveToGlobal = { steps += "move $it"; moving() },
                removeProject = { steps += "project_remove $it" }).remove(id, revision, keep)
        }
    }

    @Test fun aProjectsMemoryMovesAfterTheOwnersAnswerAndBeforeTheEntry() {
        val moved = Removal()
        moved.remove(keep = true)
        assertEquals(listOf("ask", "move $id", "project_remove $id"), moved.steps)
        val deleted = Removal()
        deleted.remove(keep = false)
        assertEquals(listOf("ask", "project_remove $id"), deleted.steps)
    }

    @Test fun aDeclinedOrOlderDeleteChangesNothing() {
        val declined = Removal().apply { confirmed = false }
        assertEquals("confirmation_required", assertThrows(MobileDeviceIdentityFailure::class.java) { declined.remove(keep = true) }.reason)
        assertEquals(listOf("ask"), declined.steps)

        val older = Removal()
        assertThrows(MobileProjectStale::class.java) { older.remove(keep = true, revision = "99".repeat(32)) }
        val gone = Removal(MobileProjectList(head, emptyList(), emptySet()))
        assertThrows(MobileProjectStale::class.java) { gone.remove(keep = true) }
        assertEquals(emptyList<String>(), older.steps + gone.steps)
    }

    @Test fun memoryThatCantMoveKeepsTheProject() {
        val account = Removal().apply { moving = { throw MobileRowsFailure("unavailable") } }
        val failure = assertThrows(MobileProjectMemoryNotMoved::class.java) { account.remove(keep = true) }
        assertEquals(listOf("ask", "move $id"), account.steps)
        assertEquals("projects_unavailable" to "The project wasn’t deleted because its memory couldn’t be moved to Global. Try again.",
            MobileProjectsPage.failure(failure, saving = true))
        account.moving = { throw CancellationException() }
        assertThrows(CancellationException::class.java) { account.remove(keep = true) }
    }

    @Test fun projectsChangedWhileTheMemoryMovedEndTheDelete() {
        val account = Removal()
        account.moving = { account.list = account.list.copy(projects = emptyList()) }
        assertThrows(MobileProjectStale::class.java) { account.remove(keep = true) }
        assertEquals(listOf("ask", "move $id"), account.steps)

        val another = Removal()
        another.moving = { another.list = another.list.copy(head = "34".repeat(32)) }
        another.remove(keep = true)
        assertEquals("another entry doesn't matter", "project_remove $id", another.steps.last())
    }

    @Test fun failuresReadAsThePagesCodesAndSentences() {
        fun saving(error: Throwable) = MobileProjectsPage.failure(error, saving = true)
        assertEquals("stale" to "This changed on another device. Check it and try again.", saving(MobileProjectStale()))
        assertEquals("context_changed" to "Open Projects again.", saving(MobileDeviceIdentityFailure("context_changed")))
        assertEquals("context_changed" to "Open Projects again.", saving(CancellationException()))
        assertEquals("context_changed" to "Open Projects again.", saving(MobileLoginFailure("changed")))
        for ((reason, sentence) in mapOf(
            "confirmation_required" to "Confirmation cancelled.",
            "approval_pending" to MobileDeviceInvitations.PENDING,
            "offer_pending" to MobileManagerOfferMade.PENDING,
            "enrollment_unavailable" to "This Station has not enabled host messaging enrollment.",
            "unconfirmed_hosts" to "Check that every paired host is online and supports this change.",
            "missing_key" to "The change wasn’t saved. Try again.",
        )) assertEquals(reason, "projects_unavailable" to sentence, saving(MobileDeviceIdentityFailure(reason)))
        for ((reason, sentence) in mapOf(
            "unauthorized" to "Sign in to Agora.Build again.",
            "unavailable" to "The Station is unavailable. Retry later.",
            "missing_key" to "This phone doesn’t hold the account key that a project’s repos are sealed with.",
            "refused" to "The Station didn’t save the project’s repos. Try again.",
            "invalid_response" to "The Station didn’t save the project’s repos. Try again.",
        )) assertEquals(reason, "projects_unavailable" to sentence, saving(MobileProjectReposFailure(reason)))
        // The device check's sentence, with the name the app shows for what holds the save.
        val blocked = MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.HOST_SILENT, mac)
        assertEquals("projects_unavailable" to "Studio hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account.",
            MobileProjectsPage.failure(blocked, saving = true) { it.sentence("Studio") })
        assertEquals("projects_unavailable" to "The Station didn’t answer. Try again.",
            saving(MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.STATION)))
        assertEquals("projects_unavailable" to "The change wasn’t saved. Try again.", saving(IllegalArgumentException()))
        assertEquals("projects_unavailable" to "Projects didn’t load.",
            MobileProjectsPage.failure(IllegalArgumentException(), saving = false))
    }
}

package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveProject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.ProjectInfo

/** What the credentials take from the device-list change they follow: its confirmation and the list's projects. */
class MobileCredentialFollowTest {
    private var clock = HostClock(1_000_000uL, 1_000uL, "boot-1")
    private val asked = mutableListOf<String>()
    private var answer = true
    private val follow = MobileCredentialFollow({ true }, {}, {}, { null }) { summary -> asked += summary; answer }

    private fun after(ms: ULong) { clock = HostClock(clock.wallMs + ms, clock.monoMs + ms, clock.bootId) }

    private fun confirm(summary: String) = runBlocking { follow.confirm(summary) { clock } }

    @Test fun theChangesOwnConfirmationCoversTheCredentialsForTwentyFiveSeconds() {
        follow.confirmed(clock)
        after(24_999uL)
        assertTrue(confirm("new key"))
        assertTrue("nobody was asked again", asked.isEmpty())

        // Too old: one more, which covers the grants that follow it.
        after(1uL)
        assertTrue(confirm("new key"))
        after(24_000uL)
        assertTrue(confirm("grants"))
        assertEquals(listOf("new key"), asked)
    }

    @Test fun aDeclinedOrUnconfirmedChangeIsAskedEachTime() {
        answer = false
        assertFalse(confirm("new key"))
        assertFalse(confirm("new key"))
        assertEquals(2, asked.size)
        // A restart ends an earlier answer.
        follow.confirmed(clock)
        clock = HostClock(clock.wallMs, clock.monoMs, "boot-2")
        assertFalse(confirm("new key"))
        assertEquals(3, asked.size)
    }

    @Test fun aFailureIsMissedAndNeverThrown() = runBlocking {
        follow.attempt {}
        assertNull(follow.missed)
        assertThrows(CancellationException::class.java) { runBlocking { follow.attempt { throw CancellationException() } } }
        assertNull("the work ended; nothing is said", follow.missed)
        follow.attempt { throw MobileProjectReposFailure("unavailable") }
        assertEquals(MobileCredentialFollow.UNCHANGED, follow.missed)
        follow.attempt { throw MobileCredentialFailure(MobileCredentialFailure.KEYS_TOO_LARGE) }
        assertEquals(MobileCredentialFollow.KEYS_TOO_LARGE, follow.missed)
        // The next one follows from where that one stopped.
        follow.attempt {}
        assertNull(follow.missed)
    }

    @Test fun onlyTheOwnerOrAnUnreachableStationHoldsARemovalBack() {
        assertTrue(listOf(CancellationException(), MobileCredentialFailure(MobileCredentialFailure.CANCELLED),
            MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE), MobileProjectReposFailure("unavailable"))
            .all(MobileCredentialFollow::holdsBack))
        assertFalse(listOf(MobileCredentialFailure(MobileCredentialFailure.REFUSED), MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION),
            MobileCredentialFailure(MobileCredentialFailure.WAITING_FOR_KEYS), MobileCredentialFailure(MobileCredentialFailure.TAKEOVER_REQUIRED),
            MobileCredentialFailure(MobileCredentialFailure.STATION_KEPT_CHANGING),
            MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE),
            MobileCredentialStationFailure(MobileCredentialStationFailure.REFUSED, 400), MobileProjectReposFailure("refused", 404),
            IllegalStateException()).any(MobileCredentialFollow::holdsBack))
    }

    @Test fun onlyEntriesThatChangeAKeysHoldersAreFollowed() {
        fun follows(action: String?, vararg roles: String, managed: Boolean = true) = MobileCredentialFollow.follows(
            JSONObject().put("action", action).put("device_id", "phone-2").put("roles", JSONArray(roles.toList()))) {
            assertEquals("phone-2", it)
            managed
        }
        assertTrue(listOf("add_host", "remove_host", "project_set", "project_remove").all { follows(it, managed = false) })
        assertFalse(listOf("host_enc_key", "k_backup", "add", null).any { follows(it) })
        // A manager holds every key: its removal, or a role change that takes `manage`.
        assertTrue(follows("remove"))
        assertTrue(follows("set_roles", "view", "control"))
        assertFalse("it still manages", follows("set_roles", "view", "control", "manage"))
        // A device that doesn't manage, or a service, holds none.
        assertFalse(follows("remove", managed = false))
        assertFalse(follows("set_roles", "view", managed = false))
        assertFalse(MobileCredentialFollow.follows(JSONObject().put("action", "set_roles")) { true })
    }

    @Test fun aProjectComesWithTheReposOfItsDocument() = runBlocking<Unit> {
        val hash = "ab".repeat(32)
        val with = ProjectInfo("project-1", "Astation", "astation-dev", listOf("dev-1"), true, hash)
        val without = ProjectInfo("project-2", "Atem", "atem", listOf("dev-1", "dev-2"), false, null)
        val hosts = listOf("dev-1", "dev-2")
        assertEquals(CredListView(hosts, listOf(CredLiveProject("project-1", listOf("dev-1"), listOf("github.com/agora-build/atem")),
            CredLiveProject("project-2", listOf("dev-1", "dev-2"), emptyList()))),
            MobileCredentialFollow.view(hosts, listOf(with, without)) { project, reposHash ->
                assertEquals("project-1" to hash, project to reposHash)
                listOf("github.com/agora-build/atem")
            })

        // A document the Station doesn't hold is never a project without repos.
        val missing = assertThrows(MobileProjectReposFailure::class.java) {
            runBlocking { MobileCredentialFollow.view(hosts, listOf(with)) { _, _ -> null } }
        }
        assertEquals(404, missing.status)
    }
}

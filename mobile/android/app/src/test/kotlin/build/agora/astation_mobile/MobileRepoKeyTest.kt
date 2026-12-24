package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

/** The Mac's cases (ProjectsPageTests), on the JVM: `core` is what the pinned core makes of each remote the rule asks it. */
class MobileRepoKeyTest {
    private val atem = "github.com/agora-build/atem"
    private val astation = "github.com/agora-build/astation"
    private val core = mapOf(
        "git@github.com:Agora-Build/Atem.git" to atem,
        "https://github.com/Agora-Build/Astation.git" to astation,
        "https://github.com/agora-build/astation" to astation,
        "git@github.com:org/repo" to "github.com/org/repo",
        "ssh://git@github.com:2222/Org/Repo.git" to "github.com/org/repo",
        "https://git.example.com:8443/Team/Tool/" to "git.example.com/team/tool",
        "https://github.com/org/repo.git/" to "github.com/org/repo",
        "http://git.example.com/Team/Tool" to "git.example.com/team/tool",
        "local:astation" to "local/astation",
        "Local:astation" to "local/astation",
        "https://user:TOKEN@github.com/Org/Repo.git" to "github.com/org/repo",
        "user:TOKEN@github.com/org/repo.git" to "user/token@github.com/org/repo",
        "https://github.com/org/repo.git?x=1#frag" to "github.com/org/repo.git?x=1#frag",
        "https://file:///Users/someone/repo" to "file:/users/someone/repo",
        "user:secret@github.com/org/repo.git" to "user/secret@github.com/org/repo",
        "https://github.com:443/org/repo/" to "github.com/org/repo",
    )
    private fun repo(input: String) = MobileRepoKey.read(input) { core[it] }

    @Test fun aRepoKeyIsWhatTheSharedCoreMakesOfARemote() {
        assertEquals("the contract's example", atem, repo("git@github.com:Agora-Build/Atem.git"))
        assertEquals(astation, repo(" https://github.com/Agora-Build/Astation.git "))
        assertEquals("typed with no scheme", astation, repo("github.com/agora-build/astation"))
        assertEquals("an scp-style remote", "github.com/org/repo", repo("git@github.com:org/repo"))
        assertEquals("no port", "github.com/org/repo", repo("ssh://git@github.com:2222/Org/Repo.git"))
        assertEquals("no port and no slash at the end", "git.example.com/team/tool", repo("https://git.example.com:8443/Team/Tool/"))
        assertEquals("github.com/org/repo", repo("https://github.com/org/repo.git/"))
        assertEquals("github.com/org/repo", repo("github.com/org/repo.git/"))
        assertEquals("git.example.com/team/tool", repo("http://git.example.com/Team/Tool"))
        assertEquals("a key stays as it is", astation, repo(astation))
        for (nonsense in listOf("not a remote", "  ", "https://", "x", "github.com", "github.com/org/re po")) {
            assertNull(nonsense, repo(nonsense))
        }
        assertNull("a folder with no remote is no project repo", repo("local:astation"))
        assertNull(repo(" Local:astation"))
    }

    @Test fun credentialsInARemoteNeverReachThePage() {
        assertEquals("github.com/org/repo", repo("https://user:TOKEN@github.com/Org/Repo.git"))
        assertNull("with no scheme the core reads an scp remote, and its key would hold the token",
            repo("user:TOKEN@github.com/org/repo.git"))
    }

    @Test fun aKeyTheCoreCouldNotPlaceIsRefused() {
        assertNull(repo("https://github.com/org/repo.git?x=1#frag"))
        assertNull(repo("file:///Users/someone/repo"))
        assertNull(repo("user:secret@github.com/org/repo.git"))
        assertEquals("github.com/org/repo", repo("https://github.com:443/org/repo/"))
    }
}

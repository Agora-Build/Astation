package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.json.JSONObject

/**
 * The repos the hosts have, from their `workspace_list` answers in this run of the app (Atem's
 * memory-and-vault-scopes.md, "Repo names"), for one account. [key] is [MobileRepoKey], a parameter so a JVM test can stand in for the core.
 */
internal class MobileHostRepos(private val key: (String) -> String? = { MobileRepoKey.read(it) },
    private val pause: suspend () -> Unit = { delay(1_000) }) {
    private val hosts = mutableMapOf<String, Map<String, String>>()

    /** The repos of every host, each as Git spells it, by its key. */
    val names: Map<String, String> get() = hosts.values.fold(emptyMap()) { all, one -> MobileGroupRepos.merged(all, one) }

    /** The repo of an agent in this folder, when exactly one of its host's repos has that name. The iPhone's twin is `RemoteSeenRepos.repo`. */
    fun repo(folder: String, host: String): String? =
        hosts[host]?.values?.filter { it.substringAfterLast('/').equals(folder, ignoreCase = true) }?.singleOrNull()

    /** Keeps the repos of [host]'s answer [page], in place of those before. A `local:` name is a folder's, not a repo's. */
    fun keep(host: String, page: JSONObject) {
        val rows = page.getJSONArray("workspaces")
        val labels = (0 until rows.length()).map { rows.getJSONObject(it).getString("repo") }
        // Of two spellings in one answer the last one stays: the lesser, as [MobileGroupRepos.merged] picks.
        hosts[host] = MobileGroupRepos.names(labels.sortedDescending()).filterKeys { key(it) == it }
    }

    /**
     * Has [list] ask [host] for its workspaces, unless it answered before: the host reads each of them with Git for it.
     * Quiet, and given up after a while: the host's next connection asks again.
     */
    suspend fun ask(host: String, list: suspend () -> Unit) {
        repeat(TRIES) {
            if (host in hosts) return
            try {
                return list()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: IllegalStateException) {
                // Its sessions and profiles, which say whether this phone may ask, are still on their way.
            } catch (error: Exception) {
                if ((error as? HostWorkRefused)?.reason != "busy") return
            }
            pause()
        }
    }

    private companion object {
        /** A second apart: as long as the New agent sheet waits for the same list. */
        const val TRIES = 45
    }
}

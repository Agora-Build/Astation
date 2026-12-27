package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveProject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.ProjectInfo

/**
 * How the credentials follow the device-list entries one change on this phone signs: [MobileHomeManager.withCredentials]'
 * parts of the app, the owner's answer both share, and whether a credentials change was [missed]. The entry stands
 * either way, so nothing here fails it.
 */
internal class MobileCredentialFollow(val inFront: () -> Boolean, val keysChanged: () -> Unit, val activated: () -> Unit,
    /** A host's name by its id. */
    val name: (String) -> String?, private val ask: suspend (String) -> Boolean) {
    /** What the page that made the change says of it. */
    var missed: String? = null
        private set
    private var confirmed: HostClock? = null

    /** The owner's answer the entry was signed under. */
    fun confirmed(at: HostClock) { confirmed = at }

    /** That answer again while [MobileOwnerConfirmation.covers] holds; after that the owner is asked with [summary]. */
    suspend fun confirm(summary: String, now: () -> HostClock): Boolean {
        if (confirmed?.let { MobileOwnerConfirmation.covers(it, now()) } == true) return true
        return ask(summary).also { if (it) confirmed = now() }
    }

    /** Makes [change]; a failure leaves it [missed]. One that goes through made up for an earlier one too. */
    suspend fun attempt(change: suspend () -> Unit) {
        missed = try {
            change()
            null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if ((error as? MobileCredentialFailure)?.reason == MobileCredentialFailure.KEYS_TOO_LARGE) KEYS_TOO_LARGE else UNCHANGED
        }
    }

    companion object {
        const val UNCHANGED = "The credentials weren’t changed. Open Credentials to finish."
        const val KEYS_TOO_LARGE = "This account holds too much to replace its credential keys. Delete some credentials, then choose Update in Credentials."

        /**
         * Whether [failure] of signing a leaving manager's credentials again holds its removal back: the owner declined, or
         * the Station can't be reached, so the entry couldn't be saved either. A manager can't block its own removal with
         * what it wrote.
         */
        fun holdsBack(failure: Exception) = when (failure) {
            is CancellationException -> true
            is MobileCredentialFailure -> failure.reason == MobileCredentialFailure.CANCELLED
            is MobileCredentialStationFailure -> failure.reason == MobileCredentialStationFailure.UNAVAILABLE
            is MobileProjectReposFailure -> failure.reason == "unavailable"
            else -> false
        }

        /** The entries that change which hosts hold which keys. */
        private val actions = setOf("add_host", "remove_host", "project_set", "project_remove")

        /** Whether the credentials follow the entry [body]: these, and one that takes `manage` from a member, who held
         * every key. */
        fun follows(body: JSONObject, managedBefore: (device: String) -> Boolean) =
            body.opt("action") in actions || MobileKeyRotation.takesManage(body, managedBefore)

        /** Who holds which key: [hosts], and [projects] with the repos [readRepos] opens. An unread document is never "no repos". */
        suspend fun view(hosts: List<String>, projects: List<ProjectInfo>, readRepos: suspend (String, String) -> List<String>?) =
            CredListView(hosts, projects.map { project ->
                val repos = project.reposHash?.let { readRepos(project.id, it) ?: throw MobileProjectReposFailure("refused", 404) }
                CredLiveProject(project.id, project.hosts, repos.orEmpty())
            })
    }
}

package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.ProjectInfo
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.projectRemoveAction
import uniffi.atem_client_ffi.projectSetAction

/** The projects changed since the read a save is based on: nothing more is signed. */
internal class MobileProjectStale : Exception("Projects: stale")

/** Something in a project to delete couldn't be moved to Global, so nothing was signed. */
internal class MobileProjectMemoryNotMoved(cause: Exception) : Exception("Projects: memory not moved", cause)

/**
 * A project as the Projects page reads and saves it (mobile/lib/src/account_project.dart): the signed `project_set`
 * entry's fields, with the repos of its repos document in place of their hash. The page reads [repos] by key, and
 * saves them as Git spells them.
 */
internal data class MobileAccountProject(val id: String, val name: String, val address: String, val hosts: List<String>,
    val messaging: Boolean, val repos: List<String>) {
    constructor(project: ProjectInfo, repos: List<String>) :
        this(project.id, project.name, project.address, project.hosts, project.messaging, repos)

    fun json(): Map<String, Any> = mapOf("id" to id, "name" to name, "address" to address, "hosts" to hosts,
        "messaging" to messaging, "repos" to repos)

    /** The entry's project: its hosts sorted as the entry signs them, and [reposHash] naming its repos document. */
    fun info(reposHash: String?): ProjectInfo {
        require((reposHash == null) == repos.isEmpty())
        return ProjectInfo(id, name, address, hosts.sorted(), messaging, reposHash)
    }

    companion object {
        /** The page's project; null for anything else. The device list checks each field when the entry is drafted. */
        fun parse(value: Any?): MobileAccountProject? {
            val row = value as? Map<*, *> ?: return null
            fun text(name: String) = (row[name] as? String)?.takeIf { it.isNotEmpty() }
            fun texts(name: String): List<String>? {
                val items = (row[name] as? List<*> ?: return null).map { it as? String ?: return null }
                return items.takeIf { it.size == it.distinct().size }
            }
            return MobileAccountProject(text("id") ?: return null, text("name") ?: return null, text("address") ?: return null,
                texts("hosts") ?: return null, row["messaging"] as? Boolean ?: return null, texts("repos") ?: return null)
        }
    }
}

/** `project_set`: a project's whole state as one signed device-list change. */
internal data class MobileProjectSet(override val genesis: String, override val head: String,
    val project: ProjectInfo) : MobileMemberReview {
    override val purpose = SigningPurpose.PROJECT

    override fun at(head: String) = copy(head = head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "project_set" &&
        read(fields) == project

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles)
        val action = projectSetAction(project, stamp)
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it)?.action == "project_set") }
    }

    companion object {
        /** The project a signed `project_set` body carries. */
        fun read(fields: JSONObject): ProjectInfo {
            require(fields.get("action") == "project_set")
            val project = fields.getJSONObject("project")
            require(project.keys().asSequence().toSet() - "repos_hash" == setOf("id", "name", "address", "hosts", "messaging"))
            return ProjectInfo(project.get("id") as String, project.get("name") as String, project.get("address") as String,
                MobileDeviceEnrollment.strings(project.getJSONArray("hosts")), project.get("messaging") as Boolean,
                if (project.has("repos_hash")) project.get("repos_hash") as String else null)
        }
    }
}

/** `project_remove`: ends a project as one signed device-list change. */
internal data class MobileProjectRemoval(override val genesis: String, override val head: String,
    val project: String) : MobileMemberReview {
    override val purpose = SigningPurpose.PROJECT

    override fun at(head: String) = copy(head = head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "project_remove" &&
        fields.opt("project_id") == project

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            list.project(project) != null)
        val action = projectRemoveAction(project, stamp)
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it)?.action == "project_remove") }
    }
}

/**
 * What the Projects page needs of the device list: its head, its live projects and the hosts whose messaging key is
 * on it.
 */
internal data class MobileProjectList(val head: String, val projects: List<ProjectInfo>, val keys: Set<String>)

/**
 * `setAccountProject` in the design's order (designs/projects/README.md, 4.1): the messaging keys the project's hosts
 * lack, the repos document, then `project_set` with the whole project. Each step is a parameter so a JVM test can
 * stand in for the device list, the hosts and the Station.
 */
internal class MobileProjectSaving(
    /** The refreshed device list. */
    private val list: suspend () -> MobileProjectList,
    /** Asks each of these hosts for its messaging key over its verified channel. */
    private val askKeys: suspend (List<String>) -> List<MobileHostMessagingKey>,
    /** Signs and appends one host's `host_enc_key`. */
    private val setKey: suspend (MobileHostMessagingKey) -> Unit,
    /** The repos of a project's document by its hash ([MobileProjectRepos.read]). */
    private val readRepos: suspend (String, String) -> Map<String, String>?,
    /** Stores a project's new repos document and answers its hash ([MobileProjectRepos.save]). */
    private val saveRepos: suspend (String, List<String>) -> String,
    /** Signs and appends the `project_set`. */
    private val setProject: suspend (ProjectInfo) -> Unit,
) {
    /**
     * [revision] is the list head the page read the projects at. False when the list holds the project as it is saved
     * already, as after a save whose answer was lost: nothing is signed.
     */
    suspend fun save(project: MobileAccountProject, revision: String): Boolean {
        val before = list()
        if (before.head != revision) throw MobileProjectStale()
        if (project.messaging) {
            val lacking = project.hosts.filter { it !in before.keys }
            if (lacking.isNotEmpty()) askKeys(lacking).forEach { setKey(it) }
        }
        val saved = project.info(reposHash(project, before))
        // The keys signed above moved the head; only a change to the projects ends the save.
        if (list().projects != before.projects) throw MobileProjectStale()
        if (saved in before.projects) return false
        setProject(saved)
        return true
    }

    /**
     * The entry's `repos_hash`: none without repos. The document the list already names for this project is kept
     * when it holds exactly these repos, spelled the same. Anything else gets a new document.
     */
    private suspend fun reposHash(project: MobileAccountProject, list: MobileProjectList): String? {
        if (project.repos.isEmpty()) return null
        val named = list.projects.firstOrNull { it.id == project.id }?.reposHash
        if (named != null && readRepos(project.id, named)?.values?.toSet() == project.repos.toSet()) return named
        return saveRepos(project.id, project.repos)
    }
}

/**
 * `removeAccountProject`: the owner's answer, then the project's memory to Global when it is kept, then `project_remove`.
 * The Station erases what is still in the project when it stores the entry. Each step is a parameter, as in
 * [MobileProjectSaving].
 */
internal class MobileProjectRemoving(
    /** The refreshed device list. */
    private val list: suspend () -> MobileProjectList,
    /** The owner's device check; false when it is declined. */
    private val confirm: suspend () -> Boolean,
    /** [MobileRowsStore.moveToGlobal]. */
    private val moveToGlobal: suspend (String) -> Unit,
    /** Signs and appends the `project_remove`. */
    private val removeProject: suspend (String) -> Unit,
) {
    /** [revision] is the list head the page read the projects at, and [keep] moves the project's memory to Global. */
    suspend fun remove(project: String, revision: String, keep: Boolean) {
        val before = list()
        if (before.head != revision || before.projects.none { it.id == project }) throw MobileProjectStale()
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        if (keep) try { moveToGlobal(project) } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { throw MobileProjectMemoryNotMoved(error) }
        // Moving takes a while; only a change to the projects meanwhile ends it.
        if (list().projects != before.projects) throw MobileProjectStale()
        removeProject(project)
    }
}

/** The Projects page's answers, in the page's own JSON, codes and sentences. */
internal object MobileProjectsPage {
    const val CONTEXT_CHANGED = "context_changed"
    /** The gateway's `GatewayFailure.stale`. */
    const val STALE = "stale"
    /** The gateway's `GatewayFailure.credentialsUnchanged`: the project is saved. */
    const val CREDENTIALS_UNCHANGED = "credentials_unchanged"
    const val UNAVAILABLE = "projects_unavailable"

    /**
     * `accountProjects`: `{projects, keys, repos, names, revision}`. Each live project comes with the repos [readRepos]
     * opens from its document; one with no `repos_hash` has none, and nothing is read for it. A document the Station
     * doesn't hold fails the read: a project shown without its repos would lose them at its next save. `repos` are the
     * keys of [repoLabels], the repos seen on the hosts, or none when they can't be read. `names` are the repos of both
     * as Git spells them, by key.
     *
     * A device that isn't a manager ([manages]) isn't given an account key made after it joined. A project whose repos
     * need one comes with null for them there; such a device saves nothing.
     */
    suspend fun read(list: MobileProjectList, manages: Boolean, repoLabels: suspend () -> Map<String, String>,
        readRepos: suspend (String, String) -> Map<String, String>?): Map<String, Any> {
        val seen = try { repoLabels() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { emptyMap() }
        var names = seen
        val projects = list.projects.map { project ->
            try {
                val repos = project.reposHash?.let { readRepos(project.id, it) ?: throw MobileProjectReposFailure("refused", 404) }.orEmpty()
                names = MobileProjectRepos.merged(names, repos)
                MobileAccountProject(project, repos.keys.sorted()).json()
            } catch (sealed: MobileProjectReposFailure) {
                if (manages || sealed.reason != "missing_key") throw sealed
                MobileAccountProject(project, emptyList()).json() + ("repos" to null)
            }
        }
        return mapOf("projects" to projects, "keys" to list.keys.sorted(), "repos" to seen.keys.sorted(), "names" to names,
            "revision" to list.head)
    }

    /**
     * Why a read or a save ([saving]) didn't go through, as the gateway's code and the sentence the page shows.
     * [blocked] is the device check's sentence for the host or device that holds the save.
     */
    fun failure(error: Throwable, saving: Boolean,
        blocked: (MobileDeviceCheckBlocked) -> String = { it.sentence(it.id) }): Pair<String, String> {
        val reason = (error as? MobileDeviceIdentityFailure)?.reason
        val unknown = if (saving) "The change wasn’t saved. Try again." else "Projects didn’t load."
        return when {
            error is MobileProjectStale -> STALE to "This changed on another device. Check it and try again."
            error is MobileProjectMemoryNotMoved -> UNAVAILABLE to
                "The project wasn’t deleted because its memory couldn’t be moved to Global. Try again."
            error is MobileDeviceCheckBlocked -> UNAVAILABLE to blocked(error)
            error is CancellationException || reason == "context_changed" || (error as? MobileLoginFailure)?.code == "changed" ->
                CONTEXT_CHANGED to "Open Projects again."
            error is MobileProjectReposFailure -> UNAVAILABLE to when (error.reason) {
                "unauthorized" -> "Sign in to Agora.Build again."
                "unavailable" -> "The Station is unavailable. Retry later."
                "missing_key" -> "This phone doesn’t hold the account key that a project’s repos are sealed with."
                else -> if (saving) "The Station didn’t save the project’s repos. Try again."
                    else "The Station didn’t give a project’s repos."
            }
            reason != null -> UNAVAILABLE to when (reason) {
                "confirmation_required" -> "Confirmation cancelled."
                "approval_pending" -> MobileDeviceInvitations.PENDING
                "offer_pending" -> MobileManagerOfferMade.PENDING
                "enrollment_unavailable" -> "This Station has not enabled host messaging enrollment."
                "unconfirmed_hosts" -> "Check that every paired host is online and supports this change."
                else -> unknown
            }
            error is MobileLoginFailure -> UNAVAILABLE to error.message.orEmpty()
            else -> UNAVAILABLE to unknown
        }
    }
}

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

/** The groups changed since the read a save is based on: nothing more is signed. */
internal class MobileGroupStale : Exception("Groups: stale")

/** Something in a group to delete couldn't be moved to Global, so nothing was signed. */
internal class MobileGroupMemoryNotMoved(cause: Exception) : Exception("Groups: memory not moved", cause)

/**
 * A group as the Groups page reads and saves it (mobile/lib/src/account_group.dart): the signed `project_set`
 * entry's fields, with the repos of its repos document in place of their hash. The page reads [repos] by key, and
 * saves them as Git spells them.
 */
internal data class MobileAccountGroup(val id: String, val name: String, val address: String, val hosts: List<String>,
    val messaging: Boolean, val repos: List<String>) {
    constructor(group: ProjectInfo, repos: List<String>) :
        this(group.id, group.name, group.address, group.hosts, group.messaging, repos)

    fun json(): Map<String, Any> = mapOf("id" to id, "name" to name, "address" to address, "hosts" to hosts,
        "messaging" to messaging, "repos" to repos)

    /** The entry's group: its hosts sorted as the entry signs them, and [reposHash] naming its repos document. */
    fun info(reposHash: String?): ProjectInfo {
        require((reposHash == null) == repos.isEmpty())
        return ProjectInfo(id, name, address, hosts.sorted(), messaging, reposHash)
    }

    companion object {
        /** The page's group; null for anything else. The device list checks each field when the entry is drafted. */
        fun parse(value: Any?): MobileAccountGroup? {
            val row = value as? Map<*, *> ?: return null
            fun text(name: String) = (row[name] as? String)?.takeIf { it.isNotEmpty() }
            fun texts(name: String): List<String>? {
                val items = (row[name] as? List<*> ?: return null).map { it as? String ?: return null }
                return items.takeIf { it.size == it.distinct().size }
            }
            return MobileAccountGroup(text("id") ?: return null, text("name") ?: return null, text("address") ?: return null,
                texts("hosts") ?: return null, row["messaging"] as? Boolean ?: return null, texts("repos") ?: return null)
        }
    }
}

/** `project_set`: a group's whole state as one signed device-list change. */
internal data class MobileGroupSet(override val genesis: String, override val head: String,
    val group: ProjectInfo) : MobileMemberReview {
    override val purpose = SigningPurpose.PROJECT

    override fun at(head: String) = copy(head = head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "project_set" &&
        read(fields) == group

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles)
        val action = projectSetAction(group, stamp)
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it)?.action == "project_set") }
    }

    companion object {
        /** The group a signed `project_set` body carries. */
        fun read(fields: JSONObject): ProjectInfo {
            require(fields.get("action") == "project_set")
            val group = fields.getJSONObject("project")
            require(group.keys().asSequence().toSet() - "repos_hash" == setOf("id", "name", "address", "hosts", "messaging"))
            return ProjectInfo(group.get("id") as String, group.get("name") as String, group.get("address") as String,
                MobileDeviceEnrollment.strings(group.getJSONArray("hosts")), group.get("messaging") as Boolean,
                if (group.has("repos_hash")) group.get("repos_hash") as String else null)
        }
    }
}

/** `project_remove`: ends a group as one signed device-list change. */
internal data class MobileGroupRemoval(override val genesis: String, override val head: String,
    val group: String) : MobileMemberReview {
    override val purpose = SigningPurpose.PROJECT

    override fun at(head: String) = copy(head = head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "project_remove" &&
        fields.opt("project_id") == group

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            list.project(group) != null)
        val action = projectRemoveAction(group, stamp)
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also { require(membershipRequiredVersion(it)?.action == "project_remove") }
    }
}

/**
 * What the Groups page needs of the device list: its head, its live groups and the hosts whose messaging key is
 * on it.
 */
internal data class MobileGroupList(val head: String, val groups: List<ProjectInfo>, val keys: Set<String>)

/**
 * `setAccountGroup` in the design's order (designs/groups/README.md, 4.1): the messaging keys the group's hosts
 * lack, the repos document, then `project_set` with the whole group. Each step is a parameter so a JVM test can
 * stand in for the device list, the hosts and the Station.
 */
internal class MobileGroupSaving(
    /** The refreshed device list. */
    private val list: suspend () -> MobileGroupList,
    /** Asks each of these hosts for its messaging key over its verified channel. */
    private val askKeys: suspend (List<String>) -> List<MobileHostMessagingKey>,
    /** Signs and appends one host's `host_enc_key`. */
    private val setKey: suspend (MobileHostMessagingKey) -> Unit,
    /** The repos of a group's document by its hash ([MobileGroupRepos.read]). */
    private val readRepos: suspend (String, String) -> Map<String, String>?,
    /** Stores a group's new repos document and answers its hash ([MobileGroupRepos.save]). */
    private val saveRepos: suspend (String, List<String>) -> String,
    /** Signs and appends the `project_set`. */
    private val setGroup: suspend (ProjectInfo) -> Unit,
) {
    /**
     * [revision] is the list head the page read the groups at. False when the list holds the group as it is saved
     * already, as after a save whose answer was lost: nothing is signed.
     */
    suspend fun save(group: MobileAccountGroup, revision: String): Boolean {
        val before = list()
        if (before.head != revision) throw MobileGroupStale()
        if (group.messaging) {
            val lacking = group.hosts.filter { it !in before.keys }
            if (lacking.isNotEmpty()) askKeys(lacking).forEach { setKey(it) }
        }
        val saved = group.info(reposHash(group, before))
        // The keys signed above moved the head; only a change to the groups ends the save.
        if (list().groups != before.groups) throw MobileGroupStale()
        if (saved in before.groups) return false
        setGroup(saved)
        return true
    }

    /**
     * The entry's `repos_hash`: none without repos. The document the list already names for this group is kept
     * when it holds exactly these repos, spelled the same. Anything else gets a new document.
     */
    private suspend fun reposHash(group: MobileAccountGroup, list: MobileGroupList): String? {
        if (group.repos.isEmpty()) return null
        val named = list.groups.firstOrNull { it.id == group.id }?.reposHash
        if (named != null && readRepos(group.id, named)?.values?.toSet() == group.repos.toSet()) return named
        return saveRepos(group.id, group.repos)
    }
}

/**
 * `removeAccountGroup`: the owner's answer, then the group's memory to Global when it is kept, then `project_remove`.
 * The Station erases what is still in the group when it stores the entry. Each step is a parameter, as in
 * [MobileGroupSaving].
 */
internal class MobileGroupRemoving(
    /** The refreshed device list. */
    private val list: suspend () -> MobileGroupList,
    /** The owner's device check; false when it is declined. */
    private val confirm: suspend () -> Boolean,
    /** [MobileRowsStore.moveToGlobal]. */
    private val moveToGlobal: suspend (String) -> Unit,
    /** Signs and appends the `project_remove`. */
    private val removeGroup: suspend (String) -> Unit,
) {
    /** [revision] is the list head the page read the groups at, and [keep] moves the group's memory to Global. */
    suspend fun remove(group: String, revision: String, keep: Boolean) {
        val before = list()
        if (before.head != revision || before.groups.none { it.id == group }) throw MobileGroupStale()
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        if (keep) try { moveToGlobal(group) } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { throw MobileGroupMemoryNotMoved(error) }
        // Moving takes a while; only a change to the groups meanwhile ends it.
        if (list().groups != before.groups) throw MobileGroupStale()
        removeGroup(group)
    }
}

/** The Groups page's answers, in the page's own JSON, codes and sentences. */
internal object MobileGroupsPage {
    const val CONTEXT_CHANGED = "context_changed"
    /** The gateway's `GatewayFailure.stale`. */
    const val STALE = "stale"
    /** The gateway's `GatewayFailure.credentialsUnchanged`: the group is saved. */
    const val CREDENTIALS_UNCHANGED = "credentials_unchanged"
    const val UNAVAILABLE = "groups_unavailable"

    /**
     * `accountGroups`: `{groups, keys, repos, names, revision}`. Each live group comes with the repos [readRepos]
     * opens from its document; one with no `repos_hash` has none, and nothing is read for it. A document the Station
     * doesn't hold fails the read: a group shown without its repos would lose them at its next save. `repos` are the
     * keys of [repoLabels], the repos seen on the hosts, or none when they can't be read. `names` are the repos of both
     * as Git spells them, by key.
     *
     * A device that isn't a manager ([manages]) isn't given an account key made after it joined. A group whose repos
     * need one comes with null for them there; such a device saves nothing.
     */
    suspend fun read(list: MobileGroupList, manages: Boolean, repoLabels: suspend () -> Map<String, String>,
        readRepos: suspend (String, String) -> Map<String, String>?): Map<String, Any> {
        val seen = try { repoLabels() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { emptyMap() }
        var names = seen
        val groups = list.groups.map { group ->
            try {
                val repos = group.reposHash?.let { readRepos(group.id, it) ?: throw MobileGroupReposFailure("refused", 404) }.orEmpty()
                names = MobileGroupRepos.merged(names, repos)
                MobileAccountGroup(group, repos.keys.sorted()).json()
            } catch (sealed: MobileGroupReposFailure) {
                if (manages || sealed.reason != "missing_key") throw sealed
                MobileAccountGroup(group, emptyList()).json() + ("repos" to null)
            }
        }
        return mapOf("groups" to groups, "keys" to list.keys.sorted(), "repos" to seen.keys.sorted(), "names" to names,
            "revision" to list.head)
    }

    /**
     * Why a read or a save ([saving]) didn't go through, as the gateway's code and the sentence the page shows.
     * [blocked] is the device check's sentence for the host or device that holds the save.
     */
    fun failure(error: Throwable, saving: Boolean,
        blocked: (MobileDeviceCheckBlocked) -> String = { it.sentence(it.id) }): Pair<String, String> {
        val reason = (error as? MobileDeviceIdentityFailure)?.reason
        val unknown = if (saving) "The change wasn’t saved. Try again." else "Groups didn’t load."
        return when {
            error is MobileGroupStale -> STALE to "This changed on another device. Check it and try again."
            error is MobileGroupMemoryNotMoved -> UNAVAILABLE to
                "The group wasn’t deleted because its memory couldn’t be moved to Global. Try again."
            error is MobileDeviceCheckBlocked -> UNAVAILABLE to blocked(error)
            error is CancellationException || reason == "context_changed" || (error as? MobileLoginFailure)?.code == "changed" ->
                CONTEXT_CHANGED to "Open the page again."
            error is MobileGroupReposFailure -> UNAVAILABLE to when (error.reason) {
                "unauthorized" -> "Sign in to Agora.Build again."
                "unavailable" -> "The Station is unavailable. Retry later."
                "missing_key" -> "This phone doesn’t hold the account key that a group’s repos are sealed with."
                else -> if (saving) "The Station didn’t save the group’s repos. Try again."
                    else "The Station didn’t give a group’s repos."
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

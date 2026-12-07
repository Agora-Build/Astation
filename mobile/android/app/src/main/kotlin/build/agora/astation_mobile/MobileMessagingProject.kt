package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.HostSenderStateInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.ProjectInfo
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.projectRemoveAction
import uniffi.atem_client_ffi.projectSetAction

internal data class MobileMessagingProject(override val genesis: String, override val head: String,
    val kind: String, val name: String, val hosts: List<String>, val ops: List<String>) : MobileMemberReview {
    override val purpose = SigningPurpose.PROJECT

    init {
        require(kind in setOf("create", "restrict", "remove") && hosts == hosts.distinct().sorted() && ops == ops.distinct().sorted())
        require(kind != "remove" || (hosts.isEmpty() && ops.isEmpty()))
    }

    fun presentation() = mapOf("kind" to kind, "name" to name, "hosts" to hosts, "ops" to ops, "head" to head)

    override fun matches(fields: JSONObject, allow: Boolean) = allow &&
        fields.optString("action") == (if (kind == "remove") "project_remove" else "project_set") &&
        fromSigned(genesis, head, kind, fields) == this

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles)
        val previous = list.projects().singleOrNull { it.name == name }
        val action = when (kind) {
            "create" -> {
                require(previous == null && hosts.size >= 2 && ops == defaultOps && hosts.all { eligible(it, list) })
                projectSetAction(name, hosts, ops, stamp)
            }
            "restrict" -> {
                require(restrictionAllowed(requireNotNull(previous), hosts, ops))
                projectSetAction(name, hosts, ops, stamp)
            }
            else -> {
                require(previous != null)
                projectRemoveAction(name, stamp)
            }
        }
        require(list.checkChange(action, stamp) == null)
        return list.draftEntry(manager, stamp, action).also {
            require(membershipRequiredVersion(it)?.action == if (kind == "remove") "project_remove" else "project_set")
        }
    }

    companion object {
        val defaultOps = listOf("message", "notify", "prompt")

        fun eligible(id: String, log: MembershipLog): Boolean {
            val host = log.host(id) ?: return false
            return log.hostSenderState(id) is HostSenderStateInfo.Authorized && log.hostEncKey(id)?.current?.hostTrustGen == host.hostTrustGen
        }

        fun restrictionAllowed(project: ProjectInfo, hosts: List<String>, ops: List<String>) =
            hosts.size >= 2 && ops.isNotEmpty() && project.members.containsAll(hosts) && project.ops.containsAll(ops) &&
                ("notify" !in ops || ops.containsAll(defaultOps)) && (hosts != project.members || ops != project.ops)

        fun fromSigned(genesis: String, head: String, kind: String, fields: JSONObject): MobileMessagingProject {
            if (kind == "remove") {
                require(fields.getString("action") == "project_remove")
                return MobileMessagingProject(genesis, head, kind, fields.getString("name"), emptyList(), emptyList())
            }
            require(fields.getString("action") == "project_set")
            val project = fields.getJSONObject("project")
            return MobileMessagingProject(genesis, head, kind, project.getString("name"),
                MobileDeviceEnrollment.strings(project.getJSONArray("hosts")), MobileDeviceEnrollment.strings(project.getJSONArray("ops")))
        }
    }
}

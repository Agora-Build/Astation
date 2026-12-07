package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.signedObjectInfo

internal sealed interface MobileMemberReview {
    val genesis: String
    val head: String
    val device: String
    val roles: List<String>
    val purpose: SigningPurpose
    fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String
    fun matches(fields: JSONObject, allow: Boolean): Boolean
}

internal data class MobileTrustedDevice(override val genesis: String, override val head: String,
    override val device: String, override val roles: List<String>) : MobileMemberReview {
    override val purpose = SigningPurpose.ROLES

    fun presentation(): Map<String, Any> = mapOf("genesis" to genesis, "head" to head, "device" to device, "roles" to roles)

    private fun changedRoles(allow: Boolean) = if (allow) (roles + "manage").distinct().sorted() else roles - "manage"

    override fun matches(fields: JSONObject, allow: Boolean) = fields.optString("action") == "set_roles" &&
        fields.optString("device_id") == device && MobileDeviceEnrollment.strings(fields.getJSONArray("roles")) == changedRoles(allow)

    fun requireCurrent(list: MembershipLog, manager: String) {
        val signer = requireNotNull(list.member(manager))
        val member = requireNotNull(list.member(device))
        require(list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            manager != device && signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            member.kind == "native" && member.status == MemberStatusKind.ACTIVE && member.roles.sorted() == roles)
    }

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        requireCurrent(list, manager)
        require(("manage" in roles) != allow)
        val action = JSONObject().put("action", "set_roles").put("device_id", device).put("roles", JSONArray(changedRoles(allow)))
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }

    companion object {
        fun active(log: MembershipLog, manager: String) = log.members()
            .filter { it.kind == "native" && it.status == MemberStatusKind.ACTIVE && it.deviceId != manager }
            .map { MobileTrustedDevice(log.genesisHash(), log.head().hash, it.deviceId, it.roles.sorted()) }.sortedBy { it.device }
    }
}

internal class MobileDeviceRemoval(val reviewed: MobileTrustedDevice) : MobileMemberReview by reviewed {
    override val purpose = SigningPurpose.REMOVE

    override fun matches(fields: JSONObject, allow: Boolean) =
        allow && fields.optString("action") == "remove" && fields.optString("device_id") == device

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        require(allow)
        reviewed.requireCurrent(list, manager)
        val action = JSONObject().put("action", "remove").put("device_id", device)
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }
}

internal data class MobileRecoveryRequest(override val genesis: String, override val head: String, val target: String,
    override val device: String, override val roles: List<String>) : MobileMemberReview {
    override val purpose = SigningPurpose.RECOVERY
    override fun matches(fields: JSONObject, allow: Boolean) = fields.optString("action") == action(allow) && fields.optString("target") == target

    fun presentation(): Map<String, Any> = mapOf("genesis" to genesis, "head" to head, "target" to target,
        "device" to device, "roles" to roles)

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(this == request(device, list) && device != manager && signer.kind == "native" &&
            signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles && MobileDeviceEnrollment.hash(target))
        val action = JSONObject().put("action", action(allow)).put("target", target)
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }

    companion object {
        fun action(allow: Boolean) = if (allow) "recovery_approve" else "recovery_veto"

        private fun request(device: String, log: MembershipLog): MobileRecoveryRequest? {
            if (log.frozen() != null) return null
            val member = log.member(device) ?: return null
            val entry = member.pendingEntryHash ?: return null
            if (member.kind != "native" || member.status != MemberStatusKind.PENDING) return null
            return MobileRecoveryRequest(log.genesisHash(), log.head().hash, entry, device, member.roles)
        }

        fun pending(log: MembershipLog, now: HostClock): List<MobileRecoveryRequest> {
            if (log.frozen() != null) return emptyList()
            return log.pendingRecovery(now).mapNotNull { pending ->
                if (pending.action != "recovery_add") null else request(pending.subject, log)?.takeIf { it.target == pending.entryHash }
            }.sortedBy { it.device }
        }

    }
}

internal object MobileDecisionJournal {
    // Both operations use the existing slot so a lost append cannot produce a sibling signature.
    fun contains(log: MembershipLog, request: AppendRequest): Boolean {
        val entries = log.entries()
        val seq = request.expected.seq
        require(seq > 0uL && seq < entries.size.toULong() &&
            signedObjectInfo(entries[seq.toInt() - 1]).entryHash == request.expected.hash)
        return signedObjectInfo(entries[seq.toInt()]).entryHash == request.entryHash
    }

    fun saved(state: JSONObject, log: MembershipLog, manager: String): AppendRequest? {
        if (!state.has("recovery_decision")) return null
        val signed = state.getString("recovery_decision")
        val info = signedObjectInfo(signed)
        val body = JSONObject(info.bodyJcs)
        require(body.get("account_id") == log.accountId() && body.get("genesis_hash") == log.genesisHash() &&
            body.get("signer") == manager)
        when (body.get("action")) {
            MobileRecoveryRequest.action(true), MobileRecoveryRequest.action(false) ->
                require(MobileDeviceEnrollment.hash(body.getString("target")))
            "remove" -> require(MobileDeviceEnrollment.id(body.getString("device_id")) && body.getString("device_id") != manager)
            "set_roles" -> {
                val roles = MobileDeviceEnrollment.strings(body.getJSONArray("roles"))
                require(MobileDeviceEnrollment.id(body.getString("device_id")) && roles == roles.distinct().sorted() &&
                    "view" in roles && roles.all { it in setOf("view", "manage", "control") })
            }
            else -> throw MobileDeviceIdentityFailure("invalid_decision")
        }
        val seq = MobileDeviceEnrollment.number(body, "seq")
        require(seq in 2..9_007_199_254_740_991L)
        return AppendRequest(signed, requireNotNull(info.entryHash), LogHead((seq - 1).toULong(), body.getString("prev_hash")))
    }
}

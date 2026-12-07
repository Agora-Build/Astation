package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.signedObjectInfo

internal data class MobileRecoveryRequest(val genesis: String, val head: String, val target: String,
    val device: String, val roles: List<String>) {
    fun presentation(): Map<String, Any> = mapOf("genesis" to genesis, "head" to head, "target" to target,
        "device" to device, "roles" to roles)

    fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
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
                body.get("signer") == manager && body.get("action") in setOf(action(true), action(false)) &&
                MobileDeviceEnrollment.hash(body.getString("target")))
            val seq = MobileDeviceEnrollment.number(body, "seq")
            require(seq in 2..9_007_199_254_740_991L)
            return AppendRequest(signed, requireNotNull(info.entryHash), LogHead((seq - 1).toULong(), body.getString("prev_hash")))
        }
    }
}

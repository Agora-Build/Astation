package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.HostSenderStateInfo
import uniffi.atem_client_ffi.hostSenderReadmitAction
import uniffi.atem_client_ffi.hostSenderRevokeAction
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.signedObjectInfo

/** One owner confirmation's reach, as on the Mac: a follow-up list change reuses it for 25 s and signs within 30 s of it. */
internal object MobileOwnerConfirmation {
    private fun within(confirmation: HostClock, now: HostClock, ms: ULong) = now.bootId == confirmation.bootId &&
        now.monoMs >= confirmation.monoMs && now.monoMs - confirmation.monoMs < ms

    fun covers(confirmation: HostClock, now: HostClock) = within(confirmation, now, 25_000uL)

    fun signable(confirmation: HostClock, now: HostClock) = within(confirmation, now, 30_000uL)

    /** [reusing] itself while it covers the change, so signing stays within 30 s of it; otherwise [ask] the owner again. */
    suspend fun confirm(reusing: HostClock?, now: () -> HostClock, ask: suspend () -> Boolean): HostClock {
        if (reusing != null && covers(reusing, now())) return reusing
        if (!ask()) throw MobileDeviceIdentityFailure("confirmation_required")
        return now()
    }
}

internal sealed interface MobileMemberReview {
    val genesis: String
    val head: String
    val purpose: SigningPurpose
    fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String
    fun matches(fields: JSONObject, allow: Boolean): Boolean
}

internal sealed interface MobileDeviceReview : MobileMemberReview {
    val device: String
}

internal data class MobileTrustedDevice(override val genesis: String, override val head: String,
    override val device: String, val roles: List<String>, val changing: Role = Role.MANAGE) : MobileDeviceReview {
    enum class Role(val wire: String) { CONTROL("control"), MANAGE("manage") }

    override val purpose = SigningPurpose.ROLES

    /** `name` is Station's label for the device, to show only. */
    fun presentation(name: String? = null): Map<String, Any> =
        mapOf("genesis" to genesis, "head" to head, "device" to device, "roles" to roles) + listOfNotNull(name?.let { "name" to it })

    private fun changedRoles(allow: Boolean) = if (allow) (roles + changing.wire).sorted() else roles - changing.wire

    override fun matches(fields: JSONObject, allow: Boolean) = (changing.wire in roles) != allow && fields.optString("action") == "set_roles" &&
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
        // Manage is granted only through an offer the device accepts, or its own approved request.
        require((changing.wire in roles) != allow && (changing != Role.MANAGE || !allow))
        val action = JSONObject().put("action", "set_roles").put("device_id", device).put("roles", JSONArray(changedRoles(allow)))
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }

    companion object {
        fun active(log: MembershipLog, manager: String) = log.members()
            .filter { it.kind == "native" && it.status == MemberStatusKind.ACTIVE && it.deviceId != manager }
            .map { MobileTrustedDevice(log.genesisHash(), log.head().hash, it.deviceId, it.roles.sorted()) }.sortedBy { it.device }
    }
}

/** `set_roles` adding control, manage and view for a device whose manager request was approved. */
internal data class MobileManagerPromotion(override val genesis: String, override val head: String, val device: String,
    val roles: List<String>) : MobileMemberReview {
    override val purpose = SigningPurpose.ROLES

    private val promoted get() = (roles + listOf("control", "manage", "view")).distinct().sorted()

    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.optString("action") == "set_roles" &&
        fields.optString("device_id") == device && MobileDeviceEnrollment.strings(fields.getJSONArray("roles")) == promoted

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        require(allow && of(list, manager, device) == this)
        val roles = keeping(requireNotNull(list.member(device)).roles)
        val action = JSONObject().put("action", "set_roles").put("device_id", device).put("roles", JSONArray(roles))
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }

    /** The roles it sets, refused unless they keep every role the member holds in [current]. */
    fun keeping(current: List<String>): List<String> = promoted.also { require(it.containsAll(current)) { "promotion drops a role" } }

    companion object {
        fun promoted(log: MembershipLog, device: String) = log.member(device)?.let {
            it.kind == "native" && it.status == MemberStatusKind.ACTIVE && "manage" in it.roles
        } == true

        fun of(log: MembershipLog, manager: String, device: String): MobileManagerPromotion {
            val signer = requireNotNull(log.member(manager))
            val member = requireNotNull(log.member(device))
            require(log.frozen() == null && manager != device && signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE &&
                "manage" in signer.roles && member.kind == "native" && member.status == MemberStatusKind.ACTIVE &&
                "manage" !in member.roles && member.authKey.alg == KeyAlg.P256 && member.encKey?.alg == KeyAlg.X25519)
            return MobileManagerPromotion(log.genesisHash(), log.head().hash, device, member.roles.sorted())
        }
    }
}

internal class MobileDeviceRemoval(val reviewed: MobileTrustedDevice) : MobileDeviceReview by reviewed {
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

internal data class MobileHostRemoval(override val genesis: String, override val head: String,
    override val device: String, val trust: Long) : MobileDeviceReview {
    override val purpose = SigningPurpose.HOST

    override fun matches(fields: JSONObject, allow: Boolean) =
        allow && fields.opt("action") == "remove_host" && fields.opt("host_id") == device

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            list.host(device)?.hostTrustGen?.toLong() == trust && signer.kind == "native" &&
            signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles)
        val action = JSONObject().put("action", "remove_host").put("host_id", device)
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }
}

internal data class MobileRecoveryRequest(override val genesis: String, override val head: String, val target: String,
    override val device: String, val roles: List<String>) : MobileDeviceReview {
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

internal data class MobileHostSenderReview(override val genesis: String, override val head: String,
    override val device: String, val interrupt: Boolean) : MobileDeviceReview {
    override val purpose = SigningPurpose.HOST_SENDER

    override fun matches(fields: JSONObject, allow: Boolean) = fields.opt("host_id") == device &&
        if (allow) !interrupt && fields.opt("action") == "host_sender_readmit"
        else fields.opt("action") == "host_sender_revoke" && fields.opt("interrupt_running") == interrupt

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(list.frozen() == null && list.genesisHash() == genesis && list.head().hash == head &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles)
        val state = requireNotNull(list.hostSenderState(device))
        val action = if (allow) {
            require(!interrupt && state is HostSenderStateInfo.Revoked)
            hostSenderReadmitAction(device, stamp)
        } else {
            require(state is HostSenderStateInfo.Authorized)
            hostSenderRevokeAction(device, interrupt, stamp)
        }
        return list.draftEntry(manager, stamp, action).also {
            require(requireNotNull(membershipRequiredVersion(it)).action == JSONObject(action).getString("action"))
        }
    }
}

internal object MobileDecisionJournal {
    fun hostChange(request: AppendRequest, state: JSONObject): Map<String, String?>? {
        val fields = JSONObject(signedObjectInfo(request.entryJson).bodyJcs)
        val action = when (fields.getString("action")) {
            "host_sender_revoke" -> if (fields.getBoolean("interrupt_running")) "revokeAndInterrupt" else "revoke"
            "host_sender_readmit" -> "readmit"
            "host_enc_key" -> when {
                fields.opt("retire_previous") == true -> "rotateAndRetire"
                state.has("key_rotation_from") -> "rotateKey"
                else -> "confirmKey"
            }
            else -> return null
        }
        val keyID = if (fields.getString("action") == "host_enc_key") uniffi.atem_client_ffi.encKid(MobileHostMessagingKey.fields(fields).publicKey) else null
        return mapOf("entryHash" to request.entryHash, "host" to fields.getString("host_id"), "action" to action, "keyId" to keyID)
    }

    // Both operations use the existing slot so a lost append cannot produce a sibling signature.
    fun contains(log: MembershipLog, request: AppendRequest): Boolean {
        val entries = log.entries()
        val seq = request.expected.seq
        require(seq > 0uL && seq < entries.size.toULong() &&
            signedObjectInfo(entries[seq.toInt() - 1]).entryHash == request.expected.hash)
        return signedObjectInfo(entries[seq.toInt()]).entryHash == request.entryHash
    }

    // The caller saves the archive and removal of the pending entry in one checkpoint.
    fun reconcile(state: JSONObject, log: MembershipLog, request: AppendRequest): Boolean {
        val included = contains(log, request)
        val fields = JSONObject(signedObjectInfo(request.entryJson).bodyJcs)
        val action = fields.getString("action")
        var satisfied = included
        val removal = MobileServiceRemoval.saved(state)
        if (removal != null && !included) {
            val archive = state.optJSONObject("superseded_host_decisions") ?: JSONObject()
            state.put("superseded_host_decisions", archive.put(request.entryHash, request.entryJson))
            val member = log.member(removal.device)
            satisfied = member?.kind == "service" && member.status == MemberStatusKind.REMOVED &&
                uniffi.atem_client_ffi.serviceKeyFingerprint(member.authKey) == removal.fingerprint
        }
        if (!included && MobileIntegrationApproval.saved(state)?.matches(fields, true) == true) state.remove("integration_approval")
        if (!included && action in setOf("host_sender_revoke", "host_sender_readmit", "host_enc_key", "project_set", "project_remove")) {
            val archive = state.optJSONObject("superseded_host_decisions") ?: JSONObject()
            state.put("superseded_host_decisions", archive.put(request.entryHash, request.entryJson))
            val sender = (fields.opt("host_id") as? String)?.let(log::hostSenderState)
            satisfied = when (action) {
                "project_set", "project_remove" -> false
                "host_enc_key" -> {
                    val key = MobileHostMessagingKey.fields(fields)
                    val installed = log.hostEncKey(key.host)?.current
                    !state.has("key_rotation_from") && installed?.hostTrustGen == key.generation && installed.key.alg == key.publicKey.alg &&
                        installed.key.raw.contentEquals(key.publicKey.raw)
                }
                "host_sender_readmit" -> sender is HostSenderStateInfo.Authorized
                else -> fields.get("interrupt_running") == false && sender is HostSenderStateInfo.Revoked
            }
        }
        state.remove("project_decision_kind")
        state.remove("key_rotation_from")
        state.remove("integration_removal")
        state.remove("recovery_decision")
        return satisfied
    }

    fun saved(state: JSONObject, log: MembershipLog, manager: String): AppendRequest? {
        if (!state.has("recovery_decision")) return null
        val signed = state.getString("recovery_decision")
        val info = signedObjectInfo(signed)
        val body = JSONObject(info.bodyJcs)
        require(body.get("account_id") == log.accountId() && body.get("genesis_hash") == log.genesisHash() &&
            body.get("signer") == manager)
        MobileServiceRemoval.saved(state)?.let { require(it.matches(body, true)) }
        when (body.get("action")) {
            "add" -> require(MobileIntegrationApproval.saved(state)?.let {
                it.genesis == log.genesisHash() && it.matches(body, true)
            } == true)
            "project_set", "project_remove" -> MobileMessagingProject.fromSigned(log.genesisHash(), body.getString("prev_hash"),
                state.getString("project_decision_kind"), body)
            "host_enc_key" -> {
                if (body.has("retire_previous")) require(body.get("retire_previous") == true && state.has("key_rotation_from"))
                if (state.has("key_rotation_from")) require(Regex("[0-9a-f]{16}").matches(state.getString("key_rotation_from")))
                MobileHostMessagingKey.fields(body)
            }
            MobileRecoveryRequest.action(true), MobileRecoveryRequest.action(false) ->
                require(MobileDeviceEnrollment.hash(body.getString("target")))
            "remove" -> require(MobileDeviceEnrollment.id(body.getString("device_id")) && body.getString("device_id") != manager)
            "remove_host" -> require(MobileDeviceEnrollment.atemId(body.getString("host_id")))
            "host_sender_readmit", "host_sender_revoke" -> require(MobileDeviceEnrollment.atemId(body.getString("host_id")) &&
                (body.getString("action") != "host_sender_revoke" || body.get("interrupt_running") is Boolean))
            "set_roles" -> {
                val roles = MobileDeviceEnrollment.strings(body.getJSONArray("roles"))
                if (roles == listOf("service")) {
                    val approval = requireNotNull(MobileIntegrationApproval.saved(state))
                    require(approval.genesis == log.genesisHash() && approval.purpose == SigningPurpose.ROLES && approval.matches(body, true))
                } else require(MobileDeviceEnrollment.id(body.getString("device_id")) && roles == roles.distinct().sorted() &&
                    "view" in roles && roles.all { it in setOf("view", "manage", "control") })
            }
            else -> throw MobileDeviceIdentityFailure("invalid_decision")
        }
        val seq = MobileDeviceEnrollment.number(body, "seq")
        require(seq in 2..9_007_199_254_740_991L)
        return AppendRequest(signed, requireNotNull(info.entryHash), LogHead((seq - 1).toULong(), body.getString("prev_hash")))
    }
}

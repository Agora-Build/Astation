package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.*

internal fun approvedServiceGrants(records: List<Map<String, Any>>, membership: MembershipLog, now: HostClock): Map<String, ServiceGrantInfo> {
    val candidates = records.filter { it["state"] in setOf("provisioning", "waiting_for_host", "ready") && it["r9Svc"] is String }
    if (candidates.isEmpty()) return emptyMap()
    return membership.snapshot().use { log ->
        log.advance(now)
        if (log.frozen() != null) return emptyMap()
        val byKey = mutableMapOf<String, MutableList<ServiceGrantInfo>>()
        for (member in log.members().filter { it.kind == "service" && it.status == MemberStatusKind.ACTIVE }) {
            val grant = log.serviceGrant(member.deviceId) ?: continue
            if (grant.expiresAt > now.wallMs) byKey.getOrPut(serviceKeyFingerprint(member.authKey)) { mutableListOf() }.add(grant)
        }
        buildMap {
            for (record in candidates) {
                val grant = byKey[record["r9Svc"]]?.singleOrNull() ?: continue
                put(record.getValue("id") as String, grant)
            }
        }
    }
}

internal data class MobileServiceRemoval(override val genesis: String, override val head: String,
    val integration: String, val device: String, val fingerprint: String) : MobileMemberReview {
    override val purpose = SigningPurpose.REMOVE
    init {
        require(MobileDeviceEnrollment.hash(genesis) && MobileDeviceEnrollment.hash(head) &&
            Regex("i-[0-9a-hjkmnp-tv-z]{26}").matches(integration) && MobileDeviceEnrollment.id(device) &&
            MobileDeviceEnrollment.hash(fingerprint))
    }
    override fun at(head: String) = copy(head = head)
    fun matchesRecord(row: Map<String, Any>) = row["id"] == integration && row["r9Svc"] == fingerprint &&
        row["state"] in listOf("revoking", "revoked")
    override fun matches(fields: JSONObject, allow: Boolean) = allow && fields.opt("action") == "remove" &&
        fields.opt("device_id") == device && fields.opt("prev_hash") == head && fields.opt("genesis_hash") == genesis

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        val signer = requireNotNull(list.member(manager))
        require(allow && list.genesisHash() == genesis && list.head().hash == head && list.frozen() == null &&
            signer.kind == "native" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles &&
            activeServices(list)[fingerprint]?.singleOrNull()?.deviceId == device)
        val action = JSONObject().put("action", "remove").put("device_id", device)
        return list.draftEntry(manager, stamp, action.toString()).also { require(membershipRequiredVersion(it) == null) }
    }
    fun checkpoint() = JSONObject().put("genesis", genesis).put("head", head).put("integration", integration)
        .put("service", device).put("fingerprint", fingerprint)
    companion object {
        private fun activeServices(log: MembershipLog) = log.members().filter { it.kind == "service" && it.status == MemberStatusKind.ACTIVE }
            .groupBy { serviceKeyFingerprint(it.authKey) }
        fun reviews(records: List<Map<String, Any>>, log: MembershipLog): Map<String, MobileServiceRemoval> {
            val revoked = records.filter { it["state"] in listOf("revoking", "revoked") && it["r9Svc"] is String }
            if (revoked.isEmpty() || log.frozen() != null) return emptyMap()
            val services = activeServices(log)
            return buildMap {
                for (record in revoked) {
                    val key = record.getValue("r9Svc") as String
                    val device = services[key]?.singleOrNull()?.deviceId ?: continue
                    val id = record.getValue("id") as String
                    put(id, MobileServiceRemoval(log.genesisHash(), log.head().hash, id, device, key))
                }
            }
        }
        fun completed(records: List<Map<String, Any>>, log: MembershipLog): Set<String> {
            val revoked = records.filter { it["state"] in listOf("revoking", "revoked") && it["r9Svc"] is String }
            if (revoked.isEmpty() || log.frozen() != null) return emptySet()
            val byKey = log.entries().mapNotNull { entry ->
                val body = JSONObject(signedObjectInfo(entry).bodyJcs)
                val member = body.optJSONObject("member")
                if (body.opt("action") == "add" && member?.opt("kind") == "service") member.getString("device_id") else null
            }.distinct().mapNotNull(log::member).filter { it.kind == "service" }.groupBy { serviceKeyFingerprint(it.authKey) }
            return revoked.mapNotNull { row ->
                if (byKey[row["r9Svc"]]?.singleOrNull()?.status == MemberStatusKind.REMOVED) row["id"] as String else null
            }.toSet()
        }
        fun saved(state: JSONObject) = state.optJSONObject("integration_removal")?.let {
            MobileServiceRemoval(it.getString("genesis"), it.getString("head"), it.getString("integration"), it.getString("service"), it.getString("fingerprint"))
        }
    }
}

internal enum class MobileIntegrationChange {
    approve, enrollSDK, renew, restrictSessions;
    val enrolls get() = this == approve || this == enrollSDK
}

internal fun acceptsSDKKey(record: Map<String, Any>) =
    record["canReview"] == true && record["scopes"] == listOf("agent.view")

private const val MAX_GRANT_MILLIS = 90L * 86_400_000

private fun Map<String, Any>.policyExpiryMillis() = MobilePortalIntegrations.expiryMillis(getValue("expiresAt") as String)

internal fun serviceChangesFor(row: Map<String, Any>, log: MembershipLog, stamp: ULong): Set<MobileIntegrationChange> {
    val service = "svc-" + row.getValue("id")
    if (row["state"] !in setOf("ready", "provisioning", "waiting_for_host") || row["pendingHostRevocation"] == true ||
        row["stationRemoved"] == true || row["r9Svc"] == null || log.serviceKeyFingerprint(service) != row["r9Svc"] ||
        log.frozen() != null) return emptySet()
    val grant = log.serviceGrant(service) ?: return emptySet()
    val limit = row.policyExpiryMillis()
    return buildSet {
        val proposed = minOf(limit / 1000 * 1000, stamp.toLong() + MAX_GRANT_MILLIS)
        if (proposed > grant.expiresAt.toLong() && proposed > stamp.toLong()) add(MobileIntegrationChange.renew)
        if (grant.expiresAt > stamp && limit >= grant.expiresAt.toLong() && (grant.scope.sessions?.size ?: 2) > 1)
            add(MobileIntegrationChange.restrictSessions)
    }
}

internal data class MobileServiceAccess(
    val integration: String, val genesis: String, val head: String, val hosts: List<String>,
    val sessions: List<String>, val projects: List<String>, val markTasks: Boolean,
    val change: MobileIntegrationChange = MobileIntegrationChange.approve, val sdkPublicKey: String? = null
) {
    val service get() = "svc-" + integration
    init {
        require(Regex("i-[0-9a-hjkmnp-tv-z]{26}").matches(integration) && (sdkPublicKey != null) == (change == MobileIntegrationChange.enrollSDK))
        when (change) {
            MobileIntegrationChange.approve -> require(hosts.isNotEmpty())
            MobileIntegrationChange.enrollSDK -> require(hosts.isNotEmpty() && !markTasks && requireNotNull(sdkPublicKey).toByteArray().size <= 512)
            MobileIntegrationChange.renew -> require(hosts.isEmpty() && sessions.isEmpty() && projects.isEmpty() && !markTasks)
            MobileIntegrationChange.restrictSessions -> require(hosts.isEmpty() && sessions.isNotEmpty() && projects.isEmpty() && !markTasks)
        }
        require(listOf(hosts, sessions, projects).all { it.size <= 64 && it.distinct().size == it.size })
    }

    fun request(log: MembershipLog, manager: String, stamp: ULong): JSONObject {
        require(log.genesisHash() == genesis && log.head().hash == head && log.frozen() == null)
        val body = JSONObject().put("genesisHash", genesis).put("managerId", manager).put("signedAt", stamp.toLong())
            .put("expectedHead", JSONObject().put("seq", log.head().seq.toLong()).put("hash", head))
        if (change == MobileIntegrationChange.renew) return body.put("renewal", true)
        require(change == MobileIntegrationChange.approve && hosts.all { log.host(it) != null } && log.member(service) == null)
        return body.put("hosts", JSONArray(hosts)).apply {
                if (sessions.isNotEmpty()) put("sessions", JSONArray(sessions))
                if (projects.isNotEmpty()) put("projects", JSONArray(projects))
                if (markTasks) put("markTasks", true)
            }
    }

    fun checkpoint() = JSONObject().put("integration", integration).put("genesis", genesis).put("head", head)
        .put("hosts", JSONArray(hosts)).put("sessions", JSONArray(sessions)).put("projects", JSONArray(projects)).put("markTasks", markTasks)
        .put("change", change.name).put("sdkPublicKey", sdkPublicKey)

    companion object {
        fun read(row: JSONObject) = MobileServiceAccess(row.getString("integration"), row.getString("genesis"), row.getString("head"),
            MobileDeviceEnrollment.strings(row.getJSONArray("hosts")), MobileDeviceEnrollment.strings(row.getJSONArray("sessions")),
            MobileDeviceEnrollment.strings(row.getJSONArray("projects")), row.getBoolean("markTasks"),
            MobileIntegrationChange.valueOf(row.optString("change", "approve")), row.opt("sdkPublicKey") as? String)

        private fun signingKey(key: JSONObject): PublicKeyData {
            require(key.keys().asSequence().toSet() == setOf("alg", "pub"))
            val alg = when (key.get("alg")) {
                "p256" -> KeyAlg.P256
                "ed25519" -> KeyAlg.ED25519
                else -> throw IllegalArgumentException("Unsupported signing key algorithm")
            }
            return PublicKeyData(alg, MobileDeviceEnrollment.bytes(key.get("pub") as String, if (alg == KeyAlg.P256) 65 else 32))
                .also(::checkPublicKey)
        }
    }

    private fun holderKey(): PublicKeyData = try {
        signingKey(MobileDeviceEnrollment.read(requireNotNull(sdkPublicKey), setOf("alg", "pub")))
    } catch (_: Exception) {
        throw MobileDeviceIdentityFailure("invalid_sdk_key")
    }

    fun sdkDraft(record: Map<String, Any>, issuer: String, owner: String, station: String,
        log: MembershipLog, manager: String, stamp: ULong): JSONObject {
        require(change == MobileIntegrationChange.enrollSDK && acceptsSDKKey(record) && record["id"] == integration &&
            log.genesisHash() == genesis && log.head().hash == head && log.frozen() == null && log.member(service) == null &&
            hosts.all { log.host(it) != null })
        val key = holderKey()
        val limit = minOf(record.policyExpiryMillis() / 1000 * 1000, stamp.toLong() + MAX_GRANT_MILLIS)
        require(limit > stamp.toLong())
        val scope = ServiceScopeInfo(hosts.sorted(), projects.sorted().ifEmpty { null }, sessions.sorted().ifEmpty { null }, listOf("view"))
        val action = serviceAddAction(service, key, scope, limit.toULong(), stamp)
        return JSONObject().put("bodyJSON", log.draftEntry(manager, stamp, action))
            .put("issuer", issuer).put("ownerAccount", owner).put("stationOrigin", station)
            .put("genesisHash", genesis).put("integrationId", integration).put("fingerprint", serviceKeyFingerprint(key))
    }

    fun review(draft: JSONObject, record: Map<String, Any>, issuer: String, owner: String, station: String,
        log: MembershipLog, manager: String, stamp: ULong, now: Long): Map<String, Any> {
        require(record["id"] == integration && stamp.toLong() <= now && log.frozen() == null &&
            draft.get("integrationId") == integration && draft.get("issuer") == issuer &&
            draft.get("ownerAccount") == owner && draft.get("stationOrigin") == station &&
            draft.get("genesisHash") == genesis && log.genesisHash() == genesis && log.head().hash == head)
        val scopes = (record.getValue("scopes") as List<*>).map { it as String }
        val ops = scopes.flatMap { scope -> when (scope) {
            "agent.view" -> listOf("view")
            "agent.prompt" -> listOf("prompt")
            "agent.approve" -> listOf("approval", "rule_revoke")
            "agent.interrupt" -> listOf("interrupt", "stop")
            "agent.terminal" -> listOf("terminal")
            "agent.launch" -> listOf("launch")
            "agent.message" -> listOf("message")
            "agent.notify" -> listOf("notify")
            else -> error("Unknown integration scope")
        } }.toMutableSet()
        if (markTasks) {
            require(scopes.containsAll(listOf("agent.view", "agent.prompt")))
            ops.addAll(listOf("message", "notify"))
        }
        val body = canonicalJson(draft.get("bodyJSON") as String)
        if (!change.enrolls) {
            val grant = requireNotNull(log.serviceGrant(service))
            require(change in serviceChangesFor(record, log, stamp))
            if (scopes.containsAll(listOf("agent.view", "agent.prompt"))) ops.addAll(listOf("message", "notify"))
            require(ops.containsAll(grant.scope.ops) && draft.get("fingerprint") == record["r9Svc"])
            val expiry: ULong
            val scope: ServiceScopeInfo
            val action = if (change == MobileIntegrationChange.renew) {
                expiry = minOf(record.policyExpiryMillis() / 1000 * 1000, stamp.toLong() + MAX_GRANT_MILLIS).toULong()
                scope = grant.scope
                log.serviceRenewalAction(service, expiry, stamp)
            } else {
                expiry = grant.expiresAt
                scope = grant.scope.copy(sessions = sessions.sorted())
                log.serviceNarrowingAction(service, scope, null, stamp)
            }
            val refusal = log.checkChange(action, stamp)
            if (refusal is ChangeRefusalInfo.ServiceChangeTooSoon) throw MobileLoginFailure("renewal_too_soon")
            require(refusal == null && expiry.toLong() > now && log.draftEntry(manager, stamp, action) == body)
            return mapOf("integration" to integration, "name" to record.getValue("name"), "head" to head, "service" to service,
                "hosts" to scope.hosts, "sessions" to scope.sessions.orEmpty(), "projects" to scope.projects.orEmpty(),
                "operations" to scope.ops, "expiresAtMs" to expiry.toLong(), "previousExpiryMs" to grant.expiresAt.toLong(),
                "change" to change.name, "fingerprint" to record.getValue("r9Svc"))
        }
        require(record["canReview"] == true)
        val member = JSONObject(body).getJSONObject("member")
        val publicKey = signingKey(member.getJSONObject("auth_key"))
        val fingerprint = serviceKeyFingerprint(publicKey)
        if (change == MobileIntegrationChange.enrollSDK) {
            val expected = sdkDraft(record, issuer, owner, station, log, manager, stamp)
            require(body == expected.getString("bodyJSON") && fingerprint == expected.getString("fingerprint"))
        }
        val expires = member.getLong("expires_at")
        require(fingerprint == draft.get("fingerprint") && expires > now && stamp.toLong() <= now &&
            expires <= MobilePortalIntegrations.expiryMillis(record.getValue("expiresAt") as String) &&
            log.members().none { it.authKey.alg == publicKey.alg && it.authKey.raw.contentEquals(publicKey.raw) })
        val service = "svc-" + integration
        val scope = ServiceScopeInfo(hosts.sorted(), projects.sorted().ifEmpty { null }, sessions.sorted().ifEmpty { null }, ops.sorted())
        val action = serviceAddAction(service, publicKey, scope, expires.toULong(), stamp)
        require(log.draftEntry(manager, stamp, action) == body)
        return mapOf("integration" to integration, "name" to record.getValue("name"), "head" to head, "service" to service,
            "hosts" to scope.hosts, "sessions" to sessions.sorted(), "projects" to projects.sorted(), "operations" to scope.ops,
            "expiresAtMs" to expires, "fingerprint" to fingerprint, "change" to change.name)
    }
}

/** Only the native manager holds this proposal. The screen returns its opaque review ID. */
internal class MobileIntegrationApproval private constructor(val choice: MobileServiceAccess, val issuer: String,
    val owner: String, val station: String, val id: String, private val draft: JSONObject,
    private val record: Map<String, Any>, val stamp: ULong) : MobileMemberReview {
    override val genesis get() = choice.genesis
    override val head get() = choice.head
    override val purpose = if (choice.change.enrolls) SigningPurpose.ENROLL else SigningPurpose.ROLES
    val exact: String = canonicalJson(draft.get("bodyJSON") as String)
    val service = "svc-" + choice.integration
    val subject: JSONObject get() = if (choice.change.enrolls) JSONObject(exact).getJSONObject("member") else JSONObject(exact)
    val expiresAt = MobileDeviceEnrollment.number(subject, "expires_at").toULong()
    val hosts = MobileDeviceEnrollment.strings(subject.getJSONObject("scope").getJSONArray("hosts"))
    val fingerprint: String get() = draft.getString("fingerprint")
    val name: String get() = record.getValue("name") as String
    val requiredFeatures = MobileDeviceEnrollment.strings(subject.getJSONObject("scope").getJSONArray("ops"))
        .mapNotNull { when (it) { "launch" -> "host.launch"; "message" -> "host.messages"; "notify" -> "host.work"; else -> null } }.toSet()

    fun presentation(log: MembershipLog, manager: String, now: Long) =
        choice.review(draft, record, issuer, owner, station, log, manager, stamp, now) + ("approvalId" to id)

    /** Whether the integration still asks for what was reviewed. */
    fun isPolicy(latest: Map<String, Any>) = latest == record

    fun checkPolicy(latest: Map<String, Any>) {
        if (!isPolicy(latest)) throw MobileLoginFailure("integration_changed")
    }

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        require(allow && list.frozen() == null && list.member(manager)?.let {
            it.kind == "native" && it.status == MemberStatusKind.ACTIVE && "manage" in it.roles } == true)
        if (choice.change == MobileIntegrationChange.approve) choice.request(list, manager, this.stamp)
        presentation(list, manager, stamp.toLong())
        return exact
    }

    override fun matches(fields: JSONObject, allow: Boolean) = allow && canonicalJson(fields.toString()) == exact

    /** The draft names its head: at another one the owner reviews the access again. */
    override fun at(head: String) = this

    fun isCommitted(log: MembershipLog, manager: String, now: Long): Boolean {
        val fields = JSONObject(exact)
        val seq = MobileDeviceEnrollment.number(fields, "seq")
        require(log.genesisHash() == genesis && log.frozen() == null && fields.get("signer") == manager)
        val entries = log.entries()
        if (seq !in 2..entries.size.toLong() || signedObjectInfo(entries[seq.toInt() - 1]).bodyJcs != exact) return false
        if (!choice.change.enrolls) return true
        val live = log.member(service) ?: return false
        return live.kind == "service" && live.status == MemberStatusKind.ACTIVE && live.roles == listOf("service") &&
            canonicalJson(subject.toString()) == live.memberJson && live.encKey == null && (live.expiresAt ?: 0uL) > now.toULong() &&
            serviceKeyFingerprint(live.authKey) == fingerprint
    }

    fun checkCommitted(log: MembershipLog, manager: String, now: Long) {
        if (!isCommitted(log, manager, now)) throw MobileLoginFailure("integration_changed")
    }

    suspend fun finish(record: Map<String, Any>, checkMembership: suspend () -> Unit, acknowledge: suspend () -> Unit) {
        require(record["id"] == choice.integration)
        checkMembership()
        if (!choice.change.enrolls) return
        if (record["state"] == "awaiting_approval") {
            checkPolicy(record)
            acknowledge()
        } else if (record["state"] !in listOf("provisioning", "waiting_for_host", "ready") ||
            record["r9Svc"] != fingerprint || record["stationRemoved"] == true || record["pendingHostRevocation"] == true) {
            throw MobileLoginFailure("integration_changed")
        }
    }

    fun checkpoint() = JSONObject().put("choice", choice.checkpoint()).put("id", id).put("draft", draft)
        .put("issuer", issuer).put("owner", owner).put("station", station).put("record", JSONObject(record)).put("stamp", stamp.toLong())

    companion object {
        fun create(choice: MobileServiceAccess, issuer: String, owner: String, station: String,
            draft: JSONObject, record: Map<String, Any>, stamp: ULong) =
            MobileIntegrationApproval(choice, issuer, owner, station, java.util.UUID.randomUUID().toString(), draft, record, stamp)

        fun saved(state: JSONObject): MobileIntegrationApproval? = state.optJSONObject("integration_approval")?.let { row ->
            val record = row.getJSONObject("record")
            val values = record.keys().asSequence().associateWith { if (it == "scopes")
                MobileDeviceEnrollment.strings(record.getJSONArray(it)) else record.get(it) }
            MobileIntegrationApproval(MobileServiceAccess.read(row.getJSONObject("choice")), row.getString("issuer"),
                row.getString("owner"), row.getString("station"), row.getString("id"), row.getJSONObject("draft"), values,
                MobileDeviceEnrollment.number(row, "stamp").toULong())
        }
    }
}

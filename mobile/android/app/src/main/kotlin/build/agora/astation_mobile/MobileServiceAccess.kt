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

internal data class MobileServiceAccess(
    val integration: String, val genesis: String, val head: String, val hosts: List<String>,
    val sessions: List<String>, val projects: List<String>, val markTasks: Boolean
) {
    init {
        require(Regex("i-[0-9a-hjkmnp-tv-z]{26}").matches(integration) && hosts.isNotEmpty())
        require(listOf(hosts, sessions, projects).all { it.size <= 64 && it.distinct().size == it.size })
    }

    fun request(log: MembershipLog, manager: String, stamp: ULong): JSONObject {
        require(log.genesisHash() == genesis && log.head().hash == head && hosts.all { log.host(it) != null } &&
            log.member("svc-" + integration) == null)
        return JSONObject().put("genesisHash", genesis).put("managerId", manager).put("signedAt", stamp.toLong())
            .put("expectedHead", JSONObject().put("seq", log.head().seq.toLong()).put("hash", head))
            .put("hosts", JSONArray(hosts)).apply {
                if (sessions.isNotEmpty()) put("sessions", JSONArray(sessions))
                if (projects.isNotEmpty()) put("projects", JSONArray(projects))
                if (markTasks) put("markTasks", true)
            }
    }

    fun checkpoint() = JSONObject().put("integration", integration).put("genesis", genesis).put("head", head)
        .put("hosts", JSONArray(hosts)).put("sessions", JSONArray(sessions)).put("projects", JSONArray(projects)).put("markTasks", markTasks)

    companion object {
        fun read(row: JSONObject) = MobileServiceAccess(row.getString("integration"), row.getString("genesis"), row.getString("head"),
            MobileDeviceEnrollment.strings(row.getJSONArray("hosts")), MobileDeviceEnrollment.strings(row.getJSONArray("sessions")),
            MobileDeviceEnrollment.strings(row.getJSONArray("projects")), row.getBoolean("markTasks"))
    }

    fun review(draft: JSONObject, record: Map<String, Any>, issuer: String, owner: String, station: String,
        log: MembershipLog, manager: String, stamp: ULong, now: Long): Map<String, Any> {
        require(record["id"] == integration && record["canReview"] == true &&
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
        val member = JSONObject(body).getJSONObject("member")
        val key = member.getJSONObject("auth_key")
        val alg = when (key.get("alg")) {
            "p256" -> KeyAlg.P256
            "ed25519" -> KeyAlg.ED25519
            else -> error("Invalid integration key")
        }
        val publicKey = PublicKeyData(alg, MobileDeviceEnrollment.bytes(key.get("pub") as String, if (alg == KeyAlg.P256) 65 else 32))
        val fingerprint = serviceKeyFingerprint(publicKey)
        val expires = member.getLong("expires_at")
        require(fingerprint == draft.get("fingerprint") && expires > now && stamp.toLong() <= now &&
            expires <= MobilePortalIntegrations.expiryMillis(record.getValue("expiresAt") as String) &&
            log.members().none { it.authKey.alg == alg && it.authKey.raw.contentEquals(publicKey.raw) })
        val service = "svc-" + integration
        val scope = ServiceScopeInfo(hosts.sorted(), projects.sorted().ifEmpty { null }, sessions.sorted().ifEmpty { null }, ops.sorted())
        val action = serviceAddAction(service, publicKey, scope, expires.toULong(), stamp)
        require(log.draftEntry(manager, stamp, action) == body)
        return mapOf("integration" to integration, "name" to record.getValue("name"), "head" to head, "service" to service,
            "hosts" to scope.hosts, "sessions" to sessions.sorted(), "projects" to projects.sorted(), "operations" to scope.ops,
            "expiresAtMs" to expires, "fingerprint" to fingerprint)
    }
}

/** Only the native manager holds this proposal. The screen returns its opaque review ID. */
internal class MobileIntegrationApproval private constructor(val choice: MobileServiceAccess, val issuer: String,
    val owner: String, val station: String, val id: String, private val draft: JSONObject,
    private val record: Map<String, Any>, val stamp: ULong) : MobileMemberReview {
    override val genesis get() = choice.genesis
    override val head get() = choice.head
    override val purpose = SigningPurpose.ENROLL
    val exact: String = canonicalJson(draft.get("bodyJSON") as String)
    val service = "svc-" + choice.integration
    val member: JSONObject get() = JSONObject(exact).getJSONObject("member")
    val expiresAt = MobileDeviceEnrollment.number(member, "expires_at").toULong()
    val fingerprint: String get() = draft.getString("fingerprint")
    val name: String get() = record.getValue("name") as String
    val requiredFeatures = MobileDeviceEnrollment.strings(member.getJSONObject("scope").getJSONArray("ops"))
        .mapNotNull { when (it) { "launch" -> "host.launch"; "message" -> "host.messages"; "notify" -> "host.work"; else -> null } }.toSet()

    fun presentation(log: MembershipLog, manager: String, now: Long) =
        choice.review(draft, record, issuer, owner, station, log, manager, stamp, now) + ("approvalId" to id)

    fun checkPolicy(latest: Map<String, Any>) {
        if (latest != record) throw MobileLoginFailure("integration_changed")
    }

    override fun body(list: MembershipLog, manager: String, allow: Boolean, stamp: ULong): String {
        require(allow && list.frozen() == null && list.member(manager)?.let {
            it.kind == "native" && it.status == MemberStatusKind.ACTIVE && "manage" in it.roles } == true)
        choice.request(list, manager, this.stamp)
        presentation(list, manager, stamp.toLong())
        return exact
    }

    override fun matches(fields: JSONObject, allow: Boolean) = allow && canonicalJson(fields.toString()) == exact

    fun checkCommitted(log: MembershipLog, manager: String, now: Long) {
        val fields = JSONObject(exact)
        val seq = MobileDeviceEnrollment.number(fields, "seq")
        require(log.genesisHash() == genesis && log.frozen() == null && fields.get("signer") == manager &&
            seq in 2..log.entries().size.toLong() && signedObjectInfo(log.entries()[seq.toInt() - 1]).bodyJcs == exact)
        val live = requireNotNull(log.member(service))
        require(live.kind == "service" && live.status == MemberStatusKind.ACTIVE && live.roles == listOf("service") &&
            canonicalJson(member.toString()) == live.memberJson && live.encKey == null && (live.expiresAt ?: 0uL) > now.toULong() &&
            serviceKeyFingerprint(live.authKey) == fingerprint)
    }

    suspend fun finish(record: Map<String, Any>, checkMembership: suspend () -> Unit, acknowledge: suspend () -> Unit) {
        require(record["id"] == choice.integration)
        checkMembership()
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

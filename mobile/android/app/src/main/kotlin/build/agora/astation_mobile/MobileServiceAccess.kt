package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.*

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

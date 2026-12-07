package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AuthClaims
import uniffi.atem_client_ffi.BindingAction
import uniffi.atem_client_ffi.ExpectedBinding
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.StationBindingRequest
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.parseStationBindingChallenge
import uniffi.atem_client_ffi.verifyStationBinding

internal data class MobileBindingReceipt(val json: String, val id: String, val version: Long, val owner: String, val bound: Boolean) {
    fun expected(): ExpectedBinding = if (bound) ExpectedBinding.Bound(id, version.toULong(), owner)
        else ExpectedBinding.Unbound(id, version.toULong(), owner)

    companion object {
        fun read(raw: String, account: String, genesis: String): MobileBindingReceipt {
            require(raw.toByteArray().size <= 4096)
            val text = canonicalJson(raw)
            val value = MobileDeviceEnrollment.read(text, setOf("bindingState", "bindingId", "version", "account", "accountId", "genesisHash"))
            val id = value.get("bindingId") as String
            val owner = value.get("account") as String
            val state = value.get("bindingState")
            val version = MobileDeviceEnrollment.number(value, "version")
            require(value.get("accountId") == account && value.get("genesisHash") == genesis &&
                MobileDeviceEnrollment.id(id) && owner.length in 1..256 && owner.all { it.code in 0x21..0x7e } &&
                state in setOf("bound", "unbound") && version >= 1)
            return MobileBindingReceipt(text, id, version, owner, state == "bound")
        }
    }
}

internal class MobileOwnershipView(state: JSONObject, log: MembershipLog, origin: String, subject: String, device: String) {
    val account = log.accountId()
    val genesis = log.genesisHash()
    val receipt = if (state.has("binding_receipt")) MobileBindingReceipt.read(state.getString("binding_receipt"), account, genesis) else null
    val proof = if (state.has("binding_proof")) state.getString("binding_proof") else null
    val revision = hashFields(listOf(origin, subject, device, account, genesis, log.head().hash, receipt?.json.orEmpty(), proof.orEmpty()).map { it.toByteArray() })
    fun presentation(): Map<String, Any?> = mapOf("accountId" to account, "genesis" to genesis, "revision" to revision,
        "pending" to (proof != null), "receipt" to receipt?.json)

    fun previous(reference: String?): MobileBindingReceipt? {
        if (reference == null) return receipt
        val other = MobileBindingReceipt.read(reference, account, genesis)
        require(receipt == null || (other.id == receipt.id && other.version >= receipt.version &&
            (other.version != receipt.version || other == receipt)))
        return other
    }
}

internal class MobileStationOwnership(private val origin: String, private val claims: AuthClaims,
    private val now: () -> ULong, private val check: () -> Unit,
    private val post: suspend (String, JSONObject) -> Pair<Int, JSONObject>) {
    private fun endpoint(genesis: String, operation: String): String {
        require(MobileDeviceEnrollment.hash(genesis))
        return "/agora-build/v1/logs/$genesis/binding/$operation"
    }

    suspend fun challenge(action: BindingAction, previous: MobileBindingReceipt?, log: MembershipLog, manager: String): String {
        val required = when {
            previous?.bound != true -> BindingAction.BIND
            previous.owner == claims.subject -> BindingAction.UNBIND
            else -> BindingAction.TRANSFER
        }
        require(required == action)
        val expected = JSONObject().put("state", "never_bound")
        if (previous != null) {
            expected.put("state", if (previous.bound) "bound" else "unbound").put("binding_id", previous.id)
                .put("version", previous.version).put("owner", previous.owner)
        }
        val head = log.head()
        val intent = JSONObject().put("action", action.name.lowercase()).put("signer", "member:$manager").put("account_id", log.accountId())
            .put("head", JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)).put("expected_binding", expected)
        check()
        val (status, data) = post(endpoint(log.genesisHash(), "challenge"), intent)
        check()
        if (status != 200) throw MobileLoginFailure("ownership_refused")
        val wire = canonicalJson(data.toString())
        val issued = parseStationBindingChallenge(wire)
        require(issued.action == action && issued.expectedBinding == (previous?.expected() ?: ExpectedBinding.NeverBound) && issued.head == head)
        request(wire, log, manager).use { } // Verify issuer, subject, signer, list and deadline before presentation.
        return wire
    }

    private fun request(wire: String, log: MembershipLog, manager: String): StationBindingRequest {
        check()
        require(parseStationBindingChallenge(wire).head == log.head())
        return StationBindingRequest(log, wire, "member:$manager", origin, claims, manager, now())
    }

    fun signConfirmed(wire: String, log: MembershipLog, identity: MobileDeviceIdentity): String {
        return request(wire, log, identity.deviceId).use { request ->
            val proof = identity.signStationBinding(request, log)
            check()
            require(verifyStationBinding(log, proof, wire, now()).atHead)
            proof
        }
    }

    // A pending receipt can only resubmit the original approved proof, under the same authentication.
    suspend fun submit(proof: String, view: MobileOwnershipView, retry: Boolean): MobileBindingReceipt? {
        require(proof.toByteArray().size <= 16_384)
        val body = JSONObject(canonicalJson(proof))
        val challenge = parseStationBindingChallenge(body.getJSONObject("body").toString())
        require(challenge.origin == origin && challenge.issuer == claims.issuer && challenge.subject == claims.subject &&
            challenge.accountId == view.account && challenge.genesisHash == view.genesis)
        val originalLogin = claims.authTime == challenge.authTime
        require(retry || originalLogin)
        var inspect = retry
        while (true) {
            check()
            if (now() >= challenge.expiresAt) inspect = true
            val (status, data) = post(endpoint(view.genesis, if (inspect) "receipt" else "commit"), body)
            check()
            val json = canonicalJson(data.toString())
            if (status == 200) {
                val receipt = MobileBindingReceipt.read(json, view.account, view.genesis)
                require(receipt.owner == claims.subject && receipt.bound == (challenge.action != BindingAction.UNBIND))
                val expected = challenge.expectedBinding
                val matches = when (expected) {
                    ExpectedBinding.NeverBound -> receipt.version == 1L
                    is ExpectedBinding.Bound -> receipt.id == expected.bindingId && receipt.version.toULong() == expected.version + 1u
                    is ExpectedBinding.Unbound -> receipt.id == expected.bindingId && receipt.version.toULong() == expected.version + 1u
                    is ExpectedBinding.Released -> receipt.id == expected.bindingId && receipt.version.toULong() == expected.version + 1u
                }
                require(matches)
                return receipt
            }
            if (inspect && status == 410 && json == """{"error":{"code":"binding_proof_expired"}}""") throw MobileLoginFailure("ownership_expired_without_commit")
            if (status != 202) throw MobileLoginFailure("ownership_unavailable")
            if (!inspect) {
                require(json == """{"awaiting_consent":true}""")
                return null
            }
            require(json == """{"pending":true}""")
            if (!originalLogin || now() >= challenge.expiresAt) throw MobileLoginFailure("ownership_check_receipt")
            inspect = false
        }
    }
}

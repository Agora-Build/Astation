package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AuthClaims
import uniffi.atem_client_ffi.BindingAction
import uniffi.atem_client_ffi.ExpectedBinding
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.StationBindingRequest
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.parseStationBindingChallenge
import uniffi.atem_client_ffi.verifyStationBinding

/**
 * Records at Station which Agora.Build account owns a device list's hosts, once for each list. The account comes from
 * this phone's sign-in ([claims]), so the Station's challenge can't choose it.
 */
internal class MobileStationOwnership(private val origin: String, private val claims: AuthClaims,
    private val now: () -> ULong, private val check: () -> Unit,
    private val post: suspend (String, JSONObject) -> Pair<Int, JSONObject>) {
    private fun endpoint(genesis: String, operation: String): String {
        require(MobileDeviceEnrollment.hash(genesis))
        return "/agora-build/v1/logs/$genesis/binding/$operation"
    }

    private fun request(wire: String, log: MembershipLog, manager: String): StationBindingRequest {
        check()
        require(parseStationBindingChallenge(wire).head == log.head())
        return StationBindingRequest(log, wire, "member:$manager", origin, claims, manager, now())
    }

    /** The signed record, for [submit]. */
    suspend fun prove(log: MembershipLog, manager: String, confirm: suspend () -> Boolean,
        sign: (StationBindingRequest) -> String): String {
        val head = log.head()
        val intent = JSONObject().put("action", "bind").put("signer", "member:$manager").put("account_id", log.accountId())
            .put("head", JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash))
            .put("expected_binding", JSONObject().put("state", "never_bound"))
        check()
        val (status, data) = post(endpoint(log.genesisHash(), "challenge"), intent)
        check()
        if (status != 200) throw MobileLoginFailure("ownership_refused")
        val wire = canonicalJson(data.toString())
        val issued = parseStationBindingChallenge(wire)
        require(issued.action == BindingAction.BIND && issued.expectedBinding == ExpectedBinding.NeverBound && issued.head == head)
        request(wire, log, manager).use { } // Verify issuer, subject, signer, list and deadline before asking.
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        return request(wire, log, manager).use { request ->
            val proof = sign(request)
            check()
            require(verifyStationBinding(log, proof, wire, now()).atHead)
            proof
        }
    }

    /**
     * Sends a proof and answers Station's receipt. [retry] sends one whose answer was lost: Station returns its receipt
     * even after the challenge expired when the first was recorded, and `ownership_expired` when it wasn't.
     */
    suspend fun submit(proof: String, account: String, genesis: String, retry: Boolean): String {
        require(proof.toByteArray().size <= 16_384)
        val body = JSONObject(canonicalJson(proof))
        val challenge = parseStationBindingChallenge(body.getJSONObject("body").toString())
        require(challenge.origin == origin && challenge.issuer == claims.issuer && challenge.subject == claims.subject &&
            challenge.action == BindingAction.BIND && challenge.expectedBinding == ExpectedBinding.NeverBound &&
            challenge.accountId == account && challenge.genesisHash == genesis)
        // Only the sign-in that proved it may still have it recorded.
        val originalLogin = claims.authTime == challenge.authTime
        require(retry || originalLogin)
        var inspect = retry
        while (true) {
            check()
            if (now() >= challenge.expiresAt) inspect = true
            val (status, data) = post(endpoint(genesis, if (inspect) "receipt" else "commit"), body)
            check()
            val json = canonicalJson(data.toString())
            if (status == 200) return receipt(json, claims.subject, account, genesis)
            if (inspect && status == 410 && json == """{"error":{"code":"binding_proof_expired"}}""") throw MobileLoginFailure("ownership_expired")
            if (status != 202) throw MobileLoginFailure("ownership_unavailable")
            if (!inspect) {
                require(json == """{"awaiting_consent":true}""")
                throw MobileLoginFailure("ownership_other_owner")
            }
            require(json == """{"pending":true}""")
            if (!originalLogin || now() >= challenge.expiresAt) throw MobileLoginFailure("ownership_waiting")
            inspect = false
        }
    }

    companion object {
        /** The Stations that keep owners. */
        fun serves(station: String) = station == MobileOAuthConfig.builtInStation(true) || station == MobileOAuthConfig.builtInStation(false)

        /** [json], when it says [owner] now owns the list's hosts. */
        fun receipt(json: String, owner: String, account: String, genesis: String): String {
            require(json.toByteArray().size <= 4096)
            val value = MobileDeviceEnrollment.read(json, setOf("bindingState", "bindingId", "version", "account", "accountId", "genesisHash"))
            require(value.get("accountId") == account && value.get("genesisHash") == genesis && value.get("account") == owner &&
                MobileDeviceEnrollment.id(value.get("bindingId") as String) && value.get("bindingState") == "bound" &&
                MobileDeviceEnrollment.number(value, "version") == 1L)
            return json
        }

        /** This phone started the list, and Station has no record of its hosts' owner, nor is one on its way. */
        fun missing(state: JSONObject, station: String) = serves(station) && state.optBoolean("kit_saved") &&
            !state.optBoolean("joined") && !state.has("restore_kit") && !state.has(RECEIPT) && !state.has(PROOF)

        const val PROOF = "binding_proof"
        const val RECEIPT = "binding_receipt"
    }
}

package build.agora.astation_mobile

import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/**
 * Signs a manager's credential statements with this device's P-256 `auth_key`, as the Mac's AtemCredentialSigner: a
 * write's statements after one device check ([confirm]) that shows what changes, and a commit the shared core calls
 * routine with none, while the app is in front ([inFront]).
 */
internal class MobileCredentialSigner(private val keyId: String, private val inFront: () -> Boolean,
    private val confirm: suspend (String) -> Boolean, private val primitive: (SignRequest) -> ByteArray) : MobileCredentialSigning {

    override suspend fun sign(requests: List<SignRequest>, summary: MobileCredentialSummary): List<ByteArray> {
        requests.forEach { validate(it, keyId) }
        if (!confirm(summary.text)) throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
        return requests.map(primitive)
    }

    override suspend fun signRoutine(requests: List<SignRequest>): List<ByteArray> {
        // Only what the core marked routine goes unconfirmed.
        if (!requests.all { it.purpose == SigningPurpose.CREDENTIALS_ROUTINE }) throw MobileCredentialFailure(
            MobileCredentialFailure.REFUSED, "A credential change that needs your confirmation was sent without one.")
        requests.forEach { validate(it, keyId) }
        if (!inFront()) throw MobileDeviceIdentityFailure("context_changed")
        return requests.map(primitive)
    }

    companion object {
        private const val GRANT = "atem-cred-grant-v1"
        private val labels = setOf("atem-cred-row-v1", "atem-cred-manifest-v1", "atem-scope-directory-v1", GRANT)

        /**
         * A credential statement the shared core built, under [keyId]. `Credentials`: the caller has just confirmed the
         * write with the owner. `CredentialsRoutine`: a commit the core says needs no confirmation, never a grant.
         */
        fun validate(request: SignRequest, keyId: String) {
            val fresh = request.purpose == SigningPurpose.CREDENTIALS && request.freshConfirmation
            val routine = request.purpose == SigningPurpose.CREDENTIALS_ROUTINE && !request.freshConfirmation && request.label != GRANT
            if (!(fresh || routine) || request.keyId != keyId || request.label !in labels || request.bodyJson != null)
                throw MobileDeviceIdentityFailure("invalid_signing_request")
        }

        /**
         * A host lock statement the shared core built, under [keyId]. `HostLockRoutine` only takes access away. `HostLock`
         * gives some back: only for a change the owner has just [confirmed].
         */
        fun validateHostLock(request: SignRequest, keyId: String, confirmed: Boolean) {
            val fresh = request.purpose == SigningPurpose.HOST_LOCK && request.freshConfirmation
            val routine = request.purpose == SigningPurpose.HOST_LOCK_ROUTINE && !request.freshConfirmation
            if (!(fresh || routine) || request.keyId != keyId || request.label != "atem-host-lock-v1" || request.bodyJson != null)
                throw MobileDeviceIdentityFailure("invalid_signing_request")
            if (fresh && !confirmed) throw MobileDeviceIdentityFailure("confirmation_required")
        }

        /** A command statement the shared core built, under [keyId]: only one the owner has just [confirmed]. */
        fun validateCommand(request: SignRequest, keyId: String, confirmed: Boolean) {
            if (request.purpose != SigningPurpose.COMMAND || !request.freshConfirmation || request.keyId != keyId ||
                request.label != "atem-command-v1" || request.bodyJson != null) throw MobileDeviceIdentityFailure("invalid_signing_request")
            if (!confirmed) throw MobileDeviceIdentityFailure("confirmation_required")
        }
    }
}

package build.agora.astation_mobile

import uniffi.atem_client_ffi.KeySigned
import uniffi.atem_client_ffi.KeyStatementRequest
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.keyGrantParse
import uniffi.atem_client_ffi.keyStateParse

/**
 * Signs K rotation v2's statements with this device's P-256 `auth_key`, routinely: key work never asks for a
 * fingerprint or face (owner decision). Only `KeyState` and `KeyGrant` requests, each over exactly the statement it
 * holds. As native-remote's RemoteKeySigner.
 */
internal class MobileKeySigner(val deviceId: String, val keyId: String = deviceId, private val primitive: (SignRequest) -> ByteArray) {
    /** The item a host takes (`Keys{bad_signature}` when the signature doesn't verify under this device's key). */
    fun sign(request: KeyStatementRequest): KeySigned {
        if (request.signer() != deviceId) throw MobileDeviceIdentityFailure("invalid_signing_request")
        val signing = request.signingRequest(keyId)
        validate(signing, keyId, deviceId)
        if (!signing.input.contentEquals(request.statementBytes())) throw MobileDeviceIdentityFailure("invalid_signing_request")
        return request.finish(primitive(signing))
    }

    companion object {
        /**
         * A v2 state or grant by [signer] under its own label, the statement as `input`, no `body_json`. The e79e97c1
         * bindings still mark `KeyState` a fresh confirmation; it is routine here. [named] reads the statement's signer.
         */
        fun validate(request: SignRequest, keyId: String, signer: String, named: (SigningPurpose, ByteArray) -> String? = ::statementSigner) {
            val label = when (request.purpose) {
                SigningPurpose.KEY_STATE -> "atem-account-state-v2"
                SigningPurpose.KEY_GRANT -> "atem-grant-v2"
                else -> null
            }
            if (label == null || request.label != label || request.keyId != keyId || request.bodyJson != null ||
                request.input.size !in 1..1024 || named(request.purpose, request.input) != signer)
                throw MobileDeviceIdentityFailure("invalid_signing_request")
        }

        private fun statementSigner(purpose: SigningPurpose, input: ByteArray): String? = try {
            if (purpose == SigningPurpose.KEY_STATE) keyStateParse(input).signer else keyGrantParse(input).signer
        } catch (_: Exception) { null }
    }
}

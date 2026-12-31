package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/** What the phone signs of Atem credentials, and when it asks (the Mac's AtemCredentialSigner and signCredentialStatement). */
class MobileCredentialSignerTest {
    private val statement = byteArrayOf(1, 2, 3)

    private fun request(purpose: SigningPurpose = SigningPurpose.CREDENTIALS, fresh: Boolean = purpose == SigningPurpose.CREDENTIALS,
        label: String = "atem-cred-row-v1", input: ByteArray = statement, body: String? = null, key: String = "dev-phone") =
        SignRequest(key, purpose, fresh, label, input, body)

    private fun routine(label: String = "atem-cred-row-v1") = request(SigningPurpose.CREDENTIALS_ROUTINE, label = label)

    /** The signer of dev-phone. [asked] are the summaries the owner was shown, [signed] the statements signed. */
    private class Phone(var approve: Boolean = true, var inFront: Boolean = true) {
        val asked = mutableListOf<String>()
        val signed = mutableListOf<ByteArray>()
        val signer = MobileCredentialSigner("dev-phone", { inFront }, { asked += it; approve }) { request ->
            MobileCredentialSigner.validate(request, "dev-phone")
            signed += request.input
            request.input + 0.toByte()
        }
    }

    private val summary = MobileCredentialSummary("Save NPM_TOKEN in Global.", listOf("Update the list of names.", "Grants dev-1: Global."))

    private fun refused(block: suspend () -> Unit) =
        assertEquals("invalid_signing_request", assertThrows(MobileDeviceIdentityFailure::class.java) { runBlocking { block() } }.reason)

    @Test fun aWriteIsSignedAfterOneCheckThatShowsItsSummary() = runBlocking {
        val phone = Phone()
        val requests = listOf(request(), request(label = "atem-cred-manifest-v1", input = byteArrayOf(4)),
            request(label = "atem-scope-directory-v1", input = byteArrayOf(5)), request(label = "atem-cred-grant-v1", input = byteArrayOf(6)))
        val signatures = phone.signer.sign(requests, summary)
        assertEquals(listOf("Save NPM_TOKEN in Global. Update the list of names. Grants dev-1: Global."), phone.asked)
        assertEquals(requests.map { it.input.toList() + 0.toByte() }, signatures.map { it.toList() })
    }

    @Test fun aCheckTheOwnerRefusesSignsNothing() {
        val phone = Phone(approve = false)
        val failure = assertThrows(MobileCredentialFailure::class.java) { runBlocking { phone.signer.sign(listOf(request()), summary) } }
        assertEquals(MobileCredentialFailure.CANCELLED, failure.reason)
        assertEquals(1, phone.asked.size)
        assertTrue(phone.signed.isEmpty())
    }

    @Test fun aRoutineCommitIsSignedWithNoCheckWhileTheAppIsInFront() = runBlocking {
        val phone = Phone()
        assertEquals(2, phone.signer.signRoutine(listOf(routine(), routine("atem-scope-directory-v1"))).size)
        assertTrue(phone.asked.isEmpty())

        phone.inFront = false
        val failure = assertThrows(MobileDeviceIdentityFailure::class.java) { runBlocking { phone.signer.signRoutine(listOf(routine())) } }
        assertEquals("context_changed", failure.reason)
        assertEquals(2, phone.signed.size)
    }

    @Test fun aStatementThatNeedsTheOwnerIsNeverSignedAsRoutine() {
        val phone = Phone()
        for (requests in listOf(listOf(request()), listOf(routine(), request()), listOf(request(label = "atem-cred-grant-v1")))) {
            val failure = assertThrows(MobileCredentialFailure::class.java) { runBlocking { phone.signer.signRoutine(requests) } }
            assertEquals(MobileCredentialFailure.REFUSED, failure.reason)
            assertEquals("A credential change that needs your confirmation was sent without one.", failure.detail)
        }
        // A routine purpose doesn't make a grant, or a statement that asks for a confirmation, routine.
        refused { phone.signer.signRoutine(listOf(routine("atem-cred-grant-v1"))) }
        refused { phone.signer.signRoutine(listOf(request(SigningPurpose.CREDENTIALS_ROUTINE, fresh = true))) }
        assertTrue(phone.asked.isEmpty())
        assertTrue(phone.signed.isEmpty())
    }

    @Test fun onlyTheCoresCredentialStatementsUnderThisDevicesKeyAreSigned() {
        val phone = Phone()
        for (wrong in listOf(request(key = "dev-other"), request(label = "atem-account-state-v2"), request(body = "{}"),
            request(fresh = false), request(SigningPurpose.KEY_STATE, fresh = false), request(SigningPurpose.CHANNEL, fresh = true)))
            refused { phone.signer.sign(listOf(request(), wrong), summary) }
        assertTrue("refused before the owner is asked", phone.asked.isEmpty())
        assertTrue(phone.signed.isEmpty())
        refused { phone.signer.signRoutine(listOf(routine(), routine().copy(keyId = "dev-other"))) }
        assertTrue(phone.signed.isEmpty())
    }

    @Test fun aHostLockIsSignedWithNoConfirmationOnlyWhenTheCoreCallsItRoutine() {
        fun lock(purpose: SigningPurpose, fresh: Boolean = purpose == SigningPurpose.HOST_LOCK) =
            request(purpose, fresh, "atem-host-lock-v1")
        val routine = lock(SigningPurpose.HOST_LOCK_ROUTINE)
        val fresh = lock(SigningPurpose.HOST_LOCK)
        MobileCredentialSigner.validateHostLock(routine, "dev-phone", confirmed = false)
        MobileCredentialSigner.validateHostLock(fresh, "dev-phone", confirmed = true)
        fun reason(request: SignRequest, confirmed: Boolean) = assertThrows(MobileDeviceIdentityFailure::class.java) {
            MobileCredentialSigner.validateHostLock(request, "dev-phone", confirmed)
        }.reason
        assertEquals("confirmation_required", reason(fresh, confirmed = false))
        for (wrong in listOf(routine.copy(freshConfirmation = true), fresh.copy(freshConfirmation = false), routine.copy(keyId = "dev-other"),
            routine.copy(label = "atem-cred-row-v1"), routine.copy(bodyJson = "{}"), routine.copy(purpose = SigningPurpose.CREDENTIALS_ROUTINE),
            fresh.copy(purpose = SigningPurpose.UNLOCK_GRANT))) assertEquals("invalid_signing_request", reason(wrong, confirmed = true))
        // And a lock statement is no credential.
        for (request in listOf(routine, fresh)) assertThrows(MobileDeviceIdentityFailure::class.java) {
            MobileCredentialSigner.validate(request, "dev-phone")
        }
    }

    @Test fun aCommandIsSignedOnlyRightAfterTheOwnersYes() {
        val command = request(SigningPurpose.COMMAND, fresh = true, label = "atem-command-v1")
        MobileCredentialSigner.validateCommand(command, "dev-phone", confirmed = true)
        fun reason(request: SignRequest, confirmed: Boolean) = assertThrows(MobileDeviceIdentityFailure::class.java) {
            MobileCredentialSigner.validateCommand(request, "dev-phone", confirmed)
        }.reason
        assertEquals("confirmation_required", reason(command, confirmed = false))
        for (wrong in listOf(command.copy(freshConfirmation = false), command.copy(keyId = "dev-other"), command.copy(label = "atem-host-lock-v1"),
            command.copy(bodyJson = "{}"), command.copy(purpose = SigningPurpose.CREDENTIALS)))
            assertEquals("invalid_signing_request", reason(wrong, confirmed = true))
        assertThrows(MobileDeviceIdentityFailure::class.java) { MobileCredentialSigner.validateHostLock(command, "dev-phone", confirmed = true) }
    }
}

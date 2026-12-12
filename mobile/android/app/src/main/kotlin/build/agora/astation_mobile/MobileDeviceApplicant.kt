package build.agora.astation_mobile

import org.json.JSONObject
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import uniffi.atem_client_ffi.HostClock

internal class MobileDeviceApplicant(private val identity: MobileDeviceIdentity, private val issuer: String,
    private val owner: String, private val station: String, private val mailbox: MobileDeviceEnrollmentHTTP,
    private val entries: suspend (String, ULong) -> JSONObject, private val now: () -> HostClock,
    private val check: () -> Unit) {
    class Pending(val invitation: MobileEnrollmentInvitation, val request: String) {
        val code get() = MobileDeviceEnrollment.safetyCode(request)
    }

    fun pending(): Pending? {
        check()
        val state = identity.homeCheckpoint(station) ?: return null
        require(state.has("join_invitation"))
        if (expired(state, now().wallMs.toLong())) throw MobileDeviceIdentityFailure("invitation_expired")
        val invitation = MobileEnrollmentInvitation.scanned(state.getString("join_invitation"), issuer, owner, station, now().wallMs.toLong())
        val request = state.getString("join_request")
        val device = MobileDeviceEnrollment.validateRequest(request, invitation, now().wallMs.toLong())
        require(device.get("device") == identity.deviceId && device.get("auth") == MobileDeviceEnrollment.text(identity.authPublicKey) &&
            device.get("encryption") == MobileDeviceEnrollment.text(identity.encryptionPublicKey))
        return Pending(invitation, request)
    }

    suspend fun apply(qr: String, name: String, confirm: suspend (List<String>) -> Boolean): Pending {
        check()
        require(identity.homeCheckpoint(station) == null)
        val invitation = try { MobileEnrollmentInvitation.scanned(qr, issuer, owner, station, now().wallMs.toLong()) }
        catch (_: Exception) { throw MobileDeviceIdentityFailure("invalid_invitation") }
        val roles = MobileDeviceEnrollment.strings(invitation.value().getJSONArray("roles"))
        val request = identity.enrollmentRequest(invitation, station, name, { now().wallMs.toLong() },
            { check(); true }, { confirm(roles) }) { signed ->
                check()
                identity.homeCheckpoint(station, JSONObject().put("join_invitation", invitation.json()).put("join_request", signed))
            }
        return Pending(invitation, request)
    }

    /** A lost submit reply reuses the stored signed request. The decrypted checkpoint replaces it atomically. */
    suspend fun refresh(pending: Pending): Boolean {
        val poll = currentCoroutineContext()
        check()
        val invitation = pending.invitation
        val request = pending.request
        require(identity.homeCheckpoint(station)?.get("join_request") == request)
        val fields = invitation.value()
        fun checkLive() {
            poll.ensureActive()
            check()
            if (now().wallMs.toLong() >= fields.getLong("expires")) throw MobileDeviceIdentityFailure("invitation_expired")
            invitation.validate(issuer, owner, station, now().wallMs.toLong())
        }
        checkLive()
        var box = mailbox.read(invitation, now().wallMs.toLong())
        checkLive()
        if (box.request == null) {
            box = mailbox.submit(request, invitation, now().wallMs.toLong())
            checkLive()
        }
        if (box.request != request) throw MobileEnrollmentTransportFailure("conflict")
        val handoff = box.response ?: return false
        MobileMembershipPages.fetch(fields.getString("account"), fields.getString("genesis"), entries, now, ::checkLive).use { list ->
            checkLive()
            identity.acceptEnrollment(handoff, invitation, request, station, list, now()) { bytes ->
                try {
                    checkLive()
                    require(identity.homeCheckpoint(station)?.get("join_request") == request)
                    val accepted = JSONObject(MobileTokenValidator.utf8(bytes))
                    identity.homeCheckpoint(station, accepted.put("joined", true))
                } finally { bytes.fill(0) }
            }.forEach { it.k.fill(0) }
        }
        return true
    }

    fun cancel(pending: Pending) {
        check()
        identity.discardJoinRequest(station, pending.request)
    }

    companion object {
        fun expired(state: JSONObject, wall: Long) = state.has("join_invitation") &&
            wall >= JSONObject(state.getString("join_invitation")).getLong("expires")

        fun validateJoined(state: JSONObject, identity: MobileDeviceIdentity, issuer: String, owner: String, station: String) {
            require(state.get("joined") == true && state.get("version") == 1 && state.get("issuer") == issuer &&
                state.get("owner") == owner && state.get("station") == station && state.get("device") == identity.deviceId &&
                state.get("auth") == MobileDeviceEnrollment.text(identity.authPublicKey) &&
                state.get("encryption") == MobileDeviceEnrollment.text(identity.encryptionPublicKey))
        }
    }
}

package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientIdentity
import uniffi.atem_client_ffi.EnrollmentOutcome
import uniffi.atem_client_ffi.HostAcceptPair
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PrincipalKind
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.RestoreSession
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.verifyHostAccept

internal class MobileReplacementRecovery(private val identity: MobileDeviceIdentity, private val station: String,
    private val now: () -> HostClock, private val check: () -> Unit,
    private val entries: suspend (String, ULong) -> JSONObject,
    private val backup: suspend (String, ULong) -> String,
    private val probe: suspend (String, String, String) -> String?,
    private val append: suspend (String, AppendRequest) -> JSONObject?) {
    enum class Status { WAITING_FOR_HOST, RETRY_CHANGED_LIST, AWAITING_APPROVAL, ACTIVE }

    suspend fun restore(input: String?, confirm: suspend (String) -> Boolean,
        refresh: suspend (JSONObject, MembershipLog) -> Boolean): Status {
        check()
        val saved = identity.homeCheckpoint(station)
        require(saved == null || saved.has("restore_kit"))
        val text = saved?.getString("restore_kit") ?: requireNotNull(input)
        require(input == null || text == input)
        val kit = try { MobileRecoveryKit.read(text) }
        catch (_: Exception) { throw MobileDeviceIdentityFailure("invalid_kit") }
        kit.use {
            val member = canonicalJson(JSONObject().put("device_id", identity.deviceId).put("kind", "native")
                .put("roles", JSONArray(listOf("control", "manage", "view")))
                .put("auth_key", JSONObject().put("alg", "p256").put("pub", MobileDeviceEnrollment.text(identity.authPublicKey)))
                .put("enc_key", JSONObject().put("alg", "x25519").put("pub", MobileDeviceEnrollment.text(identity.encryptionPublicKey))).toString())
            val state = saved ?: JSONObject().put("restore_kit", text).put("restore_member", member)
                .put("account", kit.accountId()).put("committed", false).put("kit_saved", true)
            require(state.getString("restore_member") == member && state.getString("account") == kit.accountId())
            if (state.has("restore_stopped")) throw MobileDeviceIdentityFailure("recovery_refused")
            if (!state.getBoolean("committed")) {
                val next = publish(state, kit, member, confirm)
                if (next != null) return next
            }
            check()
            return MembershipLog.fromStored(kit.accountId(), kit.genesisHash(), state.getString("membership"), now()).use { log ->
                val active = refresh(state, log)
                check()
                if (active != state.optBoolean("recovery_active")) persist(state.put("recovery_active", active))
                if (active) Status.ACTIVE else Status.AWAITING_APPROVAL
            }
        }
    }

    private fun persist(state: JSONObject) {
        check()
        identity.homeCheckpoint(station, state)
    }

    private suspend fun publish(state: JSONObject, kit: RecoveryKitHandle, member: String,
        confirm: suspend (String) -> Boolean): Status? {
        val secret = kit.secretR()
        val session = try {
            if (state.has("restore_prepared")) RestoreSession.resume(secret, kit.accountId(), kit.genesisHash(),
                kit.kitTag(), state.getString("restore_prepared"))
            else RestoreSession.read(secret, kit.accountId(), kit.genesisHash(), kit.kitTag())
        } finally { secret.fill(0) }
        session.use {
            val list = try { MobileMembershipPages.fetch(kit.accountId(), kit.genesisHash(), entries, now, check) }
            catch (failure: MobileDeviceIdentityFailure) {
                if (failure.reason == "unverified_list") throw MobileDeviceIdentityFailure("recovery_refused")
                throw failure
            }
            list.use {
                val envelope = backup(kit.genesisHash(), requireNotNull(list.kBackup()).blobVersion)
                check()
                // The SDK names the hosts eligible to prove the head, including for a resumed append.
                val hosts = try {
                    session.attempt(list.entries(), envelope, emptyList(), now())
                    error("Recovery accepted an unconfirmed head")
                } catch (failure: AtemException) { session.waitingForHosts() ?: throw failure }
                val proof = signedHead(list, hosts) ?: return Status.WAITING_FOR_HOST
                val restored = session.attempt(list.entries(), envelope, listOf(proof), now())
                val keys = JSONArray()
                for (key in restored.keys) {
                    try { keys.put(JSONObject().put("kid", key.kid).put("key", MobileDeviceEnrollment.text(key.k))) }
                    finally { key.k.fill(0) }
                }
                state.put("entry", list.entries().first()).put("restore_keys", keys)
                persist(state)
            }
            val request = session.outstanding() ?: run {
                if (!confirm(kit.accountId())) throw MobileDeviceIdentityFailure("confirmation_required")
                check()
                session.enroll(member, now().wallMs).also {
                    persist(state.put("restore_prepared", requireNotNull(session.preparedJson())))
                }
            }
            val conflict = append(kit.genesisHash(), request)
            check()
            if (conflict != null) {
                val outcome = session.appendConflict(MobileMembershipPages.head(conflict), MobileMembershipPages.entries(conflict),
                    MobileMembershipPages.more(conflict), now())
                if (outcome is EnrollmentOutcome.Stopped) {
                    persist(state.put("restore_stopped", true))
                    throw MobileDeviceIdentityFailure("recovery_refused")
                }
                require(outcome is EnrollmentOutcome.Rebuild)
                state.remove("restore_prepared")
                state.remove("restore_keys")
                persist(state)
                return Status.RETRY_CHANGED_LIST
            }
            require(session.appendStored(now()) is EnrollmentOutcome.Published)
            requireNotNull(session.log()).use { committed -> state.put("membership", committed.storedJson()) }
            state.put("committed", true)
            state.remove("restore_prepared")
            persist(state)
            return null
        }
    }

    private suspend fun signedHead(list: MembershipLog, hosts: List<String>): HostAcceptPair? {
        for (host in hosts) {
            check()
            val client = ClientIdentity(PrincipalKind.NATIVE, identity.deviceId, "recovery-probe", null)
            ClientConnection(host, client, null).use { connection ->
                val started = now()
                val init = MobileTokenValidator.utf8(connection.start(list, started.monoMs))
                val accept = probe(list.genesisHash(), host, init)
                check()
                val end = now()
                if (accept != null && end.bootId == started.bootId && end.monoMs >= started.monoMs &&
                    end.monoMs - started.monoMs < 10_000uL) {
                    verifyHostAccept(init, accept, list)
                    return HostAcceptPair(init, accept)
                }
            }
        }
        return null
    }

}

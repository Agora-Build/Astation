package build.agora.astation_mobile

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import java.security.SecureRandom
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.signedObjectInfo

internal class MobileHomeManager(context: Context, private val auth: MobileAccountAuth,
    private val owner: String, private val identity: MobileDeviceIdentity) {
    private val station = auth.config.station
    private var reviewedMembership: String? = null
    private val boot = Settings.Global.getString(context.contentResolver, Settings.Global.BOOT_COUNT)
        ?.let { "boot-$it" } ?: UUID.randomUUID().toString()
    private fun now() = HostClock(System.currentTimeMillis().toULong(), SystemClock.elapsedRealtime().toULong(), boot)

    suspend fun prepare(current: () -> Boolean, confirm: suspend () -> Boolean): String {
        reviewedMembership = null
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        val account = auth.registerManager(identity, owner, Build.MODEL, current)
        check()
        val previous = identity.homeCheckpoint(station)
        val state: JSONObject
        if (previous == null) {
            val secret = ByteArray(32).also { SecureRandom().nextBytes(it) }
            try {
                val entry = identity.firstManagerEntry(account, secret, ::now, current, confirm)
                check()
                state = JSONObject().put("account", account).put("entry", entry)
                    .put("secret", MobileDeviceEnrollment.text(secret)).put("committed", false).put("kit_saved", false)
                identity.homeCheckpoint(station, state)
            } finally { secret.fill(0) }
        } else {
            require(previous.getString("account") == account)
            if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
            check()
            state = previous
        }
        val entry = state.getString("entry")
        val genesis = requireNotNull(signedObjectInfo(entry).entryHash)
        val log = if (state.has("membership")) MembershipLog.fromStored(account, genesis, state.getString("membership"), now())
            else MembershipLog.verify(account, genesis, listOf(entry), now())
        return log.use {
            if (!state.getBoolean("committed")) {
                val reply = auth.managerEntries(owner, genesis, 0u, entry)
                check()
                require(canonicalJson(reply.getJSONObject("entry").toString()) == entry)
                identity.homeCheckpoint(station, state.put("committed", true))
            }
            refreshMembership(state, log, ::check)
            val secret = MobileDeviceEnrollment.bytes(state.getString("secret"), 32)
            try {
                RecoveryKitHandle.make(secret, account, genesis).use { kit ->
                    require(kit.recoveryKey().raw.contentEquals(log.recoveryKey().raw))
                    reviewedMembership = state.getString("membership")
                    listOf("Astation Recovery Kit v2", "Account ID: $account", "Relay: $station",
                        "Recovery Secret: " + MobileDeviceEnrollment.text(secret), "Genesis Fingerprint: $genesis",
                        "Recovery Kit Integrity Check: " + MobileDeviceEnrollment.text(kit.kitTag())).joinToString("\n")
                }
            } finally { secret.fill(0) }
        }
    }

    private suspend fun refreshMembership(state: JSONObject, log: MembershipLog, check: () -> Unit) {
        val genesis = log.genesisHash()
        fun persistHead() {
            val stored = log.storedJson()
            if (state.optString("membership") != stored) identity.homeCheckpoint(station, state.put("membership", stored))
        }
        log.advance(now())
        persistHead()
        var pages = 0
        do {
            require(++pages <= 128)
            val page = auth.managerEntries(owner, genesis, log.head().seq)
            check()
            val array = page.getJSONArray("entries")
            require(array.length() <= 64)
            val entries = (0 until array.length()).map { canonicalJson(array.getJSONObject(it).toString()) }
            val applied = log.extend(entries, now())
            persistHead()
            require(applied.stop == null && log.frozen() == null)
            val more = if (page.has("more")) page.get("more") as Boolean else false
            if (!more) {
                val head = page.getJSONObject("head")
                require(head.getString("hash") == log.head().hash && MobileDeviceEnrollment.number(head, "seq").toULong() == log.head().seq)
                break
            }
            require(entries.isNotEmpty())
        } while (true)
        val member = requireNotNull(log.member(identity.deviceId))
        require(member.status == MemberStatusKind.ACTIVE && member.kind == "native" && "manage" in member.roles &&
            member.authKey.raw.contentEquals(identity.authPublicKey) && member.encKey?.raw?.contentEquals(identity.encryptionPublicKey) == true)
    }

    suspend fun hosts(current: () -> Boolean): List<String> {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        val state = requireNotNull(identity.homeCheckpoint(station))
        require(state.getBoolean("kit_saved") && state.getBoolean("committed"))
        val genesis = requireNotNull(signedObjectInfo(state.getString("entry")).entryHash)
        return MembershipLog.fromStored(state.getString("account"), genesis, state.getString("membership"), now()).use { log ->
            refreshMembership(state, log, ::check)
            log.entries().mapNotNull { entry ->
                val body = JSONObject(signedObjectInfo(entry).bodyJcs)
                val host = body.optJSONObject("host")?.getString("host_id")
                host?.let { log.host(it)?.hostId }
            }.distinct().sorted()
        }
    }

    fun markKitSaved() {
        val state = requireNotNull(identity.homeCheckpoint(station))
        require(auth.subject == owner && state.getBoolean("committed") && state.getString("membership") == reviewedMembership)
        identity.homeCheckpoint(station, state.put("kit_saved", true))
        reviewedMembership = null
    }
}

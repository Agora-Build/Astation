package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import com.google.crypto.tink.subtle.Ed25519Verify
import com.google.crypto.tink.subtle.Hkdf
import java.nio.ByteBuffer
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.encodeFields

/** The protected home-manager checkpoint owns the signed account mode and its high-water mark. */
internal class MobileAccountEncryption(private val state: JSONObject, private val log: MembershipLog,
    private val managerKey: ByteArray, private val source: Source, private val sign: (ByteArray) -> ByteArray) {
    private val account = log.accountId()
    private val backupKid: String?
    data class Policy(val mode: String, val kid: String?, val started: Long, val epoch: Long, val signed: String?) {
        val grantsKey get() = mode != "off"
    }

    /**
     * The account key for the newest `k_backup`'s first kid ([kid], null without one): a home phone's own, or the one
     * handed to a promoted manager with the mode it starts from ([inherited]). [key] returns a copy the caller clears.
     */
    class Source(val kid: String?, val inherited: String?, val key: () -> ByteArray)

    init {
        require(state.getString("account") == account && source.kid == log.kBackup()?.kids?.firstOrNull())
        backupKid = source.kid
    }

    /** The mode before this phone signs one of its own: Off, or what a promoted manager was handed. */
    val inherited get() = source.inherited

    fun policy(): Policy {
        if (!state.has("account_encryption")) return Policy(source.inherited ?: "off", backupKid, 0, 0, null)
        val stored = state.getJSONObject("account_encryption")
        val mode = stored.getString("mode")
        val kid = stored.getString("kid")
        val started = stored.getLong("started")
        val epoch = stored.getLong("epoch")
        require(mode in setOf("off", "enabling", "on", "disabling") && kid == backupKid &&
            started in 1..epoch && epoch <= state.getLong("host_epoch"))
        val signed = stored.getJSONObject("signed")
        val bytes = stateStatement(mode, kid, epoch)
        require(MobileHostPins.bytes(signed, "statement").contentEquals(bytes))
        MobileDeviceEnrollment.verifyP256(managerKey, MobileHostPins.bytes(signed, "signature", 64), bytes)
        return Policy(mode, kid, started, epoch, MobileManagerCoding.jcs(signed.keys().asSequence().associateWith(signed::get)))
    }

    private fun stateStatement(mode: String, kid: String?, epoch: Long) =
        MobileManagerHandoff.stateStatement(account, mode, if (mode == "off") "" else requireNotNull(kid), epoch)

    private fun signed(bytes: ByteArray) = JSONObject().put("statement", base64(bytes)).put("signature", base64(sign(bytes)))

    fun recoveryKey(reviewed: Policy): String {
        // As on iOS, only this phone's own signed state shows the key; a handed mode isn't enough.
        require(reviewed.grantsKey && reviewed.signed != null && policy() == reviewed)
        val key = source.key()
        val payload = ByteArray(41)
        return try {
            val sha = MessageDigest.getInstance("SHA-256")
            val id = sha.digest(key).copyOf(4)
            require(reviewed.kid == id.joinToString("") { "%02x".format(it) })
            payload[0] = 1
            id.copyInto(payload, 1)
            key.copyInto(payload, 5)
            sha.update(payload, 0, 37)
            sha.digest().copyInto(payload, 37, 0, 4)
            "AEK1-" + base32(payload).chunked(4).joinToString("-")
        } finally { key.fill(0); payload.fill(0) }
    }

    fun beginChange(reviewed: Policy) {
        // An account never leaves On (Atem #130): only Off can change, toward Enabling.
        require(reviewed.signed != null && policy() == reviewed && reviewed.mode == "off")
        val mode = "enabling"
        val epoch = nextEpoch()
        val kid = requireNotNull(reviewed.kid)
        val record = JSONObject().put("mode", mode).put("kid", kid).put("started", epoch).put("epoch", epoch)
            .put("signed", signed(stateStatement(mode, kid, epoch)))
        // All pins from earlier phone builds predate this owner's new operation.
        state.optJSONObject("host_pins")?.let { pins ->
            for (host in pins.keys()) {
                val pin = pins.getJSONObject(host)
                if (!pin.has("verified_at")) pin.put("verified_at", epoch - 1)
            }
        }
        state.put("account_encryption", record).put("host_epoch", epoch)
        state.remove("encryption_completion")
    }

    /**
     * Signs the Enabling or On mode a promoted manager was handed ([inherited]) as this phone's own under its next
     * epoch, as pairing would, so it no longer depends on the manager that vouched for it. Its own state for the current
     * kid is kept; any other record, as an older kid's after a K rotation, no longer counts and is replaced. [state]
     * changes only once [save] succeeds. Returns whether it signed.
     */
    fun adopt(save: (JSONObject) -> Unit): Boolean {
        if (runCatching { policy() }.getOrNull()?.signed != null) return false
        val mode = inherited?.takeIf { it == "enabling" || it == "on" } ?: return false
        val kid = backupKid ?: return false
        val last = state.optLong("host_epoch", 0)
        require(last in 0 until MobileManagerCoding.MAX_SAFE)
        val epoch = last + 1
        val record = JSONObject().put("mode", mode).put("kid", kid).put("started", epoch).put("epoch", epoch)
            .put("signed", signed(stateStatement(mode, kid, epoch)))
        val kept = listOf("account_encryption", "encryption_completion", "host_epoch").associateWith(state::opt)
        // A host's report accepted for the replaced record can't finish this one.
        state.put("account_encryption", record).put("host_epoch", epoch).remove("encryption_completion")
        try { save(state) } catch (failure: Throwable) {
            kept.forEach { (key, value) -> if (value == null) state.remove(key) else state.put(key, value) }
            throw failure
        }
        return true
    }

    private fun nextEpoch(): Long {
        val last = state.getLong("host_epoch")
        require(last in 0 until Long.MAX_VALUE)
        return last + 1
    }

    fun hostState(host: String): JSONObject? {
        requireNotNull(MobileHostPins.verifiedPin(host, state, log))
        return policy().signed?.let(::JSONObject)
    }

    fun hostGrant(host: String, data: JSONObject): JSONObject {
        val pin = requireNotNull(MobileHostPins.verifiedPin(host, state, log))
        val recipient = MobileHostPins.bytes(pin, "device", 32)
        require(recipient.contentEquals(MobileHostPins.bytes(data, "public_key", 32)))
        return grant(policy(), host, recipient)
    }

    private fun verifiedCompletion(host: String, data: JSONObject, pin: JSONObject, policy: Policy): String {
        val signed = data.getJSONObject("completion")
        val statement = MobileHostPins.bytes(signed, "statement")
        Ed25519Verify(MobileHostPins.bytes(pin, "signing", 32)).verify(MobileHostPins.bytes(signed, "signature", 64), statement)
        val buffer = ByteBuffer.wrap(statement)
        val fields = List(10) {
            require(buffer.remaining() >= 4)
            val size = buffer.int
            require(size in 0..buffer.remaining())
            ByteArray(size).also(buffer::get)
        }
        fun text(index: Int) = MobileTokenValidator.utf8(fields[index])
        fun integer(index: Int): Long {
            require(fields[index].size == 8)
            return ByteBuffer.wrap(fields[index]).long
        }
        val target = text(4)
        require(!buffer.hasRemaining() && text(0) == "atem-migration-complete-v1" && text(1) == account &&
            integer(2) == 1L && text(3) == host && target in setOf("on", "off") && target == data.get("mode") &&
            text(5) == policy.kid && text(5) == data.get("kid") && integer(6) in policy.started..policy.epoch &&
            integer(6) >= pin.getLong("verified_at") &&
            integer(7) == 7L && integer(8) == 0L && fields[9].size == 32 &&
            (policy.mode == target || policy.mode == (if (target == "on") "enabling" else "disabling")))
        val key = source.key()
        val derived = try { Hkdf.computeHkdf("HmacSha256", key, byteArrayOf(), "atem-migration-proof-v1".toByteArray(), 32) }
            finally { key.fill(0) }
        try {
            val expected = Mac.getInstance("HmacSHA256").run {
                init(SecretKeySpec(derived, "HmacSHA256"))
                doFinal(encodeFields(fields.take(9)))
            }
            require(MessageDigest.isEqual(expected, fields[9]))
        } finally { derived.fill(0) }
        return target
    }

    fun accept(host: String, data: JSONObject): Boolean {
        val pin = requireNotNull(MobileHostPins.verifiedPin(host, state, log))
        val approved = policy()
        val target = verifiedCompletion(host, data, pin, approved)
        if (approved.mode == target) return false
        state.put("encryption_completion", JSONObject().put("host", host).put("pin", canonicalJson(pin.toString()))
            .put("data", canonicalJson(data.toString())))
        return true
    }

    fun finishAccepted(): Boolean {
        val accepted = state.getJSONObject("encryption_completion")
        val host = accepted.getString("host")
        val pin = MobileHostPins.verifiedPin(host, state, log)
        if (pin == null || canonicalJson(pin.toString()) != accepted.getString("pin")) {
            state.remove("encryption_completion")
            return false
        }
        val approved = policy()
        val data = JSONObject(accepted.getString("data"))
        val target = verifiedCompletion(host, data, pin, approved)
        if (approved.mode != target) {
            val epoch = nextEpoch()
            state.getJSONObject("account_encryption").put("mode", target).put("epoch", epoch)
                .put("signed", signed(stateStatement(target, approved.kid, epoch))).put("completion", data.getJSONObject("completion"))
            state.put("host_epoch", epoch)
        }
        state.remove("encryption_completion")
        return true
    }

    fun replicaUpdate(frame: JSONObject): JSONObject? {
        val local = policy()
        val remote = frame.get("mode")
        require(frame.get("data_account") == account && remote in setOf("on", "enabling", "disabling", "off"))
        val remoteKid = frame.get("kid").takeUnless { it == JSONObject.NULL }
        require(if (remote == "off") remoteKid == null else remoteKid is String && Regex("[0-9a-f]{8}").matches(remoteKid))
        if (local.signed == null || (local.mode == "off" && !state.getJSONObject("account_encryption").has("completion")) ||
            (remote == local.mode && remoteKid == local.kid.takeIf { local.grantsKey })) return null
        val requested = when {
            local.mode == "on" && remote in setOf("on", "off") -> "enabling"
            local.mode == "off" && remote == "on" -> "disabling"
            else -> local.mode
        }
        return JSONObject().put("type", "relayEncryptionSet").put("mode", requested).put("kid", local.kid)
    }

    // Persist together with the verification pin and certificate epochs after the owner approves the displayed policy.
    fun pairingState(reviewed: Policy, epoch: Long): JSONObject {
        require(policy() == reviewed && epoch > state.optLong("host_epoch", 0))
        val wire = signed(stateStatement(reviewed.mode, reviewed.kid, epoch))
        if (reviewed.kid != null) {
            val record = state.optJSONObject("account_encryption") ?: JSONObject()
            record.put("mode", reviewed.mode).put("kid", reviewed.kid).put("started", reviewed.started.takeIf { it > 0 } ?: epoch)
                .put("epoch", epoch).put("signed", wire)
            state.put("account_encryption", record)
        }
        return wire
    }

    fun grant(policy: Policy, host: String, recipient: ByteArray): JSONObject {
        val kid = requireNotNull(policy.kid)
        require(policy.grantsKey && kid == backupKid)
        val key = source.key()
        val info = encodeFields(listOf("atem-grant-info-v1".toByteArray(), account.toByteArray(), "K".toByteArray(),
            host.toByteArray(), recipient, kid.toByteArray(), byteArrayOf()))
        val (enc, cipher) = try { MobileHpke.sealStorageKey(recipient, key, info) } finally { key.fill(0) }
        val digest = MessageDigest.getInstance("SHA-256").digest(encodeFields(listOf(enc, cipher)))
        val statement = encodeFields(listOf("atem-grant-v1".toByteArray(), account.toByteArray(), number(1), "K".toByteArray(),
            host.toByteArray(), recipient, kid.toByteArray(), byteArrayOf(), digest))
        return JSONObject().put("signed", signed(statement)).put("encapped_key", base64(enc)).put("ciphertext", base64(cipher))
    }

    companion object {
        private fun number(value: Long) = ByteBuffer.allocate(8).putLong(value).array()
        private fun base64(value: ByteArray) = Base64.encodeToString(value, Base64.NO_WRAP)
    }
}

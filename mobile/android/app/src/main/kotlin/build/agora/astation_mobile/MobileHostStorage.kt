package build.agora.astation_mobile

import android.os.SystemClock
import android.util.Base64
import com.google.crypto.tink.subtle.Ed25519Verify
import com.google.crypto.tink.subtle.X25519
import java.nio.ByteBuffer
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.hashFields

/** One operation on one host. The caller loads a fresh verified list and encrypted checkpoint. */
internal class MobileHostStorage(private val host: String, log: MembershipLog, private val state: JSONObject,
    private val persist: (JSONObject) -> Unit, private val open: (ByteArray, ByteArray, ByteArray) -> ByteArray,
    private val sign: (ByteArray) -> ByteArray, managerKey: ByteArray) {
    private val account = log.accountId()
    private val pin = requireNotNull(verifiedPin(host, state, log))
    private val binding = hashFields(listOf(host.toByteArray(), bytes(pin, "device", 32)))
    private val storage = state.record("host_storage") ?: JSONObject()
    private val keys = storage.record(binding) ?: JSONObject().put("acknowledged", JSONArray())
    private val acknowledged = keys.getJSONArray("acknowledged")
    private val current get() = keys.record("current")
    private val pending get() = keys.record("pending")

    fun status(): String = when {
        current != null && pending != null -> "replacementPending"
        pending != null -> "awaitingConfirmation"
        current != null -> "confirmed"
        else -> "awaitingKey"
    }

    init {
        for (i in 0 until acknowledged.length()) require(kid.matches(acknowledged.getString(i)))
        for (held in listOfNotNull(current, pending)) {
            require(wasAcknowledged(held.getString("kid")))
            bytes(held, "key", 32).fill(0)
        }
        pending?.let { held ->
            val id = held.getString("kid")
            require(current?.getString("kid") != id)
            val rotate = fields(bytes(held, "statement"), "atem-storage-rotate-v1", 6)
            require(text(rotate[3]) == current?.getString("kid").orEmpty() && text(rotate[4]) == id)
            val ack = held.getJSONObject("ack")
            val statement = ackStatement(id)
            require(bytes(ack, "statement").contentEquals(statement))
            MobileDeviceEnrollment.verifyP256(managerKey, bytes(ack, "signature", 64), statement)
        }
    }

    private fun wasAcknowledged(id: String) = (0 until acknowledged.length()).any { acknowledged.get(it) == id }
    private fun save() { persist(state.put("host_storage", storage.put(binding, keys))) }
    private fun promote() {
        val held = requireNotNull(pending)
        keys.put("current", JSONObject().put("kid", held.getString("kid")).put("key", held.getString("key")))
        keys.remove("pending")
    }
    private fun held(id: String) = listOfNotNull(current, pending).single { it.get("kid") == id }
    private fun signed(statement: ByteArray) = JSONObject().put("statement", base64(statement)).put("signature", base64(sign(statement)))
    private fun ackStatement(id: String) = encodeFields(listOf("atem-storage-ack-v1".toByteArray(), account.toByteArray(),
        ByteBuffer.allocate(8).putLong(1).array(), host.toByteArray(), id.toByteArray()))
    private fun verify(wire: JSONObject, label: String, field: String = "statement"): ByteArray {
        val statement = bytes(wire, field)
        Ed25519Verify(bytes(pin, label, 32)).verify(bytes(wire, "signature", 64), statement)
        return statement
    }

    private fun fields(statement: ByteArray, label: String, count: Int): List<ByteArray> {
        val buffer = ByteBuffer.wrap(statement)
        val result = List(count) {
            require(buffer.remaining() >= 4)
            val size = buffer.int
            require(size in 0..buffer.remaining())
            ByteArray(size).also(buffer::get)
        }
        require(!buffer.hasRemaining() && text(result[0]) == label && text(result[1]) == account && text(result[2]) == host)
        return result
    }

    class Pending(val id: String) : Exception()

    fun rotate(wire: JSONObject): JSONObject {
        val statement = verify(wire.getJSONObject("rotate"), "signing")
        val change = fields(statement, "atem-storage-rotate-v1", 6)
        val old = text(change[3])
        val next = text(change[4])
        require((old.isEmpty() || kid.matches(old)) && kid.matches(next) && old != next)
        val enc = bytes(wire, "encapped_key", 32)
        val ciphertext = bytes(wire, "ciphertext", 48)
        require(sealedHash(enc, ciphertext).contentEquals(change[5]))
        pending?.let { stored ->
            when (val id = stored.getString("kid")) {
                next -> {
                    if (!bytes(stored, "statement").contentEquals(statement)) throw Pending(id)
                    return stored.getJSONObject("ack")
                }
                old -> { promote(); save() }
                else -> throw Pending(id)
            }
        }
        require(!wasAcknowledged(next) && old == current?.getString("kid").orEmpty())
        val info = encodeFields(listOf("atem-storage-key-info-v1", account, host, next).map(String::toByteArray))
        val key = open(enc, ciphertext, info)
        try {
            require(key.size == 32)
            val ack = signed(ackStatement(next))
            keys.put("pending", JSONObject().put("kid", next).put("key", base64(key)).put("statement", base64(statement)).put("ack", ack))
            acknowledged.put(next)
            save()
            return ack
        } finally { key.fill(0) }
    }

    fun settle(wire: JSONObject, abandon: Boolean): Boolean {
        val statement = verify(wire.getJSONObject(if (abandon) "abandon" else "confirm"), "signing")
        val values = fields(statement, if (abandon) "atem-storage-abandon-v1" else "atem-storage-confirm-v1", 4)
        val id = text(values.last())
        require(kid.matches(id))
        if (pending?.get("kid") != id) return false
        if (abandon) keys.remove("pending") else promote()
        save()
        return true
    }

    class Unlock internal constructor(val host: String, val boot: String, val previous: Long?, val wire: String,
        val pin: String, val started: Long)

    private fun unlockFields(statement: ByteArray): List<ByteArray> {
        val request = fields(statement, "atem-unlock-request-v1", 9)
        require(request[3].size <= 256 && request[4].isEmpty() && request[5].size == 32 && request[6].size == 32 && request[7].size == 8)
        val time = ByteBuffer.wrap(request[7]).long
        val now = System.currentTimeMillis() / 1000
        require(time in now - 300..now + 300)
        require(kid.matches(text(request[8])))
        held(text(request[8]))
        return request
    }

    fun review(wire: JSONObject): Unlock {
        val request = unlockFields(verify(wire, "unlock", "request"))
        val ephemeral = X25519.generatePrivateKey()
        try { X25519.computeSharedSecret(ephemeral, request[5]).fill(0) } finally { ephemeral.fill(0) }
        return Unlock(host, text(request[3]), keys.optLong("last_unlock").takeIf { it > 0 },
            wire.toString(), canonicalJson(pin.toString()), SystemClock.elapsedRealtime())
    }

    fun grant(review: Unlock): JSONObject {
        require(review.host == host && canonicalJson(pin.toString()) == review.pin &&
            SystemClock.elapsedRealtime() - review.started in 0 until 180_000)
        val statement = verify(JSONObject(review.wire), "unlock", "request")
        val request = unlockFields(statement)
        val id = text(request[8])
        val hash = MessageDigest.getInstance("SHA-256").digest(statement)
        val info = encodeFields(listOf("atem-unlock-info-v1".toByteArray(), account.toByteArray(), host.toByteArray(), request[8], hash))
        val key = bytes(held(id), "key", 32)
        val (enc, ciphertext) = try { MobileHpke.sealStorageKey(request[5], key, info) } finally { key.fill(0) }
        val grant = signed(encodeFields(listOf("atem-unlock-grant-v1".toByteArray(), account.toByteArray(), ByteBuffer.allocate(8).putLong(1).array(),
            host.toByteArray(), request[8], hash, sealedHash(enc, ciphertext))))
        if (pending?.get("kid") == id) promote()
        keys.put("last_unlock", System.currentTimeMillis() / 1000)
        save()
        return JSONObject().put("grant", grant).put("encapped_key", base64(enc)).put("ciphertext", base64(ciphertext))
    }

    companion object {
        private fun JSONObject.record(name: String): JSONObject? = if (isNull(name)) null else getJSONObject(name)

        fun verifiedPin(host: String, state: JSONObject, log: MembershipLog): JSONObject? {
            val pin = state.record("host_pins")?.record(host) ?: return null
            val registered = log.host(host) ?: return null
            return pin.takeIf { state.get("account") == log.accountId() && log.frozen() == null &&
                registered.hostTrustGen == pin.getLong("generation").toULong() && registered.hostKey.alg == KeyAlg.ED25519 &&
                registered.hostKey.raw.contentEquals(bytes(pin, "channel", 32)) }
        }

        private val kid = Regex("[a-f0-9]{8}")
        private fun text(bytes: ByteArray) = MobileTokenValidator.utf8(bytes)
        private fun base64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
        fun bytes(body: JSONObject, name: String, length: Int? = null): ByteArray {
            val value = body.get(name) as String
            require(value.length <= 10_924)
            return Base64.decode(value, Base64.NO_WRAP).also {
                require(it.size <= 8192 && (length == null || it.size == length) && base64(it) == value)
            }
        }
        private fun sealedHash(enc: ByteArray, ct: ByteArray) = MessageDigest.getInstance("SHA-256").digest(encodeFields(listOf(enc, ct)))
    }
}

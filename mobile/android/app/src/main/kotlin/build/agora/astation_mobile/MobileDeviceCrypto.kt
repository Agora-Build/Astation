package build.agora.astation_mobile

import com.google.crypto.tink.hybrid.internal.HpkeContext
import com.google.crypto.tink.hybrid.HpkePublicKey
import com.google.crypto.tink.hybrid.HpkeParameters
import com.google.crypto.tink.hybrid.internal.HpkeEncrypt
import com.google.crypto.tink.hybrid.internal.HpkeKemPrivateKey
import com.google.crypto.tink.hybrid.internal.HpkePrimitiveFactory
import com.google.crypto.tink.subtle.X25519
import com.google.crypto.tink.util.Bytes
import java.math.BigInteger
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.atem_client_ffi.SignLabelKind
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.signingInput

internal fun base32(bytes: ByteArray): String = buildString {
    val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    var bits = 0
    var buffer = 0
    for (byte in bytes) {
        buffer = (buffer shl 8) or (byte.toInt() and 255)
        bits += 8
        while (bits >= 5) {
            bits -= 5
            append(alphabet[(buffer ushr bits) and 31])
        }
    }
    if (bits > 0) append(alphabet[(buffer shl (5 - bits)) and 31])
}

/** Isolates Tink's fixed RFC 9180 suite; never assemble HPKE primitives in application code. */
internal object MobileHpke {
    private val parameters = HpkeParameters.builder().setVariant(HpkeParameters.Variant.NO_PREFIX)
        .setKemId(HpkeParameters.KemId.DHKEM_X25519_HKDF_SHA256).setKdfId(HpkeParameters.KdfId.HKDF_SHA256)
        .setAeadId(HpkeParameters.AeadId.CHACHA20_POLY1305).build()

    fun sealStorageKey(publicKey: ByteArray, key: ByteArray, info: ByteArray): Pair<ByteArray, ByteArray> {
        require(publicKey.size == 32 && key.size == 32 && info.isNotEmpty())
        val recipient = HpkePublicKey.create(parameters, Bytes.copyFrom(publicKey), null)
        val sealed = HpkeEncrypt.create(recipient).encrypt(key, info)
        require(sealed.size == 80)
        return sealed.copyOfRange(0, 32) to sealed.copyOfRange(32, 80)
    }

    fun open(privateKey: ByteArray, enc: ByteArray, ciphertext: ByteArray, info: ByteArray, aad: ByteArray): ByteArray {
        // The largest thing sealed to this device: a manager handoff's sealed part.
        if (privateKey.size != 32 || enc.size != 32 || ciphertext.size !in 16..MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES + 16 ||
            info.size > 65_536 || aad.size > 65_536) throw MobileDeviceIdentityFailure("invalid_ciphertext")
        // This pinned Tink context API is needed because HybridDecrypt has no arbitrary-AAD parameter.
        val key = HpkeKemPrivateKey(Bytes.copyFrom(privateKey), Bytes.copyFrom(X25519.publicFromPrivate(privateKey)))
        val recipient = HpkeContext.createRecipientContext(enc, key,
            HpkePrimitiveFactory.createKem(byteArrayOf(0, 0x20)),
            HpkePrimitiveFactory.createKdf(byteArrayOf(0, 1)),
            HpkePrimitiveFactory.createAead(byteArrayOf(0, 3)), info)
        return recipient.open(ciphertext, aad)
    }
}

internal object MobileP256Signature {
    private val order = BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)

    fun fromDER(der: ByteArray): ByteArray {
        if (der.size !in 8..72 || der[0] != 0x30.toByte() || der[1].toInt() != der.size - 2)
            throw MobileDeviceIdentityFailure("invalid_signature")
        var offset = 2
        fun scalar(): BigInteger {
            if (offset + 2 > der.size || der[offset++] != 2.toByte()) throw MobileDeviceIdentityFailure("invalid_signature")
            val size = der[offset++].toInt()
            if (size !in 1..33 || offset + size > der.size) throw MobileDeviceIdentityFailure("invalid_signature")
            val raw = der.copyOfRange(offset, offset + size)
            offset += size
            if (raw[0] < 0 || (raw.size > 1 && raw[0] == 0.toByte() && raw[1] >= 0)) throw MobileDeviceIdentityFailure("invalid_signature")
            return BigInteger(raw).also { if (it.signum() <= 0 || it >= order) throw MobileDeviceIdentityFailure("invalid_signature") }
        }
        val r = scalar()
        val s = scalar().let { if (it > order.shiftRight(1)) order - it else it }
        if (offset != der.size) throw MobileDeviceIdentityFailure("invalid_signature")
        fun fixed(value: BigInteger): ByteArray = value.toByteArray().let {
            if (it.size == 33) it.copyOfRange(1, 33) else ByteArray(32 - it.size) + it
        }
        return fixed(r) + fixed(s)
    }
}

/**
 * One owner confirmation covers this phone's agent and custody channels, so a key need's quiet custody channel opens
 * under the confirmation the owner gave for a host's agents. It counts while the app is in front and for 15 minutes
 * after it left, also when the phone was locked meanwhile.
 */
internal class MobileChannelApproval(private val scope: CoroutineScope, private val now: () -> Long) {
    private val lock = Any()
    private var confirmed = false
    private var leftAt: Long? = null
    private var generation = 0L
    /** The prompt that [confirm]'s callers share, and how many of them wait. */
    private var prompt: Deferred<Boolean>? = null
    private var waiting = 0

    private val open get() = prompt?.takeIf { !it.isCompleted && !it.isCancelled }

    /** The owner is being asked for connections that wait. */
    val asking: Boolean get() = synchronized(lock) { open != null }

    val live: Boolean get() = synchronized(lock) { confirmed && leftAt?.let { now() - it in 0 until 900_000 } != false }

    /** The app left the front. */
    fun left() = synchronized(lock) { leftAt = leftAt ?: now() }

    fun cameBack() = synchronized(lock) { confirmed = live; leftAt = null }

    /** A key need's channel: only under a live confirmation, never asking. */
    fun quietly() { if (!live) throw MobileCustody.NeedsOwner() }

    /**
     * Asks the owner only when no confirmation is live, and once for all who wait: the answer is everyone's. The prompt
     * runs in [scope], so it stays when one of them is cancelled and closes with the last. A clear while they're asked
     * voids their answer.
     */
    suspend fun confirm(ask: suspend () -> Boolean): Boolean {
        if (live) return true
        val answer = synchronized(lock) {
            waiting++
            open ?: scope.async(start = CoroutineStart.LAZY) { fresh(ask) }.also { prompt = it }
        }
        try { return answer.await() }
        finally { synchronized(lock) { if (--waiting == 0) prompt?.cancel() } }
    }

    /** Always asks, for what needs a confirmation of its own. That one counts for the channels too. */
    suspend fun fresh(ask: suspend () -> Boolean): Boolean {
        val asked = synchronized(lock) { generation }
        if (!ask()) return false
        return synchronized(lock) {
            if (generation != asked) return@synchronized false
            confirmed = true
            true
        }
    }

    fun clear() = synchronized(lock) { generation++; confirmed = false }
}

/** Matches the shared R9 channel-only owner gate. Lock/background invalidates its generation. */
internal class MobileDeviceChannelSigner(
    private val deviceId: String, private val now: () -> Long, private val foreground: () -> Boolean,
    private val confirm: suspend () -> Boolean, private val primitive: (SignRequest) -> ByteArray,
) {
    private val mutex = Mutex()
    private val stateLock = Any()
    private var confirmedAt: Long? = null
    private var generation = UUID.randomUUID()

    companion object {
        fun validate(request: SignRequest, keyId: String) {
            if (request.keyId != keyId || request.purpose != SigningPurpose.CHANNEL || request.freshConfirmation ||
                request.bodyJson != null || request.label != "atem-ch1-client-sig-v1" || request.input.size < 32 ||
                !request.input.contentEquals(signingInput(SignLabelKind.CHANNEL_CLIENT, request.input.takeLast(32).toByteArray())))
                throw MobileDeviceIdentityFailure("invalid_signing_request")
        }
    }

    fun invalidate() = synchronized(stateLock) { generation = UUID.randomUUID(); confirmedAt = null }

    suspend fun sign(request: SignRequest, current: () -> Boolean): ByteArray = mutex.withLock {
        validate(request, deviceId)
        val epoch = synchronized(stateLock) { generation }
        val job = currentCoroutineContext()
        fun checkContext() {
            job.ensureActive()
            synchronized(stateLock) {
                if (epoch != generation || !current() || !foreground()) throw MobileDeviceIdentityFailure("context_changed")
            }
        }
        try {
            checkContext()
            val time = now()
            if (synchronized(stateLock) { confirmedAt?.let { time >= it && time - it < 300_000 } } != true) {
                if (!confirm()) throw MobileDeviceIdentityFailure("owner_denied")
                synchronized(stateLock) { checkContext(); confirmedAt = now() }
            }
            synchronized(stateLock) {
                checkContext()
                val signingTime = now()
                if (confirmedAt?.let { signingTime >= it && signingTime - it < 300_000 } != true)
                    throw MobileDeviceIdentityFailure("owner_expired")
                primitive(request)
            }
        } catch (error: Exception) { invalidate(); throw error }
    }
}

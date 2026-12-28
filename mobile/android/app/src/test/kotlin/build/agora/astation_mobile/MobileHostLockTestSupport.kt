package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredConfirmation
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.HostLock
import uniffi.atem_client_ffi.HostLockRequestInterface
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/** The core's published host lock vectors: account `acct-1`, its manager `mgr-1`, a removed one `mgr-old`, the host `dev-1`. */
internal object HostLockVectors {
    val root = JSONObject(javaClass.getResource("/host-lock/credentials-host-lock-v1.json")!!.readText())

    fun list(name: String): List<JSONObject> = root.getJSONArray(name).let { rows -> (0 until rows.length()).map(rows::getJSONObject) }
    fun hex(text: String) = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    fun signed(row: JSONObject) = CredSigned(hex(row.getString("statement")), hex(row.getString("signature")))
}

/**
 * Stands in for the core's host lock, which a JVM test can't call: statements in their real bytes, signed with the
 * vectors' test keys, under the core's documented rules. MobileHostLocksTest holds it to every request and custodian vector.
 */
internal class HostLockStandIn : MobileHostLocks.Core() {
    private class Device(val secret: ByteArray, val pub: ByteArray, val p256: Boolean)

    private val devices = HostLockVectors.root.getJSONObject("inputs").getJSONArray("signers").let { rows ->
        (0 until rows.length()).map(rows::getJSONObject).associate {
            it.getString("device_id") to Device(HostLockVectors.hex(it.getString("secret")), HostLockVectors.hex(it.getString("pub")),
                it.getString("alg") == "p256")
        }
    }
    val managers = mutableSetOf("mgr-1", "mgr-ed")
    var frozen = false

    private fun refuse(code: String): Nothing = throw AtemException.Credential(code, code)

    private fun encode(lock: HostLock): ByteArray {
        fun u64(value: ULong) = ByteBuffer.allocate(8).putLong(value.toLong()).array()
        fun flag(value: Boolean) = byteArrayOf(if (value) 1 else 0)
        val out = ByteArrayOutputStream()
        for (field in listOf(LABEL.toByteArray(), lock.account.toByteArray(), lock.signer.toByteArray(), lock.hostId.toByteArray(),
            u64(lock.counter), flag(lock.locked), flag(lock.auto), u64(lock.time))) {
            out.write(ByteBuffer.allocate(4).putInt(field.size).array())
            out.write(field)
        }
        return out.toByteArray()
    }

    override fun parse(statement: ByteArray): HostLock = try {
        val bytes = ByteBuffer.wrap(statement)
        val fields = List(8) { ByteArray(bytes.int).also(bytes::get) }
        fun u64(field: ByteArray) = ByteBuffer.wrap(field).long.toULong()
        HostLock(String(fields[1]), String(fields[2]), String(fields[3]), u64(fields[4]), fields[5][0].toInt() == 1,
            fields[6][0].toInt() == 1, u64(fields[7])).also { require(encode(it).contentEquals(statement)) }
    } catch (_: Exception) { refuse("malformed") }

    /** The device's recorded `auth_key`. A host and the recovery key have none, and `mgr-new` isn't in the list. */
    private fun recorded(signer: String): Device {
        if (signer in setOf("dev-1", "host-old", "recovery")) refuse("signer_not_manager")
        return devices[signer]?.takeIf { signer != "mgr-new" } ?: refuse("signer_unknown")
    }

    /** A manager now, or why not. */
    private fun standing(signer: String) {
        if (frozen) refuse("list_frozen")
        recorded(signer)
        if (signer !in managers) refuse("signer_not_manager")
        if (!devices.getValue(signer).p256) refuse("signer_not_p256")
    }

    override fun verify(log: MembershipLog, lock: CredSigned, highest: ULong): HostLock {
        val read = parse(lock.statement)
        standing(read.signer)
        if (!verified(read.signer, lock.statement, lock.signature)) refuse("bad_signature")
        if (read.account != ACCOUNT) refuse("mismatch")
        if (read.counter < highest) refuse("counter_refused")
        return read
    }

    override fun next(log: MembershipLog, device: String, host: String, locked: Boolean, auto: Boolean, time: ULong,
        previous: CredSigned?): HostLockRequestInterface {
        val last = previous?.let { parse(it.statement) }
        standing(device)
        if (previous != null && last != null) {
            if (!recorded(last.signer).p256) refuse("signer_not_p256")
            if (!verified(last.signer, previous.statement, previous.signature)) refuse("bad_signature")
            if (last.account != ACCOUNT || last.hostId != host) refuse("mismatch")
            if (last.counter >= (1uL shl 53) - 1uL) refuse("counter_refused")
        }
        val fresh = when {
            last == null -> false
            last.signer in managers -> (last.locked && !locked) || (!last.auto && auto)
            else -> !locked || auto
        }
        val lock = HostLock(ACCOUNT, device, host, (last?.counter ?: 0uL) + 1uL, locked, auto, time)
        val statement = encode(lock)
        return object : HostLockRequestInterface {
            override fun confirmation() = if (fresh) CredConfirmation.FRESH else CredConfirmation.ROUTINE
            override fun signRequest() = SignRequest(device, if (fresh) SigningPurpose.HOST_LOCK else SigningPurpose.HOST_LOCK_ROUTINE,
                fresh, LABEL, statement, null)
            override fun statement() = lock
            override fun statementBytes() = statement
            override fun finish(signature: ByteArray) =
                if (verified(device, statement, signature)) signature else refuse("bad_signature")
        }
    }

    fun sign(device: String, input: ByteArray): ByteArray = MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run {
        initSign(KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, devices.getValue(device).secret), curve)))
        update(input)
        sign()
    })

    private fun verified(device: String, input: ByteArray, signature: ByteArray): Boolean {
        if (signature.size != 64 || BigInteger(1, signature.copyOfRange(32, 64)) > curve.order.shiftRight(1)) return false
        val pub = devices.getValue(device).pub
        val point = ECPoint(BigInteger(1, pub.copyOfRange(1, 33)), BigInteger(1, pub.copyOfRange(33, 65)))
        return Signature.getInstance("SHA256withECDSAinP1363Format").run {
            initVerify(KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point, curve)))
            update(input)
            verify(signature)
        }
    }

    /** A statement another device stored. */
    fun signed(counter: Int, locked: Boolean, auto: Boolean, signer: String = "mgr-1", host: String = "dev-1") =
        encode(HostLock(ACCOUNT, signer, host, counter.toULong(), locked, auto, 1uL)).let { MobileCredentialSigned(it, sign(signer, it)) }

    companion object {
        const val ACCOUNT = "acct-1"
        const val LABEL = "atem-host-lock-v1"
        private val curve: ECParameterSpec = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
            .getParameterSpec(ECParameterSpec::class.java)
    }
}

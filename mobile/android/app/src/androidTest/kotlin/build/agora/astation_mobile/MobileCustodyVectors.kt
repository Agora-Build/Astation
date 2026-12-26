package build.agora.astation_mobile

import android.content.Context
import com.google.crypto.tink.subtle.Ed25519Sign
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.ProviderException
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.signedObjectInfo

/** Atem's published custody vectors (`custody-v1.json`), shared with native-remote's tests. */
internal class CustodyVectors(context: Context) {
    val root = context.assets.open("custody-v1.json").bufferedReader().use { JSONObject(it.readText()) }
    val account: String = root.getJSONObject("inputs").getString("account_id")
    val genesis: String = root.getJSONObject("inputs").getString("genesis_hash")

    fun list(name: String): List<JSONObject> = root.getJSONArray(name).let { array -> (0 until array.length()).map(array::getJSONObject) }
    fun named(list: String, name: String) = list(list).single { it.getString("name") == name }
    fun obj(name: String): String = json(named("objects", name).get("object"))

    fun log(head: Int, now: Long = 1_793_264_500_000): MembershipLog = log(list("chain").take(head).map { json(it.get("entry")) }, now)

    fun log(entries: List<String>, now: Long): MembershipLog =
        MembershipLog.verify(account, genesis, entries, HostClock(now.toULong(), 1000uL, "custody-vectors"))

    /** The vectors' list with host-a paired as a host that reveals [machine], and dev-phone added after it; and dev-phone's
     * copy of epoch 2, signed by host-a at that list's head. */
    fun paired(machine: JSONObject, now: Long): Pair<List<String>, String> {
        val chain = list("chain").map { it.getJSONObject("entry") }
        val entries = mutableListOf(json(chain[0]))
        for (added in chain.subList(1, 3).map { it.getJSONObject("body") }) {
            val action = JSONObject().put("action", added.get("action"))
            if (added.has("host")) action.put("host", JSONObject(added.getJSONObject("host").toString()).put("machine", machine))
            else action.put("member", added.get("member"))
            val body = log(entries, now).draftEntry("dev-mac", added.getLong("signed_at").toULong(), action.toString())
            fun entry(signature: ByteArray) = """{"body":$body,"sig":"${MobileDeviceEnrollment.text(signature)}"}"""
            entries += entry(keys("dev-mac").signRaw(signedObjectInfo(entry(ByteArray(64))).signingInput))
        }
        val copy = JSONObject(obj("e2-dev-phone"))
        val body = copy.getJSONObject("body").put("signed_at_head", JSONObject().put("seq", entries.size)
            .put("hash", signedObjectInfo(entries.last()).entryHash))
        val input = encodeFields(listOf("atem-custody-v1".toByteArray(), json(body).toByteArray()))
        copy.put("sig", MobileDeviceEnrollment.text(Ed25519Sign(hex(key("host-a").getString("host_secret"))).sign(input)))
        return entries to json(copy)
    }

    class Request(val statement: ByteArray, val signature: ByteArray, val hash: String)
    fun request(name: String) = named("requests", name).let {
        Request(hex(it.getString("statement")), hex(it.getString("signature")), it.getString("request_hash"))
    }

    fun key(name: String): JSONObject = root.getJSONObject("inputs").getJSONObject("keys").getJSONObject(name)

    fun keys(device: String): VectorKeys = key(device).let {
        VectorKeys(device, hex(it.getString("auth_secret")), hex(it.getString("auth_pub")), hex(it.getString("enc_secret")), hex(it.getString("enc_pub")))
    }

    /** The app's own key provider; [open] stands in for opening the device identity. */
    fun provider(device: String, open: () -> MobileCustodyIdentity): MobileCustodyKeyProvider = key(device).let {
        MobileCustodyKeyProvider(device, hex(it.getString("auth_pub")), hex(it.getString("enc_pub")), openIdentity = open)
    }

    companion object {
        /** Canonical JSON; an object the core can't canonicalize (an unsafe integer) is handed over as it stands, to be refused. */
        fun json(value: Any): String {
            val text = when (value) {
                is JSONObject, is JSONArray -> value.toString()
                else -> JSONObject.quote(value.toString())
            }
            return try { canonicalJson(text) } catch (_: AtemException) { text }
        }

        fun hex(text: String) = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

        private val p256: ECParameterSpec = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
            .getParameterSpec(ECParameterSpec::class.java)

        fun privateKey(secret: ByteArray): PrivateKey = KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, secret), p256))

        /** Checks a raw low-S `r || s` signature against an uncompressed P-256 key. */
        fun verify(publicKey: ByteArray, input: ByteArray, raw: ByteArray): Boolean {
            val point = ECPoint(BigInteger(1, publicKey.copyOfRange(1, 33)), BigInteger(1, publicKey.copyOfRange(33, 65)))
            val key = KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point, p256))
            fun integer(value: ByteArray) = BigInteger(1, value).toByteArray().let { byteArrayOf(2, it.size.toByte()) + it }
            val r = integer(raw.copyOfRange(0, 32))
            val s = integer(raw.copyOfRange(32, 64))
            val der = byteArrayOf(0x30, (r.size + s.size).toByte()) + r + s
            return Signature.getInstance("SHA256withECDSA").run { initVerify(key); update(input); verify(der) }
        }
    }
}

/** A software stand-in for the phone's key store: the vectors' P-256 `auth_key` and X25519 `enc_key`. */
internal class VectorKeys(device: String, authSecret: ByteArray, private val authPublic: ByteArray, private val encSecret: ByteArray,
    private val encPublic: ByteArray) : MobileCustodyKeys {
    override val keyId = device
    override val approval = MobileUnlockGrantApproval()
    private val signing = CustodyVectors.privateKey(authSecret)
    var openFails = false
    /** Every call to [sign], approved or not. */
    var signCalls = 0
    var grants = 0

    fun signRaw(input: ByteArray): ByteArray =
        MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run { initSign(signing); update(input); sign() })

    override fun signRead(input: ByteArray) = signRaw(input)

    override fun publicKey(keyId: String): PublicKeyData = when (keyId) {
        this.keyId -> PublicKeyData(KeyAlg.P256, authPublic.copyOf())
        MobileCustodyKeys.ENC -> PublicKeyData(KeyAlg.X25519, encPublic.copyOf())
        else -> throw ProviderException.UnknownKey()
    }

    override fun sign(request: SignRequest): ByteArray {
        signCalls += 1
        if (request.keyId != keyId) throw ProviderException.UnknownKey()
        try { approval.consume(request) } catch (error: Exception) { throw ProviderException.Failed(error.message ?: "unapproved") }
        grants += 1
        return signRaw(request.input)
    }

    override fun x25519(keyId: String, peer: ByteArray): ByteArray = throw ProviderException.UnknownKey()

    override fun hpkeOpen(keyId: String, enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray): ByteArray {
        if (keyId != MobileCustodyKeys.ENC) throw ProviderException.UnknownKey()
        if (openFails) throw ProviderException.Failed("The key store is unavailable.")
        return try { MobileHpke.open(encSecret, enc, ct, info, aad) } catch (_: GeneralSecurityException) { throw ProviderException.OpenFailed() }
    }
}

/** The vectors' keys as the device identity behind [MobileCustodyKeyProvider]; the provider's approval gates each grant. */
internal class VectorIdentity(private val keys: VectorKeys) : MobileCustodyIdentity {
    override val deviceId = keys.keyId
    var grants = 0
    var closed = false

    override fun signUnlockGrant(request: SignRequest, approval: MobileUnlockGrantApproval): ByteArray {
        approval.consume(request)
        grants += 1
        return keys.signRaw(request.input)
    }

    override fun signCustodyRead(input: ByteArray) = keys.signRead(input)
    override fun openCustody(enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray) = keys.hpkeOpen(MobileCustodyKeys.ENC, enc, ct, info, aad)
    override fun close() { closed = true }
}

package build.agora.astation_mobile

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import android.util.Base64
import com.google.crypto.tink.subtle.X25519
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.math.BigInteger
import java.net.URI
import java.nio.channels.FileLock
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject
import org.json.JSONArray
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.StationBindingRequest
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.ProviderException
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.VerifierReportRequest
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.custodyReadLabel
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.hostUnlockedLabel
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.signedObjectInfo

internal class MobileDeviceIdentityFailure(val reason: String) : Exception("Protected device identity: $reason")

/** Capture from independently anchored native membership, never a remote challenge. */
internal class MobileVerifierReportAnchor(log: MembershipLog) {
    private val account = log.accountId()
    private val genesis = log.genesisHash()
    init { check(log) }
    fun check(log: MembershipLog) {
        if (log.frozen() != null || log.accountId() != account || log.genesisHash() != genesis) {
            throw MobileDeviceIdentityFailure("context_changed")
        }
    }
}

/** Immutable native identity. A saved key or an account login is never membership. */
internal class MobileDeviceIdentity private constructor(
    private val context: Context, private val issuer: String, private val accountId: String,
    private val scope: String, private val file: AtomicFile, private val lockFile: RandomAccessFile,
    private val fileLock: FileLock,
) : Closeable, MobileCustodyIdentity {
    private val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val authAlias = "build.agora.astation.device.auth.$scope"
    private val wrappingAlias = "build.agora.astation.device.wrap.$scope"
    private val aad = "astation-native-device-key-v1|$scope".toByteArray(Charsets.UTF_8)
    private val forgotten = MobileForgottenIdentity(file.baseFile, ::syncDirectory, ::deleteKeys)
    private var saved = byteArrayOf()
    private var closed = false
    private var uncertain = false
    private lateinit var id: String
    private lateinit var authPublic: ByteArray
    private lateinit var encryptionPublic: ByteArray

    override val deviceId: String get() = id
    val authPublicKey: ByteArray get() = authPublic.copyOf()
    val encryptionPublicKey: ByteArray get() = encryptionPublic.copyOf()

    companion object {
        /** Everything sealed per list: manager checkpoints, saved chats, credential keys, host certificates. */
        const val PREFERENCES = "mobile.home-manager.v1"
        const val RECEIPTS = "agent-receipts"

        fun open(context: Context, issuer: String, accountId: String, existingOnly: Boolean = false): MobileDeviceIdentity {
            val origin = URI(issuer)
            if (origin.scheme != "https" || origin.host.isNullOrEmpty() || origin.rawPath != "" || origin.rawQuery != null ||
                origin.rawFragment != null || origin.rawUserInfo != null || origin.toASCIIString() != issuer ||
                !Regex("[A-Za-z0-9._:-]{1,128}").matches(accountId)) throw MobileDeviceIdentityFailure("invalid_context")
            val scope = hashFields(listOf("astation-native-device-identity-v1", issuer, accountId).map { it.toByteArray(Charsets.UTF_8) })
            val directory = File(context.noBackupFilesDir, "device-identities-v1")
            if (!directory.isDirectory && !directory.mkdirs()) throw MobileDeviceIdentityFailure("storage")
            val descriptor = RandomAccessFile(File(directory, "$scope.lock"), "rw")
            try {
                val lock = descriptor.channel.tryLock() ?: throw MobileDeviceIdentityFailure("busy")
                val identity = MobileDeviceIdentity(context.applicationContext, issuer, accountId, scope,
                    AtomicFile(File(directory, "$scope.bin")), descriptor, lock)
                try { identity.initialize(existingOnly); return identity }
                catch (error: Exception) { identity.close(); throw error }
            } catch (error: Exception) { descriptor.close(); throw error }
        }
    }

    private fun requireUnlocked() {
        if (context.getSystemService(KeyguardManager::class.java).isDeviceLocked) throw MobileDeviceIdentityFailure("locked")
    }

    private fun wrappingKey(): SecretKey = keyStore.getKey(wrappingAlias, null) as? SecretKey
        ?: throw MobileDeviceIdentityFailure("missing_key")

    private fun initialize(existingOnly: Boolean) {
        requireUnlocked()
        val leftovers = forgotten.settle()
        if (file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()) saved = file.openRead().use { it.readBytesBounded() }
        else {
            if (existingOnly) throw MobileDeviceIdentityFailure("missing_identity")
            // A missing record beside existing aliases can be an interrupted or lost save. Never replace those keys,
            // unless they are a forgotten device's leftovers: generating below replaces them.
            if ((keyStore.containsAlias(authAlias) || keyStore.containsAlias(wrappingAlias)) && !leftovers)
                throw MobileDeviceIdentityFailure("incomplete_setup")
            deleteKeys()
            val authSpec = KeyGenParameterSpec.Builder(authAlias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).setDigests(KeyProperties.DIGEST_SHA256)
            val wrapSpec = KeyGenParameterSpec.Builder(wrappingAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
            if (Build.VERSION.SDK_INT >= 28) {
                authSpec.setUnlockedDeviceRequired(true)
                wrapSpec.setUnlockedDeviceRequired(true)
            }
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply { initialize(authSpec.build()) }.generateKeyPair()
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(wrapSpec.build()) }.generateKey()
            val privateX = X25519.generatePrivateKey()
            try {
                val record = JSONObject().put("v", 1).put("issuer", issuer).put("account", accountId)
                    .put("device", "astation-" + UUID.randomUUID()).put("auth", b64(actualAuthPublicKey()))
                    .put("enc", b64(X25519.publicFromPrivate(privateX))).put("private_enc", b64(privateX))
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, wrappingKey()); cipher.updateAAD(aad)
                val encrypted = cipher.iv + cipher.doFinal(record.toString().toByteArray(Charsets.UTF_8))
                val output = file.startWrite()
                try { output.write(encrypted); output.fd.sync(); file.finishWrite(output) }
                catch (error: Exception) { file.failWrite(output); throw error }
                syncDirectory()
                saved = encrypted
                if (!file.openRead().use { it.readBytesBounded() }.contentEquals(saved)) throw MobileDeviceIdentityFailure("storage")
                forgotten.clear()
            } finally { privateX.fill(0) }
        }
        val record = decryptRecord()
        if (record.getInt("v") != 1 || record.getString("issuer") != issuer || record.getString("account") != accountId ||
            !Regex("astation-[A-Za-z0-9-]{36}").matches(record.getString("device"))) throw MobileDeviceIdentityFailure("invalid_record")
        id = record.getString("device")
        authPublic = decode(record.getString("auth"), 65)
        encryptionPublic = decode(record.getString("enc"), 32)
        if (!actualAuthPublicKey().contentEquals(authPublic)) throw MobileDeviceIdentityFailure("changed_key")
        val privateX = decode(record.getString("private_enc"), 32)
        try {
            if (!X25519.publicFromPrivate(privateX).contentEquals(encryptionPublic)) throw MobileDeviceIdentityFailure("changed_key")
        } finally { privateX.fill(0) }
    }

    private fun syncDirectory() {
        val directory = Os.open(file.baseFile.parentFile!!.path, OsConstants.O_RDONLY, 0)
        try { Os.fsync(directory) } finally { Os.close(directory) }
    }

    /** A failed delete leaves keys that setup replaces; never fails the caller. */
    private fun deleteKeys() {
        for (alias in listOf(authAlias, wrappingAlias)) runCatching { keyStore.deleteEntry(alias) }
    }

    private fun actualAuthPublicKey(): ByteArray {
        val key = keyStore.getCertificate(authAlias)?.publicKey as? ECPublicKey ?: throw MobileDeviceIdentityFailure("missing_key")
        fun fixed(value: BigInteger): ByteArray = value.toByteArray().let { bytes ->
            if (bytes.size > 32) bytes.copyOfRange(bytes.size - 32, bytes.size) else ByteArray(32 - bytes.size) + bytes
        }
        return byteArrayOf(4) + fixed(key.w.affineX) + fixed(key.w.affineY)
    }

    private fun decryptRecord(): JSONObject {
        if (saved.size !in 29..65_536) throw MobileDeviceIdentityFailure("invalid_record")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, saved.copyOfRange(0, 12)))
        cipher.updateAAD(aad)
        val plaintext = cipher.doFinal(saved.copyOfRange(12, saved.size))
        try { return JSONObject(canonicalJson(MobileTokenValidator.utf8(plaintext))) }
        finally { plaintext.fill(0) }
    }

    private fun checkStorage() {
        if (closed || uncertain) throw MobileDeviceIdentityFailure("reload_required")
        try {
            requireUnlocked()
            if (!file.openRead().use { it.readBytesBounded() }.contentEquals(saved)) throw MobileDeviceIdentityFailure("changed_record")
            if (!actualAuthPublicKey().contentEquals(authPublic)) throw MobileDeviceIdentityFailure("changed_key")
        } catch (error: Exception) { uncertain = true; throw error }
    }

    fun channelSigner(now: () -> Long, foreground: () -> Boolean, confirm: suspend () -> Boolean): MobileDeviceChannelSigner =
        MobileDeviceChannelSigner(deviceId, now, foreground, confirm, ::signChannel)

    @Synchronized
    private fun signChannel(request: SignRequest): ByteArray {
        checkStorage()
        MobileDeviceChannelSigner.validate(request, deviceId)
        return sign(request.input)
    }

    /** The SDK supplies the body, inventory and process. Keystore never opens UI;
     * unavailable/locked keys fail without creating keys or asking for consent. */
    @Synchronized
    fun verifierReport(log: MembershipLog, anchor: MobileVerifierReportAnchor, challengeJSON: String, slot: String, station: String,
        wallMs: ULong, current: () -> Boolean): String {
        fun check() {
            checkStorage()
            anchor.check(log)
            val member = log.member(deviceId)
            if (!current() || member == null ||
                member.status != MemberStatusKind.ACTIVE || member.kind != "native" ||
                member.authKey.alg != KeyAlg.P256 || !member.authKey.raw.contentEquals(authPublic) ||
                member.encKey?.alg != KeyAlg.X25519 || member.encKey?.raw?.contentEquals(encryptionPublic) != true) {
                throw MobileDeviceIdentityFailure("context_changed")
            }
        }
        check()
        return VerifierReportRequest(log, challengeJSON, "member:$deviceId", slot, station, deviceId, wallMs).use { request ->
            val signature = sign(request.signRequest().input)
            check()
            request.finish(signature)
        }
    }

    private fun sign(input: ByteArray, beforeSign: () -> Unit = {}): ByteArray {
        return MobileP256Signature.fromDER(signDER(input, beforeSign))
    }

    @Synchronized
    fun signStationBinding(operation: StationBindingRequest, log: MembershipLog): String {
        checkStorage()
        val manager = requireNotNull(log.member(deviceId))
        val request = operation.signRequest()
        require(log.frozen() == null && manager.kind == "native" && manager.status == MemberStatusKind.ACTIVE &&
            "manage" in manager.roles && manager.authKey.alg == KeyAlg.P256 && manager.authKey.raw.contentEquals(authPublic) &&
            manager.encKey?.raw?.contentEquals(encryptionPublic) == true && request.keyId == deviceId &&
            request.freshConfirmation && request.purpose == SigningPurpose.STATION_BINDING && request.label == "atem-station-binding-v1")
        val signature = sign(request.input)
        checkStorage()
        return operation.finish(signature)
    }

    @Synchronized
    fun hostEntrySigner(review: MobileHostVerification.Reveal, body: String): AppKeyProvider {
        checkStorage()
        review.requireSigner(authPublic, encryptionPublic)
        review.requireHostEntry(JSONObject(body), deviceId)
        return reviewedSigner(body, SigningPurpose.HOST)
    }

    @Synchronized
    fun deviceEnrollmentSigner(invitation: MobileEnrollmentInvitation, request: String, expected: String,
        list: MembershipLog, now: HostClock): AppKeyProvider {
        checkStorage()
        val inv = invitation.value()
        invitation.validate(issuer, accountId, inv.getString("station"), now.wallMs.toLong())
        val manager = requireNotNull(list.member(deviceId))
        val stamp = MobileDeviceEnrollment.number(JSONObject(expected), "signed_at")
        require(stamp <= now.wallMs.toLong() && inv.getString("manager") == deviceId &&
            manager.authKey.raw.contentEquals(authPublicKey) && manager.encKey?.raw?.contentEquals(encryptionPublicKey) == true &&
            MobileDeviceEnrollment.addBody(invitation, request, list, stamp) == expected)
        return reviewedSigner(expected, SigningPurpose.ENROLL)
    }

    @Synchronized
    fun initialBackupSigner(body: String, log: MembershipLog, kid: String, kit: RecoveryKitHandle): AppKeyProvider {
        checkStorage()
        val fields = JSONObject(body)
        val backup = fields.getJSONObject("k_backup")
        val member = requireNotNull(log.member(deviceId))
        require(log.kBackup() == null && log.frozen() == null && member.status == MemberStatusKind.ACTIVE &&
            "manage" in member.roles && member.authKey.raw.contentEquals(authPublic) &&
            member.encKey?.raw?.contentEquals(encryptionPublic) == true && log.recoveryKey().raw.contentEquals(kit.recoveryKey().raw) &&
            fields.get("action") == "k_backup" && fields.get("signer") == deviceId && fields.get("account_id") == log.accountId() &&
            fields.get("genesis_hash") == log.genesisHash() && backup.getJSONArray("kids").let { it.length() == 1 && it.get(0) == kid } &&
            backup.getJSONObject("recovery_key").let { it.get("alg") == "ed25519" && it.get("pub") == b64(kit.recoveryKey().raw) })
        return reviewedSigner(body, SigningPurpose.KEY_BACKUP)
    }

    /**
     * A K rotation's `k_backup` naming [kids], signed by rule with no prompt (owner decision) while [log] names this phone
     * an active manager and its recovery key is the list's.
     */
    @Synchronized
    fun rotationBackupSigner(body: String, log: MembershipLog, kids: List<String>): AppKeyProvider {
        checkStorage()
        val fields = JSONObject(body)
        val backup = fields.getJSONObject("k_backup")
        val named = backup.getJSONArray("kids").let { array -> (0 until array.length()).map { array.get(it) } }
        requireManager(log)
        require(kids.isNotEmpty() && log.kBackup() != null && fields.get("action") == "k_backup" && fields.get("signer") == deviceId &&
            fields.get("account_id") == log.accountId() && fields.get("genesis_hash") == log.genesisHash() && named == kids &&
            backup.getJSONObject("recovery_key").let { it.get("alg") == "ed25519" && it.get("pub") == b64(log.recoveryKey().raw) })
        return reviewedSigner(body, SigningPurpose.KEY_BACKUP)
    }

    /** [deviceCheck] is the device check an entry that waits for it must pass again as it is signed. */
    @Synchronized
    fun memberDecisionSigner(review: MobileMemberReview, allow: Boolean, stamp: ULong, log: MembershipLog,
        expected: String, deviceCheck: (() -> Unit)? = null, beforeSign: () -> Unit): AppKeyProvider {
        checkStorage()
        val member = requireNotNull(log.member(deviceId))
        require(review.body(log, deviceId, allow, stamp) == expected && member.authKey.raw.contentEquals(authPublicKey) &&
            member.encKey?.raw?.contentEquals(encryptionPublicKey) == true)
        val required = uniffi.atem_client_ffi.membershipRequiredVersion(expected)
        require((required == null) == (deviceCheck == null))
        return reviewedSigner(expected, review.purpose) {
            deviceCheck?.invoke()
            beforeSign()
        }
    }

    private fun reviewedSigner(body: String, purpose: SigningPurpose, beforeSign: () -> Unit = {}): AppKeyProvider {
        val envelope = JSONObject().put("body", JSONObject(body)).put("sig", b64(ByteArray(64)))
        val info = signedObjectInfo(envelope.toString())
        val signature = sign(info.signingInput, beforeSign)
        val publicKey = PublicKeyData(KeyAlg.P256, authPublicKey)
        return object : AppKeyProvider {
            override fun publicKey(keyId: String): PublicKeyData {
                if (keyId != deviceId) throw ProviderException.UnknownKey()
                return publicKey
            }
            override fun sign(request: SignRequest): ByteArray {
                if (request.keyId != deviceId || request.purpose != purpose || !request.freshConfirmation ||
                    request.bodyJson != info.bodyJcs || !request.input.contentEquals(info.signingInput))
                    throw ProviderException.Cancelled("review changed")
                return signature.copyOf()
            }
            override fun x25519(keyId: String, peer: ByteArray): ByteArray = throw ProviderException.UnknownKey()
            override fun hpkeOpen(keyId: String, enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray): ByteArray =
                throw ProviderException.UnknownKey()
        }
    }

    @Synchronized
    fun hostCertificate(review: MobileHostVerification.Reveal, log: MembershipLog, epoch: Long,
        state: KeySignedState?, grants: List<KeyGrantWire>): JSONObject {
        checkStorage()
        review.requireSigner(authPublic, encryptionPublic)
        return review.certificate(log, deviceId, epoch, state, grants, ::sign).also { checkStorage() }
    }

    private fun signDER(input: ByteArray, beforeSign: () -> Unit = {}): ByteArray {
        val privateKey = keyStore.getKey(authAlias, null) as? PrivateKey ?: throw MobileDeviceIdentityFailure("missing_key")
        return Signature.getInstance("SHA256withECDSA").run {
            initSign(privateKey)
            update(input)
            beforeSign()
            sign()
        }
    }

    fun promptJournal(station: String, log: MembershipLog, host: String, trust: Long, locked: () -> Boolean): MobilePromptJournal {
        checkStorage()
        require(log.host(host)?.hostTrustGen == trust.toULong())
        val fields = listOf("astation-phone-prompts-v1", scope, deviceId, station, log.accountId(), log.genesisHash(), host, trust.toString())
        return MobilePromptJournal.open(File(context.noBackupFilesDir, RECEIPTS),
            hashFields(fields.map { it.toByteArray(Charsets.UTF_8) }), wrappingKey(), locked)
    }

    private fun lastChatSlot(station: String, genesis: String) =
        hashFields(listOf("astation-phone-last-chat-v1", scope, deviceId, station, genesis).map { it.toByteArray() })

    fun recentChats(station: String, genesis: String): List<MobileRecentChat> {
        val data = checkpoint(lastChatSlot(station, genesis), null) ?: return emptyList()
        if (data.length() == 0) return emptyList()
        val rows = data.getJSONArray("chats")
        require(rows.length() <= MobileRecentChat.limit)
        return List(rows.length()) { MobileRecentChat.read(rows.getJSONObject(it)) }.also { chats ->
            require(chats.distinctBy { it.target }.size == chats.size)
        }
    }

    fun saveRecentChats(station: String, genesis: String, chats: List<MobileRecentChat>) {
        require(chats.size <= MobileRecentChat.limit)
        checkpoint(lastChatSlot(station, genesis), JSONObject().put("chats", JSONArray(chats.map { it.json() })))
    }

    // The identity file lock serializes processes. Bind the separate manager
    // checkpoint to this account, device key and selected Station.
    private fun homeSlot(station: String): String {
        val contextBytes = listOf("astation-phone-manager-v1", scope, deviceId, station).map { it.toByteArray(Charsets.UTF_8) }
        return hashFields(contextBytes)
    }

    @Synchronized
    fun discardJoinRequest(station: String, request: String) {
        val state = requireNotNull(homeCheckpoint(station))
        require(state.has("join_invitation") && state.get("join_request") == request)
        removeHomeCheckpoint(station)
    }

    /** The setup that made [entry], a first entry the Station refused for good. This device's keys stay. */
    @Synchronized
    fun discardFirstManager(station: String, entry: String) {
        val state = requireNotNull(homeCheckpoint(station))
        require(!state.getBoolean("committed") && !state.getBoolean("kit_saved") && state.get("entry") == entry)
        removeHomeCheckpoint(station)
    }

    private fun removeHomeCheckpoint(station: String) {
        val storage = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val slot = homeSlot(station)
        if (!storage.edit().remove(slot).commit() || storage.contains(slot)) {
            uncertain = true
            throw MobileDeviceIdentityFailure("storage")
        }
    }

    @Synchronized
    fun homeCheckpoint(station: String, next: JSONObject? = null): JSONObject? = checkpoint(homeSlot(station), next)

    /**
     * Where this device keeps its credential keys for [genesis]'s account: sealed as the manager checkpoint is, in a
     * slot of their own. Bytes that aren't a saved keystore read as an unreadable one.
     */
    fun credentialKeystore(genesis: String): MobileCredentialKeystoreStorage {
        require(MobileDeviceEnrollment.hash(genesis))
        val slot = hashFields(listOf("astation-phone-credential-keys-v1", scope, deviceId, genesis).map { it.toByteArray() })
        return object : MobileCredentialKeystoreStorage {
            private var held: ByteArray? = null

            override fun read(): ByteArray? = synchronized(this@MobileDeviceIdentity) {
                checkpoint(slot, null)?.let { MobileCredentialWire.base64(it.opt("keystore")) ?: ByteArray(0) }.also { held = it }
            }

            override fun write(data: ByteArray) {
                synchronized(this@MobileDeviceIdentity) {
                    // The client saves after every read, and each save rewrites the whole preferences file.
                    if (held?.contentEquals(data) == true) return
                    // Plain JSON: many scopes with an unconfirmed commit pass the canonical form's 1 MiB limit.
                    checkpoint(slot, JSONObject().put("keystore", MobileCredentialWire.text(data)), JSONObject::toString)
                    held = data
                }
            }
        }
    }

    /**
     * Where this device keeps the certificates of the hosts it paired in [genesis]'s account: sealed as the manager
     * checkpoint is, in a slot of their own.
     */
    fun hostCertificates(genesis: String): MobileHostCertificates {
        require(MobileDeviceEnrollment.hash(genesis))
        val slot = hashFields(listOf("astation-phone-host-certificates-v1", scope, deviceId, genesis).map { it.toByteArray() })
        return MobileHostCertificates({ synchronized(this) { checkpoint(slot, null) } }, { synchronized(this) { checkpoint(slot, it) } })
    }

    private fun checkpoint(slot: String, next: JSONObject?, text: (JSONObject) -> String = { canonicalJson(it.toString()) }): JSONObject? {
        checkStorage()
        val storage = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        if (next != null) {
            cipher.init(Cipher.ENCRYPT_MODE, wrappingKey())
            cipher.updateAAD(slot.toByteArray(Charsets.UTF_8))
            val plain = text(next).toByteArray(Charsets.UTF_8)
            try {
                val encrypted = b64(cipher.iv + cipher.doFinal(plain))
                if (!storage.edit().putString(slot, encrypted).commit() || storage.getString(slot, null) != encrypted) {
                    uncertain = true
                    throw MobileDeviceIdentityFailure("storage")
                }
            } finally { plain.fill(0) }
            return next
        }
        val encrypted = storage.getString(slot, null) ?: return null
        val bytes = Base64.decode(encrypted, Base64.URL_SAFE or Base64.NO_WRAP)
        require(bytes.size > 28)
        cipher.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(slot.toByteArray(Charsets.UTF_8))
        val plain = cipher.doFinal(bytes, 12, bytes.size - 12)
        try { return JSONObject(MobileTokenValidator.utf8(plain)) } finally { plain.fill(0) }
    }

    /** A custody copy sealed to this device's `enc` key. A seal that doesn't open is `OpenFailed`: the core judges the object. */
    @Synchronized
    override fun openCustody(enc: ByteArray, ct: ByteArray, info: ByteArray, aad: ByteArray): ByteArray {
        if (enc.size != 32 || ct.size !in 16..262_144 || info.size > 65_536 || aad.size > 65_536) throw ProviderException.OpenFailed()
        return withEncryptionKey { privateX ->
            try { MobileHpke.open(privateX, enc, ct, info, aad) }
            catch (_: java.security.GeneralSecurityException) { throw ProviderException.OpenFailed() }
        }
    }

    @Synchronized
    override fun custodyBridgeKey(station: String, host: String, copy: String): ByteArray? =
        homeCheckpoint(station)?.let { MobileCustodyBridgeKeys.key(it, host, copy) }

    /** The routine signature of a custody read, or of the report that a host accepted an unlock (`astation-custody-read-v1`
     * and `astation-host-unlocked-v1` inputs only). */
    @Synchronized
    override fun signCustodyRead(input: ByteArray): ByteArray {
        if (input.size > 4096 || listOf(custodyReadLabel(), hostUnlockedLabel()).none { labelled(input, it) })
            throw MobileDeviceIdentityFailure("invalid_input")
        checkStorage()
        return sign(input)
    }

    /** The routine signature of a memory, skill or vault call (`astation-rows-request-v1` inputs only). */
    @Synchronized
    fun signRowsRequest(input: ByteArray): ByteArray {
        if (!MobileRowsRequest.isInput(input)) throw MobileDeviceIdentityFailure("invalid_input")
        checkStorage()
        return sign(input)
    }

    /** An unlock grant the owner approved in its prompt: the approval names this exact request and is spent here. */
    @Synchronized
    override fun signUnlockGrant(request: SignRequest, approval: MobileUnlockGrantApproval): ByteArray {
        approval.consume(request)
        checkStorage()
        return sign(request.input)
    }

    private fun requireManager(log: MembershipLog) {
        val member = log.member(deviceId)
        if (log.frozen() != null || member == null || member.kind != "native" || member.status != MemberStatusKind.ACTIVE ||
            "manage" !in member.roles || member.authKey.alg != KeyAlg.P256 || !member.authKey.raw.contentEquals(authPublic) ||
            member.encKey?.alg != KeyAlg.X25519 || member.encKey?.raw?.contentEquals(encryptionPublic) != true)
            throw MobileDeviceIdentityFailure("context_changed")
    }

    /** The X25519 secret a manager request's code opening derives from, only while this device is a current manager. */
    @Synchronized
    fun managerOpeningSecret(peer: ByteArray, log: MembershipLog): ByteArray {
        checkStorage()
        requireManager(log)
        return sharedSecret(peer)
    }

    /** A manager request decision the owner just confirmed in the reviewer. */
    @Synchronized
    fun signManagerDecision(decision: MobileManagerDecision, log: MembershipLog): ByteArray {
        checkStorage()
        requireManager(log)
        if (decision.manager != deviceId) throw MobileDeviceIdentityFailure("context_changed")
        return sign(decision.signingInput)
    }

    /** This device's answer to a manager offer, while the list names it an active member that doesn't manage. */
    @Synchronized
    fun signManagerOfferAnswer(answer: MobileManagerOfferDraft, log: MembershipLog): ByteArray {
        checkStorage()
        val member = log.member(deviceId)
        if (answer.signer != deviceId || log.frozen() != null || member == null || member.kind != "native" ||
            member.status != MemberStatusKind.ACTIVE || "manage" in member.roles || member.authKey.alg != KeyAlg.P256 ||
            !member.authKey.raw.contentEquals(authPublic) || member.encKey?.raw?.contentEquals(encryptionPublic) != true)
            throw MobileDeviceIdentityFailure("context_changed")
        return sign(answer.signingInput)
    }

    /** An offer of manager access this device makes as a current manager of [log], after the owner confirmed it. */
    @Synchronized
    fun signManagerOffer(body: MobileManagerOfferBody, log: MembershipLog): String {
        checkStorage()
        requireManager(log)
        if (body.manager != deviceId) throw MobileDeviceIdentityFailure("context_changed")
        return MobileManagerCoding.text(MobileManagerRequest.normalize(sign(body.signingInput)))
    }

    /** This manager's withdrawal of its own offer; nothing else is signed here. */
    @Synchronized
    fun signManagerOfferWithdrawal(cancel: MobileManagerOfferDecision, log: MembershipLog): ByteArray {
        checkStorage()
        requireManager(log)
        if (cancel.signer != deviceId || cancel.action != "cancel") throw MobileDeviceIdentityFailure("context_changed")
        return sign(cancel.signingInput)
    }

    /** The routine signature of a manager presence or seen report (only those inputs); neither can decide a request. */
    @Synchronized
    fun signManagerReport(input: ByteArray): ByteArray {
        if (!MobileManagerReports.isReportInput(input)) throw MobileDeviceIdentityFailure("invalid_input")
        checkStorage()
        return sign(input)
    }

    /** K rotation v2's signer: routine, never prompts (owner decision), its own statements only. */
    fun keySigner(): MobileKeySigner = MobileKeySigner(deviceId, primitive = ::signKeyStatement)

    /** The routine signature of this device's own v2 state or grant ([MobileKeySigner.validate]). */
    @Synchronized
    fun signKeyStatement(request: SignRequest): ByteArray {
        MobileKeySigner.validate(request, deviceId, deviceId)
        checkStorage()
        return sign(request.input)
    }

    /** This device's own manager request, while [log] names it an active native member with these keys and no `manage`. */
    @Synchronized
    fun signManagerAccessRequest(body: MobileManagerRequestBody, log: MembershipLog): String {
        checkStorage()
        val member = log.member(deviceId)
        if (body.target != deviceId || log.frozen() != null || !MobileMemberStatus.active(member, authPublic, encryptionPublic) ||
            member == null || "manage" in member.roles || member.authKey.alg != KeyAlg.P256) throw MobileDeviceIdentityFailure("context_changed")
        return MobileManagerCoding.text(sign(body.signingInput))
    }

    /** This device withdraws its own manager request. */
    @Synchronized
    fun cancelManagerAccess(request: MobileManagerEnvelope): MobileManagerSignedDecision {
        checkStorage()
        if (request.body.target != deviceId) throw MobileDeviceIdentityFailure("context_changed")
        val unsigned = MobileManagerSignedDecision(request.digest, deviceId, "cancel", null, "")
        val input = MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, unsigned.body())
        return unsigned.copy(sig = MobileManagerCoding.text(sign(input)))
    }

    /** A sealed manager handoff (`astation-manager-handoff-v2` inputs only), by this device as a current manager. */
    @Synchronized
    fun signManagerHandoff(input: ByteArray, log: MembershipLog): ByteArray {
        if (!MobileManagerHandoff.isSigningInput(input)) throw MobileDeviceIdentityFailure("invalid_input")
        checkStorage()
        requireManager(log)
        return sign(input)
    }

    /**
     * Signs this manager's credential statements ([MobileCredentialSigner]): a write's after [confirm] shows its
     * summary in the owner's device check, a routine commit's with none while [inFront].
     */
    fun credentialSigner(log: MembershipLog, inFront: () -> Boolean, confirm: suspend (String) -> Boolean): MobileCredentialSigner =
        MobileCredentialSigner(deviceId, inFront, confirm) { signCredentialStatement(it, log) }

    @Synchronized
    private fun signCredentialStatement(request: SignRequest, log: MembershipLog): ByteArray {
        MobileCredentialSigner.validate(request, deviceId)
        checkStorage()
        requireManager(log)
        return sign(request.input)
    }

    /** The next statement of a host's lock, as the shared core built it. [confirmed]: the owner just confirmed it; without
     * that only one the core calls routine is signed. */
    @Synchronized
    fun signHostLock(request: SignRequest, log: MembershipLog, confirmed: Boolean): ByteArray {
        MobileCredentialSigner.validateHostLock(request, deviceId, confirmed)
        checkStorage()
        requireManager(log)
        return sign(request.input)
    }

    /** A shell command for a host, or the switch that allows them, as the shared core built it. [confirmed]: the owner just
     * confirmed this one. */
    @Synchronized
    fun signCommand(request: SignRequest, confirmed: Boolean): ByteArray {
        MobileCredentialSigner.validateCommand(request, deviceId, confirmed)
        checkStorage()
        return sign(request.input)
    }

    private fun labelled(input: ByteArray, name: String): Boolean {
        val label = name.toByteArray(Charsets.UTF_8)
        val prefix = java.nio.ByteBuffer.allocate(4).putInt(label.size).array() + label
        return input.size >= prefix.size && input.copyOf(prefix.size).contentEquals(prefix)
    }

    @Synchronized
    fun stationRoomProof(challenge: String): String {
        require(MobileDeviceEnrollment.hash(challenge))
        checkStorage()
        val input = "station-relay-auth-v1\n$challenge\n$deviceId".toByteArray(Charsets.UTF_8)
        val proof = signDER(input)
        checkStorage()
        return proof.joinToString("") { "%02x".format(it) }
    }

    /** Construct the single owner-reviewed manager entry here; callers cannot supply arbitrary signing bytes. */
    private fun firstManagerBody(dataAccount: String, signedAt: Long, recoveryKey: ByteArray): String {
        fun key(alg: String, bytes: ByteArray) = JSONObject().put("alg", alg).put("pub", b64(bytes))
        val member = JSONObject().put("device_id", deviceId).put("kind", "native")
            .put("roles", JSONArray(listOf("control", "manage", "view")))
            .put("auth_key", key("p256", authPublicKey)).put("enc_key", key("x25519", encryptionPublicKey))
        val body = JSONObject().put("type", "atem-membership-entry").put("v", 1).put("account_id", dataAccount)
            .put("seq", 1).put("prev_hash", "0".repeat(64)).put("action", "genesis").put("signer", deviceId)
            .put("signed_at", signedAt).put("member", member).put("recovery_key", key("ed25519", recoveryKey))
        return canonicalJson(body.toString())
    }

    @Synchronized
    private fun firstManagerCheckpoint(station: String, dataAccount: String, now: HostClock): JSONObject {
        require(MobileDeviceEnrollment.id(dataAccount))
        val savedDraft = homeCheckpoint(station)
        if (savedDraft != null) {
            require(savedDraft.getString("account") == dataAccount && !savedDraft.has("restore_kit") &&
                !savedDraft.has("join_invitation") && !savedDraft.optBoolean("joined"))
            if (savedDraft.has("entry")) {
                require(!savedDraft.has("genesis_body"))
                return savedDraft
            }
            require(savedDraft.keys().asSequence().toSet() == setOf("account", "genesis_body", "secret", "committed", "kit_saved") &&
                !savedDraft.getBoolean("committed") && !savedDraft.getBoolean("kit_saved"))
        }
        val secret = if (savedDraft == null) ByteArray(32).also { SecureRandom().nextBytes(it) }
            else decode(savedDraft.getString("secret"), 32)
        try {
            val recoveryKey = RecoveryKitHandle.make(secret, dataAccount, "0".repeat(64)).use { it.recoveryKey() }
            val savedBody = savedDraft?.getString("genesis_body")
            val signedAt = savedBody?.let { MobileTokenValidator.integer(JSONObject(it), "signed_at") } ?: now.wallMs.toLong()
            val body = firstManagerBody(dataAccount, signedAt, recoveryKey.raw)
            if (savedDraft != null) {
                require(savedBody == body)
                return savedDraft
            }
            val draft = JSONObject().put("account", dataAccount).put("genesis_body", body).put("secret", b64(secret))
                .put("committed", false).put("kit_saved", false)
            homeCheckpoint(station, draft)
            return draft
        } finally { secret.fill(0) }
    }

    suspend fun firstManagerGenesis(station: String, dataAccount: String, now: () -> HostClock,
        current: () -> Boolean, confirm: suspend () -> Boolean): JSONObject {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        val state = firstManagerCheckpoint(station, dataAccount, now())
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        return synchronized(this) {
            check()
            val saved = requireNotNull(homeCheckpoint(station))
            if (canonicalJson(saved.toString()) != canonicalJson(state.toString()))
                throw MobileDeviceIdentityFailure("context_changed")
            if (saved.has("entry")) return@synchronized saved
            val body = JSONObject(saved.getString("genesis_body"))
            val envelope = JSONObject().put("body", body).put("sig", b64(ByteArray(64)))
            val review = signedObjectInfo(envelope.toString())
            val entry = canonicalJson(envelope.put("sig", b64(sign(review.signingInput, ::check))).toString())
            MembershipLog.verify(dataAccount, requireNotNull(review.entryHash), listOf(entry), now()).use { log ->
                require(log.head().seq == 1uL && b64(log.recoveryKey().raw) == body.getJSONObject("recovery_key").getString("pub"))
            }
            saved.remove("genesis_body")
            saved.put("entry", entry)
            homeCheckpoint(station, saved)
            saved
        }
    }

    suspend fun enrollmentRequest(invitation: MobileEnrollmentInvitation, station: String, name: String,
        now: () -> Long, current: () -> Boolean, confirm: suspend () -> Boolean, persist: (String) -> Unit): String {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            invitation.validate(issuer, accountId, station, now())
            synchronized(this) { checkStorage() }
        }
        check()
        if (!confirm()) throw MobileDeviceIdentityFailure("owner_denied")
        check()
        val request = synchronized(this) {
            check()
            MobileDeviceEnrollment.request(invitation, deviceId, authPublicKey, encryptionPublicKey, name, now(), ::sign)
        }
        persist(request)
        check()
        return request
    }

    @Synchronized
    fun acceptEnrollment(handoff: String, invitation: MobileEnrollmentInvitation, request: String, station: String,
        log: uniffi.atem_client_ffi.MembershipLog, now: uniffi.atem_client_ffi.HostClock,
        persist: (ByteArray) -> Unit): List<uniffi.atem_client_ffi.AccountKey> {
        checkStorage()
        invitation.validate(issuer, accountId, station, now.wallMs.toLong())
        return MobileDeviceEnrollment.accept(handoff, invitation, request, deviceId, authPublicKey, encryptionPublicKey,
            log, now, ::open, persist)
    }

    @Synchronized
    fun sharedSecret(peer: ByteArray): ByteArray = withEncryptionKey { privateX ->
        if (peer.size != 32) throw MobileDeviceIdentityFailure("invalid_peer")
        X25519.computeSharedSecret(privateX, peer)
    }

    @Synchronized
    fun open(enc: ByteArray, ciphertext: ByteArray, info: ByteArray, aad: ByteArray): ByteArray = withEncryptionKey { privateX ->
        MobileHpke.open(privateX, enc, ciphertext, info, aad)
    }

    private fun <T> withEncryptionKey(operation: (ByteArray) -> T): T {
        checkStorage()
        val privateX = decode(decryptRecord().getString("private_enc"), 32)
        try { return operation(privateX) }
        finally { privateX.fill(0) }
    }

    /**
     * Once the verified list removed this device, drop its record and keys so the next setup creates a new device:
     * ids are never reused. See `MobileForgottenIdentity` for the order and how an interrupted forget finishes.
     */
    @Synchronized
    fun forget() {
        checkStorage()
        uncertain = true
        forgotten.forget(saved)
    }

    @Synchronized
    override fun close() {
        if (!closed) {
            closed = true
            saved.fill(0)
            try { fileLock.release() } finally { lockFile.close() }
        }
    }

    private fun java.io.InputStream.readBytesBounded(): ByteArray {
        val output = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(4096)
        while (true) {
            val count = read(buffer)
            if (count < 0) return output.toByteArray()
            if (output.size() + count > 65_536) throw MobileDeviceIdentityFailure("invalid_record")
            output.write(buffer, 0, count)
        }
    }

    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
    private fun decode(value: String, count: Int): ByteArray {
        val result = Base64.decode(value, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        if (result.size != count || b64(result) != value) throw MobileDeviceIdentityFailure("invalid_record")
        return result
    }
}

package build.agora.astation_mobile

import android.content.Context
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.X25519
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredDevice
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredFloor
import uniffi.atem_client_ffi.CredGrant
import uniffi.atem_client_ffi.CredGrantType
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveGroup
import uniffi.atem_client_ffi.CredManifest
import uniffi.atem_client_ffi.CredManifestEntry
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredReadInput
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredRow
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredStatement
import uniffi.atem_client_ffi.CredStatementKind
import uniffi.atem_client_ffi.CredTextBinding
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.credCheckRead
import uniffi.atem_client_ffi.credContentParse
import uniffi.atem_client_ffi.credCtHash
import uniffi.atem_client_ffi.credGrantInfo
import uniffi.atem_client_ffi.credNameHmac
import uniffi.atem_client_ffi.credNamesEntry
import uniffi.atem_client_ffi.credOpenValue
import uniffi.atem_client_ffi.credScopeHmac
import uniffi.atem_client_ffi.credStatementEncode
import uniffi.atem_client_ffi.credStatementHash
import uniffi.atem_client_ffi.credStatementParse
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.uniffiEnsureInitialized
import uniffi.atem_client_ffi.verifyCredGrantAnyDevice
import uniffi.atem_client_ffi.verifyCredStatement

/**
 * The credentials custodian through the packaged core, against the core's credential vectors (credentials-v1.json
 * and its device list: account acct-1 whose P-256 manager mgr-1 signs, and dev-1 the current host) and an in-memory
 * Station with the relay's commit rules. As native-remote's RemoteCredentialCustodianTests and its test support; the
 * cases that need no core run on the JVM, in MobileCredentialCustodianTest.
 */
@RunWith(AndroidJUnit4::class)
class MobileCredentialCustodianDeviceTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().context
    private val dialf = "github.com/agora-build/dialf"
    private val groupId = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val openRouter = "OpenRouter:work"
    private val global = MobileCredentialScope.global
    private val repo = MobileCredentialScope.repo(dialf)
    /** dev-1 in the vectors' group, which holds the vectors' repo. */
    private val groupView = CredListView(listOf("dev-1"), listOf(CredLiveGroup(groupId, listOf("dev-1"), listOf(dialf))))

    private lateinit var vectors: JSONObject
    private lateinit var account: String
    private lateinit var genesis: String
    private lateinit var now: HostClock
    private lateinit var log: MembershipLog
    private lateinit var devicePub: ByteArray
    private lateinit var deviceSecret: ByteArray

    @Before fun setUp() {
        uniffiEnsureInitialized()
        vectors = load("credentials-v1.json")
        val list = load("credentials-device-list-v1.json")
        val clock = list.getJSONObject("now")
        now = HostClock(clock.getLong("wall_ms").toULong(), clock.getLong("mono_ms").toULong(), clock.getString("boot_id"))
        account = list.getString("account_id")
        genesis = list.getString("genesis_hash")
        log = MembershipLog.verify(account, genesis, list.getJSONArray("entries").let { entries ->
            (0 until entries.length()).map { CustodyVectors.json(entries.get(it)) }
        }, now)
        devicePub = CustodyVectors.hex(vectors.getJSONObject("derived").getString("device_pub"))
        deviceSecret = CustodyVectors.hex(vectors.getJSONObject("inputs").getString("device_x25519_secret"))
    }

    private fun load(name: String) = context.assets.open(name).bufferedReader().use { JSONObject(it.readText()) }

    private fun objects(array: JSONArray) = (0 until array.length()).map(array::getJSONObject)

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    // The vectors' keys

    /** A device's signing secret, from the vectors' device list. */
    private fun secret(device: String): ByteArray = CustodyVectors.hex(objects(vectors.getJSONObject("inputs").getJSONArray("device_list"))
        .single { it.getString("device_id") == device }.getString("secret"))

    private fun signRaw(input: ByteArray, secret: ByteArray = secret("mgr-1")): ByteArray = signRaw(input, CustodyVectors.privateKey(secret))

    private fun signRaw(input: ByteArray, key: PrivateKey): ByteArray = MobileP256Signature.fromDER(
        Signature.getInstance("SHA256withECDSA").run { initSign(key); update(input); sign() })

    /** One more current P-256 manager, added by mgr-1: its signing key. */
    private fun addManager(device: String): PrivateKey {
        val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        fun fixed(value: BigInteger) = value.toByteArray().let {
            if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
        }
        val auth = (pair.public as ECPublicKey).w.let { byteArrayOf(4) + fixed(it.affineX) + fixed(it.affineY) }
        val enc = X25519.publicFromPrivate(X25519.generatePrivateKey())
        append(JSONObject().put("action", "add").put("member", JSONObject().put("device_id", device).put("kind", "native")
            .put("roles", JSONArray(listOf("control", "manage", "view")))
            .put("auth_key", JSONObject().put("alg", "p256").put("pub", MobileManagerCoding.text(auth)))
            .put("enc_key", JSONObject().put("alg", "x25519").put("pub", MobileManagerCoding.text(enc)))))
        return pair.private
    }

    /** One more entry of the device list, signed by mgr-1. How many come before it. */
    private fun append(action: JSONObject): Int {
        val body = log.draftEntry("mgr-1", now.wallMs, action.toString())
        fun entry(signature: ByteArray) = """{"body":$body,"sig":"${MobileManagerCoding.text(signature)}"}"""
        val input = signedObjectInfo(entry(ByteArray(64))).signingInput
        assertEquals(1uL, log.extend(listOf(entry(signRaw(input))), now).appended)
        return log.entries().size - 1
    }

    /** One more current host, added by mgr-1: its device secret. */
    private fun addHost(host: String): ByteArray {
        append(JSONObject().put("action", "add_host").put("host", JSONObject().put("host_id", host).put("host_trust_gen", 1)
            .put("host_key", JSONObject().put("alg", "ed25519").put("pub", MobileManagerCoding.text(Ed25519Sign.KeyPair.newKeyPair().publicKey)))))
        return X25519.generatePrivateKey()
    }

    /** A vector's scope, `{"scope": kind, "id": id}`. */
    private fun scope(value: Any): CredScope = (value as JSONObject).let {
        val kind = it.getString("scope")
        checkNotNull(MobileCredentialScope.of(if (kind == "group") "group" else kind, if (it.isNull("id")) null else it.getString("id")))
    }

    /** A vector's content, read by the core as the sealed JSON it is. */
    private fun content(value: Any): CredContent = credContentParse(JSONObject(value.toString()).put("v", 1).toString())

    private fun number(value: Long): ByteArray = ByteBuffer.allocate(8).putLong(value).array()

    /** The fields of `enc(fields)`. */
    private fun fields(bytes: ByteArray): List<ByteArray> = ByteBuffer.wrap(bytes).let { buffer ->
        generateSequence { if (buffer.hasRemaining()) ByteArray(buffer.int).also { buffer.get(it) } else null }.toList()
    }

    /** A host's `atem-device-verified-v1` as a manager makes it at `atem pair verify` (dev-1's by default). */
    private fun certificate(device: String = "dev-1", devicePub: ByteArray = this.devicePub, channel: ByteArray? = null,
        trustGen: ULong? = null, nonceS: ByteArray = ByteArray(32) { 0x5e }, signer: ByteArray = secret("mgr-1"),
        account: String = this.account): MobileCredentialCertificate {
        val host = checkNotNull(log.host(device) ?: log.host("dev-1"))
        val key = channel ?: host.hostKey.raw
        val nonceA = ByteArray(32) { 0xa1.toByte() }
        val signing = ByteArray(32) { 0x71 }
        val unlock = ByteArray(32) { 0x72 }
        fun digest(vararg fields: ByteArray) = MobileManagerCoding.sha256(MobileManagerCoding.enc(fields.toList()))
        val commitment = digest("atem-verify-commit-v1".toByteArray(), devicePub, signing, unlock, key, nonceA)
        val transcript = digest("atem-verify-transcript-v1".toByteArray(), commitment, nonceA, nonceS)
        val statement = MobileManagerCoding.enc(listOf("atem-device-verified-v1".toByteArray(), account.toByteArray(), number(1),
            device.toByteArray(), devicePub, signing, unlock, transcript, number(3)))
        return MobileCredentialCertificate(trustGen ?: host.hostTrustGen, MobileCredentialSigned(statement, signRaw(statement, signer)), key,
            nonceA, ByteArray(32) { 0x5e })
    }

    /** Signs as mgr-1, or with [key]. [summaries] are the owner's confirmations; [routine] counts the statements signed with none. */
    private inner class Signer(val keyId: String = "mgr-1-key", private val key: PrivateKey? = null) : MobileCredentialSigning {
        private fun signature(input: ByteArray) = key?.let { signRaw(input, it) } ?: signRaw(input)

        val summaries = mutableListOf<MobileCredentialSummary>()
        var signed = 0
        var routine = 0
        /** The owner declines. */
        var cancel = false

        override suspend fun sign(requests: List<SignRequest>, summary: MobileCredentialSummary): List<ByteArray> {
            summaries += summary
            if (cancel) throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
            return requests.map { ask ->
                check(ask.purpose == SigningPurpose.CREDENTIALS && ask.freshConfirmation && ask.keyId == keyId && ask.bodyJson == null)
                signed += 1
                signature(ask.input)
            }
        }

        override suspend fun signRoutine(requests: List<SignRequest>): List<ByteArray> = requests.map { ask ->
            check(ask.purpose == SigningPurpose.CREDENTIALS_ROUTINE && !ask.freshConfirmation && ask.keyId == keyId && ask.bodyJson == null)
            routine += 1
            signature(ask.input)
        }
    }

    /** The keys a custodian draws, in order (a kid's 4 bytes, then its key's 32). */
    private class KeyFeed {
        private val queue = ArrayDeque<ByteArray>()

        fun push(key: JSONObject) {
            queue += CustodyVectors.hex(key.getString("kid"))
            queue += CustodyVectors.hex(key.getString("key"))
        }

        fun next(count: Int): ByteArray = queue.removeFirstOrNull()?.takeIf { it.size == count } ?: error("an unexpected key draw")
    }

    private class Storage : MobileCredentialKeystoreStorage {
        var data: ByteArray? = null

        override fun read() = data
        override fun write(data: ByteArray) { this.data = data }

        fun keystore(): MobileCredentialKeystore = checkNotNull(MobileCredentialKeystore.decode(checkNotNull(data)))
    }

    private class HostReadFailure(val code: String?) : Exception(code)

    /**
     * The Station's manager and host routes in memory, with the relay's commit rules (manager.rs `check_commit`): a
     * compare-and-swap on the directory, rising counters, each manifest its pin, each row its entry, grants only to
     * certified devices.
     */
    private inner class Station : MobileCredentialStation {
        inner class Grant(val grant: CredGrant, val signed: MobileCredentialSigned, val encapped: ByteArray, val ciphertext: ByteArray)

        inner class Held(val directory: MobileCredentialSigned?, val manifests: Map<String, MobileCredentialSigned>,
            val rows: Map<String, Map<String, MobileCredentialRowWire>>)

        var directory: MobileCredentialSigned? = null
        var manifests = mapOf<String, MobileCredentialSigned>()
        var rows = mapOf<String, Map<String, MobileCredentialRowWire>>()
        val grants = mutableListOf<Grant>()
        val certificates = mutableMapOf<String, MobileCredentialCertificate>()
        val fetchLog = mutableListOf<MobileCredentialFetch>()
        val commitBodies = mutableListOf<ByteArray>()
        /** How often grants were sent by themselves, outside a commit. */
        var grantUploads = 0
        /** The next commit's answer is lost: after it is applied, or (false) before. */
        var loseApplied: Boolean? = null
        /** Runs as a commit arrives, before it is weighed (another write landing first, say). */
        var beforeCommit: (() -> Unit)? = null
        /** Runs as rows are asked for, before they are read. */
        var beforeRows: (() -> Unit)? = null

        var held: Held
            get() = Held(directory, manifests, rows)
            set(value) {
                directory = value.directory
                manifests = value.manifests
                rows = value.rows
            }

        val directoryStatement: CredDirectory? get() = directory?.let(::directoryOf)

        private fun failure(reason: String, status: Int? = null, detail: String = "") = MobileCredentialStationFailure(reason, status, detail)
        private fun conflict(detail: String) = failure(MobileCredentialStationFailure.CONFLICT, detail = detail)
        private fun invalid(detail: String) = failure(MobileCredentialStationFailure.REFUSED, 400, detail)

        private fun hash(signed: MobileCredentialSigned) = credStatementHash(signed.statement)

        private fun directoryOf(signed: MobileCredentialSigned) =
            (credStatementParse(CredStatementKind.DIRECTORY, signed.statement) as CredStatement.Directory).directory

        private fun manifestOf(signed: MobileCredentialSigned): CredManifest =
            (credStatementParse(CredStatementKind.MANIFEST, signed.statement) as CredStatement.Manifest).manifest

        fun rowOf(signed: MobileCredentialSigned): CredRow = (credStatementParse(CredStatementKind.ROW, signed.statement) as CredStatement.Row).row

        private fun verify(kind: CredStatementKind, signed: MobileCredentialSigned, value: String? = null): CredStatement = try {
            verifyCredStatement(log, kind, signed.statement, signed.signature, null, value)
        } catch (_: AtemException) {
            throw failure(MobileCredentialStationFailure.REJECTED, detail = kind.name)
        }

        override suspend fun state(genesis: String) = MobileCredentialState(directory, manifests)

        override suspend fun rows(genesis: String, scope: String, names: List<String>): Map<String, MobileCredentialRowWire> {
            beforeRows?.invoke()
            return rows[scope].orEmpty().filterKeys { it in names }
        }

        override suspend fun commit(genesis: String, body: ByteArray): MobileCredentialFloorRecord {
            commitBodies += body
            val lose = loseApplied
            loseApplied = null
            beforeCommit?.invoke()
            if (lose == false) throw failure(MobileCredentialStationFailure.UNAVAILABLE)
            val answer = apply(JSONObject(String(body)))
            if (lose == true) throw failure(MobileCredentialStationFailure.UNAVAILABLE)
            return answer
        }

        private fun apply(body: JSONObject): MobileCredentialFloorRecord {
            if (MobileCredentialWire.names(body) != setOf("v", "base", "directory", "manifests", "rows", "grants")) throw invalid("invalid")
            val signedDirectory = MobileCredentialSigned.parse(body.get("directory"))
            val next = (verify(CredStatementKind.DIRECTORY, signedDirectory) as CredStatement.Directory).directory
            if ((if (body.isNull("base")) null else body.getString("base")) != directory?.let(::hash))
                throw conflict("the directory moved on; read it again")
            val held = directoryStatement
            if (next.counter <= (held?.counter ?: 0uL)) throw conflict("the directory counter must rise")
            val newManifests = LinkedHashMap<String, Pair<MobileCredentialSigned, CredManifest>>()
            val sentManifests = body.getJSONArray("manifests")
            for (index in 0 until sentManifests.length()) {
                val signed = MobileCredentialSigned.parse(sentManifests.get(index))
                val manifest = (verify(CredStatementKind.MANIFEST, signed) as CredStatement.Manifest).manifest
                val pin = next.entries.firstOrNull { it.scopeHmac == manifest.scopeHmac }
                if (pin == null || pin.manifestCounter != manifest.counter || pin.kid != manifest.kid || pin.manifestHash != hash(signed))
                    throw invalid("a manifest that isn't its directory's pin")
                manifests[manifest.scopeHmac]?.let { if (manifest.counter <= manifestOf(it).counter) throw conflict("a manifest counter must rise") }
                if (newManifests.put(manifest.scopeHmac, signed to manifest) != null) throw invalid("a scope's manifest twice")
            }
            for (pin in next.entries) {
                if (pin.scopeHmac !in newManifests && (held?.entries?.contains(pin) != true || manifests[pin.scopeHmac]?.let(::hash) != pin.manifestHash))
                    throw conflict("a pin names a manifest this Station doesn't hold")
            }
            val newRows = HashMap<String, MutableMap<String, MobileCredentialRowWire>>()
            for (wire in objects(body.getJSONArray("rows"))) {
                val signed = MobileCredentialSigned.parse(wire.get("row"))
                val text = wire.getString("value")
                val name = wire.getString("name")
                val row = (verify(CredStatementKind.ROW, signed, text) as CredStatement.Row).row
                val manifest = newManifests[row.scopeHmac]?.second
                if (manifest == null || CredManifestEntry(row.nameHmac, row.version, row.ctHash) !in manifest.entries ||
                    credCtHash(name) != row.nameCtHash) throw invalid("a row that isn't its manifest entry")
                newRows.getOrPut(row.scopeHmac) { mutableMapOf() }[row.nameHmac] = MobileCredentialRowWire(signed, text, name)
            }
            for ((scope, pinned) in newManifests) {
                for (entry in pinned.second.entries) {
                    if (newRows[scope]?.containsKey(entry.nameHmac) == true) continue
                    val kept = rows[scope]?.get(entry.nameHmac)
                    val row = kept?.let { rowOf(it.row) }
                    if (kept == null || row == null || row.version != entry.version || row.ctHash != entry.ctHash)
                        throw invalid("a manifest lists a name with no row")
                    newRows.getOrPut(scope) { mutableMapOf() }[entry.nameHmac] = kept
                }
            }
            val checked = objects(body.getJSONArray("grants")).map { checkGrant(it, next.counter) }
            directory = signedDirectory
            manifests = manifests + newManifests.mapValues { it.value.first }
            rows = (rows + newManifests.keys.associateWith { newRows[it].orEmpty() }).filterKeys { scope -> next.entries.any { it.scopeHmac == scope } }
            if (held != null) grants.removeAll { grant ->
                if (grant.grant.grantType == CredGrantType.INDEX) return@removeAll grant.grant.kid == held.indexKid && held.indexKid != next.indexKid
                val old = held.entries.firstOrNull { it.scopeHmac == grant.grant.scopeHmac }
                val current = next.entries.firstOrNull { it.scopeHmac == grant.grant.scopeHmac }
                old != null && current != null && grant.grant.kid == old.kid && old.kid != current.kid
            }
            upsert(checked)
            return MobileCredentialFloorRecord(next.counter, hash(signedDirectory))
        }

        private fun checkGrant(wire: JSONObject, newest: ULong): Grant {
            val signed = MobileCredentialSigned.parse(wire.get("signed"))
            val grant = try {
                verifyCredGrantAnyDevice(log, signed.statement, signed.signature)
            } catch (_: AtemException) {
                throw failure(MobileCredentialStationFailure.REJECTED, detail = "grant")
            }
            val certificate = certificates[grant.deviceId] ?: throw conflict("grant: no certificate")
            if (!fields(certificate.certificate.statement)[4].contentEquals(grant.devicePub)) throw conflict("grant: device_pub")
            if (grant.dirCounter > newest) throw conflict("grant: dir_counter")
            return Grant(grant, signed, checkNotNull(MobileCredentialWire.base64(wire.get("encapped_key"))),
                checkNotNull(MobileCredentialWire.base64(wire.get("ciphertext"))))
        }

        private fun upsert(checked: List<Grant>) {
            for (grant in checked) {
                grants.removeAll {
                    it.grant.deviceId == grant.grant.deviceId && it.grant.grantType == grant.grant.grantType &&
                        it.grant.scopeHmac == grant.grant.scopeHmac && it.grant.kid == grant.grant.kid
                }
                grants += grant
            }
        }

        override suspend fun grants(genesis: String, body: ByteArray) {
            grantUploads += 1
            val held = directoryStatement ?: throw invalid("invalid")
            upsert(objects(JSONObject(String(body)).getJSONArray("grants")).map { checkGrant(it, held.counter) })
        }

        override suspend fun devices(genesis: String) = certificates.toMap()

        override suspend fun putDevice(genesis: String, device: String, body: ByteArray) {
            val stored = JSONObject(String(body)).put("host_trust_gen", (log.host(device)?.hostTrustGen ?: 0uL).toLong()).put("uploaded_at", 1)
            stored.remove("v")
            val certificate = MobileCredentialCertificate.parse(stored)
            if (certificates[device]?.certificate?.statement?.contentEquals(certificate.certificate.statement) == false)
                grants.removeAll { it.grant.deviceId == device }
            certificates[device] = certificate
        }

        override suspend fun fetches(genesis: String, after: ULong?) = MobileCredentialFetchPage(fetchLog.filter { it.seq > (after ?: 0uL) }, null)

        /** A named value as [device] reads it. */
        fun hostValue(name: String, scope: CredScope = global, device: String = "dev-1", secret: ByteArray = deviceSecret): String =
            (hostRead(scope, name, device, secret) as? CredContent.Value)?.value ?: throw HostReadFailure("not_a_value")

        /**
         * What `atem cred get` does on a host (dev-1 by default): the shared core's read check over the Station's
         * answers, the grants opened with the device secret, then the content.
         */
        fun hostRead(scope: CredScope, reference: String, host: String = "dev-1", secret: ByteArray = deviceSecret): CredContent {
            val directory = this.directory ?: throw HostReadFailure("no_directory")
            val held = directoryOf(directory)
            val current = grants.filter { grant ->
                grant.grant.deviceId == host && if (grant.grant.grantType == CredGrantType.INDEX) grant.grant.kid == held.indexKid
                    else held.entries.any { it.scopeHmac == grant.grant.scopeHmac && it.kid == grant.grant.kid }
            }
            val device = CredDevice(host, X25519.publicFromPrivate(secret))
            fun open(grant: Grant): ByteArray = MobileHpke.open(secret, grant.encapped, grant.ciphertext,
                credGrantInfo(grant.grant.account, grant.grant.grantType, device, grant.grant.kid, grant.grant.scopeHmac), ByteArray(0))
            val index = open(current.firstOrNull { it.grant.grantType == CredGrantType.INDEX } ?: throw HostReadFailure("no_index_grant"))
            val scopeHmac = credScopeHmac(index, scope)
            val nameHmac = credNameHmac(index, scopeHmac, reference)
            val manifest = manifests[scopeHmac]
            val row = rows[scopeHmac]?.get(nameHmac)
            val value = row?.value
            if (manifest == null || row == null || value == null) throw HostReadFailure("not_found")
            val outcome = credCheckRead(log, CredReadInput(device, CredFloor(0uL, null), current.map { it.signed.cred }, directory.cred, null,
                scopeHmac, nameHmac, manifest.cred, row.row.cred, value, row.name))
            val checked = outcome.row
            if (outcome.exit != 0.toUByte() || checked == null) throw HostReadFailure(outcome.code)
            val scopeGrant = current.firstOrNull { it.grant.scopeHmac == scopeHmac && it.grant.kid == checked.kid }
                ?: throw HostReadFailure("no_scope_grant")
            val content = credOpenValue(open(scopeGrant), CredTextBinding(checked.account, scopeHmac, checked.kid, nameHmac, checked.version),
                reference, scope, value)
            fetchLog += MobileCredentialFetch((fetchLog.size + 1).toULong(), host, scopeHmac, nameHmac, checked.version,
                1_800_000_000_000uL, 1_800_000_000_000uL + fetchLog.size.toULong(), 1uL)
            return content
        }
    }

    private fun custodian(station: Station, storage: Storage = Storage(), signer: Signer = Signer(),
        view: (MembershipLog) -> CredListView = { CredListView(MobileCredentialHostCheck.hosts(it), emptyList()) },
        random: (Int) -> ByteArray = { MobileCredentialCustodian.secureRandom(it) }, device: String = "mgr-1",
        handedKeys: (suspend (MembershipLog) -> List<MobileCredentialKeySet>)? = null) = MobileCredentialCustodian(account, genesis, device,
        signer.keyId, station, storage, { log }, signer, { now }, listView = view, random = random, handedKeys = handedKeys)

    private fun certified(): Station = Station().also { station ->
        run { custodian(station).uploadCertificate("dev-1", certificate()) }
    }

    private fun value(text: String) = CredContent.Value(text, emptyList())

    /** A named value in one scope, the list naming it there (what an app composes for the custodian). */
    private suspend fun MobileCredentialCustodian.save(name: String, text: String, scope: CredScope = global) {
        val list = names()
        val put = MobileCredentialChange.Put(scope, name, value(text))
        if (credNamesEntry(list, name, scope) != null) return apply(listOf(put))
        apply(listOf(put, MobileCredentialChange.Names(list.copy(entries = list.entries + CredListEntry(name, null, "", listOf(scope))))))
    }

    private fun stationFailure(reason: String, block: suspend () -> Unit) =
        assertEquals(reason, assertThrows(MobileCredentialStationFailure::class.java) { run(block) }.reason)

    private fun references(overview: MobileCredentialOverview) = overview.scopes.map { scope -> scope.rows.map { it.reference } }

    // Writing and reading back

    @Test fun theFirstWriteInGlobalAndARepoScopeIsReadByTheHostTheListGivesThemTo() = run {
        val station = certified()
        val signer = Signer()
        val custodian = custodian(station, signer = signer, view = { groupView })
        val empty = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Empty, empty.status)
        assertEquals(CredNamesList(emptyList(), emptyList()), empty.names)
        assertEquals(listOf("dev-1"), empty.hosts.map { it.id })
        assertArrayEquals(devicePub, empty.hosts.first().state.devicePub)

        custodian.save("ANTHROPIC_API_KEY", "value-global")
        assertEquals(1uL, station.directoryStatement?.counter)
        assertEquals("one confirmation per write", 1, signer.summaries.size)
        assertEquals("Save ANTHROPIC_API_KEY in Global.", signer.summaries[0].title)
        assertEquals(listOf("Update the list of names.", "Grants dev-1: the credential index, Global."), signer.summaries[0].details)
        // The value's row and the list's, global's manifest, the directory, the index and scope grants.
        assertEquals(6, signer.signed)
        assertEquals("value-global", station.hostValue("ANTHROPIC_API_KEY"))

        custodian.save("GITHUB_TOKEN", "value-repo", repo)
        assertEquals(2uL, station.directoryStatement?.counter)
        assertEquals(listOf("Update the list of names.", "Grants dev-1: github.com/agora-build/dialf."), signer.summaries[1].details)
        assertEquals("value-repo", station.hostValue("GITHUB_TOKEN", repo))
        assertEquals("not_found", assertThrows(HostReadFailure::class.java) { station.hostValue("GITHUB_TOKEN") }.code)

        val overview = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, overview.status)
        assertEquals(listOf(global, repo), overview.scopes.map { it.scope })
        assertEquals(listOf(listOf("ANTHROPIC_API_KEY"), listOf("GITHUB_TOKEN")), references(overview))
        assertEquals(listOf("ANTHROPIC_API_KEY", "GITHUB_TOKEN"), overview.names.entries.map { it.reference })
        assertEquals("dev-1", overview.scopes[0].rows[0].lastFetch?.host)
        assertEquals(overview.scopes.map { it.scopeHmac }.toSet(), overview.hosts.first().calledFor)
        assertEquals(overview.scopes.map { it.scopeHmac }.toSet(), overview.hosts.first().grantedScopes)
        assertTrue(overview.hosts.first().indexGranted)
        assertEquals(0, overview.grantsDue)
        // Two spellings of one reference share a row.
        assertEquals(value("value-repo"), custodian.content(repo, "github_token"))
    }

    /**
     * The vectors' one history of commits, written through the client with the vectors' keys: each commit asks the
     * confirmation the vector says and holds its rows, pins and grants.
     */
    @Test fun theClientWritesTheVectorsHistoryOfCommits() = run {
        val commits = vectors.getJSONObject("commits")
        val station = certified()
        val signer = Signer()
        val feed = KeyFeed()
        val custodian = custodian(station, signer = signer, view = { groupView }, random = feed::next)
        var written = 0
        var lastList = CredNamesList(emptyList(), emptyList())
        for (vector in objects(commits.getJSONArray("cases"))) {
            val name = vector.getString("name")
            // These three are on other states.
            if (name in newIndexKeys + "a_sessions_row_put_for_every_session") continue
            // The client always gives the committed row, and then nobody is asked.
            val isRoutine = name in setOf("without_the_committed_row", "an_mcp_server_on_without_a_committed_row")
            val listed = objects(vector.getJSONArray("changes"))
            if (vector.isNull("directory")) feed.push(commits.getJSONObject("index"))
            val added = listed.filter { it.getString("change") == "add_scope" }.associateByTo(HashMap<CredScope, JSONObject>()) { scope(it.get("scope")) }
            val changes = mutableListOf<MobileCredentialChange>()
            for (change in listed) {
                val kind = change.getString("change")
                if (kind == "add_scope") continue
                val scope = if (kind == "names" || kind == "tools") global else scope(change.get("scope"))
                added.remove(scope)?.let(feed::push)
                val reference = change.optString("ref")
                when (kind) {
                    "put" -> changes += MobileCredentialChange.Put(scope, reference, content(change.get("content")))
                    "delete" -> changes += MobileCredentialChange.Delete(scope, reference)
                    "delete_scope" -> changes += MobileCredentialChange.DeleteScope(scope)
                    "new_key" -> {
                        feed.push(change)
                        changes += MobileCredentialChange.NewKey(scope)
                    }
                    "names" -> {
                        val list = (content(change.get("content")) as CredContent.Names).list
                        changes += MobileCredentialChange.Names(list)
                        lastList = list
                    }
                    "tools" -> changes += MobileCredentialChange.Tools((content(change.get("content")) as CredContent.Tools).tools)
                    "remove_sessions" -> changes += MobileCredentialChange.RemoveSessions(scope, reference,
                        change.getJSONArray("sessions").let { sessions -> (0 until sessions.length()).map(sessions::getString) })
                    else -> fail("$name: $kind")
                }
            }
            val asked = signer.summaries.size
            val routine = signer.routine
            custodian.apply(changes)
            written += 1

            val expect = vector.getJSONObject("expect")
            if (isRoutine || expect.getString("confirmation") == "routine") {
                assertEquals("$name asked the owner", asked, signer.summaries.size)
                assertTrue(name, signer.routine > routine)
            } else {
                assertEquals(name, asked + 1, signer.summaries.size)
                assertEquals(name, routine, signer.routine)
            }
            assertCommit(name, expect, station)

            // dev-1 opens what the commit put, by the core's read checks.
            for (change in listed) {
                if (change.getString("change") != "put") continue
                assertEquals(name, content(change.get("content")), station.hostRead(scope(change.get("scope")), change.getString("ref")))
            }
        }
        assertEquals(34, written)
        val overview = custodian.overview()
        assertEquals(lastList, overview.names)
        assertEquals(listOf(global, MobileCredentialScope.host("dev-1")), overview.scopes.map { it.scope })
        assertEquals(listOf(listOf("MCP:files-db", "MCP:GitHub Copilot", openRouter), listOf("MCP:GitHub Copilot")), references(overview))
    }

    /** The Station's newest commit is the vector's: its rows, its directory, and its keys, each granted to dev-1. */
    private fun assertCommit(name: String, expect: JSONObject, station: Station) {
        fun sorted(rows: List<List<String>>) = rows.sortedBy { it.joinToString("/") }
        val body = JSONObject(String(station.commitBodies.last()))
        assertEquals(name, sorted(objects(expect.getJSONArray("rows")).map {
            listOf(it.getString("scope_hmac"), it.getString("name_hmac"), it.getLong("version").toString())
        }), sorted(objects(body.getJSONArray("rows")).map { wire ->
            val row = station.rowOf(MobileCredentialSigned.parse(wire.get("row")))
            listOf(row.scopeHmac, row.nameHmac, row.version.toString())
        }))
        val wanted = (credStatementParse(CredStatementKind.DIRECTORY,
            CustodyVectors.hex(expect.getJSONObject("directory").getString("statement"))) as CredStatement.Directory).directory
        val directory = checkNotNull(station.directoryStatement)
        assertEquals(name, wanted.counter, directory.counter)
        assertEquals(name, wanted.indexKid, directory.indexKid)
        assertEquals(name, wanted.entries.map { listOf(it.scopeHmac, it.kid, it.manifestCounter.toString()) },
            directory.entries.map { listOf(it.scopeHmac, it.kid, it.manifestCounter.toString()) })
        assertEquals(name, sorted(objects(expect.getJSONArray("grants")).map {
            listOf(if (it.isNull("scope_hmac")) "index" else it.getString("scope_hmac"), it.getString("kid"), it.getLong("dir_counter").toString())
        }), sorted(objects(body.getJSONArray("grants")).map { wire ->
            val signed = MobileCredentialSigned.parse(wire.get("signed"))
            val grant = verifyCredGrantAnyDevice(log, signed.statement, signed.signature)
            assertEquals(name, "dev-1", grant.deviceId)
            listOf(grant.scopeHmac ?: "index", grant.kid, grant.dirCounter.toString())
        }))
    }

    // New keys for a removed host

    private val newIndexKeys = setOf("a_new_index_key", "a_host_was_removed")

    private fun signed(value: JSONObject) =
        MobileCredentialSigned(CustodyVectors.hex(value.getString("statement")), CustodyVectors.hex(value.getString("signature")))

    @Test fun theClientWritesTheVectorsNewIndexKeys() = run {
        val commits = vectors.getJSONObject("commits")
        fun key(value: JSONObject) = MobileCredentialKey(value.getString("kid"), CustodyVectors.hex(value.getString("key")))
        val cases = objects(commits.getJSONArray("cases")).filter { it.getString("name") in newIndexKeys }
        assertEquals(newIndexKeys.size, cases.size)
        for (vector in cases) {
            val name = vector.getString("name")
            // The case's own state: what the Station holds, and this manager's keys of it.
            val index = key(commits.getJSONObject("index"))
            val given = objects(vector.getJSONArray("scopes")).associateBy { credScopeHmac(index.key, scope(it.get("scope"))) }
            val station = certified()
            station.held = station.Held(signed(vector.getJSONObject("directory")), given.mapValues { signed(it.value.getJSONObject("manifest")) },
                given.mapValues { (_, state) ->
                    objects(state.getJSONArray("rows")).associate { row ->
                        station.rowOf(signed(row)).nameHmac to MobileCredentialRowWire(signed(row), row.getString("value_c1"), row.getString("name_c1"))
                    }
                })
            val storage = Storage()
            storage.write(MobileCredentialKeystore(account, genesis, "mgr-1", index = index,
                scopes = given.mapValues { MobileCredentialScopeRecord(scope(it.value.get("scope")), key(it.value)) }).encode())
            val feed = KeyFeed()
            val custodian = custodian(station, storage, view = { groupView }, random = feed::next)
            custodian.apply(objects(vector.getJSONArray("changes")).map { change ->
                if (change.has("key")) feed.push(change)
                when (change.getString("change")) {
                    "new_index_key" -> MobileCredentialChange.NewIndexKey
                    "new_key" -> MobileCredentialChange.NewKey(scope(change.get("scope")))
                    "delete_scope" -> MobileCredentialChange.DeleteScope(scope(change.get("scope")))
                    else -> throw AssertionError("$name: $change")
                }
            })
            assertCommit(name, vector.getJSONObject("expect"), station)
            // Written again under the new names, and still this manager's to read and to write.
            val overview = custodian.overview()
            assertEquals(name, MobileCredentialOverview.Status.Ready, overview.status)
            assertEquals(name, 0, overview.grantsDue)
            for (scope in overview.scopes) for (row in scope.rows)
                assertEquals(name, custodian.content(scope.scope, row.reference), station.hostRead(scope.scope, row.reference))
        }
    }

    @Test fun aRemovedHostsKeysAreReplacedInOneCommitAlsoAfterAStop() = run {
        val otherId = "9d2a41e7-5c38-4f06-8b1d-70c4e6a95f12"
        val group = MobileCredentialScope.group(groupId)
        val other = MobileCredentialScope.group(otherId)
        val gone = MobileCredentialScope.host("dev-1")
        val stays = MobileCredentialScope.host("dev-2")
        val secrets = listOf("dev-2", "dev-3").associateWith(::addHost)
        // dev-1 and dev-2 share a group with the repo; dev-2 and dev-3 share the other one.
        val view = { list: MembershipLog ->
            val hosts = MobileCredentialHostCheck.hosts(list)
            CredListView(hosts, listOf(CredLiveGroup(groupId, hosts - "dev-3", listOf(dialf)), CredLiveGroup(otherId, hosts - "dev-1", emptyList())))
        }
        val station = certified()
        val storage = Storage()
        val signer = Signer()
        val custodian = custodian(station, storage, signer, view)
        for ((device, secret) in secrets) custodian.uploadCertificate(device, certificate(device, X25519.publicFromPrivate(secret)))
        val values = mapOf("TOKEN" to global, "GROUP_KEY" to group, "REPO_TOKEN" to repo, "OTHER_KEY" to other, "STAYS" to stays)
        custodian.save("TOKEN", "first")
        for ((name, scope) in values + ("GONE" to gone)) custodian.save(name, name, scope)
        assertEquals("GONE", station.hostValue("GONE", gone))
        assertEquals("GROUP_KEY", station.hostValue("GROUP_KEY", group))
        val before = custodian.overview()
        val index = checkNotNull(station.directoryStatement).indexKid
        val commits = station.commitBodies.size
        val uploads = station.grantUploads

        // The app stops between the list's commit and the keys'.
        val place = append(JSONObject().put("action", "remove_host").put("host_id", "dev-1"))
        station.beforeCommit = { signer.cancel = true }
        assertEquals(MobileCredentialFailure.CANCELLED, assertThrows(MobileCredentialFailure::class.java) { run { custodian.follow(place) } }.reason)
        assertEquals(commits + 1, station.commitBodies.size)
        assertEquals(index, station.directoryStatement?.indexKid)
        assertEquals(place, storage.keystore().behind)
        assertEquals(values.keys.toList(), custodian.names().entries.map { it.reference })

        station.beforeCommit = null
        signer.cancel = false
        custodian.finish()
        assertEquals("the keys are one commit", commits + 2, station.commitBodies.size)
        assertNull(storage.keystore().behind)
        val rotation = JSONObject(String(station.commitBodies.last()))
        val granted = objects(rotation.getJSONArray("grants")).map { wire ->
            val signed = MobileCredentialSigned.parse(wire.get("signed"))
            verifyCredGrantAnyDevice(log, signed.statement, signed.signature).deviceId
        }
        assertEquals("the index key, global, both groups' keys, the repo's and its own", 6, granted.count { it == "dev-2" })
        assertEquals("the index key, global and the other group's", 3, granted.count { it == "dev-3" })
        assertEquals(9, granted.size)
        assertEquals("nothing was left to grant after it", uploads, station.grantUploads)

        assertNotEquals(index, station.directoryStatement?.indexKid)
        val after = custodian.overview()
        assertEquals(values.values.toSet(), after.scopes.map { it.scope }.toSet())
        for (scope in after.scopes) {
            val old = before.scopes.first { it.scope == scope.scope }
            assertNotEquals(old.scopeHmac, scope.scopeHmac)
            assertEquals("a row keeps its version", old.rows.map { it.version }, scope.rows.map { it.version })
            assertEquals("only what dev-1 held gets a new key", scope.scope == other || scope.scope == stays, old.kid == scope.kid)
        }
        for ((name, scope) in values) assertEquals(name, station.hostValue(name, scope, "dev-2", secrets.getValue("dev-2")))
        for ((name, scope) in listOf("TOKEN" to global, "OTHER_KEY" to other))
            assertEquals(name, station.hostValue(name, scope, "dev-3", secrets.getValue("dev-3")))
        assertEquals("no_index_grant", assertThrows(HostReadFailure::class.java) { station.hostValue("TOKEN") }.code)

        // The next write is under the new names.
        custodian.save("TOKEN", "next")
        assertEquals("next", station.hostValue("TOKEN", device = "dev-3", secret = secrets.getValue("dev-3")))
    }

    @Test fun anAccountTooLargeForNewKeysStaysOwed() = run {
        val station = certified()
        val storage = Storage()
        val custodian = custodian(station, storage)
        // 240 values of 64,000 bytes: more than the 15 MiB of one commit.
        val big = "v".repeat(64_000)
        for (part in 0 until 3) {
            val names = (0 until 80).map { "BIG_${part}_$it" }
            val list = custodian.names()
            custodian.apply(names.map { MobileCredentialChange.Put(global, it, value(big)) } +
                MobileCredentialChange.Names(list.copy(entries = list.entries + names.map { CredListEntry(it, null, "", listOf(global)) })))
        }
        val directory = station.directory
        val place = append(JSONObject().put("action", "remove_host").put("host_id", "dev-1"))
        assertEquals(MobileCredentialFailure.KEYS_TOO_LARGE,
            assertThrows(MobileCredentialFailure::class.java) { run { custodian.follow(place) } }.reason)
        assertSame(directory, station.directory)
        assertNull(storage.keystore().pending)
        assertEquals(place, storage.keystore().behind)
    }

    // Grants

    @Test fun aHostVerifiedAfterTheWriteIsGrantedOnRequest() = run {
        val station = Station()
        val signer = Signer()
        val custodian = custodian(station, signer = signer)
        custodian.save("TOKEN", "one")
        assertEquals(0, station.grants.size)
        val waiting = custodian.overview()
        assertSame(MobileCredentialHostState.Missing, waiting.hosts.first().state)
        assertEquals(setOf(waiting.scopes[0].scopeHmac), waiting.hosts.first().calledFor)
        assertEquals("nothing to send before the host verifies", 0, waiting.grantsDue)

        custodian.uploadCertificate("dev-1", certificate())
        assertEquals(2, custodian.overview().grantsDue)
        assertEquals(2, custodian.grant())
        assertEquals(MobileCredentialSummary("Grant access to Atem credentials.", listOf("Grants dev-1: the credential index, Global.")),
            signer.summaries.last())
        assertEquals("one", station.hostValue("TOKEN"))
        assertEquals(0, custodian.grant())

        // Re-verified with another device key: the Station drops the old grants, and the new ones are sealed to it.
        val other = ByteArray(32) { 0x42 }
        custodian.uploadCertificate("dev-1", certificate(devicePub = other))
        assertEquals(0, station.grants.size)
        assertEquals(2, custodian.grant())
        assertTrue(station.grants.all { it.grant.devicePub.contentEquals(other) })
    }

    @Test fun aHostWithARefusedCertificateGetsNoGrant() = run {
        val station = Station()
        station.certificates["dev-1"] = certificate(signer = secret("viewer-1"))
        val custodian = custodian(station)
        custodian.save("TOKEN", "v")
        assertEquals(0, station.grants.size)
        assertTrue(custodian.overview().hosts.first().state is MobileCredentialHostState.Refused)
    }

    // Conflicts and lost answers

    @Test fun aConflictAfterTheDirectoryMovedSavesNothingAndAsksOnce() = run {
        val station = certified()
        val signer = Signer()
        val storage = Storage()
        val custodian = custodian(station, storage, signer)
        custodian.save("TOKEN", "one")
        // Directory 2, kept to land as another write's while this phone, back at directory 1, commits.
        val first = station.held
        val keystore = checkNotNull(storage.data)
        custodian.save("OTHER", "two")
        val second = station.held
        station.held = first
        station.beforeCommit = { station.held = second; station.beforeCommit = null }
        storage.data = keystore

        val asked = signer.summaries.size
        assertThrows(MobileCredentialStaleRevision::class.java) { run { custodian.save("TOKEN", "new") } }
        assertEquals(asked + 1, signer.summaries.size)
        assertNull(storage.keystore().pending)
        assertEquals(2uL, station.directoryStatement?.counter)

        // From what is there now it lands, and the other change stays.
        custodian.save("TOKEN", "new")
        assertEquals(asked + 2, signer.summaries.size)
        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals("new", station.hostValue("TOKEN"))
        assertEquals("two", station.hostValue("OTHER"))
    }

    @Test fun aLostAnswerIsRecognizedAndAnUnappliedCommitResendsTheSameBytes() = run {
        val station = certified()
        val signer = Signer()
        val storage = Storage()
        val custodian = custodian(station, storage, signer)
        custodian.save("TOKEN", "one")

        // Applied, answer lost: the next read sees its own directory and keeps it.
        station.loseApplied = true
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "two") }
        assertNotNull(storage.keystore().pending)
        custodian.overview()
        assertNull(storage.keystore().pending)
        assertEquals(2uL, storage.keystore().directory?.counter)

        // Not applied: exactly the signed bytes again, with no new signature.
        station.loseApplied = false
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "three") }
        val signed = signer.signed
        val first = station.commitBodies.last()
        val sent = station.commitBodies.size
        assertEquals(2uL, station.directoryStatement?.counter)
        custodian.overview()
        assertEquals(sent + 1, station.commitBodies.size)
        assertArrayEquals(first, station.commitBodies.last())
        assertEquals(signed, signer.signed)
        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals("three", station.hostValue("TOKEN"))
        assertNull(storage.keystore().pending)
    }

    // Two managers

    /** Every manager holds the credential keys: mgr-2 waits for mgr-1's, takes them from the set handed to it, then reads and writes. */
    @Test fun aSecondManagerWithHandedKeysReadsAndWrites() = run {
        val key = addManager("mgr-2")
        val station = certified()
        val first = custodian(station)
        first.save("TOKEN", "one")
        val handed = checkNotNull(first.handing()).keys

        val waiting = custodian(station, signer = Signer("mgr-2-key", key), device = "mgr-2").overview()
        assertTrue(waiting.waitingForKeys)
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-1"), waiting.status)

        val second = custodian(station, signer = Signer("mgr-2-key", key), device = "mgr-2", handedKeys = { listOf(handed) })
        assertEquals(value("one"), second.content(global, "TOKEN"))
        assertEquals(handed.digest, second.handing()?.keys?.digest)
        second.save("TOKEN", "two")
        assertEquals(listOf("mgr-2", "2"), station.directoryStatement?.let { listOf(it.signer, it.counter.toString()) })
        assertEquals("two", station.hostValue("TOKEN"))
        assertEquals(listOf(false, true), listOf(first.handing()?.own, second.handing()?.own))
        // mgr-1 holds every key mgr-2's directory names: it reads it and builds on it.
        assertEquals(value("two"), first.content(global, "TOKEN"))
        first.save("TOKEN", "three")
        assertEquals("three", station.hostValue("TOKEN"))
    }

    /** mgr-2 with every key of [first]. */
    private suspend fun secondManager(first: MobileCredentialCustodian, station: Station, key: PrivateKey): MobileCredentialCustodian {
        val handed = checkNotNull(first.handing()).keys
        return custodian(station, signer = Signer("mgr-2-key", key), view = { groupView }, device = "mgr-2", handedKeys = { listOf(handed) })
    }

    /** mgr-2 signed the directory, both manifests and both rows; [entry] then takes `manage` from it. */
    private fun aManagerGoes(entry: JSONObject) = run {
        val key = addManager("mgr-2")
        val station = certified()
        val signer = Signer()
        val first = custodian(station, signer = signer, view = { groupView })
        first.save("TOKEN", "one")
        first.save("REPO_TOKEN", "one", repo)
        val second = secondManager(first, station, key)
        second.save("TOKEN", "two")
        second.save("REPO_TOKEN", "two", repo)
        assertEquals("mgr-2", station.directoryStatement?.signer)
        val before = first.overview()
        val asked = signer.summaries.size
        val commits = station.commitBodies.size

        first.signAgain("mgr-2")
        assertEquals("one commit", commits + 1, station.commitBodies.size)
        assertEquals("under one confirmation", asked + 1, signer.summaries.size)
        assertEquals(0, first.overview().grantsDue)
        val place = append(entry)

        // At the new head everything still verifies, and the host still reads it.
        val signed = first.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, signed.status)
        assertEquals(before.scopes.map { scope -> scope.scope to scope.rows.map { it.reference to it.version } },
            signed.scopes.map { scope -> scope.scope to scope.rows.map { it.reference to it.version } })
        assertEquals(listOf(value("two"), value("two")), listOf(first.content(global, "TOKEN"), first.content(repo, "REPO_TOKEN")))
        assertEquals(listOf("two", "two"), listOf(station.hostValue("TOKEN"), station.hostValue("REPO_TOKEN", repo)))

        first.follow(place)
        assertEquals("the key change after it", commits + 2, station.commitBodies.size)
        val after = first.overview()
        for ((old, new) in signed.scopes.zip(after.scopes)) assertNotEquals(old.kid, new.kid)
        assertEquals(listOf("two", "two"), listOf(station.hostValue("TOKEN"), station.hostValue("REPO_TOKEN", repo)))
    }

    @Test fun whatARemovedManagerSignedIsSignedAgainFirst() =
        aManagerGoes(JSONObject().put("action", "remove").put("device_id", "mgr-2"))

    @Test fun whatADemotedManagerSignedIsSignedAgainFirst() =
        aManagerGoes(JSONObject().put("action", "set_roles").put("device_id", "mgr-2").put("roles", JSONArray(listOf("control", "view"))))

    @Test fun onlyCurrentStatementsAreSignedAgain() = run {
        val key = addManager("mgr-2")
        val station = certified()
        val signer = Signer()
        val first = custodian(station, signer = signer, view = { groupView })
        first.save("TOKEN", "one")
        val second = secondManager(first, station, key)
        suspend fun signsAgain(): Int {
            val before = station.commitBodies.size to signer.summaries.size
            first.signAgain("mgr-2")
            assertEquals("asked once a commit", station.commitBodies.size - before.first, signer.summaries.size - before.second)
            return station.commitBodies.size - before.first
        }
        assertEquals("it signed nothing", 0, signsAgain())
        second.save("TOKEN", "two")
        first.save("TOKEN", "three")
        assertEquals("nothing it signed is current", 0, signsAgain())

        // Its row stays current under this phone's manifest and directory.
        second.save("TOKEN", "four")
        first.save("OTHER", "mine")
        assertEquals("mgr-1", station.directoryStatement?.signer)
        assertEquals(1, signsAgain())
        assertEquals(0, signsAgain())
        assertEquals("four", station.hostValue("TOKEN"))
    }

    /** Another write starts it over. Of the failures only an unreachable Station's holds the entry back. */
    @Test fun signingAgainStartsOverAfterAnotherWriteAndThrowsOnAFailure() = run {
        val key = addManager("mgr-2")
        val station = certified()
        val first = custodian(station, view = { groupView })
        first.save("TOKEN", "one")
        val second = secondManager(first, station, key)
        second.save("TOKEN", "two")

        station.loseApplied = false
        val offline = assertThrows(MobileCredentialStationFailure::class.java) { run { first.signAgain("mgr-2") } }
        assertTrue(MobileCredentialFollow.holdsBack(offline))
        assertEquals("mgr-2", station.directoryStatement?.signer)

        val waiting = assertThrows(MobileCredentialFailure::class.java) { run { custodian(station, view = { groupView }).signAgain("mgr-2") } }
        assertEquals(MobileCredentialFailure.WAITING_FOR_KEYS to false, waiting.reason to MobileCredentialFollow.holdsBack(waiting))

        second.save("TOKEN", "three")
        station.beforeRows = {
            station.beforeRows = null
            run { second.save("TOKEN", "four") }
            station.beforeCommit = {
                station.beforeCommit = null
                run { second.save("TOKEN", "five") }
            }
        }
        first.signAgain("mgr-2")
        assertEquals("mgr-1", station.directoryStatement?.signer)
        append(JSONObject().put("action", "remove").put("device_id", "mgr-2"))
        assertEquals(value("five"), first.content(global, "TOKEN"))
        assertEquals("five", station.hostValue("TOKEN"))
    }

    // Starting over

    /** After starting over, [custodian] saves as on a new account, and the host reads it. */
    private suspend fun savesAgain(custodian: MobileCredentialCustodian, station: Station) {
        val empty = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, empty.status)
        assertEquals(emptyList<Any>(), empty.scopes)
        assertEquals(CredNamesList(emptyList(), emptyList()), empty.names)
        assertTrue("dev-1 has the new index key", empty.hosts.first().indexGranted)
        assertFalse(custodian.unfinished())
        custodian.save("TOKEN", "new")
        custodian.save("REPO_TOKEN", "new", repo)
        assertEquals(listOf("new", "new"), listOf(station.hostValue("TOKEN"), station.hostValue("REPO_TOKEN", repo)))
        assertEquals(0, custodian.overview().grantsDue)
    }

    private fun lost(custodian: MobileCredentialCustodian) = assertEquals(MobileCredentialFailure.TAKEOVER_REQUIRED,
        assertThrows(MobileCredentialFailure::class.java) { run { MobileCredentialStore(custodian).items { "" } } }.reason)

    /** mgr-2 wrote something that this phone can't sign again: it goes all the same, and the credentials start over. */
    @Test fun aManagerCantBlockItsRemovalAndTheCredentialsStartOver() = run {
        val key = addManager("mgr-2")
        val station = certified()
        val signer = Signer()
        val first = custodian(station, signer = signer, view = { groupView })
        first.save("TOKEN", "one")
        val held = checkNotNull(station.directoryStatement)
        val scope = held.entries.single().scopeHmac
        // Its row holds a text that doesn't open, under statements that all verify.
        val old = checkNotNull(station.rows[scope]).values.first()
        val row = station.rowOf(old.row)
        val text = checkNotNull(old.value).let { it.dropLast(8) + if (it.takeLast(8) == "AAAAAAAA") "BBBBBBBB" else "AAAAAAAA" }
        fun signed(statement: CredStatement) = credStatementEncode(statement).let { MobileCredentialSigned(it, signRaw(it, key)) }
        val broken = row.copy(signer = "mgr-2", version = row.version + 1uL, ctHash = credCtHash(text))
        val manifest = (credStatementParse(CredStatementKind.MANIFEST, checkNotNull(station.manifests[scope]).statement) as CredStatement.Manifest).manifest
        val counter = manifest.counter + 1uL
        val signedManifest = signed(CredStatement.Manifest(manifest.copy(signer = "mgr-2", counter = counter, entries = manifest.entries.map {
            if (it.nameHmac == row.nameHmac) CredManifestEntry(it.nameHmac, broken.version, broken.ctHash) else it
        })))
        station.held = station.Held(signed(CredStatement.Directory(held.copy(signer = "mgr-2", counter = held.counter + 1uL,
            entries = held.entries.map { it.copy(manifestCounter = counter, manifestHash = credStatementHash(signedManifest.statement)) }))),
            mapOf(scope to signedManifest), mapOf(scope to checkNotNull(station.rows[scope]) +
                (row.nameHmac to MobileCredentialRowWire(signed(CredStatement.Row(broken)), text, old.name))))

        val refused = assertThrows(MobileCredentialFailure::class.java) { run { first.signAgain("mgr-2") } }
        assertEquals(MobileCredentialFailure.REFUSED to false, refused.reason to MobileCredentialFollow.holdsBack(refused))
        val place = append(JSONObject().put("action", "remove").put("device_id", "mgr-2"))
        assertThrows(MobileCredentialFailure::class.java) { run { first.follow(place) } }
        lost(first)

        val asked = signer.summaries.size
        first.startOver()
        assertEquals("the directory, then the host's key", asked + 2, signer.summaries.size)
        assertEquals(held.counter + 1uL + (1uL shl 32), station.directoryStatement?.counter)
        savesAgain(first, station)
    }

    /** Only a manifest, then only a row, is the removed manager's. */
    @Test fun oneStatementOfARemovedManagerIsLostToo() = run {
        for (scope in listOf(repo, global)) {
            setUp()
            val key = addManager("mgr-2")
            val station = certified()
            val first = custodian(station, view = { groupView })
            first.save("TOKEN", "one")
            first.save("REPO_TOKEN", "one", repo)
            secondManager(first, station, key).save(if (scope == repo) "REPO_TOKEN" else "TOKEN", "two", scope)
            first.save("OTHER", "mine")
            assertEquals("mgr-1", station.directoryStatement?.signer)
            append(JSONObject().put("action", "remove").put("device_id", "mgr-2"))
            lost(first)
            first.startOver()
            savesAgain(first, station)
        }
    }

    /** This phone's keystore is gone and no other manager is there: also when an answer is lost, before the commit lands or after. */
    @Test fun aDirectoryWhoseKeysNobodyHasIsStartedOver() = run {
        for (applied in listOf(null, true, false)) {
            setUp()
            val station = certified()
            custodian(station, view = { groupView }).save("TOKEN", "one")
            val storage = Storage()
            val signer = Signer()
            val fresh = custodian(station, storage, signer, view = { groupView })
            lost(fresh)
            val commits = station.commitBodies.size
            station.loseApplied = applied
            if (applied == null) fresh.startOver()
            else {
                stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { fresh.startOver() }
                assertTrue("the hosts' keys are owed", fresh.unfinished())
                assertEquals("signed once", 1, signer.signed)
                fresh.finish()
                assertEquals("the directory once, then the host's key", 2, signer.signed)
                assertArrayEquals("the same bytes", station.commitBodies[commits], station.commitBodies.last())
            }
            assertEquals(commits + if (applied == false) 2 else 1, station.commitBodies.size)
            assertEquals(1uL + (1uL shl 32), station.directoryStatement?.counter)
            savesAgain(fresh, station)
        }
    }

    @Test fun credentialsThatCanStillBeOpenedAreNotStartedOver() = run {
        val key = addManager("mgr-2")
        val station = certified()
        val first = custodian(station, view = { groupView })
        assertThrows(MobileCredentialStaleRevision::class.java) { run { first.startOver() } }
        first.save("TOKEN", "one")
        val directory = station.directory
        assertThrows(MobileCredentialStaleRevision::class.java) { run { first.startOver() } }
        // mgr-1 can still hand the keys over.
        val second = custodian(station, signer = Signer("mgr-2-key", key), view = { groupView }, device = "mgr-2")
        assertEquals(MobileCredentialFailure.WAITING_FOR_KEYS,
            assertThrows(MobileCredentialFailure::class.java) { run { second.startOver() } }.reason)
        assertSame(directory, station.directory)
    }

    // The Credentials page's store (the rest runs on the JVM, in MobileCredentialStoreTest)

    @Test fun theStoreWritesThePagesChangesAsCommitsTheHostReads() = run {
        val station = certified()
        val signer = Signer()
        val custodian = custodian(station, signer = signer, view = { groupView })
        val store = MobileCredentialStore(custodian)
        suspend fun read() = store.items { "at ${it / 1000}" }
        val added = MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = "FISH_AUDIO_API_KEY",
            scope = MobileConnectionPlace("global", null), service = "Fish Audio", isDefault = true)

        store.save(MobileScopedChange(MobileScopedChange.Op.ADD, added, value = "fa-1"))
        assertEquals("the row and the list of names in one commit", 1uL, station.directoryStatement?.counter)
        assertEquals("one confirmation", 1, signer.summaries.size)
        assertEquals(listOf(added.copy(id = "global  fish_audio_api_key", detail = "Version 1 · never fetched")), read())
        assertEquals(listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), custodian.names().defaults)
        assertEquals("fa-1", station.hostValue("FISH_AUDIO_API_KEY"))

        store.save(MobileScopedChange(MobileScopedChange.Op.CHANGE_VALUE, read()[0], value = "fa-2"))
        assertEquals("fa-2", station.hostValue("FISH_AUDIO_API_KEY"))
        assertEquals(listOf("Version 2 · last used by dev-1 at 1800000000"), read().map { it.detail })

        store.save(MobileScopedChange(MobileScopedChange.Op.MOVE, read()[0], MobileConnectionPlace("repo", dialf)))
        assertEquals("fa-2", station.hostValue("FISH_AUDIO_API_KEY", repo))
        assertEquals("not_found", assertThrows(HostReadFailure::class.java) { station.hostValue("FISH_AUDIO_API_KEY") }.code)
        assertEquals(listOf(MobileConnectionPlace("repo", dialf)), read().map { it.scope })

        store.save(MobileScopedChange(MobileScopedChange.Op.DELETE, read()[0]))
        assertEquals(emptyList<MobileScopedItem>(), read())
        assertEquals(CredNamesList(emptyList(), emptyList()), custodian.names())
        assertEquals(4, signer.summaries.size)
    }

    /** An agent's request, approved for its session: the host's row names it, and taking it off asks nobody. */
    @Test fun anApprovalForOneSessionIsConfirmedOnceAndTakenAwayRoutinely() = run {
        val station = certified()
        val signer = Signer()
        val custodian = custodian(station, signer = signer, view = { groupView })
        val store = MobileCredentialStore(custodian)
        val host = MobileCredentialScope.host("dev-1")
        val sessions = listOf("ses-abcdefghij23", "ses-zyxwvutsrq76")
        custodian.save("NPM_TOKEN", "npm-1", repo)
        suspend fun approve(session: String, answer: CredAnswer) = store.approve(CredRequest("6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f", "npm_token",
            "Publish the test package", session, groupId, dialf, 1_800_000_000_000uL, 1_800_086_400_000uL), "dev-1", answer,
            { null }) { throw AssertionError("a named value needs no service") }
        val asked = signer.summaries.size
        for (session in sessions) approve(session, CredAnswer.SESSION)
        assertEquals("one confirmation each", asked + 2, signer.summaries.size)
        assertEquals(CredContent.Value("npm-1", sessions), station.hostRead(host, "NPM_TOKEN"))
        assertEquals(sessions.map { MobileCredentialStore.SessionAccess("dev-1", it, "NPM_TOKEN") }, store.sessionAccesses())

        store.endSessionAccesses { it.session == sessions[0] }
        assertEquals(CredContent.Value("npm-1", sessions.drop(1)), station.hostRead(host, "NPM_TOKEN"))
        store.endSessionAccesses { true }
        assertEquals("not_found", assertThrows(HostReadFailure::class.java) { station.hostRead(host, "NPM_TOKEN") }.code)
        assertEquals("nobody was asked", asked + 2, signer.summaries.size)
        assertEquals(emptyList<Any>(), store.sessionAccesses())

        approve(sessions[0], CredAnswer.GROUP)
        assertEquals("npm-1", station.hostValue("NPM_TOKEN", MobileCredentialScope.group(groupId)))
    }

    /** What a host's `credentials` launch mode refuses, by the core's own rules for a base URL and a key. */
    @Test fun theLaunchModesCheckIsOneForASheetAndTheStore() {
        val store = MobileCredentialStore(custodian(Station()))
        fun refusal(name: String, value: String, holds: String? = null) =
            store.refusal(name, value) { it == holds }?.let { it.reason to it.detail }
        val invalidUrl = MobileCredentialFailure.INVALID_URL to ""
        assertEquals(invalidUrl, refusal("ANTHROPIC_BASE_URL", "ftp://api.example.com"))
        assertEquals(invalidUrl, refusal("ANTHROPIC_BASE_URL", "https://user@api.example.com"))
        assertNull(refusal("ANTHROPIC_BASE_URL", "https://api.example.com"))
        assertNull("only the names that the launch mode reads", refusal("OPENAI_BASE_URL", "http://localhost:8080/v1"))
        assertEquals(MobileCredentialFailure.REFUSED to "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.",
            refusal("ANTHROPIC_API_KEY", ""))
        assertEquals(MobileCredentialFailure.REFUSED to "ANTHROPIC_AUTH_TOKEN must be 1 to 4,096 bytes of visible ASCII.",
            refusal("ANTHROPIC_AUTH_TOKEN", "a".repeat(4097)))
        assertNull(refusal("ANTHROPIC_AUTH_TOKEN", "a".repeat(4096)))
        assertEquals(MobileCredentialFailure.REFUSED to
            "This scope already holds ANTHROPIC_AUTH_TOKEN. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.",
            refusal("ANTHROPIC_API_KEY", "sk-ant", holds = "ANTHROPIC_AUTH_TOKEN"))
        assertNull(refusal("ANTHROPIC_API_KEY", "sk-ant", holds = "ANTHROPIC_API_KEY"))
        assertNull("any other value is saved as typed", refusal("NPM_TOKEN", "two words", holds = "ANTHROPIC_API_KEY"))
    }

    // The host's certificate

    @Test fun onlyACertificateBoundToTheNewestAddHostAuthenticatesTheDeviceKey() {
        assertEquals(listOf("dev-1"), MobileCredentialHostCheck.hosts(log))
        val good = certificate()
        assertArrayEquals(devicePub, (MobileCredentialHostCheck.check(log, "dev-1", good, now) as? MobileCredentialHostState.Bound)?.devicePub)
        assertSame(MobileCredentialHostState.Missing, MobileCredentialHostCheck.check(log, "dev-1", null, now))
        assertSame(MobileCredentialHostState.Removed, MobileCredentialHostCheck.check(log, "host-old", good, now))
        assertSame(MobileCredentialHostState.Removed, MobileCredentialHostCheck.check(log, "nobody", good, now))

        val bytes = good.certificate.statement + 0.toByte()
        for ((what, certificate) in listOf(
            "another channel key" to certificate(channel = ByteArray(32) { 0x5d }),
            "a stale trust generation" to certificate(trustGen = checkNotNull(log.host("dev-1")).hostTrustGen + 1uL),
            "another host's certificate" to certificate(device = "host-old"),
            "another account's" to certificate(account = "acct-2"),
            "a certificate by a manager that didn't add the host" to certificate(signer = secret("viewer-1")),
            "a removed manager's" to certificate(signer = secret("mgr-old")),
            "another ceremony's transcript" to certificate(nonceS = ByteArray(32) { 0x5f }),
            "trailing bytes" to MobileCredentialCertificate(good.hostTrustGen, MobileCredentialSigned(bytes, signRaw(bytes)), good.hostChannelPub,
                good.nonceA, good.nonceS),
        )) assertTrue("accepted $what", MobileCredentialHostCheck.check(log, "dev-1", certificate, now) is MobileCredentialHostState.Refused)
    }
}

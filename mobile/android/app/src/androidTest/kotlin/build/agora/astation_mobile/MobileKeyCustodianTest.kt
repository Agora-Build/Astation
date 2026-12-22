package build.agora.astation_mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.crypto.tink.subtle.X25519
import java.io.File
import java.nio.ByteBuffer
import java.security.KeyStore
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.*

/** Atem's K rotation v2 vectors (keys-v1.json, and r9-vectors-push-hint.json's `key_needed` part) through the packaged core. */
internal class KeyVectors(context: Context) {
    private fun load(context: Context, name: String) = context.assets.open(name).bufferedReader().use { JSONObject(it.readText()) }
    val root = load(context, "keys-v1.json")
    val push = load(context, "r9-vectors-push-hint.json")
    val membership = load(context, "r9-vectors-membership-log.json")
    private val inputs = root.getJSONObject("inputs")
    val account: String = inputs.getString("account_id")
    val genesis: String = inputs.getString("genesis_hash")
    val now = inputs.getLong("judge_now").toULong()
    private val chain = objects(root.getJSONArray("chain")).map { CustodyVectors.json(it.get("entry")) }
    val kid1 = "b982533d"
    val kid2 = "7a3c9e10"
    val kid3 = "5d1f0c24"

    val clock get() = HostClock(now, 1000uL, "key-vectors")

    fun log(head: Int): MembershipLog = MembershipLog.verify(account, genesis, chain.take(head), clock)

    /** The list at 11 frozen by a sibling of K11. */
    fun frozen(): MembershipLog = log(11).also {
        it.extend(listOf(CustodyVectors.json(root.getJSONObject("frozen").getJSONObject("sibling").get("entry"))), clock)
        assertNotNull(it.frozen())
    }

    fun log(at: Any): MembershipLog = if (at is Int) log(at) else frozen().also { assertEquals("frozen-11", at) }

    fun list(name: String) = objects(root.getJSONArray(name))
    fun ops(name: String) = objects(root.getJSONObject("key_ops").getJSONArray(name))
    fun record(name: String) = (list("statements") + list("grants")).single { it.getString("name") == name }
    fun hex(name: String, field: String) = CustodyVectors.hex(record(name).getString(field))

    fun state(name: String) = KeySignedState(hex(name, "statement_hex"), hex(name, "signature_hex"))
    fun known(name: String) = MobileKeyCustodian.KnownState.read(state(name))
    fun grant(name: String) = KeyGrantWire(hex(name, "statement_hex"), hex(name, "signature_hex"), hex(name, "encapped_key_hex"),
        hex(name, "ciphertext_hex"))

    fun k(kid: String) = CustodyVectors.hex(inputs.getJSONObject("k").getJSONObject(kid).getString("secret"))
    val keys get() = listOf(kid1, kid2, kid3).associateWith(::k)
    val hostPub get() = CustodyVectors.hex(inputs.getJSONObject("host").getString("device_pub"))
    private val hostSecret get() = CustodyVectors.hex(inputs.getJSONObject("host").getString("device_secret"))

    /** A software P-256 `auth_key` for [device] and an X25519 `enc_key` ([enc] or the vectors'). */
    fun keys(device: String, enc: ByteArray? = null): VectorKeys = inputs.getJSONObject("keys").getJSONObject(device).let {
        val secret = enc ?: CustodyVectors.hex(it.getString("enc_secret"))
        VectorKeys(device, CustodyVectors.hex(it.getString("auth_secret")), CustodyVectors.hex(it.getString("auth_pub")), secret,
            X25519.publicFromPrivate(secret))
    }

    fun info(name: String): KeyInfoMessage = keyInfoRead(ops("key_info").single { it.getString("name") == name }.getString("text"))

    /** The seal opened with host-a's device key under [info]. */
    fun open(grant: KeyGrantWire, info: ByteArray): ByteArray = MobileHpke.open(hostSecret, grant.encappedKey, grant.ciphertext, info, ByteArray(0))

    companion object {
        fun objects(array: JSONArray) = (0 until array.length()).map(array::getJSONObject)
        fun strings(array: JSONArray) = (0 until array.length()).map(array::getString)

        fun code(error: Throwable): String = when (error) {
            is AtemException.Keys -> error.code
            is AtemException.Push -> error.code
            is AtemException.Invalid -> error.code
            else -> error.toString()
        }
    }
}

@RunWith(AndroidJUnit4::class)
class MobileKeyCustodianTest {
    private val v = KeyVectors(InstrumentationRegistry.getInstrumentation().context)
    private var signatures = 0

    @Before fun loadNativeLibrary() = uniffiEnsureInitialized()

    private fun signer(device: String): MobileKeySigner {
        val keys = v.keys(device)
        return MobileKeySigner(device) { request -> signatures += 1; keys.signRaw(request.input) }
    }

    private fun custodian(device: String = "dev-mac", keys: List<String>? = null, states: List<String> = emptyList(),
        retired: Set<String> = emptySet(), committed: String? = null) =
        MobileKeyCustodian(device, keys?.let { names -> v.keys.filterKeys { it in names } } ?: v.keys, states.map(v::known), retired, committed)

    private fun refuses(code: String, block: () -> Unit) {
        assertEquals(code, KeyVectors.code(assertThrows(AtemException::class.java, block)))
    }

    private val report get() = v.info("on_needed").migration!!

    // The order and the statements

    @Test fun theOrderAndTheCustodiansAtEveryHead() {
        for (row in v.list("heads")) {
            val seq = row.getInt("seq")
            val head = MobileKeyCustodian.Head.of(v.log(seq), "dev-mac", listOf("host-a", "host-b"),
                listOf("dev-phone", "dev-laptop", "dev-desk", "dev-ipad", "dev-newmac", "svc-discord", "host-a", "recovery"))
            assertEquals("head $seq", if (row.isNull("current_kid")) null else row.getString("current_kid"), head.currentKid)
            assertEquals("head $seq", KeyVectors.strings(row.getJSONArray("listed")), head.listed)
            assertEquals("head $seq", KeyVectors.strings(row.getJSONArray("custodians")).toSet(), head.custodians)
            assertEquals("head $seq", if (seq == 15) setOf("host-a", "host-b") else setOf("host-a"), head.hosts)
            assertEquals("head $seq", row.getString("hash"), head.hash)
            assertFalse(head.frozen)
        }
        assertTrue(MobileKeyCustodian.Head.of(v.frozen(), "dev-mac", listOf("host-a")).frozen)
    }

    @Test fun statesReplayTheBuildersBytesAndSignWithTheDevicesKey() {
        val cases = listOf(Triple("S1", 8, Triple("dev-mac", KeyModeKind.ENABLING, v.kid1)), Triple("S2", 8, Triple("dev-mac", KeyModeKind.ON, v.kid1)),
            Triple("S4", 11, Triple("dev-mac", KeyModeKind.ENABLING, v.kid2)), Triple("S5", 11, Triple("dev-mac", KeyModeKind.ON, v.kid2)),
            Triple("S6", 11, Triple("dev-laptop", KeyModeKind.ENABLING, v.kid2)), Triple("S21", 17, Triple("dev-mac", KeyModeKind.ENABLING, v.kid3)),
            Triple("S22", 17, Triple("dev-mac", KeyModeKind.ON, v.kid3)))
        for ((name, seq, fields) in cases) {
            val (device, mode, kid) = fields
            val log = v.log(seq)
            val vector = v.state(name)
            keyStateRequest(log, device, mode, kid).use { request ->
                assertArrayEquals(name, vector.statement, request.statementBytes())
                val signing = request.signingRequest(device)
                assertEquals(name, SigningPurpose.KEY_STATE, signing.purpose)
                assertEquals(name, "atem-account-state-v2", signing.label)
                assertArrayEquals(name, vector.statement, signing.input)
                MobileKeySigner.validate(signing, device, device)
                // The vectors' RFC 6979 signature finishes to the vectors' wire.
                val replayed = (request.finish(vector.signature) as KeySigned.State).state
                assertArrayEquals(name, vector.signature, replayed.signature)
                assertEquals(name, canonicalJson(CustodyVectors.json(v.record(name).get("wire"))), canonicalJson(keyStateToJson(replayed)))
            }
            // This device's own signature through the signer.
            val own = keyStateRequest(log, device, mode, kid).use { (signer(device).sign(it) as KeySigned.State).state }
            assertArrayEquals(name, vector.statement, own.statement)
            assertEquals(name, device, keyCheckState(log, own.statement, own.signature).signer)
            val known = MobileKeyCustodian.KnownState.read(own)
            assertEquals(name, v.record(name).getString("state_hash"), known.stateHash)
            assertEquals(name, listOf<Any>(mode, kid, device, v.account), listOf<Any>(known.mode, known.kid, known.signer, known.account))
        }
        // A high S is normalized to the low one.
        keyStateRequest(v.log(11), "dev-mac", KeyModeKind.ON, v.kid2).use { request ->
            assertArrayEquals(v.state("S5").signature, (request.finish(v.state("S9").signature) as KeySigned.State).state.signature)
        }
        refuses("malformed") { v.known("S11") }
        refuses("malformed") { v.known("S19") }
    }

    @Test fun grantsSealTheHeldKeyToTheHostsDeviceKeyUnderV2Info() {
        val host = KeyHost("host-a", v.hostPub)
        for ((name, seq, signerKid) in listOf(Triple("G1", 8, "dev-mac" to v.kid1), Triple("G2", 11, "dev-mac" to v.kid2),
            Triple("G3", 11, "dev-laptop" to v.kid2), Triple("G16", 17, "dev-mac" to v.kid3))) {
            val (device, kid) = signerKid
            val info = keyGrantInfo(v.account, "host-a", host.devicePub, kid)
            assertArrayEquals(name, v.hex(name, "info_hex"), info)
            val vector = v.grant(name)
            assertArrayEquals("$name: the vectors' seal", v.k(kid), v.open(vector, info))
            assertArrayEquals(name, vector.ciphertext, keyGrantFromJson(CustodyVectors.json(v.record(name).get("wire"))).ciphertext)

            val grant = keyGrantRequest(v.log(seq), device, host, kid, v.k(kid)).use { request ->
                val signing = request.signingRequest(device)
                assertEquals(name, listOf(true, false, true),
                    listOf(signing.purpose == SigningPurpose.KEY_GRANT, signing.freshConfirmation, signing.label == "atem-grant-v2"))
                (signer(device).sign(request) as KeySigned.Grant).grant
            }
            val fields = keyGrantParse(grant.statement)
            val expected = keyGrantParse(vector.statement)
            assertEquals(name, listOf(expected.account, expected.signer, expected.deviceId, expected.kid),
                listOf(fields.account, fields.signer, fields.deviceId, fields.kid))
            assertArrayEquals(name, expected.devicePub, fields.devicePub)
            assertEquals(name, hashFields(listOf(grant.encappedKey, grant.ciphertext)), fields.sealedHash)
            assertFalse("$name: a fresh ephemeral", grant.encappedKey.contentEquals(vector.encappedKey))
            assertArrayEquals(name, v.k(kid), v.open(grant, info))
        }
    }

    @Test fun theBuildersRefuseBeforeAnySignatureAsAHostWould() {
        val at11 = v.log(11)
        val host = KeyHost("host-a", v.hostPub)
        for ((signer, kid, code) in listOf(Triple("dev-mac", v.kid1, "not_current_kid"), Triple("dev-mac", "00000000", "kid_not_listed"),
            Triple("dev-phone", v.kid2, "signer_not_manager"), Triple("dev-desk", v.kid2, "signer_not_p256"), Triple("dev-nobody", v.kid2, "signer_unknown"))) {
            refuses(code) { keyStateRequest(at11, signer, KeyModeKind.ON, kid).close() }
        }
        refuses("mismatch") { keyGrantRequest(at11, "dev-mac", KeyHost("host-b", host.devicePub), v.kid2, v.k(v.kid2)).close() }
        refuses("signer_not_manager") { keyStateRequest(v.frozen(), "dev-mac", KeyModeKind.ON, v.kid2).close() }

        // The custodian's put: a demoted manager signs nothing, and a host no longer listed gets no grant.
        refuses("signer_not_manager") {
            custodian("dev-phone", states = listOf("S4")).put(MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), emptyList()),
                v.info("on_needed"), at11, signer("dev-phone"))
        }
        val removed = v.info("lacking").copy(deviceId = "host-b")
        refuses("mismatch") { custodian().put(MobileKeyCustodian.Answer.Put(null, listOf(v.kid2)), removed, at11, signer("dev-mac")) }
        // Nothing under a retired kid, `enabling` only for the kid this device committed, `on` only after the report.
        fun invalid(subject: MobileKeyCustodian, answer: MobileKeyCustodian.Answer, info: KeyInfoMessage) =
            assertThrows(IllegalArgumentException::class.java) { subject.put(answer, info, at11, signer("dev-mac")) }
        invalid(custodian(retired = setOf(v.kid1)), MobileKeyCustodian.Answer.Put(null, listOf(v.kid1)), v.info("lacking"))
        invalid(custodian(), MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ENABLING, v.kid2), emptyList()), v.info("state_needed"))
        invalid(custodian(states = listOf("S4")), MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), emptyList()),
            v.info("state_needed"))
        invalid(custodian(states = listOf("S4", "S5")), MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Send(v.known("S5")), emptyList()),
            v.info("state_needed"))
        invalid(custodian(), MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), emptyList()), v.info("on_needed"))
        assertEquals(0, signatures)
    }

    @Test fun noOnIsSignedOrSentBesideAReportThatLeftRows() {
        val at11 = v.log(11)
        val left = v.info("migrating_with_rows_left")
        assertTrue("the report checks", keyVerifyMigrationReport(v.k(v.kid2), v.account, "host-a", v.kid2, v.known("S4").stateHash, left.migration!!))
        val subject = custodian(states = listOf("S4", "S5"))
        for (plan in listOf(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), MobileKeyCustodian.StatePlan.Send(v.known("S5")))) {
            assertThrows(IllegalArgumentException::class.java) {
                subject.put(MobileKeyCustodian.Answer.Put(plan, emptyList()), left, at11, signer("dev-mac"))
            }
        }
        assertEquals(0, signatures)
        val none = v.info("on_needed")
        val answer = subject.answer(none, "host-a", subject.head(at11, "host-a"))
        assertEquals("a later report that left none", MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Send(v.known("S5")), emptyList()), answer)
        assertNotNull(subject.put(answer, none, at11, signer("dev-mac")))
    }

    @Test fun everyStateIsJudgedAtEveryHeadAsTheVectorsSay() {
        val logs = mutableMapOf<String, MembershipLog>()
        var judged = 0
        for (row in v.list("judgements").filter { it.getString("kind") == "state" }) {
            val at = row.get("head")
            val log = logs.getOrPut(at.toString()) { v.log(at) }
            val item = row.getString("item")
            val state = v.state(item)
            val code = try { MobileKeyCustodian.KnownState.verified(state.statement, state.signature, log); null }
                catch (error: AtemException) { KeyVectors.code(error) }
            assertEquals("$item at $at", if (row.isNull("code")) null else row.getString("code"), code)
            judged += 1
        }
        assertEquals(264, judged)
    }

    // The ops

    @Test fun theKeyOpsReadOrRefuseAsTheVectorsSay() {
        for (row in v.ops("key_info")) {
            val valid = try { keyInfoRead(row.getString("text")); true } catch (_: AtemException) { false }
            assertEquals("key_info ${row.getString("name")}", row.getBoolean("valid"), valid)
        }
        for (row in v.ops("key_put_result")) {
            val valid = try { keyPutResultRead(row.getString("text")); true } catch (_: AtemException) { false }
            assertEquals("key_put_result ${row.getString("name")}", row.getBoolean("valid"), valid)
        }
        val id = "aaaaaaaa-0000-4000-8000-0000000000f1"
        assertEquals(canonicalJson(v.ops("key_get").first().getString("text")), canonicalJson(keyGetMessage(id)))
        val both = v.ops("key_put").single { it.getString("name") == "state_and_grants" }.getString("text")
        assertEquals(canonicalJson(both), canonicalJson(keyPutMessage(id, v.state("S4"), listOf(v.grant("G2"), v.grant("G1")))))
        refuses("malformed") { keyPutMessage(id, null, emptyList()) }
        refuses("malformed") { keyPutMessage(id, null, List(9) { v.grant("G1") }) }
        assertTrue(keysAllowed(listOf("host.unlock", "host.keys")))
        assertFalse(keysAllowed(listOf("host.unlock")))

        val answers = KeyVectors.objects(v.root.getJSONObject("key_ops").getJSONArray("answers"))
        assertEquals(4, answers.size)
        for (row in answers) {
            assertEquals(row.getBoolean("answers"), MobileKeyCustodian.answers(keyPutResultRead(row.getString("result")), id, true, 2))
        }

        // The replies arrive as `session` family events.
        val infoText = v.ops("key_info").single { it.getString("name") == "lacking" }.getString("text")
        val read = MobileKeyCustodian.Reply.read(ClientEvent.Family("session", "key_info", infoText)) as MobileKeyCustodian.Reply.Info
        assertEquals(v.info("lacking").held, read.info.held)
        val resultText = v.ops("key_put_result").first().getString("text")
        assertEquals(MobileKeyCustodian.Reply.Result(keyPutResultRead(resultText)), MobileKeyCustodian.Reply.read("key_put_result", resultText))
        assertNull(MobileKeyCustodian.Reply.read(ClientEvent.Family("session", "unlock_result", "{}")))
        assertNull(MobileKeyCustodian.Reply.read(ClientEvent.Family("terminal", "key_info", infoText)))
        assertThrows(AtemException::class.java) { MobileKeyCustodian.Reply.read("key_info", "{}") }
    }

    @Test fun theMigrationReportsCheckOnlyWithTheirKidsKeyHostAndState() {
        val migration = v.root.getJSONObject("migration_reports")
        val reports = KeyVectors.objects(migration.getJSONArray("reports"))
        for (row in KeyVectors.objects(migration.getJSONArray("checks"))) {
            val named = reports.single { it.getString("name") == row.getString("report") }
            // A check's `remaining` stands in for the report's: the proof binds it.
            val report = KeyMigrationReport(named.getString("kid"), named.getString("state_hash"), row.getLong("remaining").toULong(),
                named.getString("key_proof"))
            val verified = keyVerifyMigrationReport(v.k(row.getString("k_kid")), row.getString("account"), row.getString("device_id"),
                row.getString("kid"), row.getString("state_hash"), report)
            assertEquals(row.toString(), row.getBoolean("verified"), verified)
        }
        assertEquals(v.known("S4").stateHash, report.stateHash)
        // The production check behind the answer.
        val two = custodian(states = listOf("S4")).head(v.log(11), "host-a")
        assertEquals(MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), emptyList()),
            custodian(states = listOf("S4")).answer(v.info("on_needed"), "host-a", two))
        val tampered = v.info("on_needed").copy(migration = report.copy(keyProof = report.keyProof.reversed()))
        assertEquals(MobileKeyCustodian.Answer.NoPut(MobileKeyCustodian.Reason.ReportRefused), custodian(states = listOf("S4")).answer(tampered, "host-a", two))
    }

    // The put and its result

    @Test fun thePutSignsAndSealsWhatTheAnswerSays() {
        val log = v.log(11)
        val subject = custodian(states = listOf("S4"))
        val lacking = v.info("lacking")
        val answer = subject.answer(lacking, "host-a", subject.head(log, "host-a"))
        assertEquals(MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Send(v.known("S4")), listOf(v.kid2)), answer)
        val put = subject.put(answer, lacking, log, signer("dev-mac"))!!
        assertArrayEquals(v.state("S4").statement, put.state!!.statement)
        assertFalse(put.signed)
        assertEquals(listOf(v.kid2), put.grantKids)
        assertEquals(listOf(MobileKeyCustodian.Outcome.Item.State(KeyModeKind.ENABLING, v.kid2), MobileKeyCustodian.Outcome.Item.Grant(v.kid2)), put.items)
        val info = keyGrantInfo(v.account, "host-a", v.hostPub, v.kid2)
        assertArrayEquals(v.k(v.kid2), v.open(put.grants[0], info))
        assertEquals("dev-mac", keyGrantParse(put.grants[0].statement).signer)
        keyPutMessage("aaaaaaaa-0000-4000-8000-0000000000f1", put.state, put.grants)
        assertEquals(1, signatures)

        val onNeeded = v.info("on_needed")
        val on = subject.answer(onNeeded, "host-a", subject.head(log, "host-a"))
        assertEquals(MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Sign(KeyModeKind.ON, v.kid2), emptyList()), on)
        val signed = subject.put(on, onNeeded, log, signer("dev-mac"))!!
        assertTrue(signed.signed)
        assertTrue(signed.grants.isEmpty())
        val known = signed.known!!
        assertEquals(listOf<Any>(KeyModeKind.ON, v.kid2, "dev-mac"), listOf<Any>(known.mode, known.kid, known.signer))
        assertArrayEquals(v.state("S5").statement, known.statement)
        keyCheckState(log, known.statement, known.signature)
        assertNull(subject.put(MobileKeyCustodian.Answer.NoPut(MobileKeyCustodian.Reason.Satisfied), onNeeded, log, signer("dev-mac")))
        assertThrows("another device's signer", IllegalArgumentException::class.java) { subject.put(on, onNeeded, log, signer("dev-laptop")) }
    }

    @Test fun aResultIsReadAgainstTheSignedPut() {
        val log = v.log(11)
        val subject = custodian(states = listOf("S4", "S5"))
        val two = subject.head(log, "host-a")
        val info = v.info("on_needed").copy(held = emptyList(), lacking = v.kid2, need = null)
        val put = subject.put(MobileKeyCustodian.Answer.Put(MobileKeyCustodian.StatePlan.Send(v.known("S5")), listOf(v.kid2)), info, log, signer("dev-mac"))!!
        val id = "aaaaaaaa-0000-4000-8000-0000000000f1"
        val result = keyPutResultRead("""{"type":"session","data":{"v":1,"op":"key_put_result","id":"aaaaaaaa-0000-4000-8000-0000000000f2","re":"$id","state":{"outcome":"applied"},"grants":[{"outcome":"pending","code":"locked"}]}}""")
        val outcome = subject.outcome(result, put, id, two)!!
        assertEquals(setOf(v.kid1), outcome.retire)
        assertEquals(listOf(MobileKeyCustodian.Outcome.Item.Grant(v.kid2)), outcome.pending.map { it.item })
    }

    // The identity's signer

    @Test fun theIdentitySignsItsOwnKeyStatementsRoutinely() {
        val context: Context = ApplicationProvider.getApplicationContext()
        val issuer = "https://auth.dev.agora.build"
        val account = "keys-test-" + UUID.randomUUID()
        val scope = hashFields(listOf("astation-native-device-identity-v1", issuer, account).map { it.toByteArray() })
        try {
            MobileDeviceIdentity.open(context, issuer, account).use { identity ->
                val device = identity.deviceId
                fun statement(signer: String) = listOf("atem-account-state-v2", v.account, signer, "enabling", v.kid2).map { it.toByteArray() }
                    .fold(ByteArray(0)) { bytes, field -> bytes + ByteBuffer.allocate(4).putInt(field.size).array() + field }
                fun request(input: ByteArray, purpose: SigningPurpose = SigningPurpose.KEY_STATE) =
                    SignRequest(device, purpose, true, "atem-account-state-v2", input, null)
                val own = request(statement(device))
                assertTrue("routine, never prompting", CustodyVectors.verify(identity.authPublicKey, own.input, identity.signKeyStatement(own)))
                for (bad in listOf(request(statement("dev-mac")), request(statement(device), SigningPurpose.CHANNEL))) {
                    assertThrows(MobileDeviceIdentityFailure::class.java) { identity.signKeyStatement(bad) }
                }
                keyStateRequest(v.log(11), "dev-mac", KeyModeKind.ENABLING, v.kid2).use { other ->
                    assertThrows("another device's statement", MobileDeviceIdentityFailure::class.java) { identity.keySigner().sign(other) }
                }
            }
        } finally {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            for (kind in listOf("auth", "wrap")) store.deleteEntry("build.agora.astation.device.$kind.$scope")
            File(context.noBackupFilesDir, "device-identities-v1").listFiles()?.filter { it.name.startsWith("$scope.") }?.forEach { it.delete() }
        }
    }

    // Hints

    private fun hintLog(): MembershipLog = MembershipLog.verify(v.membership.getString("account_id"), v.membership.getString("genesis_hash"),
        KeyVectors.objects(v.membership.getJSONArray("log")).map { CustodyVectors.json(it.get("entry")) }, HostClock(1_793_264_001_000uL, 1000uL, "key-hints"))

    private fun hints(device: String) =
        MobileKeyHints(device, MobileCustodyKeys.ENC, v.keys(device, CustodyVectors.hex(v.push.getJSONObject("recipient_secrets").getString(device))))

    @Test fun keyNeededHintsOpenForTheirRecipientAndResolvedOnesWin() {
        val log = hintLog()
        val now = v.push.getLong("verifier_now").toULong()
        val array = v.push.getJSONArray("key_needed")
        val texts = (0 until array.length()).map { CustodyVectors.json(array.get(it)) }
        val details = KeyVectors.objects(v.push.getJSONArray("key_needed_details"))
        assertEquals(5, texts.size)
        fun need(index: Int) = verifyKeyHint(texts[index], log, now, PushVerifier.CLIENT).need()
        fun plain(index: Int) = JSONObject(details[index].getString("plain_jcs")).let {
            it.getString("kid") to KeyNeedKind.valueOf(it.getString("need").uppercase())
        }
        val mac = hints("dev-mac")
        val phone = hints("dev-phone")
        val (kid0, need0) = plain(0)
        val (kid1, need1) = plain(1)
        val (kid2, need2) = plain(2)
        assertEquals(MobileKeyHints.Event.Open(need(0), kid0, need0, 1_793_264_907_000uL), mac.receive(texts[0], log, now))
        assertNull("dev-phone's", mac.receive(texts[1], log, now))
        assertNull("a repeat", mac.receive(texts[0], log, now))
        assertEquals(MobileKeyHints.Event.Open(need(2), kid2, need2, 1_793_264_910_000uL), mac.receive(texts[2], log, now))
        assertEquals(listOf(v.kid2, v.kid2), listOf(kid0, kid2))
        assertEquals(listOf(KeyNeedKind.GRANT, KeyNeedKind.ON), listOf(need0, need2))
        assertFalse(mac.isResolved(need(0)))
        assertEquals(MobileKeyHints.Event.Resolved(need(3), KeyReason.APPLIED), mac.receive(texts[3], log, now))
        assertEquals(MobileKeyHints.Event.Resolved(need(4), KeyReason.ENDED), mac.receive(texts[4], log, now))
        assertTrue(mac.isResolved(need(0)))
        assertNull("an open after its resolved", mac.receive(texts[0], log, now))

        assertEquals("resolved first", MobileKeyHints.Event.Resolved(need(1), KeyReason.APPLIED), phone.receive(texts[3], log, now))
        assertNull(phone.receive(texts[1], log, now))
        val late = hints("dev-phone")
        assertEquals(MobileKeyHints.Event.Open(need(1), kid1, need1, 1_793_264_907_000uL), late.receive(texts[1], log, now))
        assertNull("dev-mac's", late.receive(texts[0], log, now))

        // The relay's verdicts as the hints come, through the core's book.
        for (row in KeyVectors.objects(v.push.getJSONArray("key_needed_sequences"))) {
            val book = PushHintBook()
            val verdicts = mutableListOf<String>()
            val indices = row.getJSONArray("hints")
            for (i in 0 until indices.length()) {
                verdicts += when (book.offerKey(verifyKeyHint(texts[indices.getInt(i)], log, now, PushVerifier.RELAY))) {
                    HintOffer.ACCEPTED -> "accepted"
                    HintOffer.IDEMPOTENT -> "idempotent"
                    HintOffer.IGNORED_AFTER_RESOLVED -> "ignored_after_resolved"
                }
            }
            assertEquals(row.optString("name"), KeyVectors.strings(row.getJSONArray("verdicts")), verdicts)
        }
    }

    @Test fun refusedKeyHintsAreRefusedByTheReader() {
        val log = hintLog()
        val array = v.push.getJSONArray("key_needed")
        val texts = (0 until array.length()).map { CustodyVectors.json(array.get(it)) }
        val cases = KeyVectors.objects(v.push.getJSONArray("key_needed_invalid"))
        assertEquals(31, cases.size)
        var refused = 0
        for (row in cases) {
            val name = row.getString("name")
            val at = row.getLong("now").toULong()
            val expected = row.getString("client")
            val reader = hints("dev-phone")
            val book = row.getJSONArray("book")
            for (i in 0 until book.length()) reader.receive(texts[book.getInt(i)], log, at)
            try {
                reader.receive(CustodyVectors.json(row.get("hint")), log, at)
                assertEquals(name, "accepted", expected)
            } catch (_: MobileKeyHints.OpenFailed) {
                // Taken by the book; its seal (bound to the changed fields) is opened on the next copy.
                assertEquals(name, "accepted", expected)
            } catch (error: AtemException) {
                assertEquals(name, expected, KeyVectors.code(error))
                refused += 1
            }
        }
        assertEquals(25, refused)
        // Another kind's verifier refuses the key hints.
        refuses("malformed") { verifyUnlockHint(texts[0], log, 1_793_264_005_000uL, PushVerifier.CLIENT) }
    }
}

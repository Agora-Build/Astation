package build.agora.astation_mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.google.crypto.tink.subtle.X25519
import com.google.crypto.tink.subtle.Ed25519Sign
import java.io.File
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SignLabelKind
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.signingInput
import uniffi.atem_client_ffi.uniffiEnsureInitialized
import uniffi.atem_client_ffi.verifySignature
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifierInventory
import uniffi.atem_client_ffi.verifierReportChallenge
import uniffi.atem_client_ffi.verifierReportProcess
import uniffi.atem_client_ffi.verifyVerifierReport

@RunWith(AndroidJUnit4::class)
class MobileDeviceIdentityTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val issuer = "https://auth.dev.agora.build"
    private val account = "identity-test-" + UUID.randomUUID()
    private lateinit var scope: String
    private val identities = mutableListOf<MobileDeviceIdentity>()

    @Before fun setUp() {
        uniffiEnsureInitialized()
        scope = hashFields(listOf("astation-native-device-identity-v1", issuer, account).map { it.toByteArray() })
    }

    @After fun removeOnlyThisTestsKeys() {
        identities.forEach { it.close() }
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        for (kind in listOf("auth", "wrap")) store.deleteEntry("build.agora.astation.device.$kind.$scope")
        File(context.noBackupFilesDir, "device-identities-v1").listFiles()?.filter { it.name.startsWith(scope + ".") }?.forEach { it.delete() }
    }

    private fun open(existingOnly: Boolean = false): MobileDeviceIdentity =
        MobileDeviceIdentity.open(context, issuer, account, existingOnly).also { identities += it }
    private fun request(identity: MobileDeviceIdentity) = SignRequest(identity.deviceId, SigningPurpose.CHANNEL, false,
        "atem-ch1-client-sig-v1", signingInput(SignLabelKind.CHANNEL_CLIENT, ByteArray(32) { 7 }), null)

    private fun reportLog(identity: MobileDeviceIdentity, owner: String = "protocol-account"): MembershipLog {
        val body = JSONObject().put("type", "atem-membership-entry").put("v", 1).put("account_id", owner)
            .put("seq", 1).put("prev_hash", "0".repeat(64)).put("action", "genesis")
            .put("signer", identity.deviceId).put("signed_at", 1_792_400_000_000L)
            .put("member", JSONObject().put("device_id", identity.deviceId).put("kind", "native")
                .put("roles", org.json.JSONArray(listOf("control", "manage", "view")))
                .put("auth_key", JSONObject().put("alg", "p256").put("pub", MobileDeviceEnrollment.text(identity.authPublicKey)))
                .put("enc_key", JSONObject().put("alg", "x25519").put("pub", MobileDeviceEnrollment.text(identity.encryptionPublicKey))))
            .put("recovery_key", JSONObject().put("alg", "ed25519")
                .put("pub", MobileDeviceEnrollment.text(Ed25519Sign.KeyPair.newKeyPair().publicKey)))
        val objectJSON = JSONObject().put("body", body).put("sig", MobileDeviceEnrollment.text(ByteArray(64)))
        val input = signedObjectInfo(objectJSON.toString()).signingInput
        val key = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            .getKey("build.agora.astation.device.auth.$scope", null) as PrivateKey
        val signature = Signature.getInstance("SHA256withECDSA").run { initSign(key); update(input); sign() }
        objectJSON.put("sig", MobileDeviceEnrollment.text(MobileP256Signature.fromDER(signature)))
        val entry = objectJSON.toString()
        return MembershipLog.verify(owner, signedObjectInfo(entry).entryHash!!, listOf(entry),
            HostClock(1_792_400_000_000uL, 100uL, "android-report-tests"))
    }

    @Test fun reportingLoadNeverCreatesKeysAndRestoresOnlyTheExistingIdentity() {
        val failure = assertThrows(MobileDeviceIdentityFailure::class.java) { open(existingOnly = true) }
        assertEquals("missing_identity", failure.reason)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        for (kind in listOf("auth", "wrap")) assertFalse(store.containsAlias("build.agora.astation.device.$kind.$scope"))
        val first = open()
        val id = first.deviceId
        val file = File(context.noBackupFilesDir, "device-identities-v1/$scope.bin")
        val saved = file.readBytes()
        first.close()
        val restored = open(existingOnly = true)
        assertEquals(id, restored.deviceId)
        assertArrayEquals(saved, file.readBytes())
        restored.close()
        file.writeBytes(byteArrayOf(0))
        assertThrows(Exception::class.java) { open(existingOnly = true) }
        assertArrayEquals(byteArrayOf(0), file.readBytes())
    }

    @Test fun verifierReportUsesTheLoadedCoreAndExistingKeystoreKeyWithoutOwnerPrompts() {
        val identity = open()
        val file = File(context.noBackupFilesDir, "device-identities-v1/$scope.bin")
        val saved = file.readBytes()
        val wall = 1_792_400_000_000uL
        val challenge = verifierReportChallenge("member:${identity.deviceId}", "astation-android", "https://station.example",
            1uL, wall, wall + 30_000uL)
        reportLog(identity).use { log ->
            val anchor = MobileVerifierReportAnchor(log)
            fun report(station: String = "https://station.example", current: Boolean = true): String =
                identity.verifierReport(log, anchor, challenge, "astation-android", station, wall) { current }
            val verified = verifyVerifierReport(log, report(), challenge, wall)
            assertEquals(verifierReportProcess(), verified.process)
            assertEquals(verifierInventory(), verified.inventory)
            assertTrue(verified.atHead)
            assertArrayEquals(saved, file.readBytes())
            assertThrows(Exception::class.java) { report(station = "https://other.example") }
            assertThrows(Exception::class.java) { report(current = false) }
            reportLog(identity, owner = "another-account").use { other ->
                assertThrows(Exception::class.java) {
                    identity.verifierReport(other, anchor, challenge, "astation-android", "https://station.example", wall) { true }
                }
            }
            file.writeBytes(byteArrayOf(0))
            assertThrows(Exception::class.java) { report() }
            file.writeBytes(saved)
            assertThrows(Exception::class.java) { report() } // Uncertain storage requires reload.
        }
    }

    @Test fun keystoreIdentitySurvivesReloadAndItsPrivateSigningKeyCannotBeExported() {
        val first = open()
        val id = first.deviceId
        val auth = first.authPublicKey
        val encryption = first.encryptionPublicKey
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        assertNull(store.getKey("build.agora.astation.device.auth.$scope", null).encoded)
        assertNull(store.getKey("build.agora.astation.device.wrap.$scope", null).encoded)
        assertThrows(Exception::class.java) { MobileDeviceIdentity.open(context, issuer, account) }
        first.close()
        val restored = open()
        assertEquals(id, restored.deviceId)
        assertArrayEquals(auth, restored.authPublicKey)
        assertArrayEquals(encryption, restored.encryptionPublicKey)
        restored.authPublicKey.fill(0)
        assertArrayEquals(auth, restored.authPublicKey)
        val peer = X25519.generatePrivateKey()
        assertArrayEquals(X25519.computeSharedSecret(peer, encryption), restored.sharedSecret(X25519.publicFromPrivate(peer)))
        assertThrows(Exception::class.java) { restored.sharedSecret(ByteArray(32)) }
    }

    @Test fun aRefusedFirstEntryLeavesThePhoneAsItWasBeforeSetup() = runBlocking {
        val station = "https://station.example"
        val identity = open()
        val device = identity.deviceId
        suspend fun setUp() = identity.firstManagerGenesis(station, "protocol-account",
            { HostClock(1_792_400_000_000uL, 100uL, "android-setup-tests") }, { true }) { true }.getString("entry")
        val refused = setUp()
        assertEquals("a lost reply sends the same one", refused, setUp())
        assertThrows(Exception::class.java) { identity.discardFirstManager(station, "another entry") }
        assertNotNull(identity.homeCheckpoint(station))

        identity.discardFirstManager(station, refused)
        // What an invitation and the Recovery Kit start from.
        assertNull(identity.homeCheckpoint(station))
        val next = setUp()
        assertNotEquals("a new list", signedObjectInfo(refused).entryHash, signedObjectInfo(next).entryHash)
        assertEquals("the same device", device, identity.deviceId)

        identity.homeCheckpoint(station, requireNotNull(identity.homeCheckpoint(station)).put("committed", true))
        assertThrows("the Station holds this one", Exception::class.java) { identity.discardFirstManager(station, next) }
        assertNotNull(identity.homeCheckpoint(station))
    }

    @Test fun rowsRequestsAreSignedRoutinelyAndNothingElseIs() {
        val identity = open()
        val genesis = "12".repeat(32)
        val path = "/api/memory/batch?id=${identity.deviceId}&genesis=$genesis"
        val body = """{"ops":[]}""".toByteArray()
        fun input(path: String) = MobileRowsRequest.input(identity.deviceId, genesis, "POST", path, body, 1_798_761_600_000L)
        val headers = MobileRowsRequest.headers(identity.deviceId, genesis, "POST", path, body, 1_798_761_600_000L,
            identity::signRowsRequest)
        assertEquals("1798761600000", headers[MobileRowsRequest.TIME_HEADER])
        MobileManagerRequest.verify(PublicKeyData(KeyAlg.P256, identity.authPublicKey),
            headers.getValue(MobileRowsRequest.SIGNATURE_HEADER), input(path))
        assertThrows("another label", MobileDeviceIdentityFailure::class.java) {
            identity.signRowsRequest(MobileCustodyRead.input("CQ".repeat(22), identity.deviceId, genesis, "host-a"))
        }
        assertThrows(MobileDeviceIdentityFailure::class.java) { identity.signCustodyRead(input(path)) }
        assertThrows("oversized", MobileDeviceIdentityFailure::class.java) { identity.signRowsRequest(input(path + "a".repeat(4096))) }
    }

    @Test fun credentialStatementsAreSignedByThisManagerAfterTheOwnersCheck() = runBlocking {
        val identity = open()
        val log = reportLog(identity)
        var approve = false
        val asked = mutableListOf<String>()
        val signer = identity.credentialSigner(log, { true }) { asked += it; approve }
        val statement = ByteArray(48) { 9 }
        fun request(purpose: SigningPurpose, label: String = "atem-cred-row-v1") =
            SignRequest(identity.deviceId, purpose, purpose == SigningPurpose.CREDENTIALS, label, statement, null)
        fun verify(signature: ByteArray) =
            MobileManagerRequest.verify(PublicKeyData(KeyAlg.P256, identity.authPublicKey), MobileManagerCoding.text(signature), statement)
        val summary = MobileCredentialSummary("Save NPM_TOKEN in Global.", listOf("Update the list of names."))
        try { signer.sign(listOf(request(SigningPurpose.CREDENTIALS)), summary); fail("Owner denied") }
        catch (failure: MobileCredentialFailure) { assertEquals(MobileCredentialFailure.CANCELLED, failure.reason) }
        approve = true
        verify(signer.sign(listOf(request(SigningPurpose.CREDENTIALS)), summary).single())
        assertEquals(List(2) { "Save NPM_TOKEN in Global. Update the list of names." }, asked)

        // A routine commit asks nothing; a statement that needs the owner, or a grant, is never signed as one.
        verify(signer.signRoutine(listOf(request(SigningPurpose.CREDENTIALS_ROUTINE))).single())
        try { signer.signRoutine(listOf(request(SigningPurpose.CREDENTIALS))); fail("Unconfirmed") }
        catch (failure: MobileCredentialFailure) { assertEquals(MobileCredentialFailure.REFUSED, failure.reason) }
        try { signer.signRoutine(listOf(request(SigningPurpose.CREDENTIALS_ROUTINE, "atem-cred-grant-v1"))); fail("A routine grant") }
        catch (_: MobileDeviceIdentityFailure) { }
        try { signer.sign(listOf(request(SigningPurpose.CREDENTIALS, "atem-account-state-v2")), summary); fail("Another label") }
        catch (_: MobileDeviceIdentityFailure) { }
        assertEquals(2, asked.size)
    }

    @Test fun theCredentialKeystoreIsSealedPerListAndSurvivesReload() {
        val first = open()
        val genesis = "12".repeat(32)
        val other = "34".repeat(32)
        val preferences = context.getSharedPreferences("mobile.home-manager.v1", Context.MODE_PRIVATE)
        fun slot(genesis: String) =
            hashFields(listOf("astation-phone-credential-keys-v1", scope, first.deviceId, genesis).map { it.toByteArray() })
        try {
            val keystore = first.credentialKeystore(genesis)
            assertNull(keystore.read())
            val data = ByteArray(40_000) { (it % 251).toByte() }
            keystore.write(data)
            assertArrayEquals(data, keystore.read())
            assertFalse("sealed", MobileCredentialWire.text(data).take(64) in preferences.getString(slot(genesis), "").orEmpty())
            assertNull("another list's", first.credentialKeystore(other).read())
            first.close()
            val restored = open(existingOnly = true)
            assertArrayEquals(data, restored.credentialKeystore(genesis).read())
            assertThrows(Exception::class.java) { restored.credentialKeystore("not a hash") }
        } finally {
            preferences.edit().remove(slot(genesis)).remove(slot(other)).commit()
        }
    }

    @Test fun channelSignatureRequiresOwnerApprovalAndSDKTranscriptValidation() = runBlocking {
        val identity = open()
        var foreground = true
        var allowed = false
        var prompts = 0
        var time = 100L
        val signer = identity.channelSigner({ time }, { foreground }, { prompts++; allowed })
        val request = request(identity)
        try { signer.sign(request) { true }; fail("Owner denied") } catch (_: MobileDeviceIdentityFailure) { }
        allowed = true
        val signature = signer.sign(request) { true }
        verifySignature(PublicKeyData(KeyAlg.P256, identity.authPublicKey), SignLabelKind.CHANNEL_CLIENT, ByteArray(32) { 7 }, signature)
        assertEquals(2, prompts)
        signer.sign(request) { true }
        assertEquals(2, prompts)
        time += 300_000
        signer.sign(request) { true }
        assertEquals(3, prompts)
        foreground = false
        try { signer.sign(request) { true }; fail("Background") } catch (_: MobileDeviceIdentityFailure) { }
        foreground = true
        signer.sign(request) { true }
        assertEquals(4, prompts)
        try { signer.sign(request.copy(purpose = SigningPurpose.ENROLL)) { true }; fail("Wrong purpose") }
        catch (_: MobileDeviceIdentityFailure) { }
    }

    @Test fun invalidatedOwnerPromptCannotRestoreSigningAuthority() = runBlocking {
        val identity = open()
        lateinit var signer: MobileDeviceChannelSigner
        signer = identity.channelSigner({ 100L }, { true }, { signer.invalidate(); true })
        try { signer.sign(request(identity)) { true }; fail("Invalidated confirmation") }
        catch (error: MobileDeviceIdentityFailure) { assertEquals("context_changed", error.reason) }
    }

    @Test fun corruptOrMissingSavedRecordNeverReplacesExistingKeystoreKeys() {
        val identity = open()
        val auth = identity.authPublicKey
        val file = File(context.noBackupFilesDir, "device-identities-v1/$scope.bin")
        val original = file.readBytes()
        file.writeBytes(original.copyOf().also { it[15] = (it[15].toInt() xor 1).toByte() })
        assertThrows(Exception::class.java) { identity.sharedSecret(ByteArray(32) { 3 }) }
        identity.close()
        assertThrows(Exception::class.java) { open() }
        file.writeBytes(original)
        val restored = open()
        assertArrayEquals(auth, restored.authPublicKey)
        restored.close()
        assertTrue(file.delete())
        val failure = assertThrows(MobileDeviceIdentityFailure::class.java) { open() }
        assertEquals("incomplete_setup", failure.reason)
    }
}

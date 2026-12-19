package build.agora.astation_mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.security.KeyStore
import java.util.UUID
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.ProviderException
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.uniffiEnsureInitialized

/** The production custody keys on a real Keystore identity: reads signed routinely, a grant only with the owner's
 * approval and `enc` opening only its own seals, all only while attached; and the custodian's own sealed store. */
@RunWith(AndroidJUnit4::class)
class MobileCustodyKeysTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val issuer = "https://auth.dev.agora.build"
    private val account = "custody-test-" + UUID.randomUUID()
    private val genesis = "a".repeat(64)
    private lateinit var scope: String

    @Before fun setUp() {
        uniffiEnsureInitialized()
        scope = hashFields(listOf("astation-native-device-identity-v1", issuer, account).map { it.toByteArray() })
    }

    @After fun removeOnlyThisTestsKeys() {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        for (kind in listOf("auth", "wrap")) store.deleteEntry("build.agora.astation.device.$kind.$scope")
        File(context.noBackupFilesDir, "device-identities-v1").listFiles()?.filter { it.name.startsWith("$scope.") }?.forEach { it.delete() }
    }

    @Test fun theIdentitySignsReadsRoutinelyAndAGrantOnlyWithTheOwnersApproval() {
        val (device, auth, enc) = MobileDeviceIdentity.open(context, issuer, account).use {
            Triple(it.deviceId, it.authPublicKey, it.encryptionPublicKey)
        }
        var opened = 0
        val keys = MobileCustodyKeyProvider(device, auth, enc) {
            opened += 1
            MobileDeviceIdentity.open(context, issuer, account, existingOnly = true)
        }
        val input = MobileCustodyRead.input("CQ".repeat(22), device, genesis, "host-a")
        assertThrows("only while attached", MobileDeviceIdentityFailure::class.java) { keys.signRead(input) }
        keys.attach {}
        assertEquals("an attachment that uses no key opens nothing", 0, opened)

        keys.attach {
            assertTrue(CustodyVectors.verify(auth, input, keys.signRead(input)))
            assertThrows(MobileDeviceIdentityFailure::class.java) { keys.signRead("not a custody read".toByteArray()) }

            val grant = SignRequest(device, SigningPurpose.UNLOCK_GRANT, true, "atem-unlock-grant-v2", ByteArray(48) { 7 }, """{"unlock":1}""")
            assertThrows("no prompt approved it", ProviderException::class.java) { keys.sign(grant) }
            keys.approval.approve(grant)
            assertTrue(CustodyVectors.verify(auth, grant.input, keys.sign(grant)))
            assertThrows("spent by its signature", ProviderException::class.java) { keys.sign(grant) }
            assertThrows(ProviderException.UnknownKey::class.java) { keys.sign(grant.copy(keyId = "dev-mac")) }

            assertThrows(ProviderException.UnknownKey::class.java) { keys.publicKey("dev-mac") }
            assertArrayEquals(enc, keys.publicKey(MobileCustodyKeys.ENC).raw)
            val info = "custody".toByteArray()
            val (encapped, sealed) = MobileHpke.sealStorageKey(enc, ByteArray(32) { 9 }, info)
            assertArrayEquals(ByteArray(32) { 9 }, keys.hpkeOpen(MobileCustodyKeys.ENC, encapped, sealed, info, ByteArray(0)))
            assertThrows(ProviderException.OpenFailed::class.java) {
                keys.hpkeOpen(MobileCustodyKeys.ENC, encapped, sealed, "other".toByteArray(), ByteArray(0))
            }
            assertThrows(ProviderException.OpenFailed::class.java) { keys.hpkeOpen(MobileCustodyKeys.ENC, ByteArray(31), sealed, info, ByteArray(0)) }
            assertThrows(ProviderException.UnknownKey::class.java) { keys.hpkeOpen(device, encapped, sealed, info, ByteArray(0)) }
        }
        assertEquals("the identity opens once per attachment, on first use", 1, opened)
        assertThrows(MobileDeviceIdentityFailure::class.java) { keys.signRead(input) }
    }

    @Test fun theCustodyStoreIsSealedToItsSlotAndNeedsNoIdentity() {
        val scope = MobileCustody.Scope(account, genesis, "astation-" + UUID.randomUUID(), "https://station.invalid")
        val slot = MobileCustodyStore.slot(issuer, scope)
        val other = MobileCustodyStore.slot(issuer, scope.copy(station = "https://other.invalid"))
        assertNotEquals("each Station has its own slot", slot, other)
        val alias = "build.agora.astation.custody.store.test-" + UUID.randomUUID()
        val preferences = context.getSharedPreferences(MobileCustodyStore.PREFERENCES, Context.MODE_PRIVATE)
        try {
            // The identity is held open the whole time: the store never touches it.
            MobileDeviceIdentity.open(context, issuer, account).use {
                val store = MobileCustodyStore(context, slot, alias)
                assertNull(store.read())
                store.write("""{"version":1}""".toByteArray())
                assertEquals("""{"version":1}""", String(requireNotNull(MobileCustodyStore(context, slot, alias).read())))
                assertFalse("never stored in the clear", preferences.getString(slot, null)!!.contains("version"))

                preferences.edit().putString(other, preferences.getString(slot, null)).commit()
                assertThrows("sealed to its own slot", Exception::class.java) { MobileCustodyStore(context, other, alias).read() }
                assertThrows("a missing key doesn't read as empty", MobileDeviceIdentityFailure::class.java) {
                    MobileCustodyStore(context, slot, "$alias-missing").read()
                }
            }
        } finally {
            preferences.edit().remove(slot).remove(other).commit()
            KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(alias)
        }
    }
}

package build.agora.astation_mobile

import java.security.MessageDigest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.KBackupInfo
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle
import uniffi.atem_client_ffi.PublicKeyData

class MobilePromotedManagerTest {
    private val account = "account-test"
    private val handed = ByteArray(32) { 5 }
    private val kid = MessageDigest.getInstance("SHA-256").digest(handed).take(4).joinToString("") { "%02x".format(it) }

    /** The list facts the encryption reads; any other use fails, as there is no Rust object behind it. */
    private class Log(private val account: String, private val kids: List<String>?) : MembershipLog(NoHandle) {
        override fun accountId() = account
        override fun kBackup() = kids?.let { KBackupInfo(1uL, it, PublicKeyData(KeyAlg.ED25519, ByteArray(32)), "ab".repeat(32)) }
    }

    @Test fun aJoinedOrActiveRestoredDeviceIsPromotedAndAHomePhoneIsNot() {
        assertTrue(MobileManagerAuthority.promoted(JSONObject().put("joined", true)))
        assertTrue(MobileManagerAuthority.promoted(JSONObject().put("restore_kit", "kit").put("recovery_active", true)))
        assertFalse("restore pending", MobileManagerAuthority.promoted(JSONObject().put("restore_kit", "kit").put("recovery_active", false)))
        assertFalse("home", MobileManagerAuthority.promoted(JSONObject().put("kit_saved", true).put("secret", "s")))
        assertFalse(MobileManagerAuthority.promoted(JSONObject()))
    }

    @Test fun currentKeysAreTheNewestBackupsInItsOrderOrNone() {
        val held = listOf(AccountKey("bbbbbbbb", ByteArray(32) { 2 }), AccountKey("aaaaaaaa", ByteArray(32) { 1 }),
            AccountKey("cccccccc", ByteArray(32) { 3 }))
        val keys = requireNotNull(MobileManagerHandoff.currentKeys(listOf("aaaaaaaa", "bbbbbbbb"), held))
        assertEquals(listOf("aaaaaaaa", "bbbbbbbb"), keys.map { it.kid })
        assertArrayEquals(ByteArray(32) { 1 }, keys[0].k)
        keys.forEach { it.k.fill(0) }
        assertArrayEquals("copies, so clearing them leaves the held keys", ByteArray(32) { 1 }, held[1].k)
        assertNull("a rotated key this phone never got", MobileManagerHandoff.currentKeys(listOf("dddddddd", "aaaaaaaa"), held))
        assertEquals(emptyList<AccountKey>(), MobileManagerHandoff.currentKeys(emptyList(), held))
    }

    @Test fun anAuthorityGivesCopiesOfItsKeysAndClearsThem() {
        val authority = MobileManagerAuthority(handoff(), listOf(AccountKey(kid, handed.copyOf())), null)
        val copy = authority.key(kid)
        assertArrayEquals(handed, copy)
        copy.fill(0)
        assertArrayEquals(handed, authority.key(kid))
        assertThrows(IllegalArgumentException::class.java) { authority.key("ffffffff") }
        authority.clear()
        assertArrayEquals(ByteArray(32), authority.keys.single().k)
    }

    private fun handoff() = MobileManagerHandoff.parse(JSONObject().put("context", JSONObject().put("version", 2)
        .put("account", account).put("genesis", "ab".repeat(32)).put("signer", "desk").put("target", "phone").put("seq", 3)
        .put("head", "cd".repeat(32))).put("enc", MobileManagerCoding.text(ByteArray(32) { 1 }))
        .put("ciphertext", MobileManagerCoding.text(ByteArray(48) { 2 })).put("sig", MobileManagerCoding.text(ByteArray(64) { 3 })))

    private fun encryption(source: MobileAccountEncryption.Source, kids: List<String>? = listOf(kid), state: JSONObject = JSONObject()
        .put("account", account)) = MobileAccountEncryption(state, Log(account, kids), ByteArray(65), source) { error("unsigned") }

    @Test fun aPromotedManagerStartsFromTheHandedModeAndGrantsTheHandedKey() {
        var reads = 0
        val source = MobileAccountEncryption.Source(kid, "on") { reads++; handed.copyOf() }
        val promoted = encryption(source)
        val policy = promoted.policy()
        assertEquals(MobileAccountEncryption.Policy("on", kid, 0, 0, null), policy)
        assertTrue(policy.grantsKey)
        assertEquals("on", promoted.inherited)
        assertThrows("the recovery key needs this phone's own signed state", IllegalArgumentException::class.java) {
            promoted.recoveryKey(policy)
        }
        assertEquals(0, reads)
        // Only the newest k_backup's first kid can be granted.
        assertThrows(IllegalArgumentException::class.java) { encryption(source, kids = listOf("ffffffff", kid)) }
        assertThrows(IllegalArgumentException::class.java) { encryption(MobileAccountEncryption.Source("ffffffff", "on") { handed.copyOf() }) }
    }

    /**
     * The handing manager left after this phone opened its handoff: the readiness still yields the key and the mode
     * opened, and the encryption built from it as MobileHomeManager.encryptionSource does grants that key.
     */
    @Test fun aPromotedManagerStillGrantsTheOpenedKeyOnceItsSignerIsGone() {
        fun member(id: String, roles: List<String>, status: MemberStatusKind = MemberStatusKind.ACTIVE, byte: Int) =
            MemberInfo(id, "native", roles, status, null, PublicKeyData(KeyAlg.P256, ByteArray(65) { byte.toByte() }),
                PublicKeyData(KeyAlg.X25519, ByteArray(32) { byte.toByte() }), null, null, "{}")
        val list = MobileHandoffList(MobileManagerList(account, "ab".repeat(32), "ef".repeat(32), false, listOf(
            member("desk", listOf("view"), MemberStatusKind.REMOVED, 1), member("phone", listOf("manage", "view"), byte = 2))),
            4, listOf(kid)) { mapOf(3L to "cd".repeat(32), 4L to "ef".repeat(32))[it] }
        val self = MobileManagerSelf("phone", ByteArray(65) { 2 }, ByteArray(32) { 2 })
        val authority = MobileManagerAuthority(handoff(), listOf(AccountKey(kid, handed.copyOf())), null,
            opened = MobileManagerAuthority.Opened("on", kid))
        val ready = authority.readiness(list, self) as MobileManagerReadiness.Ready
        assertEquals("on", ready.mode)
        val key = requireNotNull(ready.key)
        val source = MobileAccountEncryption.Source(key.kid, ready.mode) { authority.key(kid) }
        key.k.fill(0)
        val policy = encryption(source).policy()
        assertEquals(MobileAccountEncryption.Policy("on", kid, 0, 0, null), policy)
        assertTrue(policy.grantsKey)
        assertArrayEquals(handed, source.key())
        assertSame("without the mode opened it waits", MobileManagerReadiness.WaitingForEncryption,
            MobileManagerAuthority(handoff(), listOf(AccountKey(kid, handed.copyOf())), null).readiness(list, self))
    }

    @Test fun aHomePhoneWithoutItsOwnStateIsOffAndShowsNoRecoveryKey() {
        val home = encryption(MobileAccountEncryption.Source(kid, null) { handed.copyOf() })
        val policy = home.policy()
        assertEquals(MobileAccountEncryption.Policy("off", kid, 0, 0, null), policy)
        assertNull(home.inherited)
        assertThrows(IllegalArgumentException::class.java) { home.recoveryKey(policy) }
        val unkeyed = encryption(MobileAccountEncryption.Source(null, "off") { error("no key") }, kids = null)
        assertEquals(MobileAccountEncryption.Policy("off", null, 0, 0, null), unkeyed.policy())
    }

    @Test fun anOwnStateForAnotherKeyIsRefused() {
        val state = JSONObject().put("account", account).put("host_epoch", 4).put("account_encryption", JSONObject()
            .put("mode", "on").put("kid", "ffffffff").put("started", 2).put("epoch", 3).put("signed", JSONObject()))
        assertThrows(IllegalArgumentException::class.java) {
            encryption(MobileAccountEncryption.Source(kid, "on") { handed.copyOf() }, state = state).policy()
        }
    }
}

package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

class MobilePromotedManagerTest {
    private val account = "account-test"
    private val handed = ByteArray(32) { 5 }
    private val kid = MobileKeyRotation.kid(handed)

    @Test fun aJoinedOrActiveRestoredDeviceIsPromotedAndAHomePhoneIsNot() {
        assertTrue(MobileManagerAuthority.promoted(JSONObject().put("joined", true)))
        assertTrue(MobileManagerAuthority.promoted(JSONObject().put("restore_kit", "kit").put("recovery_active", true)))
        assertFalse("restore pending", MobileManagerAuthority.promoted(JSONObject().put("restore_kit", "kit").put("recovery_active", false)))
        assertFalse("home", MobileManagerAuthority.promoted(JSONObject().put("kit_saved", true).put("secret", "s")))
        assertFalse(MobileManagerAuthority.promoted(JSONObject()))
    }

    @Test fun aHomePhoneAndARestoredOneThatTookNoHandoffKeepNone() {
        val restored = { JSONObject().put("restore_kit", "kit").put("recovery_active", true) }
        assertTrue("home", MobileManagerAuthority.keepsNoHandoff(JSONObject().put("kit_saved", true).put("secret", "s")))
        assertTrue(MobileManagerAuthority.keepsNoHandoff(restored()))
        assertFalse("took one since", MobileManagerAuthority.keepsNoHandoff(restored().put(MobileManagerAuthority.KEY, JSONObject())))
        // A joined phone waits for its first handoff, which the owner confirms where manager access is taken.
        assertFalse(MobileManagerAuthority.keepsNoHandoff(JSONObject().put("joined", true)))
        assertFalse(MobileManagerAuthority.keepsNoHandoff(JSONObject().put("joined", true).put(MobileManagerAuthority.KEY, JSONObject())))
    }

    @Test fun currentKeysAreTheNewestBackupsInItsOrderOrNone() {
        fun key(byte: Int) = ByteArray(32) { byte.toByte() }.let { AccountKey(MobileKeyRotation.kid(it), it) }
        val (a, b, c) = listOf(key(1), key(2), key(3))
        val held = listOf(b, a, c)
        val keys = requireNotNull(MobileManagerReadiness.currentKeys(listOf(a.kid, b.kid), held))
        assertEquals(listOf(a.kid, b.kid), keys.map { it.kid })
        assertArrayEquals(ByteArray(32) { 1 }, keys[0].k)
        keys.forEach { it.k.fill(0) }
        assertArrayEquals("copies, so clearing them leaves the held keys", ByteArray(32) { 1 }, held[1].k)
        assertNull("a rotated key this phone never got", MobileManagerReadiness.currentKeys(listOf("dddddddd", a.kid), held))
        assertNull("a key under another kid", MobileManagerReadiness.currentKeys(listOf(a.kid), listOf(AccountKey(a.kid, key(9).k))))
        assertNull(MobileManagerReadiness.currentKeys(emptyList(), held))
    }

    private fun handoff() = MobileManagerHandoff.parse(JSONObject().put("context", JSONObject().put("version", 2)
        .put("account", account).put("genesis", "ab".repeat(32)).put("signer", "desk").put("target", "phone").put("seq", 3)
        .put("head", "cd".repeat(32))).put("enc", MobileManagerCoding.text(ByteArray(32) { 1 }))
        .put("ciphertext", MobileManagerCoding.text(ByteArray(48) { 2 })).put("sig", MobileManagerCoding.text(ByteArray(64) { 3 })))

    /** The handing manager left after this phone opened its handoff: the handed keys still make it ready. */
    @Test fun aPromotedManagerStaysReadyOnceItsSignerIsGone() {
        fun member(id: String, roles: List<String>, status: MemberStatusKind = MemberStatusKind.ACTIVE, byte: Int) =
            MemberInfo(id, "native", roles, status, null, PublicKeyData(KeyAlg.P256, ByteArray(65) { byte.toByte() }),
                PublicKeyData(KeyAlg.X25519, ByteArray(32) { byte.toByte() }), null, null, "{}")
        fun list(kids: List<String>?) = MobileHandoffList(MobileManagerList(account, "ab".repeat(32), "ef".repeat(32), false, listOf(
            member("desk", listOf("view"), MemberStatusKind.REMOVED, 1), member("phone", listOf("manage", "view"), byte = 2))),
            4, kids) { mapOf(3L to "cd".repeat(32), 4L to "ef".repeat(32))[it] }
        val self = MobileManagerSelf("phone", ByteArray(65) { 2 }, ByteArray(32) { 2 })
        val authority = MobileManagerAuthority(handoff(), listOf(AccountKey(kid, handed.copyOf())))
        val ready = authority.readiness(list(listOf(kid)), self) as MobileManagerReadiness.Ready
        assertArrayEquals(handed, ready.keys.single().k)
        val rotated = ByteArray(32) { 6 }
        val rotatedKid = MobileKeyRotation.kid(rotated)
        assertSame(MobileManagerReadiness.Stale, authority.readiness(list(listOf(rotatedKid, kid)), self))
        assertTrue("its ring holds the rotated key", authority.readiness(list(listOf(rotatedKid, kid)), self,
            listOf(AccountKey(rotatedKid, rotated))) is MobileManagerReadiness.Ready)
        assertSame("another device", MobileManagerReadiness.Stale,
            authority.readiness(list(listOf(kid)), MobileManagerSelf("phone", ByteArray(65) { 9 }, ByteArray(32) { 2 })))
        authority.clear()
        assertArrayEquals(ByteArray(32), authority.keys.single().k)
    }
}

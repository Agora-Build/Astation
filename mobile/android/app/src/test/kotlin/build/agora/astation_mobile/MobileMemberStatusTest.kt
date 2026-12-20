package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

class MobileMemberStatusTest {
    private val auth = ByteArray(65) { 4 }
    private val encryption = ByteArray(32) { 7 }

    private fun member(status: MemberStatusKind, roles: List<String> = listOf("control", "view"), key: ByteArray = auth) =
        MemberInfo("astation-phone", "native", roles, status, null, PublicKeyData(KeyAlg.P256, key),
            PublicKeyData(KeyAlg.X25519, encryption), null, null, "{}")

    @Test fun aRemovedPhoneKeepsItsRolesButIsNotActive() {
        val removed = member(MemberStatusKind.REMOVED)
        assertTrue("view" in removed.roles)
        assertFalse(MobileMemberStatus.active(removed, auth, encryption))
        assertTrue(MobileMemberStatus.removed(removed, auth))
    }

    @Test fun onlyThisPhonesExactKeysCount() {
        assertTrue(MobileMemberStatus.active(member(MemberStatusKind.ACTIVE), auth, encryption))
        assertFalse(MobileMemberStatus.active(member(MemberStatusKind.ACTIVE, key = ByteArray(65) { 5 }), auth, encryption))
        assertFalse(MobileMemberStatus.removed(member(MemberStatusKind.REMOVED, key = ByteArray(65) { 5 }), auth))
        assertFalse(MobileMemberStatus.active(member(MemberStatusKind.PENDING), auth, encryption))
        assertFalse(MobileMemberStatus.removed(member(MemberStatusKind.ACTIVE), auth))
        assertFalse(MobileMemberStatus.active(null, auth, encryption))
        assertFalse(MobileMemberStatus.removed(null, auth))
    }
}

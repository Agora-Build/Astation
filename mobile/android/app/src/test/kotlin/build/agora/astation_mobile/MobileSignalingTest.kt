package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import io.agora.rtm.RtmConstants.RtmErrorCode
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MobileSignalingTest {
    @Test fun theContractsEncryption() {
        val key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
        val sealed = "e1.AQIDBAUGBwgJCgsMfsg1pc6u0vU1zABlbWrpXtLhWs6Gi9/nvI0exbE="
        val sync = """{"op":"sync"}""".toByteArray()
        assertEquals(sealed, MobileSignaling.seal(sync, key, ByteArray(12) { (it + 1).toByte() }))
        assertArrayEquals(sync, MobileSignaling.open(sealed, key))
        val one = MobileSignaling.seal(sync, key)!!
        assertNotEquals("each has an iv of its own", one, MobileSignaling.seal(sync, key))
        assertArrayEquals(sync, MobileSignaling.open(one, key))
        for (text in listOf("""{"op":"sync"}""", "", "e1.", "e1.AQID", "e2." + sealed.drop(3), sealed.replace("fsg1", "fsg2"), sealed.drop(3))) {
            assertNull(text, MobileSignaling.open(text, key))
        }
        assertNull(MobileSignaling.open(sealed, Base64.encode(ByteArray(32) { 7 })))
        assertNull(MobileSignaling.seal(sync, "not a key"))
        assertTrue(MobileSignaling.seal(ByteArray(20_000) { 65 }, key)!!.length < 32 * 1024)
    }

    @Test fun whatAgoraSaysForAProjectWithoutSignaling() {
        assertTrue(MobileSignaling.isRefusal(RtmErrorCode.LOGIN_NOT_AUTHORIZED) && MobileSignaling.isRefusal(RtmErrorCode.LOGIN_REJECTED))
        for (other in listOf(null, RtmErrorCode.TOKEN_EXPIRED, RtmErrorCode.NOT_CONNECTED)) assertEquals(false, MobileSignaling.isRefusal(other))
    }
}

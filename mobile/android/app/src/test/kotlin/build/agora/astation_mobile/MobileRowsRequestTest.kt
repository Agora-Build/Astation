package build.agora.astation_mobile

import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.PublicKeyData

/** The device signature on an app's memory, skill and vault calls, with the vector the Station
 * (relay-server/src/scopes.rs), native-remote and the Mac assert too. */
class MobileRowsRequestTest {
    private val vector = JSONObject(javaClass.getResource("/rows-request-v1.json")!!.readText())
    private fun text(name: String) = vector.getString(name)
    private fun input(path: String = text("path")) = MobileRowsRequest.input(text("device_id"), text("genesis_hash"),
        text("method"), path, text("body").toByteArray(), vector.getLong("time"))

    @Test fun theSignedMessageIsTheSharedVector() {
        assertEquals(text("message"), MobileManagerCoding.hex(input()))
    }

    @Test fun theTwoHeadersCarryTheTimeAndALowSSignatureUnderTheDevicesKey() {
        val keys = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        fun fixed(value: BigInteger) = value.toByteArray().let {
            if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
        }
        val auth = (keys.public as ECPublicKey).w.let { byteArrayOf(4) + fixed(it.affineX) + fixed(it.affineY) }
        // The identity's signature: Keystore DER as raw `r || s`.
        val headers = MobileRowsRequest.headers(text("device_id"), text("genesis_hash"), text("method"), text("path"),
            text("body").toByteArray(), vector.getLong("time")) { input ->
            assertTrue(MobileRowsRequest.isInput(input))
            MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run { initSign(keys.private); update(input); sign() })
        }
        assertEquals(setOf("Astation-Device-Time", "Astation-Device-Signature"), headers.keys)
        assertEquals("1798761600000", headers["Astation-Device-Time"])
        // 64 bytes in unpadded base64url, low S, under the key the device list holds for this device.
        MobileManagerRequest.verify(PublicKeyData(KeyAlg.P256, auth), headers.getValue("Astation-Device-Signature"), input())
    }

    @Test fun aRoutineSignerTakesOnlyABoundedRowsRequest() {
        assertTrue(MobileRowsRequest.isInput(input()))
        val read = MobileManagerCoding.input("astation-custody-read-v1", mapOf("challenge" to "CQ".repeat(22),
            "device_id" to text("device_id"), "genesis_hash" to text("genesis_hash"), "host_id" to "host-a"))
        assertFalse("another label", MobileRowsRequest.isInput(read))
        assertFalse("the label without its length", MobileRowsRequest.isInput(MobileRowsRequest.LABEL.toByteArray()))
        assertFalse(MobileRowsRequest.isInput(MobileManagerCoding.prefix(MobileRowsRequest.LABEL + "x")))
        val room = 4096 - input().size
        assertTrue(MobileRowsRequest.isInput(input(text("path") + "a".repeat(room))))
        assertFalse("oversized", MobileRowsRequest.isInput(input(text("path") + "a".repeat(room + 1))))
        assertThrows(IllegalArgumentException::class.java) {
            MobileRowsRequest.input(text("device_id"), text("genesis_hash"), text("method"), text("path"), ByteArray(0), -1)
        }
    }
}

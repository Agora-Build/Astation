package build.agora.astation_mobile

import com.google.crypto.tink.subtle.X25519
import kotlinx.coroutines.async
import java.math.BigInteger
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileDeviceCryptoTest {
    private fun hex(value: String): ByteArray = value.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** The Wraith case: the owner's confirmation for a host's agents lets a key need's quiet custody channel open. */
    @Test fun anAgentConfirmationLetsAQuietCustodyChannelOpenForUnderFiveMinutes() = kotlinx.coroutines.runBlocking {
        var now = 100L
        var prompts = 0
        val approval = MobileChannelApproval { now }
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertTrue(approval.confirm { prompts++; true })
        now += 299_999
        approval.quietly()
        assertTrue("Custody's own open doesn't ask again", approval.confirm { prompts++; true })
        now += 1
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertFalse(approval.confirm { prompts++; false })
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertTrue(approval.confirm { prompts++; true })
        approval.clear()
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertEquals(3, prompts)
    }

    /** An approval of its own, whose answer may still need a channel. */
    @Test fun aFreshConfirmationAlwaysAsksAndCountsForTheChannels() = kotlinx.coroutines.runBlocking {
        var prompts = 0
        val approval = MobileChannelApproval { 100L }
        assertFalse(approval.fresh { prompts++; false })
        assertFalse(approval.live)
        assertTrue(approval.fresh { prompts++; true })
        approval.quietly()
        assertTrue("the channel doesn't ask again", approval.confirm { prompts++; false })
        assertFalse("another approval does", approval.fresh { prompts++; false })
        assertEquals(3, prompts)
    }

    @Test fun aClearWhileTheOwnerIsAskedVoidsTheirAnswer() {
        kotlinx.coroutines.runBlocking {
            val approval = MobileChannelApproval { 100L }
            val answer = kotlinx.coroutines.CompletableDeferred<Boolean>()
            val asking = kotlinx.coroutines.CompletableDeferred<Unit>()
            val confirmed = async(kotlinx.coroutines.Dispatchers.Default) {
                approval.confirm { asking.complete(Unit); answer.await() }
            }
            asking.await()
            approval.clear()
            answer.complete(true)
            assertFalse(confirmed.await())
            assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        }
    }

    @Test fun hpkeUsesThePublishedRFC9180BaseVector() {
        val vector = JSONObject(javaClass.getResource("/hpke-base-x25519.json")!!.readText())
        val privateKey = hex(vector.getString("skRm"))
        assertArrayEquals(hex(vector.getString("pkRm")), X25519.publicFromPrivate(privateKey))
        val enc = hex(vector.getString("enc"))
        val info = hex(vector.getString("info"))
        val encryption = vector.getJSONObject("encryption")
        val ciphertext = hex(encryption.getString("ct"))
        val aad = hex(encryption.getString("aad"))
        assertArrayEquals(hex(encryption.getString("pt")), MobileHpke.open(privateKey, enc, ciphertext, info, aad))
        for ((changedCiphertext, changedInfo, changedAAD) in listOf(
            Triple(ciphertext.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() }, info, aad),
            Triple(ciphertext, byteArrayOf(), aad), Triple(ciphertext, info, byteArrayOf()))) {
            assertThrows(Exception::class.java) { MobileHpke.open(privateKey, enc, changedCiphertext, changedInfo, changedAAD) }
        }
    }

    @Test fun hpkeRejectsLowOrderPeersAndUnboundedInputs() {
        val privateKey = X25519.generatePrivateKey()
        assertThrows(Exception::class.java) { MobileHpke.open(privateKey, ByteArray(32), ByteArray(32), byteArrayOf(), byteArrayOf()) }
        assertThrows(MobileDeviceIdentityFailure::class.java) { MobileHpke.open(privateKey, ByteArray(31), ByteArray(32), byteArrayOf(), byteArrayOf()) }
        // One byte past the largest thing sealed to a device: a manager handoff's sealed part and its tag.
        assertThrows(MobileDeviceIdentityFailure::class.java) {
            MobileHpke.open(privateKey, ByteArray(32), ByteArray(MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES + 17), byteArrayOf(), byteArrayOf())
        }
    }

    @Test fun p256DERIsConvertedToTheSameCanonicalLowSFormatAsApple() {
        val order = BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)
        fun der(r: BigInteger, s: BigInteger): ByteArray {
            fun integer(value: BigInteger) = value.toByteArray().let { byteArrayOf(2, it.size.toByte()) + it }
            val values = integer(r) + integer(s)
            return byteArrayOf(0x30, values.size.toByte()) + values
        }
        val expected = ByteArray(64).also { it[31] = 1; it[63] = 2 }
        assertArrayEquals(expected, MobileP256Signature.fromDER(der(BigInteger.ONE, BigInteger.TWO)))
        assertArrayEquals(expected, MobileP256Signature.fromDER(der(BigInteger.ONE, order - BigInteger.TWO)))
        for (invalid in listOf(der(BigInteger.ZERO, BigInteger.ONE), der(order, BigInteger.ONE),
            der(BigInteger.ONE, BigInteger.valueOf(-1)), byteArrayOf(0x30, 6, 2, 2, 0, 1, 2, 0))) {
            assertThrows(MobileDeviceIdentityFailure::class.java) { MobileP256Signature.fromDER(invalid) }
        }
    }
}

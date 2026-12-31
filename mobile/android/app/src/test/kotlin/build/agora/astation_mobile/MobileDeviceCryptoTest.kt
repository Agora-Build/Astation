package build.agora.astation_mobile

import com.google.crypto.tink.subtle.X25519
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import java.math.BigInteger
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileDeviceCryptoTest {
    private fun hex(value: String): ByteArray = value.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** The Wraith case: the owner's confirmation for a host's agents lets a key need's quiet custody channel open. */
    @Test fun anAgentConfirmationLetsAQuietCustodyChannelOpenInFrontAndForUnder15MinutesAway() = kotlinx.coroutines.runBlocking {
        var now = 100L
        var prompts = 0
        val approval = MobileChannelApproval(this) { now }
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertTrue(approval.confirm { prompts++; true })
        now += 7_200_000
        approval.quietly()
        assertTrue("Custody's own open doesn't ask again", approval.confirm { prompts++; true })
        approval.left()
        now += 899_999
        approval.left()
        approval.cameBack()
        now += 7_200_000
        approval.quietly()
        approval.left()
        now += 900_000
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        approval.cameBack()
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertFalse(approval.confirm { prompts++; false })
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertTrue(approval.confirm { prompts++; true })
        approval.clear()
        assertThrows(MobileCustody.NeedsOwner::class.java) { approval.quietly() }
        assertEquals(3, prompts)
    }

    /** A discussion's host whose link breaks while Astation is away. */
    @Test fun behindAnotherAppNobodyIsAsked() = kotlinx.coroutines.runBlocking {
        var now = 100L
        var prompts = 0
        var front = true
        val approval = MobileChannelApproval(this) { now }
        suspend fun connects() = approval.confirm { front && true.also { prompts++ } }
        assertTrue(connects())
        front = false
        approval.left()
        now += 899_999
        assertTrue(connects())
        now += 1
        assertFalse(connects())
        assertEquals(1, prompts)
        approval.cameBack()
        front = true
        assertTrue(connects())
        assertEquals("the owner is back", 2, prompts)
    }

    /** An approval of its own, whose answer may still need a channel. */
    @Test fun aFreshConfirmationAlwaysAsksAndCountsForTheChannels() = kotlinx.coroutines.runBlocking {
        var prompts = 0
        val approval = MobileChannelApproval(this) { 100L }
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
            val approval = MobileChannelApproval(this) { 100L }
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

    /** The owner's prompts, each answered by the test. */
    private class Prompts {
        val shown = mutableListOf<CompletableDeferred<Boolean>>()
        var closed = 0
        suspend fun ask(): Boolean {
            val answer = CompletableDeferred<Boolean>().also { shown += it }
            try { return answer.await() } finally { if (!answer.isCompleted) closed++ }
        }
    }

    private suspend fun settle() = repeat(10) { yield() }

    @Test(timeout = 10_000) fun connectionsThatWaitTogetherShareOnePromptAndItsYes() = runBlocking {
        val prompts = Prompts()
        val approval = MobileChannelApproval(this) { 100L }
        val hosts = List(5) { async { approval.confirm(prompts::ask) } }
        settle()
        assertTrue(approval.asking)
        prompts.shown.single().complete(true)
        assertEquals(List(5) { true }, hosts.map { it.await() })
        assertFalse(approval.asking)
        assertTrue("its yes counts for later ones too", approval.confirm(prompts::ask))
        assertEquals(1, prompts.shown.size)
    }

    @Test(timeout = 10_000) fun aNoEndsEveryConnectionThatWaitsAndALaterOneAsksAgain() = runBlocking {
        val prompts = Prompts()
        val approval = MobileChannelApproval(this) { 100L }
        val test = this
        lateinit var later: Deferred<Boolean>
        val hosts = List(3) { host -> async {
            approval.confirm(prompts::ask).also {
                // The owner's next try, before the others have heard the No.
                if (host == 0) later = test.async(start = CoroutineStart.UNDISPATCHED) { approval.confirm(prompts::ask) }
            }
        } }
        settle()
        prompts.shown.single().complete(false)
        assertEquals(List(3) { false }, hosts.map { it.await() })
        settle()
        assertEquals("one more prompt, for the later one", 2, prompts.shown.size)
        prompts.shown.last().complete(true)
        assertTrue(later.await())
    }

    @Test(timeout = 10_000) fun aCancelledConnectionLeavesThePromptToTheOthersAndTheLastOneClosesIt() = runBlocking {
        val prompts = Prompts()
        val approval = MobileChannelApproval(this) { 100L }
        val (first, second, third) = List(3) { async { approval.confirm(prompts::ask) } }
        settle()
        first.cancelAndJoin()
        assertTrue("the one that asked first", approval.asking)
        assertEquals(1 to 0, prompts.shown.size to prompts.closed)
        second.cancelAndJoin()
        third.cancelAndJoin()
        settle()
        assertFalse(approval.asking)
        assertEquals(1 to 1, prompts.shown.size to prompts.closed)

        val again = async { approval.confirm(prompts::ask) }
        settle()
        prompts.shown.last().complete(true)
        assertTrue(again.await())
        assertEquals(2, prompts.shown.size)
    }

    @Test(timeout = 10_000) fun aClearVoidsTheAnswerForEveryConnectionThatWaits() = runBlocking {
        val prompts = Prompts()
        val approval = MobileChannelApproval(this) { 100L }
        val hosts = List(2) { async { approval.confirm(prompts::ask) } }
        settle()
        approval.clear()
        prompts.shown.single().complete(true)
        assertEquals(List(2) { false }, hosts.map { it.await() })
        assertFalse(approval.live)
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

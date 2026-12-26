package build.agora.astation_mobile

import android.content.Context
import android.util.Base64
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.X25519
import java.nio.ByteBuffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.MachineProof
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.uniffiEnsureInitialized
import uniffi.atem_client_ffi.verifyMachineProof

/** The machine proof a host reveals at its pairing (Atem's projects.md, section 1), through the packaged core: read in its
 * exact form, copied unchanged into the `add_host`, and out of the Safety Code. As native-remote's RemotePairingSafetyTests. */
@RunWith(AndroidJUnit4::class)
class MobileHostVerificationTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().context
    private lateinit var vectors: CustodyVectors
    private lateinit var manager: VectorKeys
    private val now = 1_793_264_160_000L
    private val print = "ab".repeat(32)

    @Before fun setUp() {
        uniffiEnsureInitialized()
        vectors = CustodyVectors(context)
        manager = vectors.keys("dev-mac")
    }

    private fun repeated(byte: Int) = ByteArray(32) { byte.toByte() }
    private fun signing(byte: Int) = Ed25519Sign.KeyPair.newKeyPairFromSeed(repeated(byte))
    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
    private fun text(bytes: ByteArray) = MobileDeviceEnrollment.text(bytes)
    private fun managerKey(name: String) = CustodyVectors.hex(vectors.key("dev-mac").getString(name))

    private fun verification(): MobileHostVerification {
        // The commitment of Atem's own known-answer ceremony.
        val commit = JSONObject().put("type", "verifyCommit").put("data", JSONObject().put("device_id", "host-a").put("host_trust_gen", 1)
            .put("commitment", b64(CustodyVectors.hex("44c67e878ff3ab25acc7f0b84ad08b3e0ca107aba9fe3ce98d351c48f31661c4"))))
        return MobileHostVerification(commit.toString(), "host-a", vectors.account, vectors.genesis, managerKey("auth_pub"),
            managerKey("enc_pub"), signing(0x77).publicKey, repeated(0x88))
    }

    /** The host's `verifyReveal`, with [machine] when there is one. */
    private fun reveal(machine: Any?): String {
        val channel = signing(0xaa)
        val key = X25519.publicFromPrivate(repeated(0x99))
        val input = encodeFields(listOf("atem-host-enc-key-v1".toByteArray(), vectors.account.toByteArray(),
            CustodyVectors.hex(vectors.genesis), "host-a".toByteArray(), ByteBuffer.allocate(8).putLong(1).array(), key))
        val data = JSONObject().put("device_pub", b64(X25519.publicFromPrivate(repeated(0x11))))
            .put("device_sign_pub", b64(signing(0x22).publicKey)).put("unlock_auth_pub", b64(signing(0x33).publicKey))
            .put("host_channel_pub", text(channel.publicKey)).put("nonce", b64(repeated(0x44)))
            .put("host_enc_key", JSONObject().put("host_id", "host-a").put("host_trust_gen", 1)
                .put("enc_key", JSONObject().put("alg", "x25519").put("pub", text(key)))
                .put("enc_sig", text(Ed25519Sign(channel.privateKey).sign(input))))
        return JSONObject().put("type", "verifyReveal").put("data", data.put("machine", machine)).toString()
    }

    private fun json(text: String) = JSONObject(text)

    private fun proofs(): List<JSONObject> = """{"alg":"p256","pub":"${text(managerKey("auth_pub"))}"}""".let { key ->
        listOf(json("""{"kind":"secure_enclave","key":$key}"""), json("""{"kind":"tpm2","key":$key}"""),
            json("""{"kind":"fingerprint","value":"$print"}"""))
    }

    @Test fun aMachineProofGoesUnchangedIntoTheAddHostThatTheManagerSigns() {
        val codes = mutableSetOf<String>()
        for (proof in proofs()) {
            val reveal = verification().Reveal(reveal(proof))
            codes += reveal.safetyCode()
            val genesis = listOf(CustodyVectors.json(vectors.list("chain")[0].get("entry")))
            val draft = vectors.log(genesis, now).draftEntry("dev-mac", now.toULong(), reveal.addHost().toString())
            fun entry(signature: ByteArray) = """{"body":$draft,"sig":"${text(signature)}"}"""
            val signed = entry(manager.signRaw(signedObjectInfo(entry(ByteArray(64))).signingInput))
            val body = JSONObject(signedObjectInfo(signed).bodyJcs)
            assertEquals(CustodyVectors.json(proof), CustodyVectors.json(body.getJSONObject("host").get("machine")))
            reveal.requireHostEntry(body, "dev-mac")
            val log = vectors.log(genesis + signed, now)
            if (proof.getString("kind") == "fingerprint")
                verifyMachineProof(log, "host-a", vectors.request("for-epoch-2").hash, MachineProof.Fingerprint(print))

            for (other in proofs() + listOf(null)) {
                val host = JSONObject(body.getJSONObject("host").toString()).put("machine", other)
                val changed = JSONObject(body.toString()).put("host", host)
                assertEquals("$other for $proof", other?.getString("kind") == proof.getString("kind"),
                    runCatching { reveal.requireHostEntry(changed, "dev-mac") }.isSuccess)
            }
        }
        assertEquals("it is no part of the code", 1, codes.size)
    }

    @Test fun aRevealWithoutAMachineProofOrWithOneInAnotherFormIsRefused() {
        val key = proofs()[1].getJSONObject("key")
        val malformed = listOf(null, "fingerprint", JSONObject.NULL, json("""{"kind":"fingerprint"}"""),
            json("""{"kind":"fingerprint","value":"${print.uppercase()}"}"""), json("""{"kind":"fingerprint","value":"$print","note":""}"""),
            json("""{"kind":"fingerprint","value":"$print","key":$key}"""), json("""{"kind":"tpm2","value":"$print"}"""),
            json("""{"kind":"tpm2","key":{"alg":"ed25519","pub":"${key.getString("pub")}"}}"""),
            json("""{"kind":"tpm2","key":{"alg":"p256","pub":"${key.getString("pub")}","note":""}}"""),
            json("""{"kind":"tpm2","key":{"alg":"p256","pub":"AAAA"}}"""), json("""{"kind":"serial","value":"$print"}"""))
        for (proof in malformed) assertTrue("$proof", runCatching { verification().Reveal(reveal(proof)) }.isFailure)
    }
}

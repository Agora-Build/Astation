package build.agora.astation_mobile

import java.nio.ByteBuffer
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.HostInfo
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.encodeFields
import uniffi.atem_client_ffi.hashFields
import uniffi.atem_client_ffi.signedObjectInfo

/**
 * Whether a manager may seal a credential key to a host (e2e-encryption.md "Before a manager seals a grant to a
 * host"): the host's device key comes from its certificate, bound to its newest current `add_host`, never from the
 * Station's row alone.
 */
internal sealed class MobileCredentialHostState {
    /** The host's device key, once its certificate binds it. */
    open val devicePub: ByteArray? get() = null

    class Bound(override val devicePub: ByteArray) : MobileCredentialHostState()
    /** The Station holds no certificate: `atem pair verify` on the host uploads one. */
    data object Missing : MobileCredentialHostState()
    class Refused(val reason: String) : MobileCredentialHostState()
    /** Not current in the device list: it gets nothing new. */
    data object Removed : MobileCredentialHostState()
}

/** As native-remote's RemoteCredentialHostCheck. */
internal object MobileCredentialHostCheck {
    private const val CERTIFICATE_LABEL = "atem-device-verified-v1"

    /** Every host current in [log], sorted. */
    fun hosts(log: MembershipLog): List<String> = log.entries().mapNotNull { entry ->
        try { body(entry).optJSONObject("host")?.opt("host_id") as? String } catch (_: Exception) { null }
    }.toSet().filter { log.host(it) != null }.sorted()

    fun check(log: MembershipLog, hostId: String, certificate: MobileCredentialCertificate?, now: HostClock): MobileCredentialHostState {
        val host = log.host(hostId) ?: return MobileCredentialHostState.Removed
        if (certificate == null) return MobileCredentialHostState.Missing
        return try {
            MobileCredentialHostState.Bound(bind(log, host, certificate, now))
        } catch (refusal: Refusal) {
            MobileCredentialHostState.Refused(refusal.reason)
        } catch (_: Exception) {
            MobileCredentialHostState.Refused("the certificate doesn't verify")
        }
    }

    private class Refusal(val reason: String) : Exception(reason)

    private fun body(entry: String) = JSONObject(signedObjectInfo(entry).bodyJcs)

    private fun digest(label: String, vararg fields: ByteArray): ByteArray =
        hashFields(listOf(label.toByteArray()) + fields).chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** The fields of `enc(fields)`, at most [maximum]; null for other bytes. */
    private fun fields(bytes: ByteArray, maximum: Int): List<ByteArray>? {
        val buffer = ByteBuffer.wrap(bytes)
        val fields = mutableListOf<ByteArray>()
        while (buffer.hasRemaining()) {
            if (fields.size >= maximum || buffer.remaining() < 4) return null
            val length = buffer.int
            if (length < 0 || length > buffer.remaining()) return null
            fields += ByteArray(length).also { buffer.get(it) }
        }
        return fields
    }

    private fun bind(log: MembershipLog, host: HostInfo, certificate: MobileCredentialCertificate, now: HostClock): ByteArray {
        val entries = log.entries()
        // The newest add_host of this host, with its signer and position.
        val index = entries.indexOfLast { entry ->
            val body = try { body(entry) } catch (_: Exception) { null }
            body?.opt("action") == "add_host" && body.optJSONObject("host")?.opt("host_id") == host.hostId
        }
        if (index < 0) throw Refusal("no add_host for this host")
        val added = body(entries[index])
        val signer = added.opt("signer") as? String
        val key = added.optJSONObject("host")?.optJSONObject("host_key")
        if (signer == null || key == null || host.hostKey.alg != KeyAlg.ED25519 ||
            MobileCredentialWire.names(key) != setOf("alg", "pub") || key.opt("alg") != "ed25519" ||
            key.opt("pub") != MobileManagerCoding.text(host.hostKey.raw)) throw Refusal("the newest add_host isn't the host the list names")
        if (!certificate.hostChannelPub.contentEquals(host.hostKey.raw) || certificate.hostTrustGen != host.hostTrustGen)
            throw Refusal("the certificate isn't bound to the host's newest add_host")
        val statement = certificate.certificate.statement
        val fields = fields(statement, 9)
        if (fields == null || fields.size != 9 || !encodeFields(fields).contentEquals(statement) ||
            !fields[0].contentEquals(CERTIFICATE_LABEL.toByteArray()) || fields[2].size != 8 || fields[8].size != 8 ||
            (4..7).any { fields[it].size != 32 }) throw Refusal("a certificate of another shape")
        if (!fields[1].contentEquals(log.accountId().toByteArray())) throw Refusal("a certificate for another account")
        if (!fields[3].contentEquals(host.hostId.toByteArray())) throw Refusal("a certificate for another host")
        val devicePub = fields[4]
        if (certificate.nonceA.size != 32 || certificate.nonceS.size != 32) throw Refusal("the certificate doesn't verify")
        val commitment = digest("atem-verify-commit-v1", devicePub, fields[5], fields[6], certificate.hostChannelPub, certificate.nonceA)
        if (!digest("atem-verify-transcript-v1", commitment, certificate.nonceA, certificate.nonceS).contentEquals(fields[7]))
            throw Refusal("the transcript isn't this ceremony's")
        // The P-256 auth_key the add_host's signer held at that entry (a later removal doesn't void a pairing):
        // the list as it stood there.
        val member = MembershipLog.verify(log.accountId(), log.genesisHash(), entries.subList(0, index + 1), now)
            .use { it.member(signer) }
        val signed = member != null && member.authKey.alg == KeyAlg.P256 && member.authKey.raw.size == 65 && try {
            MobileDeviceEnrollment.verifyP256(member.authKey.raw, certificate.certificate.signature, statement)
            true
        } catch (_: Exception) { false }
        if (!signed) throw Refusal("the certificate isn't signed by the manager that added this host")
        return devicePub
    }
}

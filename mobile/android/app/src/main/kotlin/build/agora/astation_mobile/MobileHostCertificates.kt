package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/**
 * Each host's `atem-device-verified-v1` and ceremony values, kept from its pairing on this phone so the Station can be
 * given them (now, or again after it lost them), as the Mac's AtemHostCeremonyStore. [read] and [write] are one device
 * list's slot in this identity's sealed storage.
 */
internal class MobileHostCertificates(private val read: () -> JSONObject?, private val write: (JSONObject) -> Unit) {
    /** Every kept certificate by host. A record of another shape is refused whole. */
    fun all(): Map<String, MobileCredentialCertificate> {
        val hosts = (read() ?: return emptyMap()).getJSONObject("hosts")
        return hosts.keys().asSequence().associateWith { MobileCredentialCertificate.kept(hosts.get(it)) }
    }

    /** A host paired again takes its newer certificate's place. */
    fun keep(host: String, certificate: MobileCredentialCertificate) {
        val hosts = JSONObject()
        for ((id, kept) in all() + (host to certificate)) hosts.put(id, kept.json())
        write(JSONObject().put("hosts", hosts))
    }

    /**
     * Uploads the certificates the Station lacks ([MobileCredentialCustodian.offer]). The page that asks says itself why
     * the credentials can't be read, so nothing here fails it.
     */
    suspend fun offer(custodian: MobileCredentialCustodian) =
        try { custodian.offer(all()) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
}

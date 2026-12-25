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
     * Uploads the certificate of each host verified by this phone that the Station lacks, or holds one of that doesn't
     * bind the host: the Mac's rule (AtemCredentialService.offer). The page that asks says itself why the credentials
     * can't be read, so nothing here fails it.
     */
    suspend fun offer(custodian: MobileCredentialCustodian) = quietly {
        val held = all()
        if (held.isEmpty()) return@quietly
        for (host in custodian.overview(holders = false).hosts) {
            if (host.state.devicePub != null || host.state == MobileCredentialHostState.Removed) continue
            val certificate = held[host.id] ?: continue
            quietly { custodian.uploadCertificate(host.id, certificate) }
        }
    }

    private suspend fun quietly(work: suspend () -> Unit) =
        try { work() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
}

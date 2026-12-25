package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle

/**
 * A host paired on this phone gets its certificate: the phone keeps it and gives the Station what it lacks, by the
 * Mac's rule. mgr-1 manages a list whose current hosts are dev-1, dev-2 and dev-3, against an in-memory Station and the
 * stand-in core.
 */
class MobileHostCertificatesTest {
    private val account = "acct-1"
    private val genesis = "12".repeat(32)
    private val core = CredentialStandIn(account).also { it.hostIds = listOf("dev-1", "dev-2", "dev-3") }
    private val log = MembershipLog(NoHandle)
    private val now = HostClock(1_800_000_060_000uL, 1000uL, "boot-1")

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    /** One device list's slot of the sealed storage, which holds what was written as text. */
    private class Slot {
        var text: String? = null

        fun certificates() = MobileHostCertificates({ text?.let(::JSONObject) }, { text = it.toString() })
    }

    /** The Station's routes, with every call and every upload noted. */
    private class Watched(val held: CredentialMemoryStation) : MobileCredentialStation by held {
        var calls = 0
        val uploads = mutableListOf<String>()
        var fault: ((String) -> Exception?)? = null

        override suspend fun state(genesis: String): MobileCredentialState {
            calls++
            return held.state(genesis)
        }

        override suspend fun putDevice(genesis: String, device: String, body: ByteArray) {
            uploads += device
            fault?.invoke(device)?.let { throw it }
            held.putDevice(genesis, device, body)
        }
    }

    private fun custodian(station: MobileCredentialStation, device: String = "mgr-1") = MobileCredentialCustodian(account, genesis, device,
        "$device-key", station, CredentialMemoryStorage(), { log }, CredentialTestSigner("$device-key"), { now }, core)

    private fun certificate(byte: Int, signed: Boolean = true) = CredentialStandIn.certificate(ByteArray(32) { byte.toByte() }, signed)

    private fun body(certificate: MobileCredentialCertificate?) = certificate?.let { String(it.uploadBody()) }

    private fun devicePub(certificate: MobileCredentialCertificate?) = certificate?.certificate?.statement?.first()?.toInt()

    // Keeping

    @Test fun aPairedHostsCertificateIsKeptWithItsCeremonyValues() {
        val slot = Slot()
        assertEquals(emptyMap<String, MobileCredentialCertificate>(), slot.certificates().all())
        val one = MobileCredentialCertificate(7uL, MobileCredentialSigned(ByteArray(40) { 4 }, ByteArray(64) { 5 }), ByteArray(32) { 1 },
            ByteArray(32) { 2 }, ByteArray(32) { 3 })
        slot.certificates().keep("dev-1", one)
        slot.certificates().keep("dev-2", certificate(8))

        // As the Station's row without `uploaded_at`: the generation, the signed statement and the three ceremony values.
        val kept = JSONObject(checkNotNull(slot.text)).getJSONObject("hosts")
        assertEquals(setOf("dev-1", "dev-2"), MobileCredentialWire.names(kept))
        assertEquals(setOf("host_trust_gen", "certificate", "host_channel_pub", "nonce_a", "nonce_s"),
            MobileCredentialWire.names(kept.getJSONObject("dev-1")))

        // Read again after a relaunch, it goes up exactly as it was made.
        val read = slot.certificates().all()
        assertEquals(setOf("dev-1", "dev-2"), read.keys)
        assertEquals(7uL, read.getValue("dev-1").hostTrustGen)
        assertEquals(body(one), body(read["dev-1"]))
        assertEquals(body(certificate(8)), body(read["dev-2"]))

        // A host paired again: its newer certificate takes the old one's place, and the others stay.
        slot.certificates().keep("dev-1", certificate(9))
        assertEquals(listOf(body(certificate(9)), body(certificate(8))), listOf("dev-1", "dev-2").map { body(slot.certificates().all()[it]) })
    }

    @Test fun aRecordOfAnotherShapeIsRefusedWholeAndLeftAsItIs() = run {
        val slot = Slot()
        slot.certificates().keep("dev-2", certificate(8))
        val hosts = JSONObject(checkNotNull(slot.text)).getJSONObject("hosts")
        hosts.getJSONObject("dev-2").put("uploaded_at", 1)
        val other = JSONObject().put("hosts", hosts).toString()
        slot.text = other
        assertThrows(MobileCredentialStationFailure::class.java) { slot.certificates().all() }
        assertThrows(MobileCredentialStationFailure::class.java) { slot.certificates().keep("dev-1", certificate(7)) }
        assertEquals(other, slot.text)

        // Nothing is offered from it, and the page that asked goes on.
        val station = Watched(CredentialMemoryStation(core))
        slot.certificates().offer(custodian(station))
        assertEquals(listOf(0, 0), listOf(station.calls, station.uploads.size))
    }

    // Offering

    @Test fun thePageOffersTheCertificatesTheStationLacksByTheMacsRule() = run {
        val station = Watched(CredentialMemoryStation(core))
        val slot = Slot()

        // Nothing kept: the Station isn't asked anything.
        slot.certificates().offer(custodian(station))
        assertEquals(0, station.calls)

        // dev-1's binds at the Station; dev-2 has none there; dev-3's doesn't verify; dev-4 left the list.
        station.held.certificates["dev-1"] = certificate(1)
        station.held.certificates["dev-3"] = certificate(3, signed = false)
        for ((host, byte) in listOf("dev-1" to 11, "dev-2" to 12, "dev-3" to 13, "dev-4" to 14)) slot.certificates().keep(host, certificate(byte))
        slot.certificates().offer(custodian(station))
        assertEquals(listOf("dev-2", "dev-3"), station.uploads)
        assertEquals(mapOf("dev-1" to 1, "dev-2" to 12, "dev-3" to 13), station.held.certificates.mapValues { devicePub(it.value) })

        // Each binds now: nothing more goes up.
        slot.certificates().offer(custodian(station))
        assertEquals(2, station.uploads.size)

        // The Station lost them: they are given again.
        station.held.certificates.clear()
        slot.certificates().offer(custodian(station))
        assertEquals(listOf("dev-1", "dev-2", "dev-3"), station.uploads.drop(2))
        assertEquals(mapOf("dev-1" to 11, "dev-2" to 12, "dev-3" to 13), station.held.certificates.mapValues { devicePub(it.value) })
    }

    @Test fun aPhoneThatWaitsForCredentialKeysStillOffers() = run {
        core.members["mgr-2"] = CredentialStandIn.member("mgr-2")
        val station = Watched(CredentialMemoryStation(core))
        val global = MobileCredentialScope.global
        custodian(station).apply(listOf(MobileCredentialChange.Put(global, "TOKEN", CredContent.Value("one", emptyList())),
            MobileCredentialChange.Names(CredNamesList(listOf(CredListEntry("TOKEN", null, "", listOf(global))), emptyList()))))
        val second = custodian(station, "mgr-2")
        assertTrue(second.overview().waitingForKeys)
        val slot = Slot()
        slot.certificates().keep("dev-2", certificate(12))
        slot.certificates().offer(second)
        assertEquals(listOf("dev-2"), station.uploads)
        assertEquals(12, devicePub(station.held.certificates["dev-2"]))
    }

    @Test fun anOfferNeverFailsThePageThatAsks() = run {
        val station = Watched(CredentialMemoryStation(core))
        val slot = Slot()
        for ((host, byte) in listOf("dev-1" to 11, "dev-2" to 12, "dev-3" to 13)) slot.certificates().keep(host, certificate(byte))

        // One the Station refuses doesn't stop the next.
        station.fault = { if (it == "dev-2") MobileCredentialStationFailure(MobileCredentialStationFailure.REJECTED, detail = "refused by a test") else null }
        slot.certificates().offer(custodian(station))
        assertEquals(listOf("dev-1", "dev-2", "dev-3"), station.uploads)
        assertEquals(setOf("dev-1", "dev-3"), station.held.certificates.keys)

        // Credentials this phone can't read: the page says why itself.
        core.frozen = true
        slot.certificates().offer(custodian(station))
        assertEquals(3, station.uploads.size)
        core.frozen = false

        // Leaving the page stops it.
        val gone = CancellationException("gone")
        station.fault = { gone }
        assertSame(gone, try { slot.certificates().offer(custodian(station)); null } catch (stopped: CancellationException) { stopped })
        assertEquals(listOf("dev-2"), station.uploads.drop(3))
    }
}

package build.agora.astation_mobile

import java.net.URI
import uniffi.atem_client_ffi.RecoveryKitHandle

/** The relay is a routing hint. Authenticated recovery uses the Station selected at login. */
internal object MobileRecoveryKit {
    private const val title = "Astation Recovery Kit v2"
    private const val integrity = "Recovery Kit Integrity Check"

    fun read(input: String): RecoveryKitHandle {
        require(input.toByteArray(Charsets.UTF_8).size <= 16_384)
        val lines = input.lineSequence().map(String::trim).filter(String::isNotEmpty).toList()
        require(lines.size == 6 && lines.first() == title)
        val fields = lines.drop(1).associate {
            require(':' in it)
            it.substringBefore(':') to it.substringAfter(':').trim()
        }
        require(fields.keys == setOf("Account ID", "Relay", "Recovery Secret", "Genesis Fingerprint", integrity))
        val hint = URI(fields.getValue("Relay"))
        require(hint.scheme?.lowercase() in setOf("http", "https", "ws", "wss") && !hint.host.isNullOrBlank() &&
            hint.rawUserInfo == null && hint.rawFragment == null && hint.rawQuery == null)
        val account = fields.getValue("Account ID")
        val genesis = fields.getValue("Genesis Fingerprint")
        require(MobileDeviceEnrollment.id(account) && MobileDeviceEnrollment.hash(genesis))
        val tag = MobileDeviceEnrollment.bytes(fields.getValue(integrity), 16)
        val secret = MobileDeviceEnrollment.bytes(fields.getValue("Recovery Secret"), 32)
        return try { RecoveryKitHandle.read(secret, account, genesis, tag) } finally { secret.fill(0) }
    }

    fun text(kit: RecoveryKitHandle, station: String): String {
        val secret = kit.secretR()
        return try {
            listOf(title, "Account ID: ${kit.accountId()}", "Relay: $station",
                "Recovery Secret: " + MobileDeviceEnrollment.text(secret), "Genesis Fingerprint: ${kit.genesisHash()}",
                "$integrity: " + MobileDeviceEnrollment.text(kit.kitTag())).joinToString("\n")
        } finally { secret.fill(0) }
    }
}

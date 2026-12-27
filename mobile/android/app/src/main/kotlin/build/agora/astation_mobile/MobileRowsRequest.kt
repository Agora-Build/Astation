package build.agora.astation_mobile

/**
 * The device signature the Station asks of an app's memory, skill and vault calls (relay-server/README.md,
 * "Calls from an app"). Free of the native SDK so a JVM test pins the shared vector.
 */
internal object MobileRowsRequest {
    /** Astation's own label: the core has no function for it, so it is spelled here as the Station spells it. */
    const val LABEL = "astation-rows-request-v1"
    const val TIME_HEADER = "Astation-Device-Time"
    const val SIGNATURE_HEADER = "Astation-Device-Signature"

    /**
     * `enc(["astation-rows-request-v1", jcs({body_sha256, device_id, genesis_hash, method, path, time})])`.
     * [device] and [genesis] are the `?id=` and `?genesis=` values, [method] is upper case, [path] is the path with
     * its query string exactly as sent, [body] is the body as sent (empty for a GET) and [time] is milliseconds
     * since the Unix epoch.
     */
    fun input(device: String, genesis: String, method: String, path: String, body: ByteArray, time: Long): ByteArray {
        require(time >= 0)
        return MobileManagerCoding.input(LABEL, mapOf(
            "body_sha256" to MobileManagerCoding.hex(MobileManagerCoding.sha256(body)), "device_id" to device,
            "genesis_hash" to genesis, "method" to method, "path" to path, "time" to time))
    }

    /** Whether [input] is a rows-request signing input, so a routine signer can refuse anything else. */
    fun isInput(input: ByteArray): Boolean {
        val prefix = MobileManagerCoding.prefix(LABEL)
        return input.size <= 4096 && input.size >= prefix.size && input.copyOf(prefix.size).contentEquals(prefix)
    }

    /** The two headers of a call, by name. [sign] is the routine `auth_key` signature; it is normalized to low S here. */
    inline fun headers(device: String, genesis: String, method: String, path: String, body: ByteArray, time: Long,
        sign: (ByteArray) -> ByteArray): Map<String, String> {
        val signature = MobileManagerRequest.normalize(sign(input(device, genesis, method, path, body, time)))
        return mapOf(TIME_HEADER to time.toString(), SIGNATURE_HEADER to MobileManagerCoding.text(signature))
    }
}

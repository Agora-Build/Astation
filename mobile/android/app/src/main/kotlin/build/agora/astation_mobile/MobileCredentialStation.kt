package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.CredSigned

/** A credential statement as the Station carries it: its exact bytes and `r ‖ s`. */
internal class MobileCredentialSigned(val statement: ByteArray, val signature: ByteArray) {
    val cred: CredSigned get() = CredSigned(statement, signature)

    val wire: Map<String, Any?>
        get() = mapOf("statement" to MobileCredentialWire.text(statement), "signature" to MobileCredentialWire.text(signature))

    companion object {
        fun parse(value: Any?): MobileCredentialSigned {
            val fields = value as? JSONObject
            val statement = MobileCredentialWire.base64(fields?.opt("statement"))
            val signature = MobileCredentialWire.base64(fields?.opt("signature"))
            if (fields == null || MobileCredentialWire.names(fields) != setOf("statement", "signature") || statement == null ||
                signature == null || statement.size !in 1..MobileCredentialWire.MAX_STATEMENT || signature.size != 64)
                throw MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)
            return MobileCredentialSigned(statement, signature)
        }
    }
}

/** A row with its display name's `c1.` text and, on a value read, its value's. */
internal class MobileCredentialRowWire(val row: MobileCredentialSigned, val value: String?, val name: String)

/** A host's `atem-device-verified-v1` with the ceremony values the Station keeps beside it. */
internal class MobileCredentialCertificate(val hostTrustGen: ULong, val certificate: MobileCredentialSigned,
    val hostChannelPub: ByteArray, val nonceA: ByteArray, val nonceS: ByteArray) {
    /** The `PUT devices/:device` body. */
    fun uploadBody(): ByteArray = MobileCredentialWire.encode(mapOf("v" to 1, "certificate" to certificate.wire,
        "host_channel_pub" to MobileCredentialWire.text(hostChannelPub), "nonce_a" to MobileCredentialWire.text(nonceA),
        "nonce_s" to MobileCredentialWire.text(nonceS)))

    /** As the phone that verified the host keeps it ([kept]): the Station's row without `uploaded_at`. */
    fun json(): JSONObject = JSONObject().put("host_trust_gen", hostTrustGen.toLong()).put("certificate", JSONObject(certificate.wire))
        .put("host_channel_pub", MobileCredentialWire.text(hostChannelPub)).put("nonce_a", MobileCredentialWire.text(nonceA))
        .put("nonce_s", MobileCredentialWire.text(nonceS))

    companion object {
        private val KEPT = setOf("host_trust_gen", "certificate", "host_channel_pub", "nonce_a", "nonce_s")

        /** The Station's row. */
        fun parse(value: Any?): MobileCredentialCertificate {
            val fields = value as? JSONObject
            if (fields == null || MobileCredentialWire.names(fields) != KEPT + "uploaded_at" ||
                MobileCredentialWire.counter(fields.opt("uploaded_at")) == null)
                throw MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)
            return read(fields)
        }

        /** One written by [json]. */
        fun kept(value: Any?): MobileCredentialCertificate {
            val fields = value as? JSONObject
            if (fields == null || MobileCredentialWire.names(fields) != KEPT)
                throw MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)
            return read(fields)
        }

        private fun read(fields: JSONObject): MobileCredentialCertificate {
            val generation = MobileCredentialWire.counter(fields.opt("host_trust_gen"))
            fun key(name: String) = MobileCredentialWire.base64(fields.opt(name))?.takeIf { it.size == 32 }
            val channel = key("host_channel_pub")
            val nonceA = key("nonce_a")
            val nonceS = key("nonce_s")
            if (generation == null || channel == null || nonceA == null || nonceS == null)
                throw MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)
            return MobileCredentialCertificate(generation, MobileCredentialSigned.parse(fields.opt("certificate")), channel, nonceA, nonceS)
        }
    }
}

/** One fetch-log entry: which host fetched which version of a value, first and last when. */
internal data class MobileCredentialFetch(val seq: ULong, val deviceId: String, val scopeHmac: String, val nameHmac: String,
    val version: ULong, val firstAt: ULong, val lastAt: ULong, val count: ULong)

internal class MobileCredentialFetchPage(val entries: List<MobileCredentialFetch>, val next: ULong?)

/** What the Station holds: its newest directory and every manifest, pinned or not. */
internal class MobileCredentialState(val directory: MobileCredentialSigned?, val manifests: Map<String, MobileCredentialSigned>)

/**
 * Why a credentials call to the Station failed: its [reason], the HTTP [status] of a `refused`, and the Station's
 * words ([detail]) of a `conflict`, `rejected` or `refused`.
 */
internal class MobileCredentialStationFailure(val reason: String, val status: Int? = null, val detail: String = "") :
    Exception("Credentials Station: $reason") {
    companion object {
        const val UNAUTHORIZED = "unauthorized"
        const val NOT_FOUND = "not_found"
        const val TOO_LARGE = "too_large"
        const val RATE_LIMITED = "rate_limited"
        const val UNAVAILABLE = "unavailable"
        const val INVALID_RESPONSE = "invalid_response"
        const val INSECURE_URL = "insecure_url"
        /** A 409: the Station's credentials changed. */
        const val CONFLICT = "conflict"
        /** A 422: the Station refused a credential statement. */
        const val REJECTED = "rejected"
        const val REFUSED = "refused"
    }
}

/** A manager's credential routes under `/api/remote/v1/logs/:genesis/cred`. */
internal interface MobileCredentialStation {
    suspend fun state(genesis: String): MobileCredentialState
    /** Rows of [scope] with their values (1 to 64 names a request). */
    suspend fun rows(genesis: String, scope: String, names: List<String>): Map<String, MobileCredentialRowWire>
    /** The commit's exact bytes; answers the committed directory's counter and hash. */
    suspend fun commit(genesis: String, body: ByteArray): MobileCredentialFloorRecord
    suspend fun grants(genesis: String, body: ByteArray)
    suspend fun devices(genesis: String): Map<String, MobileCredentialCertificate>
    suspend fun putDevice(genesis: String, device: String, body: ByteArray)
    suspend fun fetches(genesis: String, after: ULong?): MobileCredentialFetchPage
}

internal object MobileCredentialWire {
    const val MAX_STATEMENT = 256 shl 10
    const val MAX_COMMIT = 16 shl 20
    const val MAX_RESPONSE = 64 shl 20
    const val MAX_ROWS_PER_READ = 64

    fun text(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.NO_WRAP)

    /** Standard base64 in its one spelling. */
    fun base64(value: Any?): ByteArray? {
        val text = value as? String ?: return null
        val bytes = try { Base64.decode(text, Base64.NO_WRAP) } catch (_: IllegalArgumentException) { return null }
        return bytes.takeIf { text(it) == text }
    }

    fun counter(value: Any?): ULong? = when (value) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }?.takeIf { it >= 0 }?.toULong()

    fun hmac(value: Any?): String? = (value as? String)?.takeIf(MobileManagerCoding::hash)

    fun names(value: JSONObject): Set<String> = value.keys().asSequence().toSet()

    /** Keys sorted and no slash escaped, so a body's size is what its statements make it. */
    fun encode(value: Map<String, Any?>): ByteArray = MobileManagerCoding.jcs(value).toByteArray(Charsets.UTF_8)

    /** A Station's words, shown plainly: no control or format characters, at most 256 bytes. */
    fun plain(value: Any?): String {
        val text = value as? String ?: return ""
        val out = StringBuilder()
        var bytes = 0
        var index = 0
        while (index < text.length) {
            val point = text.codePointAt(index)
            index += Character.charCount(point)
            val type = Character.getType(point)
            if (type == Character.CONTROL.toInt() || type == Character.FORMAT.toInt() || type == Character.SURROGATE.toInt()) continue
            bytes += when {
                point < 0x80 -> 1
                point < 0x800 -> 2
                point < 0x10000 -> 3
                else -> 4
            }
            if (bytes > 256) break
            out.appendCodePoint(point)
        }
        return out.toString()
    }
}

/**
 * The Station's credential routes over HTTPS, as native-remote's RemoteCredentialHTTP. Account login limits who may
 * write; only the shared core's checks decide what is trusted.
 */
internal class MobileCredentialHTTP(station: String, private val token: suspend () -> String) : MobileCredentialStation {
    private val base: String

    init {
        val url = try { URI(station) } catch (_: Exception) { null }
        val scheme = when (url?.scheme) {
            "wss" -> "https"
            "ws" -> "http"
            else -> url?.scheme
        }
        val local = url?.host?.lowercase() in setOf("localhost", "127.0.0.1", "::1", "[::1]")
        if (url?.host == null || url.userInfo != null || !(scheme == "https" || (scheme == "http" && local)))
            throw MobileCredentialStationFailure(MobileCredentialStationFailure.INSECURE_URL)
        base = "$scheme://${url.rawAuthority}/api/remote/v1/logs/"
    }

    private fun invalid() = MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)

    private fun path(genesis: String, suffix: String): String {
        require(MobileManagerCoding.hash(genesis))
        return "$genesis/$suffix"
    }

    override suspend fun state(genesis: String): MobileCredentialState {
        val reply = call("GET", path(genesis, "cred"))
        val manifests = reply.opt("manifests") as? JSONObject
        if (MobileCredentialWire.names(reply) != setOf("v", "directory", "manifests") || manifests == null ||
            manifests.length() > 4096) throw invalid()
        val directory = if (reply.isNull("directory")) null else MobileCredentialSigned.parse(reply.get("directory"))
        return MobileCredentialState(directory, MobileCredentialWire.names(manifests).associateWith { scope ->
            if (!MobileManagerCoding.hash(scope)) throw invalid()
            MobileCredentialSigned.parse(manifests.get(scope))
        })
    }

    override suspend fun rows(genesis: String, scope: String, names: List<String>): Map<String, MobileCredentialRowWire> {
        require(MobileManagerCoding.hash(scope) && names.size in 1..MobileCredentialWire.MAX_ROWS_PER_READ &&
            names.toSet().size == names.size && names.all(MobileManagerCoding::hash))
        val body = MobileCredentialWire.encode(mapOf("v" to 1, "form" to "values", "scope" to scope, "names" to names))
        val reply = call("POST", path(genesis, "cred/read"), body)
        val rows = reply.opt("rows") as? JSONObject
        if (MobileCredentialWire.names(reply) != setOf("v", "rows") || rows == null) throw invalid()
        return MobileCredentialWire.names(rows).associateWith { name ->
            val fields = rows.opt(name) as? JSONObject
            val text = fields?.opt("value") as? String
            val display = fields?.opt("name") as? String
            if (name !in names || fields == null || MobileCredentialWire.names(fields) != setOf("row", "value", "name") ||
                text == null || display == null) throw invalid()
            MobileCredentialRowWire(MobileCredentialSigned.parse(fields.opt("row")), text, display)
        }
    }

    override suspend fun commit(genesis: String, body: ByteArray): MobileCredentialFloorRecord {
        if (body.size > MobileCredentialWire.MAX_COMMIT) throw MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE)
        val reply = call("POST", path(genesis, "cred/commit"), body)
        val counter = MobileCredentialWire.counter(reply.opt("counter"))
        val hash = MobileCredentialWire.hmac(reply.opt("hash"))
        if (MobileCredentialWire.names(reply) != setOf("v", "counter", "hash") || counter == null || hash == null) throw invalid()
        return MobileCredentialFloorRecord(counter, hash)
    }

    override suspend fun grants(genesis: String, body: ByteArray) {
        if (body.size > MobileCredentialWire.MAX_COMMIT) throw MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE)
        if (MobileCredentialWire.names(call("POST", path(genesis, "cred/grants"), body)) != setOf("v")) throw invalid()
    }

    override suspend fun devices(genesis: String): Map<String, MobileCredentialCertificate> {
        val reply = call("GET", path(genesis, "cred/devices"))
        val devices = reply.opt("devices") as? JSONObject
        if (MobileCredentialWire.names(reply) != setOf("v", "devices") || devices == null) throw invalid()
        return MobileCredentialWire.names(devices).associateWith { device ->
            if (!MobileDeviceEnrollment.id(device)) throw invalid()
            MobileCredentialCertificate.parse(devices.opt(device))
        }
    }

    override suspend fun putDevice(genesis: String, device: String, body: ByteArray) {
        require(MobileDeviceEnrollment.id(device) && device != "." && device != "..")
        val reply = call("PUT", path(genesis, "cred/devices/$device"), body)
        if (MobileCredentialWire.names(reply) != setOf("v", "device")) throw invalid()
        MobileCredentialCertificate.parse(reply.opt("device"))
    }

    override suspend fun fetches(genesis: String, after: ULong?): MobileCredentialFetchPage {
        val reply = call("GET", path(genesis, "cred/fetches") + if (after == null) "" else "?after=$after")
        val rows = reply.opt("fetches") as? JSONArray
        if (MobileCredentialWire.names(reply) != setOf("v", "fetches", "next") || rows == null || rows.length() > 1000) throw invalid()
        val next = if (reply.isNull("next")) null else MobileCredentialWire.counter(reply.opt("next")) ?: throw invalid()
        return MobileCredentialFetchPage((0 until rows.length()).map { index ->
            val row = rows.opt(index) as? JSONObject
            fun counter(name: String) = MobileCredentialWire.counter(row?.opt(name))
            val seq = counter("seq")
            val device = (row?.opt("device_id") as? String)?.takeIf(MobileDeviceEnrollment::id)
            val scope = MobileCredentialWire.hmac(row?.opt("scope"))
            val name = MobileCredentialWire.hmac(row?.opt("name"))
            val version = counter("version")
            val first = counter("first_at")
            val last = counter("last_at")
            val count = counter("count")
            if (row == null || MobileCredentialWire.names(row) !=
                setOf("seq", "device_id", "scope", "name", "version", "first_at", "last_at", "count") || seq == null ||
                device == null || scope == null || name == null || version == null || first == null || last == null ||
                count == null) throw invalid()
            MobileCredentialFetch(seq, device, scope, name, version, first, last, count)
        }, next)
    }

    private suspend fun call(method: String, path: String, body: ByteArray? = null): JSONObject {
        val access = token()
        if (access.isEmpty() || !access.all { it.code in 0x21..0x7e })
            throw MobileCredentialStationFailure(MobileCredentialStationFailure.UNAUTHORIZED)
        val url = URI(base + path).toURL()
        val (status, bytes) = try {
            withContext(Dispatchers.IO) {
                val connection = url.openConnection() as HttpURLConnection
                try {
                    connection.instanceFollowRedirects = false
                    connection.connectTimeout = 10_000
                    connection.readTimeout = 20_000
                    connection.useCaches = false
                    connection.requestMethod = method
                    connection.setRequestProperty("Accept", "application/json")
                    connection.setRequestProperty("Authorization", "Bearer $access")
                    if (body != null) {
                        connection.doOutput = true
                        connection.setRequestProperty("Content-Type", "application/json")
                        connection.outputStream.use { it.write(body) }
                    }
                    val status = connection.responseCode
                    val bytes = (if (status in 200..299) connection.inputStream else connection.errorStream)?.use { stream ->
                        val output = ByteArrayOutputStream()
                        val buffer = ByteArray(65_536)
                        while (true) {
                            val count = stream.read(buffer)
                            if (count < 0) break
                            if (output.size() + count > MobileCredentialWire.MAX_RESPONSE) throw invalid()
                            output.write(buffer, 0, count)
                        }
                        output.toByteArray()
                    } ?: ByteArray(0)
                    status to bytes
                } finally { connection.disconnect() }
            }
        } catch (_: IOException) { throw MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE) }
        val reply = try { JSONObject(MobileTokenValidator.utf8(bytes)) } catch (_: Exception) { null }
        if (status != 200) {
            val detail = MobileCredentialWire.plain(reply?.opt("detail"))
            throw when (status) {
                401 -> MobileCredentialStationFailure(MobileCredentialStationFailure.UNAUTHORIZED)
                404 -> MobileCredentialStationFailure(MobileCredentialStationFailure.NOT_FOUND)
                409 -> MobileCredentialStationFailure(MobileCredentialStationFailure.CONFLICT, detail = detail)
                413 -> MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE)
                422 -> MobileCredentialStationFailure(MobileCredentialStationFailure.REJECTED, detail = detail)
                429 -> MobileCredentialStationFailure(MobileCredentialStationFailure.RATE_LIMITED)
                503 -> MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE)
                else -> MobileCredentialStationFailure(MobileCredentialStationFailure.REFUSED, status, detail)
            }
        }
        if (reply == null || MobileCredentialWire.counter(reply.opt("v")) != 1uL) throw invalid()
        return reply
    }
}

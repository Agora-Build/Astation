package build.agora.astation_mobile

import com.squareup.moshi.JsonReader
import java.io.IOException
import java.security.SecureRandom
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import okio.Buffer
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson

/** A pairing code as it is typed: letters and digits upper-cased, with the dash after the fourth once a fifth
 * follows, so it never needs typing and backspace never stops on it. Nothing is cut, so a long code is refused. */
internal object MobilePairingCode {
    fun formatted(raw: CharSequence): String {
        val characters = raw.filter { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }.toString().uppercase(Locale.ROOT)
        return if (characters.length > 4) characters.take(4) + "-" + characters.drop(4) else characters
    }

    /** Where the caret at [caret] in [raw] goes in `formatted(raw)`: after the same letters and digits. */
    fun caret(raw: CharSequence, caret: Int): Int {
        val kept = raw.subSequence(0, caret.coerceIn(0, raw.length)).count { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }
        return if (kept > 4) kept + 1 else kept
    }
}

internal class MobileHostPairing(private val auth: MobileAccountAuth, private val owner: String,
    private val identity: MobileDeviceIdentity, private val manager: MobileHomeManager, private val keyItems: MobileKeyItems,
    private val credentials: MobileCredentialFollow, private val clearLock: suspend (host: String) -> Unit,
    private val current: () -> Boolean) {
    private data class Introduction(val host: String, val attempt: String)
    private data class Request(val connection: String, val name: String)

    suspend fun pair(input: String, knownHosts: Set<String>, allow: suspend (String, String) -> Boolean,
        compare: suspend (String, String, String, Boolean) -> Boolean): MobileHomeRelay.Connection {
        val code = MobilePairingCode.formatted(input)
        require(Regex("[A-HJKMNP-Z2-9]{4}-[A-HJKMNP-Z2-9]{4}").matches(code))
        val room = MobileStationRoom(auth.config.station, identity.deviceId, knownHosts = knownHosts)
        try {
            return withTimeout(600_000) {
                val account = auth.registerManager(identity, owner, manager.deviceName, current, room)
                val checkpoint = requireNotNull(identity.homeCheckpoint(auth.config.station))
                require((checkpoint.optBoolean("kit_saved") || checkpoint.optBoolean("joined")) && checkpoint.getString("account") == account)
                MobileStationRoom(auth.config.station, code, introduction = true).use { shortRoom ->
                    val target = withTimeout(20_000) { introduction(shortRoom, room) }
                    val peer = exchange(room, target, code, account, allow, compare)
                    MobileHomeRelay.Connection(room, identity.deviceId, peer)
                }
            }
        } catch (failure: Throwable) {
            room.close()
            throw failure
        }
    }

    private suspend fun introduction(shortRoom: MobileStationRoom, ownerRoom: MobileStationRoom): Introduction {
        repeat(13) {
            val message = JSONObject(canonicalJson(shortRoom.receive()))
            if (message.opt("type") in setOf("relayAuthChallenge", "relayAuthResult")) return@repeat
            val host = message.get("atem_id") as String
            val connection = message.get("connection_id") as String
            require(MobileDeviceEnrollment.atemId(host) && uuid(connection))
            if (message.namesSet() == setOf("atem_id", "connection_id", "relay_event") &&
                message.opt("relay_event") in setOf("connected", "disconnected")) return@repeat
            require(message.namesSet() == setOf("atem_id", "connection_id", "payload"))
            val payload = message.getJSONObject("payload")
            val data = payload.getJSONObject("data")
            require(payload.namesSet() == setOf("type", "data") && payload.get("type") == "pairing" &&
                data.namesSet() == setOf("id", "v", "op") && data.get("v") == 1 && data.get("op") == "hello")
            val id = data.get("id") as String
            require(uuid(id) && current())
            ownerRoom.listen(setOf(host))
            val response = frame("pairing", JSONObject().put("v", 1).put("op", "introduction").put("id", id)
                .put("astation_id", identity.deviceId))
            shortRoom.send(route(host, connection, response))
            return Introduction(host, id)
        }
        throw IOException("No pairing introduction")
    }

    private suspend fun exchange(room: MobileStationRoom, target: Introduction, code: String, account: String,
        allow: suspend (String, String) -> Boolean, compare: suspend (String, String, String, Boolean) -> Boolean) = coroutineScope {
        val scope = currentCoroutineContext()
        fun check() {
            scope.ensureActive()
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
        }
        val requests = Channel<Request>(1)
        val acks = Channel<Unit>(1)
        val verification = Channel<String>(2)
        var challenged: String? = null
        var challenge: String? = null
        var pending: Request? = null
        var binding = false
        var granted = false
        var verified = false
        var expected = "verifyCommit"
        val reader = launch {
            while (true) {
                val text = room.receive()
                check()
                val envelope = JSONObject(canonicalJson(text))
                if (!envelope.has("atem_id") && !envelope.has("connection_id")) {
                    if (binding && envelope.opt("type") == "relayAck" && envelope.opt("for") == "relayBind") {
                        require(envelope.get("ok") == true)
                        binding = false
                        acks.send(Unit)
                    }
                    continue
                }
                require(envelope.get("atem_id") == target.host)
                val connection = envelope.get("connection_id") as String
                require(uuid(connection))
                val event = envelope.opt("relay_event")
                val body = envelope.optJSONObject("payload")
                if (event != null) require(envelope.namesSet() == setOf("atem_id", "connection_id", "relay_event"))
                else require(envelope.namesSet() == setOf("atem_id", "connection_id", "payload") && body != null)
                val request = pending
                if (request != null) {
                    if ((event == "disconnected" && connection == request.connection) ||
                        (event == "connected" && connection != request.connection)) throw IOException("Host disconnected during pairing")
                    if (body == null || connection != request.connection) continue
                    when (body.opt("type")) {
                        "verifyAbort" -> throw IOException("Atem stopped verification")
                        "verifyCommit", "verifyReveal" -> {
                            require(granted && body.get("type") == expected && verification.trySend(rawPayload(text)).isSuccess)
                            expected = ""
                        }
                    }
                    continue
                }
                if (event == "disconnected" && challenged == connection) { challenged = null; challenge = null }
                val status = body?.takeIf { it.opt("type") == "statusUpdate" }?.optJSONObject("data")
                if (event == "connected" || status?.opt("status") == "hello") {
                    if (challenged != connection) { challenged = connection; challenge = randomHex() }
                    room.send(route(target.host, connection, status("auth_required", JSONObject()
                        .put("protocol", "2").put("transport", "relay").put("astation_id", identity.deviceId)
                        .put("hostname", "unknown").put("challenge", challenge))))
                } else if (status?.opt("status") == "auth" && challenged == connection) {
                    val data = status.getJSONObject("data")
                    if (data.has("session_id") || data.opt("atem_id") != target.host || data.opt("pairing_code") != code ||
                        data.opt("pairing_attempt_id") != target.attempt) continue
                    val selected = Request(connection, MobileHostName.read(data.opt("display_name"))?.let(MobileHostName::isolate) ?: target.host)
                    pending = selected
                    requests.send(selected)
                }
            }
        }
        try {
            val request = requests.receive()
            if (!allow(request.name, target.host)) throw MobileDeviceIdentityFailure("confirmation_required")
            check()
            val session = UUID.randomUUID().toString()
            val token = randomHex()
            val genesis = MobileHomeManager.listGenesis(requireNotNull(identity.homeCheckpoint(auth.config.station)))
            binding = true
            room.send(relayBind(session, target.host, genesis))
            withTimeout(30_000) { acks.receive() }
            check()
            val state = requireNotNull(identity.homeCheckpoint(auth.config.station))
            val sessions = state.optJSONObject("host_sessions") ?: JSONObject()
            sessions.put(target.host, JSONObject().put("session", session).put("token", token).put("last_used", System.currentTimeMillis()))
            identity.homeCheckpoint(auth.config.station, state.put("host_sessions", sessions))
            granted = true
            room.send(route(target.host, request.connection, status("auth", JSONObject().put("status", "granted")
                .put("session_id", session).put("token", token).put("protocol", "2"))))
            val commit = verification.receive()
            withTimeout(180_000) {
                val attempt = manager.verification(commit, target.host, account, current)
                check()
                expected = "verifyReveal"
                room.send(route(target.host, request.connection, attempt.keys()))
                val review = attempt.Reveal(verification.receive())
                val certificate = manager.completeHost(target.host, review, keyItems, current, credentials) { safety, grantsKey ->
                    compare(request.name, target.host, safety, grantsKey)
                }
                // The home relay takes the next receive.
                reader.cancelAndJoin()
                check()
                // Before the certificate: a verified host reads its lock and would close again.
                clearLock(target.host)
                check()
                room.send(route(target.host, request.connection, certificate))
                verified = true
            }
            // The Station's copy, for the host's credentials. The host is verified with or without it.
            manager.uploadHostCertificate(target.host, current)
            manager.followPairing(target.host, credentials, current)
            MobileHomeRelay.Peer(target.host, request.connection, session)
        } finally {
            reader.cancel()
            val request = pending
            if (granted && !verified && request != null) runCatching {
                room.send(route(target.host, request.connection,
                    frame("verifyAbort", JSONObject().put("reason", "The manager stopped device verification."))))
            }
        }
    }

    companion object {
        private fun JSONObject.namesSet() = keys().asSequence().toSet()
        internal fun uuid(text: String) = text.length == 36 && runCatching { UUID.fromString(text).toString().equals(text, true) }.getOrDefault(false)
        internal fun randomHex() = ByteArray(32).also(SecureRandom()::nextBytes).joinToString("") { "%02x".format(it) }
        private fun frame(type: String, data: JSONObject) = MobileHostVerification.frame(type, data)
        /** Names the session's host in this device list, which the Station's credentials routes require (Atem #236). */
        internal fun relayBind(session: String, host: String, genesis: String?): JSONObject {
            require(genesis != null && MobileDeviceEnrollment.atemId(host) && MobileDeviceEnrollment.hash(genesis)) { "relayBind needs a host and genesis" }
            return JSONObject().put("type", "relayBind").put("session_id", session).put("host", host).put("genesis", genesis)
        }

        /** Every saved session still in use, to bind again with its host on a new Station connection. */
        internal fun savedBinds(state: JSONObject, now: Long): List<JSONObject> {
            val sessions = state.optJSONObject("host_sessions") ?: return emptyList()
            val genesis = MobileHomeManager.listGenesis(state)
            if (genesis == null) return emptyList()
            return sessions.keys().asSequence().sorted().mapNotNull { host ->
                val saved = sessions.optJSONObject(host) ?: return@mapNotNull null
                val used = saved.optLong("last_used", -1)
                val session = saved.optString("session")
                if (!MobileDeviceEnrollment.atemId(host) || used !in 0..now || now - used >= 7L * 24 * 60 * 60 * 1000 || !uuid(session)) null
                else relayBind(session, host, genesis)
            }.toList()
        }

        internal fun status(value: String, data: JSONObject) = frame("statusUpdate", JSONObject().put("status", value).put("data", data))
        internal fun route(host: String, connection: String, data: JSONObject) =
            JSONObject().put("atem_id", host).put("connection_id", connection).put("payload", data)

        /** The outer document has passed the SDK's strict reader. Preserve the inner numeric spelling for verifyCommit. */
        internal fun rawPayload(envelope: String): String {
            JsonReader.of(Buffer().writeUtf8(envelope)).use { reader ->
                reader.beginObject()
                while (reader.hasNext()) {
                    if (reader.nextName() == "payload") return reader.nextSource().use { it.readUtf8() }
                    reader.skipValue()
                }
            }
            throw IOException("Missing relay payload")
        }
    }
}

package build.agora.astation_mobile

import android.content.Context
import android.os.Build
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.canonicalJson

/** Foreground owner room. Every new host connection must prove its own saved session. */
internal class MobileHomeRelay(private val context: Context, private val auth: MobileAccountAuth, private val owner: String,
    private val keyLock: Mutex, private val current: () -> Boolean,
    private val encryptionChanged: () -> Unit,
    private val custody: MobileCustody? = null) {
    data class Peer(val host: String, val connection: String, val session: String)
    data class Connection(val room: MobileStationRoom, val manager: String, val paired: Peer? = null)
    private class HostFrame(val body: JSONObject, val routeWire: String?)
    /** Live links by connection id, for custody answers. */
    private val live = mutableMapOf<String, Link>()

    /** Answers an unlock on the home link it came on; false once that link is gone. */
    fun sendCustody(link: String, unlockId: String, body: UnlockAnswerBody): Boolean =
        live[link]?.answer(MobileCustodyLink.answer(body, unlockId)) == true

    private suspend fun <T> withManager(operation: suspend (MobileHomeManager, MobileDeviceIdentity) -> T): T = keyLock.withLock {
        currentCoroutineContext().ensureActive()
        require(current() && auth.subject == owner)
        MobileDeviceIdentity.open(context, auth.config.issuer, owner, existingOnly = true).use {
            operation(MobileHomeManager(context, auth, owner, it), it)
        }
    }

    private suspend fun open(hosts: Set<String>): Connection = withManager { _, identity ->
        val state = requireNotNull(identity.homeCheckpoint(auth.config.station))
        require(state.optBoolean("kit_saved") || state.optBoolean("joined"))
        val room = MobileStationRoom(auth.config.station, identity.deviceId, knownHosts = hosts)
        try {
            val account = auth.registerManager(identity, owner, Build.MODEL, current, room)
            require(state.getString("account") == account && current())
            // Sessions bound before the Station took hosts gain theirs here; the acks are ignored.
            MobileHostPairing.savedBinds(state, System.currentTimeMillis()).forEach(room::send)
            Connection(room, identity.deviceId)
        } catch (failure: Throwable) { room.close(); throw failure }
    }

    suspend fun serve(hosts: Set<String>, existing: Connection?, ready: () -> Unit = {}) = coroutineScope {
        val connection = existing ?: open(hosts)
        connection.room.use { room ->
            val links = mutableMapOf<String, Link>()
            var replicaRetry: Job? = null
            fun retryReplicaUntilConfirmed() {
                if (replicaRetry?.isActive != true) replicaRetry = launch {
                    var wait = 2_000L
                    while (current()) {
                        delay(wait)
                        room.send(JSONObject().put("type", "relayEncryptionGet"))
                        wait = (wait * 2).coerceAtMost(30_000)
                    }
                }
            }
            fun checkReplica() {
                retryReplicaUntilConfirmed()
                room.send(JSONObject().put("type", "relayEncryptionGet"))
            }
            fun connect(host: String, id: String, session: String? = null): Link {
                links[host]?.close()
                val link = Link(host, id, session, room, connection.manager)
                links[host] = link
                live[id] = link
                if (session != null) custody?.linkUp(host, id)
                link.worker = launch {
                    for (frame in link.inbox) {
                        val body = frame.body
                        if (frame.routeWire != null) {
                            link.stationRoute(frame.routeWire, body.optJSONObject("data")?.opt("op"))
                            continue
                        }
                        if (body.opt("type") == "unlockRequest") {
                            // A request must name its unlock_id; one without it is dropped.
                            val request = body.optJSONObject("data")?.let(MobileCustodyLink::request) ?: continue
                            if (link.session != null) custody?.linkRequest(host, link.id, request)
                        } else link.receive(body)
                    }
                }
                return link
            }
            connection.paired?.let { connect(it.host, it.connection, it.session) }
            for ((host, id) in room.listen(hosts)) if (links[host]?.id != id) connect(host, id).challenge()
            try {
                if (withManager { manager, _ -> manager.finishEncryption(current) }) encryptionChanged()
                try { withManager { manager, _ -> manager.publishAccountState(current) } }
                catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
                val hasPolicy = withManager { _, identity -> identity.homeCheckpoint(auth.config.station)?.has("account_encryption") == true }
                if (hasPolicy) checkReplica()
                ready()
                while (current()) {
                    val wire = room.receive()
                    val frame = JSONObject(canonicalJson(wire))
                    val host = frame.opt("atem_id") as? String
                    if (host == null) {
                        if (!hasPolicy || frame.has("atem_id") || frame.has("payload") || frame.has("connection_id")) continue
                        when (frame.opt("type")) {
                            "relayEncryptionChanged" -> checkReplica()
                            "relayEncryptionState" -> {
                                // A promoted manager whose handoff went stale keeps serving its hosts' unlocks meanwhile.
                                val update = try { withManager { manager, _ -> manager.encryption(current) { it.replicaUpdate(frame) } } }
                                    catch (error: CancellationException) { throw error }
                                    catch (_: Exception) { null }
                                if (update == null) { replicaRetry?.cancel(); replicaRetry = null }
                                else {
                                    retryReplicaUntilConfirmed()
                                    room.send(update)
                                }
                            }
                        }
                        continue
                    }
                    val id = frame.opt("connection_id") as? String ?: continue
                    if (host !in hosts || !MobileHostPairing.uuid(id) || frame.length() != 3) continue
                    val link = links[host]
                    when (frame.opt("relay_event")) {
                        "connected" -> if (link?.id != id) connect(host, id).challenge() else link.challenge()
                        "disconnected" -> if (link?.id == id) links.remove(host)?.close()
                        null -> {
                            val body = frame.optJSONObject("payload") ?: continue
                            val type = body.opt("type")
                            if (type == "encryptionMigrationComplete") {
                                if (link?.id != id || link.session == null) continue
                                val data = body.optJSONObject("data") ?: continue
                                val accepted = try { withManager { manager, _ -> manager.acceptEncryption(host, data, current) } }
                                    catch (error: CancellationException) { throw error }
                                    catch (_: Exception) { continue }
                                if (!accepted) link.sendEncryption()
                                else if (withManager { manager, _ -> manager.finishEncryption(current) }) {
                                    encryptionChanged()
                                    checkReplica()
                                    for (peer in links.values.toList()) peer.sendEncryption()
                                }
                                continue
                            }
                            if (type !in setOf("stationRoute", "statusUpdate", "unlockRequest", "keyRequest")) continue
                            val routeWire = if (type == "stationRoute") {
                                if (link?.id != id) continue
                                val raw = MobileHostPairing.rawPayload(wire)
                                if (raw.toByteArray().size > MobileStationRoute.MAX_BYTES) continue
                                raw
                            } else null
                            val peer = link ?: connect(host, id)
                            if (peer.id != id) continue
                            if (!peer.inbox.trySend(HostFrame(body, routeWire)).isSuccess) links.remove(host)?.close()
                        }
                    }
                }
            } finally { replicaRetry?.cancel(); links.values.forEach(Link::close) }
        }
    }

    private inner class Link(val host: String, val id: String, var session: String?, private val room: MobileStationRoom,
        private val managerID: String) {
        val inbox = Channel<HostFrame>(8)
        var worker: Job? = null
        private var active = true
        private var nonce: String? = null
        private val routes = MobileStationRoute()
        private fun live() = active && current()
        fun close() {
            if (active && live[id] === this) live.remove(id)
            active = false; worker?.cancel(); inbox.cancel()
            custody?.linkLost(host, id)
        }
        fun answer(body: JSONObject): Boolean {
            if (!live() || session == null) return false
            return try { send(body); true } catch (_: java.io.IOException) { false }
        }
        private fun send(body: JSONObject) {
            if (live()) room.send(MobileHostPairing.route(host, id, body))
        }
        fun challenge() {
            if (session != null) return
            val challenge = nonce ?: MobileHostPairing.randomHex().also { nonce = it }
            send(MobileHostPairing.status("auth_required", JSONObject().put("challenge", challenge).put("protocol", "2")
                .put("transport", "relay").put("astation_id", managerID).put("hostname", "unknown")))
        }

        private suspend fun authenticate(data: JSONObject) {
            if (data.opt("status") == "hello") { challenge(); return }
            if (data.opt("status") != "auth") return
            val challenge = nonce ?: return
            val fields = data.optJSONObject("data") ?: return
            if (fields.opt("atem_id") != host) return
            val sessionID = fields.opt("session_id") as? String ?: return
            val proof = fields.opt("proof") as? String ?: return
            nonce = null
            val valid = try { withManager { manager, _ -> manager.authenticateHost(host, sessionID, challenge, proof, ::live) } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { false }
            if (!live()) return
            if (valid) {
                session = sessionID
                custody?.linkUp(host, id)
                send(MobileHostPairing.status("authenticated", JSONObject().put("session_id", sessionID)
                    .put("method", "session_proof").put("protocol", "2")))
                sendEncryption()
            } else send(MobileHostPairing.status("error", JSONObject().put("message", "Session proof invalid - pairing required")))
        }

        suspend fun stationRoute(raw: String, op: Any?) {
            val sessionID = session ?: return
            if (!live() || (op != "request" && op != "accepted")) return
            try {
                withManager { manager, _ -> manager.stationRoute(host, sessionID, ::live) handle@{ scope, token ->
                    if (!live() || scope.manager != managerID) return@handle
                    if (op == "accepted") routes.accept(raw, scope, token)
                    else routes.offer(raw, scope, token)?.let { room.sendRouteOffer(host, id, it) }
                } }
            } catch (error: CancellationException) { throw error }
            catch (error: java.io.IOException) { throw error }
            catch (_: Exception) { /* Invalid frames and expired or superseded pairings have no routing effect. */ }
        }

        suspend fun sendEncryption() {
            if (session == null || !live()) return
            val state = try {
                withManager { manager, identity ->
                    if (identity.homeCheckpoint(auth.config.station)?.has("account_encryption") != true) null
                    else manager.encryption(::live) { it.hostState(host) }
                }
            } catch (error: CancellationException) { throw error }
            catch (_: Exception) { null } ?: return
            send(MobileHostVerification.frame("encryptionMode", JSONObject().put("account_state", state)))
        }

        suspend fun receive(body: JSONObject) {
            val data = body.optJSONObject("data") ?: return
            if (session == null) {
                if (body.opt("type") == "statusUpdate") authenticate(data)
                return
            }
            if (body.opt("type") != "keyRequest") return
            val grant = try { withManager { manager, _ -> manager.encryption(::live) { it.hostGrant(host, data) } } }
                catch (error: CancellationException) { throw error }
                catch (_: Exception) { return }
            send(MobileHostVerification.frame("keyGrant", JSONObject().put("grant", grant)))
        }
    }
}

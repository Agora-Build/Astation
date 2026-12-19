package build.agora.astation_mobile

import android.content.Context
import android.os.Build
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.canonicalJson

/** Foreground owner room. Every new host connection must prove its own saved session. */
internal class MobileHomeRelay(private val context: Context, private val auth: MobileAccountAuth, private val owner: String,
    private val keyLock: Mutex, private val current: () -> Boolean, private val confirm: suspend (MobileHostStorage.Unlock) -> Boolean,
    private val encryptionChanged: () -> Unit, private val policyChanged: (String) -> Unit, private val notice: (String) -> Unit,
    private val custody: MobileCustody? = null) {
    data class Peer(val host: String, val connection: String, val session: String)
    data class Connection(val room: MobileStationRoom, val manager: String, val paired: Peer? = null)
    private class HostFrame(val body: JSONObject, val routeWire: String?, val settled: CompletableDeferred<Unit>?)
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
        require(state.getBoolean("kit_saved"))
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
            var approval: Job? = null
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
                        if (body.opt("type") == "unlockRequest" && link.session != null) {
                            val request = body.optJSONObject("data") ?: continue
                            val custodyRequest = MobileCustodyLink.request(request)
                            if (custody != null && custodyRequest != null) custody.linkRequest(host, link.id, custodyRequest)
                            else if (approval?.isActive == true) link.deny("Another unlock request is being reviewed.")
                            else {
                                approval = launch { link.unlock(request) }
                                link.approval = approval
                            }
                        } else link.receive(body)
                        frame.settled?.complete(Unit)
                    }
                }
                return link
            }
            connection.paired?.let { connect(it.host, it.connection, it.session) }
            for ((host, id) in room.listen(hosts)) if (links[host]?.id != id) connect(host, id).challenge()
            try {
                if (withManager { manager, _ -> manager.finishEncryption(current) }) encryptionChanged()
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
                                val update = withManager { manager, _ -> manager.encryption(current) { it.replicaUpdate(frame) } }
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
                            if (type !in setOf("stationRoute", "statusUpdate", "unlockRequest", "keyRequest", "storageKeyRotate", "storageKeyConfirm", "storageKeyAbandon")) continue
                            val routeWire = if (type == "stationRoute") {
                                if (link?.id != id) continue
                                val raw = MobileHostPairing.rawPayload(wire)
                                if (raw.toByteArray().size > MobileStationRoute.MAX_BYTES) continue
                                raw
                            } else null
                            val peer = link ?: connect(host, id)
                            if (peer.id != id) continue
                            // Atem can close its pairing socket immediately after its signed settlement.
                            // Finish that frame in order before a disconnect can cancel this link's worker.
                            val settled = if (peer.session != null && (type == "storageKeyConfirm" || type == "storageKeyAbandon"))
                                CompletableDeferred<Unit>() else null
                            if (!peer.inbox.trySend(HostFrame(body, routeWire, settled)).isSuccess) {
                                links.remove(host)?.close()
                            } else if (settled != null && withTimeoutOrNull(30_000) { settled.await() } == null) {
                                links.remove(host)?.close()
                            }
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
        var approval: Job? = null
        private var active = true
        private var nonce: String? = null
        private val routes = MobileStationRoute()
        private fun live() = active && current()
        fun close() {
            if (active && live[id] === this) live.remove(id)
            active = false; approval?.cancel(); worker?.cancel(); inbox.cancel()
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
        fun deny(reason: String) = send(MobileHostVerification.frame("unlockDenied", JSONObject().put("revoked", false).put("reason", reason)))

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

        private suspend fun <T> storage(action: (MobileHostStorage) -> T) =
            withManager { manager, _ -> manager.storage(host, ::live, action) }

        suspend fun stationRoute(raw: String, op: Any?) {
            val sessionID = session ?: return
            if (!live() || (op != "request" && op != "accepted")) return
            try {
                val changed = withManager { manager, _ -> manager.stationRoute(host, sessionID, ::live) handle@{ scope, token ->
                    if (!live() || scope.manager != managerID) return@handle null
                    if (op == "accepted") return@handle routes.accept(raw, scope, token)
                    routes.offer(raw, scope, token)?.let { room.sendRouteOffer(host, id, it) }
                    null
                } }
                if (changed && live()) policyChanged(host)
            } catch (error: CancellationException) { throw error }
            catch (error: java.io.IOException) { throw error }
            catch (_: Exception) { /* Invalid frames and expired or superseded pairings have no routing effect. */ }
        }

        suspend fun sendEncryption() {
            if (session == null || !live()) return
            val state = withManager { manager, identity ->
                if (identity.homeCheckpoint(auth.config.station)?.has("account_encryption") != true) null
                else manager.encryption(::live) { it.hostState(host) }
            } ?: return
            send(MobileHostVerification.frame("encryptionMode", JSONObject().put("account_state", state)))
        }

        suspend fun receive(body: JSONObject) {
            val data = body.optJSONObject("data") ?: return
            if (session == null) {
                if (body.opt("type") == "statusUpdate") authenticate(data)
                return
            }
            when (val type = body.opt("type")) {
                "keyRequest" -> {
                    val grant = try { withManager { manager, _ -> manager.encryption(::live) { it.hostGrant(host, data) } } }
                        catch (error: CancellationException) { throw error }
                        catch (_: Exception) { return }
                    send(MobileHostVerification.frame("keyGrant", JSONObject().put("grant", grant)))
                }
                "storageKeyRotate" -> {
                    val ack = try { storage { it.rotate(data) } }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (error: Exception) {
                        val reason = JSONObject().put("reason", "The phone could not accept this storage key.")
                        if (error is MobileHostStorage.Pending) reason.put("pending_kid", error.id)
                        send(MobileHostVerification.frame("storageKeyRejected", reason))
                        return
                    }
                    send(MobileHostVerification.frame("storageKeyAck", JSONObject().put("ack", ack)))
                    if (live()) notice("Storage key saved on this phone. Waiting for $host to confirm.")
                }
                "storageKeyConfirm", "storageKeyAbandon" -> try {
                    val abandoned = type == "storageKeyAbandon"
                    val changed = storage { it.settle(data, abandoned) }
                    if (changed && live()) notice(if (abandoned) "$host cancelled its pending storage key."
                        else "$host confirmed that this phone holds its storage key.")
                }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { /* Invalid settlements leave the durable key unchanged. */ }
            }
        }

        suspend fun unlock(data: JSONObject) {
            try {
                val review = storage { it.review(data) }
                if (!live() || !confirm(review)) { deny("Unlock declined on the phone."); return }
                val grant = storage { it.grant(review) }
                send(MobileHostVerification.frame("unlockGrant", grant))
                if (live()) notice("Unlock approved for $host.")
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { deny("The phone could not approve this unlock request.") }
        }
    }
}

package build.agora.astation_mobile

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.ClientIdentity
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PrincipalKind
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.VerifierInventory

internal object MobileHostVerifierInspection {
    internal class Link(val relay: MobileMemberRelay, val welcome: MobileMemberRelay.Welcome, private val client: ClientConnection) {
        private var reply: ((ClientEvent) -> Unit)? = null
        private var closed: (() -> Unit)? = null

        fun receive(event: ClientEvent) { reply?.invoke(event) }
        fun close() { closed?.invoke() }

        suspend fun applyPolicy(decision: String, journal: MobileHostPolicySession.Journal, current: () -> Boolean) {
            fun applicable(): Boolean {
                if (!current() || relay.ended || "host.policy" !in welcome.info.features ||
                    SystemClock.elapsedRealtime() - welcome.receivedAt !in 0 until welcome.info.authorizationMsLeft.toLong()) return false
                val review = journal.load() ?: return false
                return review.id == decision && review.verifiedPin
            }
            if (reply != null || !applicable()) return
            val policy = MobileHostPolicySession.connected(welcome.info.head, journal, client, relay, ::applicable)
            val done = CompletableDeferred<Unit>()
            closed = { done.complete(Unit) }
            reply = { event ->
                if (done.isCompleted || !applicable()) done.complete(Unit)
                else {
                    policy.receive(event)
                    if (!policy.awaitingReply) done.complete(Unit)
                }
            }
            try {
                policy.read()
                if (policy.awaitingReply) withTimeoutOrNull(30_000) { done.await() }
            } finally { closed = null; reply = null }
        }

        private suspend fun <T> query(send: () -> String, read: (String, ClientEvent) -> T?): T {
            check(!relay.ended && reply == null)
            val result = CompletableDeferred<T>()
            val id = send()
            closed = { result.completeExceptionally(MobileDeviceIdentityFailure("unconfirmed_hosts")) }
            reply = { event ->
                if (event is ClientEvent.Error && event.re == id) closed?.invoke()
                else try { read(id, event)?.let { result.complete(it) } }
                catch (failure: Exception) { result.completeExceptionally(failure) }
            }
            return try { withTimeout(30_000) { result.await() } }
            finally { reply = null; closed = null }
        }

        suspend fun messagingSetting(): String {
            fun now() = SystemClock.elapsedRealtime().toULong()
            if ("host.senders.status" !in welcome.info.features)
                return if ("host.senders" in welcome.info.features) "advertised" else "unavailable"
            return query(send = { client.hostSendersStatus(now()).let { relay.frame(it.frame); it.id } }) { id, event ->
                (event as? ClientEvent.HostSendersStatus)?.takeIf { it.re == id }?.state?.also {
                    require(it in setOf("enabled", "paused", "disabled"))
                }
            }
        }

        suspend fun requireMessagingEnabled() {
            if ("host.senders" !in welcome.info.features || messagingSetting() != "enabled")
                throw MobileDeviceIdentityFailure("messaging_unavailable")
        }

        suspend fun messagingKey(rotationId: String? = null): MobileHostMessagingKey {
            if (rotationId == null) requireMessagingEnabled()
            return query(send = {
                val now = SystemClock.elapsedRealtime().toULong()
                if (rotationId != null) {
                    val outgoing = client.sendHostEncKeyNew(rotationId, now)
                    relay.frame(outgoing.frame)
                    outgoing.id
                } else {
                    val id = UUID.randomUUID().toString()
                    val data = JSONObject().put("v", 1).put("op","host_enc_key_get").put("id", id)
                    relay.frame(client.sendJson(JSONObject().put("type","session").put("data", data).toString(), now))
                    id
                }
            }) { id, event ->
                if (event is ClientEvent.Family && event.family == "session" && event.op == "host_enc_key")
                    MobileHostMessagingKey.reply(event.json, id, rotationId) else null
            }
        }
    }

    internal class Links(val hosts: Set<String>, private val live: Map<String, Link>, private val member: String,
        private val current: () -> Boolean) {
        fun authenticated(host: String, log: MembershipLog): Link? = live[host]?.takeIf {
            current() && !it.relay.ended && matchesWelcome(it.welcome, host, member, log, SystemClock.elapsedRealtime())
        }
        fun inventory(host: String, log: MembershipLog) = live[host]?.takeUnless { it.relay.ended || !current() }?.let {
            inventory(it.welcome, host, member, log, SystemClock.elapsedRealtime())
        }
        suspend fun applyPolicies(decision: String, journal: (String) -> MobileHostPolicySession.Journal) = coroutineScope {
            for ((host, link) in live.toMap()) launch {
                try { link.applyPolicy(decision, journal(host), current) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { /* A failed host does not cancel the other hosts' requests. */ }
            }
        }
        fun requireServiceFeatures(review: MobileIntegrationApproval, log: MembershipLog) {
            for (id in review.hosts) {
                val info = live[id]?.welcome?.info
                if (inventory(id, log) == null || info == null || "control" !in info.permissions ||
                    !info.features.containsAll(review.requiredFeatures)) throw MobileDeviceIdentityFailure("service_host_unsupported")
            }
        }
        suspend fun requireMessagingEnabled(hosts: List<String>, log: MembershipLog) {
            for (id in hosts) {
                require(inventory(id, log) != null)
                requireNotNull(live[id]).requireMessagingEnabled()
                require(inventory(id, log) != null)
            }
        }
        suspend fun messagingKey(host: String, log: MembershipLog, rotationId: String? = null): MobileHostMessagingKey {
            require(inventory(host, log) != null)
            val key = requireNotNull(live[host]).messagingKey(rotationId)
            require(inventory(host, log) != null && key.host == host)
            return key
        }
    }
    private fun matchesWelcome(reply: MobileMemberRelay.Welcome, host: String, member: String, log: MembershipLog, now: Long): Boolean {
        val info = reply.info
        return log.frozen() == null && info.accountId == log.accountId() && info.atemDeviceId == host &&
            info.clientKind == "native" && info.principal == "member:$member" && info.head == log.head() &&
            log.host(host)?.hostTrustGen == info.hostTrustGen && info.revision == 9uL &&
            info.authorizationMsLeft in 1uL..86_400_000uL && now - reply.receivedAt in 0 until info.authorizationMsLeft.toLong()
    }

    fun inventory(reply: MobileMemberRelay.Welcome, host: String, member: String, log: MembershipLog,
        now: Long): VerifierInventory? {
        if (!matchesWelcome(reply, host, member, log, now)) return null
        val inventory = reply.info.verifier ?: return null
        val actions = inventory.actions
        return inventory.takeIf { it.version > 0u && actions.size in 1..64 && actions == actions.distinct().sorted() &&
            actions.all { action -> action.matches(Regex("[a-z][a-z0-9_]{0,31}")) } }
    }

    suspend fun <T> withLinks(hosts: Map<String, Long>, log: MembershipLog, member: String, current: () -> Boolean,
        refresh: suspend () -> Unit, open: suspend (String) -> MobileMemberRelay,
        sign: suspend (SignRequest) -> ByteArray, use: suspend (Links) -> T): T = coroutineScope {
        val live = mutableMapOf<String, Link>()
        val waiting = hosts.mapValues { CompletableDeferred<Unit>() }
        val jobs = hosts.map { (host, trust) ->
            launch {
                try {
                    open(host).use { relay ->
                        ClientConnection(host, ClientIdentity(PrincipalKind.NATIVE, member, member, null), null).use { client ->
                            try {
                                val welcome = relay.authenticate(client, log, member, host, trust.toULong(), current, sign)
                                val link = Link(relay, welcome, client)
                                live[host] = link
                                waiting.getValue(host).complete(Unit)
                                while (current()) {
                                    val frame = relay.receive()
                                    if (!current() || relay.ended) break
                                    val events = client.onFrame(frame, SystemClock.elapsedRealtime().toULong())
                                    if (events.any { it is ClientEvent.Fenced || (it is ClientEvent.MembershipHead && it.head != welcome.info.head) }) break
                                    for (event in events) {
                                        if (event is ClientEvent.Outgoing) relay.frame(event.frame) else link.receive(event)
                                    }
                                }
                            } finally { client.disconnect() }
                        }
                    }
                } catch (_: TimeoutCancellationException) { /* No authenticated report from this host. */ }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { /* Keep the signed host in the results as unanswered. */ }
                finally { live.remove(host)?.close(); waiting.getValue(host).complete(Unit) }
            }
        }
        try {
            withTimeoutOrNull(15_000) { for (ready in waiting.values) ready.await() }
            refresh()
            check(current())
            use(Links(hosts.keys, live, member, current))
        } finally { jobs.forEach { it.cancel() } }
    }
}

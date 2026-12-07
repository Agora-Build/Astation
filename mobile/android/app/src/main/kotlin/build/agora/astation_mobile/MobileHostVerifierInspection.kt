package build.agora.astation_mobile

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.ClientIdentity
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PrincipalKind
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.VerifierInventory

internal object MobileHostVerifierInspection {
    fun inventory(reply: MobileMemberRelay.Welcome, host: String, member: String, log: MembershipLog,
        now: Long): VerifierInventory? {
        val info = reply.info
        if (log.frozen() != null || info.accountId != log.accountId() || info.atemDeviceId != host ||
            info.clientKind != "native" || info.principal != "member:$member" || info.head != log.head() ||
            log.host(host)?.hostTrustGen != info.hostTrustGen || info.revision != 9uL ||
            info.authorizationMsLeft !in 1uL..86_400_000uL || now < reply.receivedAt ||
            now - reply.receivedAt >= info.authorizationMsLeft.toLong()) return null
        val inventory = info.verifier ?: return null
        val actions = inventory.actions
        return inventory.takeIf { it.version > 0u && actions.size in 1..64 && actions == actions.distinct().sorted() &&
            actions.all { action -> action.matches(Regex("[a-z][a-z0-9_]{0,31}")) } }
    }

    suspend fun inspect(hosts: Map<String, Long>, log: MembershipLog, member: String, current: () -> Boolean,
        refresh: suspend () -> Unit, open: suspend (String) -> MobileMemberRelay,
        sign: suspend (SignRequest) -> ByteArray): List<Map<String, Any?>> = coroutineScope {
        val live = mutableMapOf<String, Pair<MobileMemberRelay, MobileMemberRelay.Welcome>>()
        val waiting = hosts.mapValues { CompletableDeferred<Unit>() }
        val jobs = hosts.map { (host, trust) ->
            launch {
                try {
                    open(host).use { relay ->
                        ClientConnection(host, ClientIdentity(PrincipalKind.NATIVE, member, member, null), null).use { client ->
                            try {
                                val welcome = relay.authenticate(client, log, member, host, trust.toULong(), current, sign)
                                live[host] = relay to welcome
                                waiting.getValue(host).complete(Unit)
                                while (current()) {
                                    val frame = relay.receive()
                                    if (!current() || relay.ended) break
                                    val events = client.onFrame(frame, SystemClock.elapsedRealtime().toULong())
                                    if (events.any { it is ClientEvent.Fenced || (it is ClientEvent.MembershipHead && it.head != welcome.info.head) }) break
                                    for (event in events) if (event is ClientEvent.Outgoing) relay.frame(event.frame)
                                }
                            } finally { client.disconnect() }
                        }
                    }
                } catch (_: TimeoutCancellationException) { /* No authenticated report from this host. */ }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { /* Keep the signed host in the results as unanswered. */ }
                finally { live.remove(host); waiting.getValue(host).complete(Unit) }
            }
        }
        try {
            withTimeoutOrNull(15_000) { for (ready in waiting.values) ready.await() }
            refresh()
            check(current())
            val time = SystemClock.elapsedRealtime()
            hosts.keys.sorted().map { host ->
                val report = live[host]?.takeUnless { it.first.ended }?.let { inventory(it.second, host, member, log, time) }
                mapOf("host" to host, "version" to report?.version?.toLong(), "actions" to report?.actions.orEmpty())
            }
        } finally { jobs.forEach { it.cancel() } }
    }
}

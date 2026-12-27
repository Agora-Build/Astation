package build.agora.astation_mobile

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** A host row's status, the same five on the Mac, iPhone and Android. */
internal enum class MobileHostStatus(val wire: String) {
    CONNECTED("connected"), CONNECTING("connecting"), DISCONNECTED("disconnected"), AVAILABLE("available"), OFFLINE("offline");

    companion object {
        /** [failed]: this app's last attempt failed or its session ended with an error, other than the owner not
         * confirming. [present]: Station reaches the host now; null until Station first answers, when a host that
         * no session decides shows no status rather than Offline. */
        fun of(open: Boolean, opening: Boolean, failed: Boolean, present: Boolean?) = when {
            open -> CONNECTED
            opening -> CONNECTING
            present == null -> null
            !present -> OFFLINE
            failed -> DISCONNECTED
            else -> AVAILABLE
        }
    }
}

/** Who paired a host: the manager device that signed its newest `add_host`, and the kind of the machine proof the
 * host gave then, null for none. */
internal data class MobileAddedHost(val by: String, val machine: String?) {
    companion object {
        /** By host, from the device list's entry bodies, oldest first. */
        fun read(entries: List<JSONObject>): Map<String, MobileAddedHost> =
            entries.filter { it.opt("action") == "add_host" }.associate { entry ->
                val host = entry.getJSONObject("host")
                host.getString("host_id") to
                    MobileAddedHost(entry.getString("signer"), host.optJSONObject("machine")?.getString("kind"))
            }
    }
}

/**
 * Station's answer to which listed hosts a channel would reach now, polled every 15 s while the app shows a host
 * list in front. A failed poll keeps the last answer for 60 s from when it was asked; after that, or after a failed
 * first ask, no host is present. Before any answer or failure, presence is unknown.
 * [now] is elapsed milliseconds that keep counting while the device sleeps.
 */
internal class MobileHostPresence(private val read: suspend () -> Set<String>, private val now: () -> Long,
    private val changed: () -> Unit) {
    private var reading = false
    private var attemptedAt: Long? = null
    private var answer: Pair<Set<String>, Long>? = null
    private var lastAskFailed = false
    private var announced: Set<String>? = null

    /** Whether Station reaches [host]: null until an answer within its lifetime or a failed ask says. */
    fun present(host: String): Boolean? = if (known()) host in current() else null

    /** Asks Station unless an ask started under 15 s ago, and announces any change to the hosts present.
     * Returns the delay before the next call: the poll interval, or sooner when the answer lapses first. */
    suspend fun poll(): Long {
        announce()
        val started = now()
        val previous = attemptedAt
        if (!reading && (previous == null || started - previous >= POLL_MS)) {
            reading = true
            attemptedAt = started
            // Stopping the poll keeps an answer already on its way.
            try {
                answer = withContext(NonCancellable) { read() } to started
                lastAskFailed = false
            } catch (_: Exception) {
                lastAskFailed = true
            } finally { reading = false }
            announce()
        }
        val time = now()
        var delay = attemptedAt?.let { POLL_MS - (time - it).coerceIn(0, POLL_MS) } ?: POLL_MS
        if (reading) delay = POLL_MS
        answer?.let { (_, at) -> if (current().isNotEmpty()) delay = minOf(delay, ANSWER_MS - (time - at).coerceIn(0, ANSWER_MS)) }
        return delay.coerceAtLeast(250)
    }

    private fun current(): Set<String> {
        val (hosts, at) = answer ?: return emptySet()
        return if (now() - at in 0 until ANSWER_MS) hosts else emptySet()
    }

    /** Reopening a list after its answer lapsed shows no status until the next answer, not a flash of Offline. */
    private fun known() = lastAskFailed || answer?.let { (_, at) -> now() - at in 0 until ANSWER_MS } == true

    private fun announce() {
        val hosts = if (known()) current() else null
        if (hosts == announced) return
        announced = hosts
        changed()
    }

    /** [copies]: hosts the Station saw a second link claim to be, until the owner next unlocks them. */
    data class Answer(val connected: Set<String>, val copies: Set<String>)

    companion object {
        const val POLL_MS = 15_000L
        const val ANSWER_MS = 60_000L

        /** A 200 body: exactly `{"connected":[...],"copies":[...]}`, each sorted by UTF-8 bytes without duplicates. */
        fun parse(body: JSONObject): Answer {
            require(body.keys().asSequence().toSet() == setOf("connected", "copies"))
            return Answer(hosts(body, "connected"), hosts(body, "copies"))
        }

        private fun hosts(body: JSONObject, name: String): Set<String> {
            val rows = body.get(name) as JSONArray
            val hosts = (0 until rows.length()).map { rows.get(it) as String }
            require(hosts.all { it.toByteArray(Charsets.UTF_8).size in 1..128 })
            require(hosts.zipWithNext().all { (a, b) -> before(a, b) })
            return hosts.toSet()
        }

        private fun before(a: String, b: String): Boolean {
            val x = a.toByteArray(Charsets.UTF_8)
            val y = b.toByteArray(Charsets.UTF_8)
            for (i in 0 until minOf(x.size, y.size)) {
                val order = (x[i].toInt() and 0xff) - (y[i].toInt() and 0xff)
                if (order != 0) return order < 0
            }
            return x.size < y.size
        }
    }
}

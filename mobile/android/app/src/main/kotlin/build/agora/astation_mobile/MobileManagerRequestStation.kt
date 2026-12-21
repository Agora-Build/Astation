package build.agora.astation_mobile

import android.util.Log
import kotlinx.coroutines.CancellationException
import org.json.JSONException
import org.json.JSONObject

/**
 * The manager request routes under `/api/remote/v1/logs/{genesis}` for a manager (native-remote's RemoteRecoveryHTTP).
 * [send] carries the account's bearer token and answers the status and the reply's strictly parsed JSON. [log] gets
 * the reason an inbox row was skipped, never a name, ID or key.
 */
internal class MobileManagerRequestStation(private val station: String,
    private val log: (String) -> Unit = { Log.w("AstationManagerRequests", it) },
    private val send: suspend (String, String, JSONObject?) -> Pair<Int, JSONObject>) : MobileManagerAccessTransport {

    private fun path(genesis: String, id: String? = null, seen: Boolean = false): String {
        if (!MobileManagerCoding.hash(genesis) || (id != null && MobileManagerCoding.bytes(id, 32) == null))
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return "/api/remote/v1/logs/$genesis/manager-requests" + (id?.let { "/$it" } ?: "") + if (seen) "/seen" else ""
    }

    private suspend fun perform(method: String, path: String, body: JSONObject? = null): JSONObject {
        val (status, reply) = send(method, path, body)
        if (status == 200) return reply
        val code = reply.optJSONObject("error")?.opt("code")
        throw MobileManagerRequestFailure(when (status to code) {
            404 to "manager_request_not_found" -> MobileManagerRequestFailure.NOT_FOUND
            409 to "manager_request_changed" -> MobileManagerRequestFailure.CHANGED
            410 to "manager_request_expired" -> MobileManagerRequestFailure.EXPIRED
            429 to "manager_request_limit" -> MobileManagerRequestFailure.LIMIT
            400 to "manager_clock_skew" -> MobileManagerRequestFailure.CLOCK
            400 to "invalid_manager_request" -> MobileManagerRequestFailure.INVALID
            else -> MobileManagerRequestFailure.UNAVAILABLE
        })
    }

    suspend fun record(genesis: String, id: String): MobileManagerRecord = MobileManagerRecord.parse(perform("GET", path(genesis, id)))

    private suspend fun own(request: MobileManagerEnvelope, method: String, body: Map<String, Any?>?): MobileManagerRecord {
        if (request.body.station != station) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val reply = perform(method, path(request.body.genesis, request.body.id), body?.let { JSONObject(MobileManagerCoding.jcs(it)) })
        return MobileManagerRecord.parse(reply)
    }

    override suspend fun read(request: MobileManagerEnvelope) = own(request, "GET", null)

    override suspend fun submit(request: MobileManagerEnvelope) = own(request, "PUT", request.json())

    override suspend fun cancel(request: MobileManagerEnvelope, decision: MobileManagerSignedDecision) =
        own(request, "POST", decision.json())

    /**
     * Verified, undecided requests, timed by the listing's `now` (Station's clock). Station's names are discovery hints:
     * only a verified request's own name is shown. A row that doesn't read or verify hides only itself; Station
     * failing fails the inbox, so cards already shown stay.
     */
    suspend fun inbox(list: MobileManagerList, manager: String, check: () -> Unit): MobileManagerInbox {
        check()
        val listing = MobileManagerListing.parse(perform("GET", path(list.genesis)))
        check()
        var recentlyExpired = listing.recentlyExpired
        var behind = false
        val reviews = mutableListOf<MobileManagerReview>()
        for (id in listing.ids) {
            check()
            val reply = try { perform("GET", path(list.genesis, id)) } catch (failure: MobileManagerRequestFailure) {
                when (failure.reason) {
                    MobileManagerRequestFailure.EXPIRED -> recentlyExpired = true
                    MobileManagerRequestFailure.CHANGED, MobileManagerRequestFailure.NOT_FOUND -> {}
                    MobileManagerRequestFailure.UNAVAILABLE, MobileManagerRequestFailure.LIMIT -> throw failure
                    else -> skipped(failure.reason)
                }
                continue
            }
            check()
            try {
                val record = MobileManagerRecord.parse(reply)
                if (record.request.body.head != list.head) {
                    behind = true
                    skipped("list_head")
                    continue
                }
                if (record.resolution(list) != null) continue
                reviews += MobileManagerReview.verify(record.request, id, station, manager, list, listing.now)
            } catch (failure: MobileManagerRequestFailure) {
                if (failure.reason == MobileManagerRequestFailure.EXPIRED) recentlyExpired = true else skipped(failure.reason)
            } catch (_: JSONException) { skipped(MobileManagerRequestFailure.INVALID) }
            catch (_: IllegalArgumentException) { skipped(MobileManagerRequestFailure.INVALID) }
        }
        check()
        return MobileManagerInbox(listing.now, reviews.sortedWith(compareBy({ it.expires }, { it.id })), recentlyExpired,
            listing.schedule, behind)
    }

    private fun skipped(reason: String) = log("Skipped a manager request: $reason")

    /** The winning decision for [review], or null while it is open. */
    suspend fun result(review: MobileManagerReview, list: MobileManagerList): MobileManagerResolution? {
        if (review.station != station) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val record = record(list.genesis, review.id)
        if (record.request != review.envelope) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return record.resolution(list)
    }

    suspend fun submit(decision: MobileManagerDecision, signature: ByteArray, list: MobileManagerList): MobileManagerResolution {
        val review = decision.review
        if (review.station != station) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val signed = decision.signed(signature, list)
        val reply = try { perform("POST", path(list.genesis, review.id), JSONObject(MobileManagerCoding.jcs(signed.json()))) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            // POST may have committed before the reply was lost, or another manager may have won.
            return result(review, list) ?: throw failure
        }
        val record = MobileManagerRecord.parse(reply)
        if (record.request != review.envelope) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
        return record.resolution(list) ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
    }

    /** Reports that this manager showed [review] to its active user. A decided or expired request is not an error. */
    suspend fun seen(review: MobileManagerReview, list: MobileManagerList, at: Long, sign: (ByteArray) -> ByteArray) {
        val key = list.member(review.manager)?.authKey
        if (review.station != station || key == null || !list.isManager(review.manager))
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val signed = MobileManagerReports.signed(MobileManagerReports.seen(review, list, at), MobileManagerReports.SEEN_LABEL, key, sign)
        try {
            val reply = perform("POST", path(list.genesis, review.id, seen = true), JSONObject(MobileManagerCoding.jcs(signed)))
            MobileManagerCoding.integer(reply, "seen")
        } catch (failure: MobileManagerRequestFailure) {
            if (failure.reason != MobileManagerRequestFailure.CHANGED && failure.reason != MobileManagerRequestFailure.EXPIRED) throw failure
        }
    }

    companion object {
        /** [read] again, once, when a request named another list head: the list moved after it was refreshed. */
        suspend fun latest(read: suspend () -> MobileManagerInbox): MobileManagerInbox = read().let { if (it.behind) read() else it }
    }
}

/** A manager request a phone shows a card for. */
internal data class MobileManagerNotice(val id: String, val name: String, val device: String, val expires: Long) {
    fun presentation(): Map<String, Any> = mapOf("id" to id, "name" to name, "device" to device, "expires" to expires)
}

/**
 * Polls the inbox while the app is in front on a manager phone: every 10 s, sooner when a request falls due on
 * phones, backing off while Station fails. Notices are in-app only. Confined to the main thread.
 */
internal class MobileManagerRequestPoller(private val inbox: suspend () -> MobileManagerInbox, private val changed: () -> Unit) {
    var due: List<MobileManagerNotice> = emptyList()
        private set
    private var failures = 0
    private var generation = 0L

    /** One poll; returns the delay before the next. */
    suspend fun poll(): Long {
        val started = generation
        val reply = try { inbox() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            if (generation != started) return POLL_MS
            failures += 1
            return backoff(failures)
        }
        if (generation != started) return POLL_MS
        failures = 0
        val plan = plan(reply)
        if (plan.due != due) {
            due = plan.due
            changed()
        }
        return plan.delay
    }

    /** Paused, signed out, another account or no longer a manager: the cards close. True when any were shown. */
    fun clear(): Boolean {
        generation += 1
        failures = 0
        if (due.isEmpty()) return false
        due = emptyList()
        return true
    }

    data class Plan(val due: List<MobileManagerNotice>, val delay: Long)

    companion object {
        const val POLL_MS = 10_000L
        const val MAXIMUM_POLL_MS = 60_000L
        /** Never sooner than this, whatever the schedule says. */
        const val MINIMUM_POLL_MS = 500L
        const val MAXIMUM_NOTICES = 32

        fun backoff(failures: Int): Long = minOf(POLL_MS shl minOf(failures, 8), MAXIMUM_POLL_MS)

        fun plan(inbox: MobileManagerInbox): Plan {
            val due = inbox.due(desktop = false).distinctBy { it.id }.take(MAXIMUM_NOTICES)
                .map { MobileManagerNotice(it.id, it.name, it.target, it.expires) }
            val delay = inbox.nextDue(desktop = false)?.coerceIn(MINIMUM_POLL_MS, POLL_MS) ?: POLL_MS
            return Plan(due, delay)
        }
    }
}

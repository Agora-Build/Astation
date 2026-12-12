package build.agora.astation_mobile

import android.os.SystemClock
import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.ClientEvent
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.LogHead

/** Policy operations use the admitted agent attachment. Only the reviewed intent and mutation survive reconnect. */
internal class MobileHostPolicySession(private val head: LogHead, private val journal: Journal,
    private val get: (Boolean) -> String, private val retry: (Mutation) -> String,
    private val now: () -> Long = SystemClock::elapsedRealtime) {
    data class Policy(val relayOnly: Boolean, val revision: ULong)
    data class Mutation(val id: String, val value: Boolean, val revision: ULong, val fence: ULong?)
    sealed class Progress {
        data class Pending(val mutation: Mutation) : Progress()
        data class Aligned(val revision: ULong) : Progress()
        data class Confirmed(val revision: ULong, val clearedFence: ULong?) : Progress()
        data object Conflict : Progress()
        fun acknowledges(relayOnly: Boolean, fence: ULong?): Boolean = this is Confirmed &&
            (relayOnly || fence == null || clearedFence?.let { it >= fence } == true)
        fun json(): JSONObject = when (this) {
            is Pending -> JSONObject().put("phase", "pending").put("request", mutation.id).put("value", mutation.value)
                .put("revision", mutation.revision.toString()).put("fence", mutation.fence?.toString())
            is Aligned -> JSONObject().put("phase", "aligned").put("revision", revision.toString())
            is Confirmed -> JSONObject().put("phase", "confirmed").put("revision", revision.toString()).put("fence", clearedFence?.toString())
            Conflict -> JSONObject().put("phase", "conflict")
        }

        companion object {
            fun parse(row: JSONObject): Progress {
                fun revision() = row.getString("revision").toULong()
                val fence = if (row.has("fence")) row.getString("fence").toULong() else null
                return when (row.getString("phase")) {
                    "pending" -> Pending(Mutation(row.getString("request").also { require(MobileHostPairing.uuid(it)) },
                        row.get("value") as Boolean, revision(), fence))
                    "aligned" -> Aligned(revision())
                    "confirmed" -> Confirmed(revision(), fence)
                    "conflict" -> Conflict
                    else -> error("Unknown host policy checkpoint")
                }
            }
        }
    }
    data class Review(val id: String, val value: Boolean, val verifiedPin: Boolean, val progress: Progress?, val fence: ULong?)
    data class Journal(val load: () -> Review?, val save: (Review, Progress) -> Unit)
    private data class Request(val wire: String, val decision: String?, val mutation: Mutation?, val deadline: Long)
    var policy: Policy? = null
        private set
    var confirmedDecision: String? = null
        private set
    var notice: String? = null
        private set
    private var request: Request? = null
    val awaitingReply get() = request != null
    private var revisionFloor = 0uL
    private var refreshAfterReply = false
    private var retryAt: Long? = null
    private var retries = 0

    companion object {
        fun reviewedPolicy(previous: JSONObject?, station: String, head: String, hosts: Map<String, Long>, relayOnly: Boolean): JSONObject {
            val receipts = previous?.optJSONObject("receipts")
            val sameValue = previous?.getBoolean("relayOnly") == relayOnly
            if (sameValue && hosts.keys.none { receipts?.optJSONObject(it)?.getString("phase") == "conflict" }) return requireNotNull(previous)
            val next = JSONObject().put("id", UUID.randomUUID().toString()).put("station", station)
                .put("head", head).put("hosts", JSONObject(hosts)).put("relayOnly", relayOnly)
            previous?.optJSONObject("direct_fences")?.let { next.put("direct_fences", it) }
            if (sameValue && receipts != null) {
                val unfinished = JSONObject()
                for (host in hosts.keys) {
                    val receipt = receipts.optJSONObject(host) ?: continue
                    if (receipt.getString("phase") in setOf("pending", "aligned")) unfinished.put(host, receipt)
                }
                next.put("receipts", unfinished)
            }
            return next
        }

        fun connected(head: LogHead, journal: Journal, client: ClientConnection, relay: MobileMemberRelay,
            current: () -> Boolean): MobileHostPolicySession =
            MobileHostPolicySession(head, journal, get = { desired ->
                check(current())
                val read = client.hostPolicyGet(desired, SystemClock.elapsedRealtime().toULong())
                relay.frame(read.frame)
                read.id
            }, retry = { mutation ->
                check(current())
                val write = client.hostPolicyRetry(mutation.value, mutation.id, mutation.revision, SystemClock.elapsedRealtime().toULong())
                relay.frame(write.frame)
                write.id
            })
    }

    fun read() {
        retries = 0
        if (request != null) { refreshAfterReply = true; return }
        startRead()
    }

    private fun startRead() {
        refreshAfterReply = false
        retryAt = null
        policy = null
        confirmedDecision = null
        notice = null
        try {
            val review = journal.load()
            request = Request(get(review?.value ?: true), review?.id, null, now() + 15_000)
        } catch (_: Exception) { unavailable() }
    }

    private fun unavailable() {
        retryLater()
        notice = "Could not check the saved policy and host connection. Refresh to retry."
    }

    private fun retryLater() {
        policy = null
        confirmedDecision = null
        notice = "The host has not confirmed the policy. Refresh to retry."
        if (retries < 3) {
            retryAt = now() + (1_000L shl retries)
            retries++
        }
    }

    fun tick(): Boolean {
        if (request?.let { now() >= it.deadline } == true) {
            request = null
            retryLater()
            return true
        }
        if (retryAt?.let { now() >= it } == true) { startRead(); return true }
        return false
    }

    private fun checkHead(json: String) {
        check(MobileMembershipPages.head(JSONObject(json).getJSONObject("data")) == head) {
            "The host's policy belongs to a different device list head."
        }
    }

    private fun conflict(review: Review) {
        if (review.progress != Progress.Conflict) journal.save(review, Progress.Conflict)
        notice = "Another policy decision conflicts with this request. Review Host connections again."
    }

    private fun transmit(mutation: Mutation, review: Review) {
        val pending = Progress.Pending(mutation)
        if (review.progress != pending) journal.save(review, pending)
        request = Request(retry(mutation), review.id, mutation, now() + 15_000)
        policy = null
    }

    private fun reconcile(review: Review, reported: Policy, ready: Boolean) {
        var clearedFence: ULong? = null
        when (val saved = review.progress) {
            is Progress.Pending -> { transmit(saved.mutation, review); return }
            Progress.Conflict -> { conflict(review); return }
            is Progress.Aligned -> if (!reported.relayOnly || reported.revision != saved.revision) { conflict(review); return }
            is Progress.Confirmed -> {
                if (reported.relayOnly != review.value || reported.revision < saved.revision) { conflict(review); return }
                clearedFence = saved.clearedFence
            }
            null -> Unit
        }
        val fence = review.fence
        val mustClear = !review.value && fence != null && (clearedFence == null || clearedFence < fence)
        if (reported.relayOnly == review.value && !mustClear) {
            if (!ready) { retryLater(); return }
            val completed = Progress.Confirmed(reported.revision, clearedFence)
            if (review.progress != completed) journal.save(review, completed)
            confirmedDecision = review.id
            return
        }
        // The host clears an existing route block only on a newer durable false mutation.
        val align = mustClear && !reported.relayOnly && reported.revision <= fence
        transmit(Mutation(UUID.randomUUID().toString(), align || review.value, reported.revision, fence), review)
    }

    fun receive(event: ClientEvent): Boolean {
        when (event) {
            is ClientEvent.HostPolicyChanged -> {
                if (event.observed !in setOf("ready", "not_ready") || event.revision < revisionFloor) return false
                checkHead(event.json)
                revisionFloor = event.revision
                confirmedDecision = null
                policy = null
                if (request != null) refreshAfterReply = true else startRead()
            }
            is ClientEvent.Error -> {
                if (event.re == null || event.re != request?.wire) return false
                request = null
                policy = null
                if (refreshAfterReply) startRead()
                else if (event.code == "busy") retryLater()
                else notice = "Atem refused the policy request. Review manager access and refresh."
            }
            is ClientEvent.HostPolicy -> {
                val sent = request ?: return false
                if (event.re != sent.wire || event.requestId != sent.mutation?.id || event.observed !in setOf("ready", "not_ready")) return false
                checkHead(event.json)
                request = null
                policy = null
                if (now() >= sent.deadline) { retryLater(); return true }
                try { handleReply(event, sent) } catch (_: Exception) { unavailable() }
            }
            else -> return false
        }
        return true
    }

    private fun handleReply(event: ClientEvent.HostPolicy, sent: Request) {
        val review = journal.load()
        if (review?.id != sent.decision) { startRead(); return }
        val mutation = sent.mutation
        if (review != null && !review.verifiedPin) {
            if (mutation == null && event.outcome == "current" && event.state == "durable" && !refreshAfterReply && event.revision >= revisionFloor) {
                revisionFloor = event.revision
                policy = Policy(event.relayOnly, revisionFloor)
            }
            notice = "This phone needs the verified pairing for this host to apply the request."
            return
        }
        if (review != null && mutation != null) {
            if (review.progress != Progress.Pending(mutation)) { startRead(); return }
            if (event.outcome in setOf("conflict", "superseded")) { conflict(review); return }
        }
        if (event.state != "durable" || event.outcome in setOf("uncertain", "save_failed")) { retryLater(); return }
        val revision = event.revision
        if (revision < revisionFloor) { retryLater(); return }
        revisionFloor = revision
        val reported = Policy(event.relayOnly, revision)
        if (mutation != null && review != null) {
            val expectedRevision = if (event.outcome == "unchanged") mutation.revision else mutation.revision + 1uL
            if (event.observed != "ready" || event.outcome !in setOf("committed", "unchanged") ||
                event.relayOnly != mutation.value || revision < mutation.revision || revision != expectedRevision) {
                conflict(review); return
            }
            if (event.relayOnly != review.value) {
                journal.save(review, Progress.Aligned(revision))
                startRead()
            } else {
                journal.save(review, Progress.Confirmed(revision, mutation.fence))
                if (refreshAfterReply || review.fence != mutation.fence) startRead()
                else { policy = reported; confirmedDecision = review.id }
            }
        } else if (refreshAfterReply) startRead()
        else if (event.outcome == "current") {
            policy = reported
            if (review != null) reconcile(review, reported, event.observed == "ready")
        } else retryLater()
    }
}

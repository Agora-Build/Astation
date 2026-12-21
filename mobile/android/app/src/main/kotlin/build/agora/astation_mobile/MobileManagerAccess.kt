package build.agora.astation_mobile

import java.security.SecureRandom
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg

/** This device's own manager request, as its screen shows it. */
internal sealed class MobileManagerAccessState {
    object Available : MobileManagerAccessState()
    data class Waiting(val id: String, val code: String, val expires: Long) : MobileManagerAccessState()
    object Approved : MobileManagerAccessState()
    object Denied : MobileManagerAccessState()
    object Cancelled : MobileManagerAccessState()
    object Expired : MobileManagerAccessState()
    object Changed : MobileManagerAccessState()
}

internal sealed class MobileManagerAccessAction {
    object Refresh : MobileManagerAccessAction()
    object Request : MobileManagerAccessAction()
    data class Cancel(val id: String) : MobileManagerAccessAction()
}

/** The requester's routes under manager-requests/{id}: GET reads, PUT creates, POST carries its cancel. */
internal interface MobileManagerAccessTransport {
    suspend fun read(request: MobileManagerEnvelope): MobileManagerRecord
    suspend fun submit(request: MobileManagerEnvelope): MobileManagerRecord
    suspend fun cancel(request: MobileManagerEnvelope, decision: MobileManagerSignedDecision): MobileManagerRecord
}

/**
 * Saved only on the requesting device: Station receives the signed envelope, never the code (native-remote's
 * RemoteManagerAccessRequest). A decision only changes what the screen shows; the signed list and handoff confer access.
 */
internal class MobileManagerAccessRequest(val code: String, val request: MobileManagerEnvelope) {
    fun json(): Map<String, Any?> = mapOf("code" to code, "request" to request.json())

    fun state(record: MobileManagerRecord, list: MobileManagerList): MobileManagerAccessState {
        if (record.request != request) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return when (record.resolution(list)) {
            null -> MobileManagerAccessState.Waiting(request.body.id, code, request.body.expires)
            MobileManagerResolution.APPROVED -> MobileManagerAccessState.Approved
            MobileManagerResolution.DENIED -> MobileManagerAccessState.Denied
            MobileManagerResolution.CANCELLED -> MobileManagerAccessState.Cancelled
        }
    }

    companion object {
        fun parse(value: JSONObject): MobileManagerAccessRequest {
            if (MobileManagerCoding.keys(value) != setOf("code", "request")) throw MobileManagerCoding.invalid()
            val code = MobileManagerCoding.string(value, "code")
            if (code.length != 6 || !code.all { it in '0'..'9' }) throw MobileManagerCoding.invalid()
            return MobileManagerAccessRequest(code, MobileManagerEnvelope.parse(value.get("request") as? JSONObject
                ?: throw MobileManagerCoding.invalid()))
        }

        /**
         * A new request from [self] at [list]'s head, committing a fresh six-digit code to every current manager. [sign]
         * signs the body with this device's enrolled key.
         */
        fun create(list: MobileManagerList, self: MobileManagerSelf, station: String, name: String, now: Long,
            sharedSecret: (ByteArray) -> ByteArray, sign: (MobileManagerRequestBody) -> String,
            random: SecureRandom = SecureRandom()): MobileManagerAccessRequest {
            val member = list.member(self.device)
            if (!MobileManagerReview.validName(name) || !MobileOAuthConfig.validOrigin(station) || list.frozen ||
                now !in 0..MobileManagerCoding.MAX_SAFE - MobileManagerRequest.LIFETIME_MS || !self.listed(list) ||
                member == null || "manage" in member.roles) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            val id = MobileManagerCoding.text(ByteArray(32).also(random::nextBytes))
            val code = random.nextInt(1_000_000).toString().padStart(6, '0')
            val commitments = list.managers().associateWith { manager ->
                val peer = list.member(manager)?.encKey
                if (peer == null || peer.alg != KeyAlg.X25519) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
                val secret = sharedSecret(peer.raw)
                try {
                    MobileManagerRequest.commitment(MobileManagerRequest.opening(code, id, station, list.account, list.genesis,
                        list.head, self.device, manager, secret))
                } finally { secret.fill(0) }
            }
            if (commitments.isEmpty()) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            val body = MobileManagerRequestBody(station, list.account, list.genesis, list.head, id, self.device, name, now,
                now + MobileManagerRequest.LIFETIME_MS, commitments)
            val envelope = MobileManagerEnvelope(body, sign(body))
            MobileManagerRequest.verify(member.authKey, envelope.sig, body.signingInput)
            return MobileManagerAccessRequest(code, envelope)
        }
    }
}

/**
 * The request's journal in the protected home checkpoint, bound to the list and device: the pending request (saved before
 * it is sent, so a lost reply is reconciled with the exact signed request) or how it ended at a head.
 */
internal object MobileManagerAccessJournal {
    const val KEY = "manager_request"

    enum class Outcome(val state: MobileManagerAccessState) {
        APPROVED(MobileManagerAccessState.Approved), DENIED(MobileManagerAccessState.Denied),
        CANCELLED(MobileManagerAccessState.Cancelled), EXPIRED(MobileManagerAccessState.Expired),
        CHANGED(MobileManagerAccessState.Changed)
    }

    sealed class Entry {
        class Pending(val request: MobileManagerAccessRequest) : Entry()
        class Resolved(val head: String, val outcome: Outcome) : Entry()
    }

    fun read(saved: JSONObject?, genesis: String, device: String): Entry? {
        saved ?: return null
        if (saved.opt("genesis") != genesis || saved.opt("device") != device) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return when {
            saved.has("pending") -> Entry.Pending(MobileManagerAccessRequest.parse(saved.getJSONObject("pending")))
            saved.has("resolved") -> saved.getJSONObject("resolved").let {
                Entry.Resolved(MobileManagerCoding.string(it, "head"), Outcome.valueOf(MobileManagerCoding.string(it, "outcome")))
            }
            else -> throw MobileManagerCoding.invalid()
        }
    }

    fun pendingEntry(request: MobileManagerAccessRequest, genesis: String, device: String) =
        JSONObject(MobileManagerCoding.jcs(mapOf("genesis" to genesis, "device" to device, "pending" to request.json())))

    fun resolvedEntry(head: String, outcome: Outcome, genesis: String, device: String) = JSONObject(MobileManagerCoding.jcs(mapOf(
        "genesis" to genesis, "device" to device, "resolved" to mapOf("head" to head, "outcome" to outcome.name))))

    /** A display hint from a verified approval at this exact head; only the list and handoff grant access. */
    fun approved(saved: JSONObject?, genesis: String, device: String, head: String): Boolean = runCatching {
        (read(saved, genesis, device) as? Entry.Resolved)?.let { it.head == head && it.outcome == Outcome.APPROVED } == true
    }.getOrDefault(false)

    /**
     * Refreshes, sends, or cancels this device's request at [list]'s head. A request is made only after [confirm]. [load]
     * and [save] are the journal's slot; [check] throws once the screen or account changed.
     */
    suspend fun update(action: MobileManagerAccessAction, list: MobileManagerList, self: MobileManagerSelf, station: String,
        transport: MobileManagerAccessTransport, load: () -> JSONObject?, save: (JSONObject) -> Unit, now: () -> Long,
        check: () -> Unit, confirm: suspend () -> Boolean, create: () -> MobileManagerAccessRequest,
        cancel: (MobileManagerAccessRequest) -> MobileManagerSignedDecision): MobileManagerAccessState {
        check()
        fun finish(outcome: Outcome): MobileManagerAccessState {
            check()
            // The code goes as soon as it can't be used.
            save(resolvedEntry(list.head, outcome, list.genesis, self.device))
            return outcome.state
        }
        var pending: MobileManagerAccessRequest? = null
        when (val saved = read(load(), list.genesis, self.device)) {
            is Entry.Resolved -> {
                val status = if (saved.head == list.head) saved.outcome else Outcome.CHANGED
                // An approval read here was never published: a new request can replace it.
                if (action != MobileManagerAccessAction.Request) return status.state
            }
            is Entry.Pending -> {
                val body = saved.request.request.body
                if (body.target != self.device || body.station != station || body.account != list.account || body.genesis != list.genesis)
                    throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
                if (body.head != list.head) { if (action != MobileManagerAccessAction.Request) return finish(Outcome.CHANGED) }
                else pending = saved.request
            }
            null -> {}
        }
        val request = pending ?: run {
            if (action != MobileManagerAccessAction.Request) return MobileManagerAccessState.Available
            if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
            check()
            create().also { save(pendingEntry(it, list.genesis, self.device)) }
        }
        val body = request.request.body
        if (action is MobileManagerAccessAction.Cancel && action.id != body.id) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)

        suspend fun status(): MobileManagerAccessState {
            val record = try { transport.read(request.request) } catch (failure: MobileManagerRequestFailure) {
                if (failure.reason != MobileManagerRequestFailure.NOT_FOUND) throw failure
                check()
                if (now() >= body.expires) return MobileManagerAccessState.Expired
                transport.submit(request.request)
            }
            check()
            val state = request.state(record, list)
            return if (state is MobileManagerAccessState.Waiting && now() >= body.expires) MobileManagerAccessState.Expired else state
        }
        try {
            var state = status()
            if (action is MobileManagerAccessAction.Cancel && state is MobileManagerAccessState.Waiting) {
                val decision = cancel(request)
                state = try {
                    val record = transport.cancel(request.request, decision)
                    check()
                    request.state(record, list)
                } catch (failure: MobileManagerRequestFailure) {
                    // A manager or an earlier attempt won: read its signed decision.
                    if (failure.reason != MobileManagerRequestFailure.CHANGED) throw failure
                    status()
                }
            }
            return when (state) {
                MobileManagerAccessState.Approved -> finish(Outcome.APPROVED)
                MobileManagerAccessState.Denied -> finish(Outcome.DENIED)
                MobileManagerAccessState.Cancelled -> finish(Outcome.CANCELLED)
                MobileManagerAccessState.Expired -> finish(Outcome.EXPIRED)
                else -> state
            }
        } catch (failure: MobileManagerRequestFailure) {
            return when (failure.reason) {
                MobileManagerRequestFailure.EXPIRED -> finish(Outcome.EXPIRED)
                MobileManagerRequestFailure.CHANGED -> finish(Outcome.CHANGED)
                else -> throw failure
            }
        }
    }
}

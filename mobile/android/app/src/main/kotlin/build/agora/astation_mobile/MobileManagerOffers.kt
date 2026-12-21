package build.agora.astation_mobile

import android.util.Log
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import uniffi.atem_client_ffi.MemberStatusKind

/**
 * Manager offers on the offered device (designs/manager-offers.md): a current manager offers manager access to this
 * enrolled device, and only this device's signed answer accepts or declines it. Free of the native SDK, so JVM tests
 * pin the shared vectors with relay-server's manager_offers_tests.rs.
 */
internal object MobileManagerOffer {
    const val OFFER_LABEL = "astation-manager-offer-v1"
    const val DECISION_LABEL = "astation-manager-offer-decision-v1"
    const val LIFETIME_MS = 300_000L
    /** Where this device saves its signed answer before sending it. */
    const val KEY = "manager_offer"
}

internal data class MobileManagerOfferBody(val station: String, val account: String, val genesis: String, val head: String,
    val id: String, val manager: String, val target: String, val name: String, val created: Long, val expires: Long) {
    fun json(): Map<String, Any?> = mapOf("station" to station, "account" to account, "genesis" to genesis, "head" to head,
        "id" to id, "manager" to manager, "target" to target, "name" to name, "created" to created, "expires" to expires)

    val signingInput: ByteArray get() = MobileManagerCoding.input(MobileManagerOffer.OFFER_LABEL, json())

    /** Lowercase hex SHA-256 of the signing input: what an answer names. */
    val digest: String get() = MobileManagerCoding.hex(MobileManagerCoding.sha256(signingInput))

    companion object {
        private val fields = setOf("station", "account", "genesis", "head", "id", "manager", "target", "name", "created", "expires")

        fun parse(value: JSONObject): MobileManagerOfferBody {
            if (MobileManagerCoding.keys(value) != fields) throw MobileManagerCoding.invalid()
            fun text(name: String) = MobileManagerCoding.string(value, name)
            return MobileManagerOfferBody(text("station"), text("account"), text("genesis"), text("head"), text("id"),
                text("manager"), text("target"), text("name"), MobileManagerCoding.integer(value, "created"),
                MobileManagerCoding.integer(value, "expires"))
        }
    }
}

internal data class MobileManagerOfferEnvelope(val body: MobileManagerOfferBody, val sig: String) {
    val digest: String get() = body.digest

    fun json(): Map<String, Any?> = mapOf("body" to body.json(), "sig" to sig)

    companion object {
        fun parse(value: JSONObject): MobileManagerOfferEnvelope {
            if (MobileManagerCoding.keys(value) != setOf("body", "sig")) throw MobileManagerCoding.invalid()
            val body = value.get("body") as? JSONObject ?: throw MobileManagerCoding.invalid()
            return MobileManagerOfferEnvelope(MobileManagerOfferBody.parse(body), MobileManagerCoding.string(value, "sig"))
        }
    }
}

/** A signed answer: `{offer, signer, answer: {action}}` under `astation-manager-offer-decision-v1`. */
internal data class MobileManagerOfferDecision(val offer: String, val signer: String, val action: String, val sig: String) {
    fun body(): Map<String, Any?> = mapOf("offer" to offer, "signer" to signer, "answer" to mapOf("action" to action))

    val signingInput: ByteArray get() = MobileManagerCoding.input(MobileManagerOffer.DECISION_LABEL, body())

    fun json(): Map<String, Any?> = mapOf("body" to body(), "sig" to sig)

    companion object {
        fun parse(value: JSONObject): MobileManagerOfferDecision {
            if (MobileManagerCoding.keys(value) != setOf("body", "sig")) throw MobileManagerCoding.invalid()
            val body = value.get("body") as? JSONObject ?: throw MobileManagerCoding.invalid()
            if (MobileManagerCoding.keys(body) != setOf("offer", "signer", "answer")) throw MobileManagerCoding.invalid()
            val answer = body.get("answer") as? JSONObject ?: throw MobileManagerCoding.invalid()
            if (MobileManagerCoding.keys(answer) != setOf("action")) throw MobileManagerCoding.invalid()
            return MobileManagerOfferDecision(MobileManagerCoding.string(body, "offer"), MobileManagerCoding.string(body, "signer"),
                MobileManagerCoding.string(answer, "action"), MobileManagerCoding.string(value, "sig"))
        }
    }
}

internal enum class MobileManagerOfferOutcome { ACCEPTED, DECLINED, WITHDRAWN }

/** Station's `{offer, decision}` for one offer. The winning answer changes only what this device shows. */
internal class MobileManagerOfferRecord(val offer: MobileManagerOfferEnvelope, val decision: MobileManagerOfferDecision?) {
    fun resolution(list: MobileManagerList): MobileManagerOfferOutcome? {
        val body = offer.body
        if (list.account != body.account || list.genesis != body.genesis) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val answer = decision ?: return null
        val signer = list.member(answer.signer)
        if (answer.offer != offer.digest || signer == null || signer.kind != "native") throw MobileManagerCoding.invalid()
        MobileManagerRequest.verify(signer.authKey, answer.sig, answer.signingInput)
        return when {
            answer.action == "accept" && answer.signer == body.target -> MobileManagerOfferOutcome.ACCEPTED
            answer.action == "decline" && answer.signer == body.target -> MobileManagerOfferOutcome.DECLINED
            answer.action == "cancel" && signer.status == MemberStatusKind.ACTIVE && "manage" in signer.roles ->
                MobileManagerOfferOutcome.WITHDRAWN
            else -> throw MobileManagerCoding.invalid()
        }
    }

    companion object {
        fun parse(value: JSONObject): MobileManagerOfferRecord {
            if (MobileManagerCoding.keys(value) != setOf("offer", "decision")) throw MobileManagerCoding.invalid()
            val offer = value.get("offer") as? JSONObject ?: throw MobileManagerCoding.invalid()
            val decision = value.get("decision")
            return MobileManagerOfferRecord(MobileManagerOfferEnvelope.parse(offer), when {
                decision == JSONObject.NULL -> null
                decision is JSONObject -> MobileManagerOfferDecision.parse(decision)
                else -> throw MobileManagerCoding.invalid()
            })
        }
    }
}

/** An offer to this device that verified against its own list: only such an offer is shown or answered. */
internal class MobileManagerOfferReview private constructor(val envelope: MobileManagerOfferEnvelope, val device: String) {
    val id get() = envelope.body.id
    val name get() = envelope.body.name
    val manager get() = envelope.body.manager
    val expires get() = envelope.body.expires

    override fun equals(other: Any?) = other is MobileManagerOfferReview && other.envelope == envelope && other.device == device
    override fun hashCode() = envelope.hashCode() * 31 + device.hashCode()

    /** This device's unsigned answer. Checked again at [list] and Station's [now], so a stale offer can't be answered. */
    fun prepare(accept: Boolean, station: String, list: MobileManagerList, now: Long): MobileManagerOfferDraft {
        verify(envelope, station, device, list, now)
        return MobileManagerOfferDraft(this, if (accept) "accept" else "decline")
    }

    companion object {
        /** [now] is Station's, from the listing that carried the offer. */
        fun verify(offer: MobileManagerOfferEnvelope, station: String, device: String, list: MobileManagerList,
            now: Long): MobileManagerOfferReview {
            val body = offer.body
            if (body.station != station || !MobileOAuthConfig.validOrigin(station) || MobileManagerCoding.bytes(body.id, 32) == null ||
                body.account != list.account || body.genesis != list.genesis || body.head != list.head || list.frozen ||
                body.target != device || body.manager == device || body.created > now || body.created >= body.expires ||
                body.expires - body.created > MobileManagerOffer.LIFETIME_MS || body.expires > MobileManagerCoding.MAX_SAFE)
                throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            if (now >= body.expires) throw MobileManagerRequestFailure(MobileManagerRequestFailure.EXPIRED)
            val own = list.member(device)
            if (own == null || own.kind != "native" || own.status != MemberStatusKind.ACTIVE || "manage" in own.roles ||
                !list.isManager(body.manager)) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            if (!MobileManagerReview.validName(body.name)) throw MobileManagerCoding.invalid()
            MobileManagerRequest.verify(requireNotNull(list.member(body.manager)).authKey, offer.sig, body.signingInput)
            return MobileManagerOfferReview(offer, device)
        }
    }
}

/** A prepared, unsigned answer. Only [MobileManagerOfferReview.prepare] makes one. */
internal class MobileManagerOfferDraft internal constructor(val review: MobileManagerOfferReview, val action: String) {
    val signer get() = review.device
    val accepts get() = action == "accept"

    val signingInput: ByteArray get() = MobileManagerOfferDecision(review.envelope.digest, signer, action, "").signingInput

    /** The signature checked against this device's listed key before it leaves the device. */
    fun signed(signature: ByteArray, list: MobileManagerList): MobileManagerOfferDecision {
        val key = list.member(signer)?.authKey ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val sig = MobileManagerCoding.text(MobileManagerRequest.normalize(signature))
        MobileManagerRequest.verify(key, sig, signingInput)
        return MobileManagerOfferDecision(review.envelope.digest, signer, action, sig)
    }
}

/** An answer saved before it is sent, so a lost reply is read back, or sent again with the same bytes. */
internal data class MobileManagerOfferAnswer(val offer: MobileManagerOfferEnvelope, val decision: MobileManagerOfferDecision) {
    fun json(): JSONObject = JSONObject(MobileManagerCoding.jcs(mapOf("offer" to offer.json(), "decision" to decision.json())))

    companion object {
        fun saved(state: JSONObject): MobileManagerOfferAnswer? = state.optJSONObject(MobileManagerOffer.KEY)?.let {
            MobileManagerOfferAnswer(MobileManagerOfferEnvelope.parse(it.getJSONObject("offer")),
                MobileManagerOfferDecision.parse(it.getJSONObject("decision")))
        }
    }
}

/** What the manager access screen shows. */
internal sealed interface MobileManagerOfferState {
    object None : MobileManagerOfferState
    /** [now] is Station's clock when the offer was listed. */
    class Open(val review: MobileManagerOfferReview, val now: Long) : MobileManagerOfferState
    class Accepted(val name: String) : MobileManagerOfferState
    object Declined : MobileManagerOfferState
    object Withdrawn : MobileManagerOfferState
    object Expired : MobileManagerOfferState
    object Changed : MobileManagerOfferState
    object Manager : MobileManagerOfferState

    companion object {
        /**
         * How a saved [answer] stands. [record] is Station's, null once Station no longer serves it ([closed] says why:
         * [MobileManagerRequestFailure.EXPIRED], CHANGED or NOT_FOUND). [list] is this device's refreshed list.
         * Accepted is the only outcome kept saved: it waits for the role.
         */
        fun judge(answer: MobileManagerOfferAnswer, record: MobileManagerOfferRecord?, closed: String?, list: MobileManagerList,
            device: String): MobileManagerOfferState {
            if (list.isManager(device)) return Manager
            val moved = list.head != answer.offer.body.head
            if (record == null) return when {
                closed == MobileManagerRequestFailure.CHANGED || moved -> Changed
                else -> Expired
            }
            if (record.offer != answer.offer) throw MobileManagerCoding.invalid()
            // Another head ends the offer, even when the winner's signer has since left the list.
            val outcome = try { record.resolution(list) } catch (failure: MobileManagerRequestFailure) { if (moved) return Changed else throw failure }
            return when (outcome) {
                // The offering manager's role entry follows the head the offer was made at. Any other head ends it.
                MobileManagerOfferOutcome.ACCEPTED -> if (moved) Changed else Accepted(answer.offer.body.name)
                MobileManagerOfferOutcome.DECLINED -> Declined
                MobileManagerOfferOutcome.WITHDRAWN -> Withdrawn
                // The caller sends the saved answer again before judging an open offer.
                null -> if (moved) Changed else throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
            }
        }

        fun message(state: MobileManagerOfferState): String = when (state) {
            None -> "No manager offers. Ask a manager to offer this phone manager access."
            is Open -> "${state.review.name} offers to make this phone a manager of your account."
            is Accepted -> "Accepted. Waiting for ${state.name} to finish. Keep Astation open there."
            Declined -> "You declined the offer."
            Withdrawn -> "The offer was withdrawn."
            Expired -> "The offer expired. Ask for a new one."
            Changed -> "The device list changed. Ask for a new offer."
            Manager -> "This phone is now a manager."
        }
    }
}

/**
 * The manager offer routes under `/api/remote/v1/logs/{genesis}`, for the offered device and the offering manager. [send] carries the account's
 * bearer token and answers the status and the reply's strictly parsed JSON. [log] gets the reason a listed offer was
 * skipped, never a name, ID or key.
 */
internal class MobileManagerOfferStation(private val station: String,
    private val log: (String) -> Unit = { Log.w("AstationManagerOffers", it) },
    private val send: suspend (String, String, JSONObject?) -> Pair<Int, JSONObject>) {

    private fun path(genesis: String, id: String? = null): String {
        if (!MobileManagerCoding.hash(genesis) || (id != null && MobileManagerCoding.bytes(id, 32) == null))
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return "/api/remote/v1/logs/$genesis/manager-offers" + (id?.let { "/$it" } ?: "")
    }

    private suspend fun perform(method: String, path: String, body: JSONObject? = null): JSONObject {
        val (status, reply) = send(method, path, body)
        if (status == 200) return reply
        val code = reply.optJSONObject("error")?.opt("code")
        throw MobileManagerRequestFailure(when (status to code) {
            404 to "manager_offer_not_found" -> MobileManagerRequestFailure.NOT_FOUND
            409 to "manager_offer_changed" -> MobileManagerRequestFailure.CHANGED
            410 to "manager_offer_expired" -> MobileManagerRequestFailure.EXPIRED
            409 to "manager_request_open" -> MobileManagerRequestFailure.REQUEST_OPEN
            429 to "manager_offer_limit" -> MobileManagerRequestFailure.LIMIT
            400 to "invalid_manager_offer" -> MobileManagerRequestFailure.INVALID
            else -> MobileManagerRequestFailure.UNAVAILABLE
        })
    }

    suspend fun record(genesis: String, id: String): MobileManagerOfferRecord =
        MobileManagerOfferRecord.parse(perform("GET", path(genesis, id)))

    /** The open offer to [device] that verifies against [list], judged by Station's `now`. A bad row hides only itself. */
    suspend fun open(list: MobileManagerList, device: String, check: () -> Unit): MobileManagerOfferState.Open? {
        check()
        val reply = perform("GET", path(list.genesis))
        check()
        val now = MobileManagerCoding.integer(reply, "now")
        val rows = reply.get("offers") as? JSONArray ?: throw MobileManagerCoding.invalid()
        if (rows.length() > 32) throw MobileManagerCoding.invalid()
        val verified = mutableListOf<MobileManagerOfferReview>()
        for (index in 0 until rows.length()) {
            try {
                val offer = MobileManagerOfferEnvelope.parse(rows.get(index) as? JSONObject ?: throw MobileManagerCoding.invalid())
                // Offers to other devices on the account aren't this device's to judge.
                if (offer.body.target != device) continue
                verified += MobileManagerOfferReview.verify(offer, station, device, list, now)
            } catch (failure: MobileManagerRequestFailure) { skipped(failure.reason) }
            catch (_: JSONException) { skipped(MobileManagerRequestFailure.INVALID) }
            catch (_: IllegalArgumentException) { skipped(MobileManagerRequestFailure.INVALID) }
        }
        return verified.minWithOrNull(compareBy({ it.expires }, { it.id }))?.let { MobileManagerOfferState.Open(it, now) }
    }

    /** Sends [answer], or reads the winner when the reply is lost or another answer won first. */
    suspend fun send(answer: MobileManagerOfferAnswer): MobileManagerOfferRecord {
        val body = answer.offer.body
        if (body.station != station) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val record = try {
            MobileManagerOfferRecord.parse(perform("POST", path(body.genesis, body.id), JSONObject(MobileManagerCoding.jcs(answer.decision.json()))))
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            val winner = record(body.genesis, body.id)
            if (winner.decision == null) throw failure
            winner
        }
        if (record.offer != answer.offer || record.decision == null) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
        return record
    }

    /** Creates this manager's [offer], or after a lost reply finds the same one. */
    suspend fun create(offer: MobileManagerOfferEnvelope): MobileManagerOfferRecord {
        val body = offer.body
        if (body.station != station) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val record = MobileManagerOfferRecord.parse(perform("PUT", path(body.genesis, body.id), JSONObject(MobileManagerCoding.jcs(offer.json()))))
        if (record.offer != offer) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
        return record
    }

    /** This manager's signed [cancel]. When another answer won first, that answer. */
    suspend fun withdraw(offer: MobileManagerOfferEnvelope, cancel: MobileManagerOfferDecision): MobileManagerOfferRecord {
        val body = offer.body
        if (body.station != station || cancel.action != "cancel" || cancel.offer != offer.digest)
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val record = try {
            MobileManagerOfferRecord.parse(perform("POST", path(body.genesis, body.id), JSONObject(MobileManagerCoding.jcs(cancel.json()))))
        } catch (failure: MobileManagerRequestFailure) {
            if (failure.reason != MobileManagerRequestFailure.CHANGED) throw failure
            record(body.genesis, body.id).takeIf { it.decision != null } ?: throw failure
        }
        if (record.offer != offer || record.decision == null) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
        return record
    }

    private fun skipped(reason: String) = log("Skipped a manager offer: $reason")
}

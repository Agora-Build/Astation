package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.LogHead

/** Where this manager phone's own offer stands. Every state but NONE names the offered device. */
internal data class MobileManagerOfferProgress(val state: State, val device: String? = null, val expires: Long? = null,
    val notice: String? = null) {
    enum class State { NONE, WAITING, ADDED, DECLINED, WITHDRAWN, EXPIRED, CHANGED }

    fun presentation(): Map<String, Any> = listOfNotNull("state" to state.name.lowercase(), device?.let { "device" to it },
        expires?.let { "expires" to it }, notice?.let { "notice" to it }).toMap()
}

/**
 * An offer this manager phone made (designs/manager-offers.md), saved under [KEY] with the offered device's signed
 * `set_roles` entry. The entry follows the offer's head and is appended only after the device's signed acceptance
 * verifies; [accepted] is saved first, so a restart finishes it without asking again.
 */
internal data class MobileManagerOfferMade(val offer: MobileManagerOfferEnvelope, val entry: String, val entryHash: String,
    val seq: Long, val accepted: Boolean = false) {
    val target get() = offer.body.target
    /** The list head the entry follows. */
    val head get() = offer.body.head

    val request get() = AppendRequest(entry, entryHash, LogHead((seq - 1).toULong(), head))

    /** The entry can still land at [head], so this phone signs no other list change. */
    fun blocks(head: String) = this.head == head

    fun json(): JSONObject = JSONObject().put("offer", JSONObject(MobileManagerCoding.jcs(offer.json()))).put("entry", entry)
        .put("entry_hash", entryHash).put("seq", seq).put("accepted", accepted)

    companion object {
        const val KEY = "manager_offer_made"
        const val PENDING = "You offered manager access to a device. Withdraw the offer or wait for it to end, then try again."

        fun saved(state: JSONObject, manager: String, station: String): MobileManagerOfferMade? {
            val made = parse(state.optJSONObject(KEY) ?: return null)
            if (made.offer.body.manager != manager || made.offer.body.station != station) throw MobileManagerCoding.invalid()
            return made
        }

        fun parse(value: JSONObject): MobileManagerOfferMade {
            if (MobileManagerCoding.keys(value) != setOf("offer", "entry", "entry_hash", "seq", "accepted")) throw MobileManagerCoding.invalid()
            val offer = MobileManagerOfferEnvelope.parse(value.get("offer") as? JSONObject ?: throw MobileManagerCoding.invalid())
            val made = MobileManagerOfferMade(offer, MobileManagerCoding.string(value, "entry"), MobileManagerCoding.string(value, "entry_hash"),
                MobileManagerCoding.integer(value, "seq"), value.get("accepted") as? Boolean ?: throw MobileManagerCoding.invalid())
            if (!MobileManagerCoding.hash(made.entryHash) || made.seq < 2) throw MobileManagerCoding.invalid()
            return made
        }
    }
}

/** The offering manager's side of an offer, free of the native SDK so JVM tests drive it. */
internal object MobileManagerOfferMaking {
    /**
     * How [made] stands at [list], this manager's refreshed list, as the Mac settles its offer: Station's answer is
     * read, and a lost offer sent again while it can still be answered. With [withdraw], an open offer is withdrawn
     * under [cancel]'s signature; an acceptance that won first still finishes. [save] keeps the journal (null clears
     * it). An accepted offer's entry goes to [append], which answers the refreshed list.
     */
    suspend fun settle(made: MobileManagerOfferMade, list: MobileManagerList, station: MobileManagerOfferStation, manager: String,
        withdraw: Boolean, now: Long, cancel: (MobileManagerOfferDecision) -> ByteArray, save: (MobileManagerOfferMade?) -> Unit,
        append: suspend (MobileManagerOfferMade) -> MobileManagerList): MobileManagerOfferProgress {
        val target = made.target
        fun ended(state: MobileManagerOfferProgress.State) = MobileManagerOfferProgress(state, target).also { save(null) }
        var journal = made
        if (!made.accepted) {
            val body = made.offer.body
            val outcome = try {
                var record = try { station.record(body.genesis, body.id) }
                catch (failure: MobileManagerRequestFailure) {
                    if (failure.reason != MobileManagerRequestFailure.NOT_FOUND || now >= body.expires) throw failure
                    try { station.create(made.offer) }
                    catch (refused: MobileManagerRequestFailure) {
                        // As on the first send, only a lost reply can leave the offer at Station.
                        if (refused.reason != MobileManagerRequestFailure.UNAVAILABLE) save(null)
                        throw refused
                    }
                }
                if (record.offer != made.offer) throw MobileManagerCoding.invalid()
                if (record.decision == null && withdraw) {
                    val unsigned = MobileManagerOfferDecision(made.offer.digest, manager, "cancel", "")
                    val sig = MobileManagerCoding.text(MobileManagerRequest.normalize(cancel(unsigned)))
                    record = station.withdraw(made.offer, unsigned.copy(sig = sig))
                }
                record.resolution(list)
            } catch (failure: MobileManagerRequestFailure) {
                when (failure.reason) {
                    MobileManagerRequestFailure.EXPIRED, MobileManagerRequestFailure.NOT_FOUND -> return ended(MobileManagerOfferProgress.State.EXPIRED)
                    MobileManagerRequestFailure.CHANGED -> return ended(MobileManagerOfferProgress.State.CHANGED)
                    else -> throw failure
                }
            }
            when (outcome) {
                null -> return MobileManagerOfferProgress(MobileManagerOfferProgress.State.WAITING, target, body.expires)
                MobileManagerOfferOutcome.DECLINED -> return ended(MobileManagerOfferProgress.State.DECLINED)
                MobileManagerOfferOutcome.WITHDRAWN -> return ended(MobileManagerOfferProgress.State.WITHDRAWN)
                MobileManagerOfferOutcome.ACCEPTED -> {
                    journal = made.copy(accepted = true)
                    save(journal)
                }
            }
        }
        var latest = list
        if (!latest.isManager(target) && journal.blocks(latest.head)) latest = append(journal)
        // The added manager's offer stays until its handoff is answered ([finishes]), so a restart still sends its keys.
        if (latest.isManager(target)) return MobileManagerOfferProgress(MobileManagerOfferProgress.State.ADDED, target)
        save(null)
        // Another list change took the offer's place before the role was added; its entry can't apply now.
        return MobileManagerOfferProgress(MobileManagerOfferProgress.State.CHANGED, target)
    }

    /** [saved] is the accepted offer that added [target]: its handoff answered, it is done. */
    fun finishes(saved: MobileManagerOfferMade?, target: String) = saved?.accepted == true && saved.target == target
}

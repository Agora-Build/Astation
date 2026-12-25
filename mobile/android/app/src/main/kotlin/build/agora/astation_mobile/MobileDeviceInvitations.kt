package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.EntryPublisher
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.signedObjectInfo

/** The native screen holds the identity lock for the ceremony. Its journal survives activity and process restarts. */
internal class MobileDeviceInvitations(
    private val identity: MobileDeviceIdentity, private val issuer: String, private val owner: String, private val station: String,
    private val mailbox: MobileDeviceEnrollmentHTTP, private val verified: suspend () -> MembershipLog,
    private val accountKeys: suspend (MembershipLog) -> List<AccountKey>, private val append: suspend (String, AppendRequest) -> Unit,
    private val now: () -> HostClock, private val check: () -> Unit,
) {
    sealed interface Step {
        data object Choose : Step
        data class Scan(val invitation: MobileEnrollmentInvitation) : Step
        data class Review(val request: String, val body: String) : Step
        data class DeviceIdAlreadyUsed(val device: String) : Step
        data class ExpiredPending(val entryHash: String, val device: String, val roles: List<String>) : Step
        data class ExpiredRecorded(val device: String) : Step
        data object Approved : Step
    }

    private fun state() = requireNotNull(identity.homeCheckpoint(station))
    private fun saved() = state().optJSONObject("device_invitation")
    private fun save(journal: JSONObject?) {
        check()
        val state = state()
        if (journal == null) state.remove("device_invitation") else state.put("device_invitation", journal)
        identity.homeCheckpoint(station, state)
    }

    private fun clock() = now().wallMs.toLong()
    private fun invitation(journal: JSONObject): MobileEnrollmentInvitation {
        val qr = journal.getString("invitation")
        // An expired QR can identify its saved approval. Live operations always check the current clock separately.
        return MobileEnrollmentInvitation.scanned(qr, issuer, owner, station, JSONObject(qr).getLong("created")).also {
            require(it.value().getString("manager") == identity.deviceId)
        }
    }

    suspend fun read(roles: List<String>? = null): Step {
        check()
        val journal = saved() ?: run {
            if (roles == null) return Step.Choose
            val fresh = verified().use { list ->
                accountKeys(list).forEach { it.k.fill(0) }
                check()
                MobileEnrollmentInvitation.create(issuer, owner, station, identity.deviceId, roles, list, clock())
            }
            JSONObject().put("invitation", fresh.json()).also(::save)
        }
        val invite = invitation(journal)
        val fields = invite.value()
        if (clock() >= fields.getLong("expires")) {
            val entry = signed(journal, identity.deviceId)
            if (entry != null) verified().use { list ->
                invite.requireManager(list)
                val member = JSONObject(signedObjectInfo(entry.entryJson).bodyJcs).getJSONObject("member")
                val device = member.getString("device_id")
                if (entry.expected == list.head()) return Step.ExpiredPending(entry.entryHash, device,
                    MobileDeviceEnrollment.strings(member.getJSONArray("roles")))
                if (MobileDecisionJournal.contains(list, entry)) return Step.ExpiredRecorded(device)
            }
            save(null)
            return Step.Choose
        }
        invite.validate(issuer, owner, station, clock())
        val box = try { mailbox.read(invite, clock()) } catch (e: MobileEnrollmentTransportFailure) {
            if (e.reason == "closed" && !journal.has("entry")) {
                save(null)
                return Step.Choose
            }
            if (e.reason != "not_found") throw e
            check()
            mailbox.create(invite, clock())
        }
        check()
        invite.validate(issuer, owner, station, clock())
        val request = box.request ?: run { require(!journal.has("request")); return Step.Scan(invite) }
        if (journal.has("request")) require(journal.getString("request") == request)
        else save(journal.put("request", request))
        if (box.response != null) {
            require(journal.opt("response") == box.response)
            return Step.Approved
        }
        return verified().use { list ->
            check()
            invite.requireManager(list)
            val pending = signed(journal, identity.deviceId)
            if (pending != null && (pending.expected == list.head() || MobileDecisionJournal.contains(list, pending))) {
                return@use Step.Review(request, journal.getString("body"))
            }
            val device = JSONObject(request).getJSONObject("body").getString("device")
            if (list.member(device) != null) return@use Step.DeviceIdAlreadyUsed(device)
            val draft = MobileDeviceEnrollment.addBody(invite, request, list, clock())
            journal.remove("entry")
            journal.remove("response")
            save(journal.put("body", draft))
            Step.Review(request, draft)
        }
    }

    suspend fun approve(review: Step.Review, confirm: suspend () -> Boolean) {
        check()
        val journal = requireNotNull(saved())
        val invite = invitation(journal)
        require(journal.getString("request") == review.request && journal.getString("body") == review.body)
        val box = mailbox.read(invite, clock())
        check()
        require(box.request == review.request)
        if (box.response != null) { require(box.response == journal.opt("response")); return }
        var entry = signed(journal, identity.deviceId)
        if (entry == null) {
            if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
            val confirmed = now()
            entry = verified().use { list ->
                check()
                val time = now()
                require(time.bootId == confirmed.bootId && time.monoMs >= confirmed.monoMs && time.monoMs - confirmed.monoMs < 30_000uL)
                requireFreeSlot(state(), list, identity.deviceId, "device_invitation")
                EntryPublisher().use { publisher ->
                    publisher.prepare(list, review.body)
                    val signer = identity.deviceEnrollmentSigner(invite, review.request, review.body, list, time)
                    publisher.sign(signer, identity.deviceId, null).also { save(journal.put("entry", it.entryJson)) }
                }
            }
        }
        val approval = requireNotNull(entry)
        verified().use { list ->
            check()
            invite.requireManager(list)
            invite.validate(issuer, owner, station, clock())
            if (list.head() == approval.expected) append(list.genesisHash(), approval)
            else require(MobileDecisionJournal.contains(list, approval))
        }
        val response = verified().use { list ->
            check()
            require(MobileDecisionJournal.contains(list, approval))
            val keys = accountKeys(list)
            try {
                verified().use { latest ->
                    check()
                    invite.validate(issuer, owner, station, clock())
                    invite.requireManager(latest)
                    require(MobileAccountBackup.sameCommit(list.kBackup(), latest.kBackup()) && MobileDecisionJournal.contains(latest, approval))
                    if (journal.has("response")) {
                        val existing = journal.getString("response")
                        val envelope = MobileDeviceEnrollment.validateHandoff(existing, invite, review.request, clock())
                        val context = envelope.getJSONObject("context")
                        MobileDeviceEnrollment.requireAccepted(invite, JSONObject(review.request).getJSONObject("body"), latest,
                            context.getLong("seq"), context.getString("entry"))
                        require(journal.getString("backup") == latest.kBackup()?.backupHash)
                        existing
                    } else MobileDeviceEnrollment.handoff(invite, review.request, approval.entryHash, latest, keys, clock()).also {
                        save(journal.put("response", it).put("backup", requireNotNull(latest.kBackup()).backupHash))
                    }
                }
            } finally { keys.forEach { it.k.fill(0) } }
        }
        check()
        mailbox.publish(response, review.request, invite, clock())
        check()
    }

    suspend fun retryExpired(review: Step.ExpiredPending, confirm: suspend () -> Boolean) {
        check()
        val journal = requireNotNull(saved())
        val invite = invitation(journal)
        val entry = requireNotNull(signed(journal, identity.deviceId))
        require(review.entryHash == entry.entryHash && clock() >= invite.value().getLong("expires"))
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmed = now()
        verified().use { list ->
            check()
            val time = now()
            require(confirmed.bootId == time.bootId && time.monoMs >= confirmed.monoMs && time.monoMs - confirmed.monoMs < 30_000uL)
            invite.requireManager(list)
            if (entry.expected == list.head()) append(list.genesisHash(), entry) else MobileDecisionJournal.contains(list, entry)
        }
    }

    suspend fun cancel() {
        check()
        val journal = saved() ?: return
        val invite = invitation(journal)
        signed(journal, identity.deviceId)?.let { entry -> verified().use { list ->
            if (list.head() == entry.expected) throw MobileDeviceIdentityFailure("approval_pending")
            MobileDecisionJournal.contains(list, entry)
        } }
        check()
        if (!journal.has("response") && clock() < invite.value().getLong("expires")) {
            try { mailbox.cancel(invite) } catch (e: MobileEnrollmentTransportFailure) { if (e.reason != "not_found") throw e }
        }
        save(null)
    }

    companion object {
        /** Why another change waits: an approval that couldn't be sent before its invitation expired. */
        const val PENDING = "A device approval wasn’t sent before its code expired. Open Add a trusted device to finish it, then try again."

        private fun signed(journal: JSONObject?, manager: String): AppendRequest? {
            if (journal == null || !journal.has("entry")) return null
            val entry = journal.getString("entry")
            val info = signedObjectInfo(entry)
            val body = JSONObject(info.bodyJcs)
            require(info.bodyJcs == journal.getString("body") && body.get("signer") == manager && body.get("action") == "add")
            val seq = MobileDeviceEnrollment.number(body, "seq")
            require(seq > 1)
            return AppendRequest(entry, requireNotNull(info.entryHash), LogHead((seq - 1).toULong(), body.getString("prev_hash")))
        }

        /** The entries this phone signed on the owner's answer and still keeps, by their place in [state]. */
        fun savedEntries(state: JSONObject, log: MembershipLog, manager: String): Map<String, AppendRequest> = buildMap {
            signed(state.optJSONObject("device_invitation"), manager)?.let { put("device_invitation", it) }
            MobileDecisionJournal.saved(state, log, manager)?.let { put("recovery_decision", it) }
            state.optJSONObject("host_publication")?.let { pending ->
                EntryPublisher.resume(pending.getString("prepared")).use { it.outstanding() }
            }?.let { put("host_publication", it) }
        }

        /** Whether the invitation in [state] ended: its approval can no longer deliver the keys. */
        fun expired(state: JSONObject, now: Long) =
            now >= JSONObject(state.getJSONObject("device_invitation").getString("invitation")).getLong("expires")

        /** A lost append answer must never lead to signing a sibling at the same list head. */
        fun requireFreeSlot(state: JSONObject, log: MembershipLog, manager: String, operation: String) {
            for ((place, entry) in savedEntries(state, log, manager)) {
                if (place == operation) continue
                if (entry.expected == log.head()) throw MobileDeviceIdentityFailure("approval_pending")
                MobileDecisionJournal.contains(log, entry)
            }
            // An open offer's entry is sent only on that offer's acceptance.
            if (operation != MobileManagerOfferMade.KEY) state.optJSONObject(MobileManagerOfferMade.KEY)?.let {
                if (MobileManagerOfferMade.parse(it).blocks(log.head().hash)) throw MobileDeviceIdentityFailure("offer_pending")
            }
        }
    }
}

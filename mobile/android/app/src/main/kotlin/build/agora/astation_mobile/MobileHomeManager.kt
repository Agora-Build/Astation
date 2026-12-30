package build.agora.astation_mobile

import android.content.Context
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyHost
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.EntryPublisher
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.VerifierRequirement
import uniffi.atem_client_ffi.WelcomeInfo
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.keyCurrentKid
import uniffi.atem_client_ffi.keyListedKids
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifierInventory
import uniffi.atem_client_ffi.verifierReportChallenge
import uniffi.atem_client_ffi.verifyVerifierReport

internal class MobileHomeManager(context: Context, private val auth: MobileAccountAuth,
    private val owner: String, private val identity: MobileDeviceIdentity) {
    private val station = auth.config.station
    private val enrollmentTestStation = context.getString(R.string.astation_enrollment_test_station)
    internal val deviceName = MobilePhoneName.current(context)
    private var reviewedMembership: String? = null
    private val boot = Settings.Global.getString(context.contentResolver, Settings.Global.BOOT_COUNT)
        ?.let { "boot-$it" } ?: UUID.randomUUID().toString()
    private fun now() = HostClock(System.currentTimeMillis().toULong(), SystemClock.elapsedRealtime().toULong(), boot)

    /**
     * Sets this phone up as the account's first manager. The first key's `k_backup` names one kid, so its state goes
     * straight to `on`: [markCommitted] records the kid in the key book (genesis, kid) before the key joins the ring.
     */
    suspend fun prepare(current: () -> Boolean, confirm: suspend () -> Boolean, confirmBackup: suspend () -> Boolean,
        confirmOwnership: suspend () -> Boolean, markCommitted: (String, String) -> Unit): String {
        reviewedMembership = null
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        var previous = identity.homeCheckpoint(station)
        require(previous?.has("restore_kit") != true && previous?.has("join_invitation") != true && previous?.optBoolean("joined") != true)
        if (previous?.optBoolean("kit_saved") == true) {
            previous = withList(current) { state, _ -> state }
        }
        val requiresInitialOff = previous?.optJSONObject("off_backup")?.has("verified_hash") != true
        val account = auth.registerManager(identity, owner, deviceName, current, requireInitialEncryptionOff = requiresInitialOff)
        check()
        val state = identity.firstManagerGenesis(station, account, ::now, current, confirm)
        check()
        val entry = state.getString("entry")
        val genesis = requireNotNull(signedObjectInfo(entry).entryHash)
        val log = if (state.has("membership")) MembershipLog.fromStored(account, genesis, state.getString("membership"), now())
            else MembershipLog.verify(account, genesis, listOf(entry), now())
        return log.use {
            if (!state.getBoolean("committed")) {
                // Its Recovery Kit is shown only once the Station holds the entry, so a refused one's was never seen.
                val reply = MobileEnrollmentTransportFailure.firstEntry({ auth.managerEntries(owner, genesis, 0u, entry) }) {
                    identity.discardFirstManager(station, entry)
                }
                check()
                require(canonicalJson(reply.getJSONObject("entry").toString()) == entry)
                identity.homeCheckpoint(station, state.put("committed", true))
            }
            refreshMembership(state, log, ::check)
            requireManager(log)
            val secret = MobileDeviceEnrollment.bytes(state.getString("secret"), 32)
            try {
                RecoveryKitHandle.make(secret, account, genesis).use { kit ->
                    require(kit.recoveryKey().raw.contentEquals(log.recoveryKey().raw))
                    var backedUpAt: Long? = null
                    MobileAccountBackup.prepare(state, log, kit, identity, auth, owner, ::now, ::check, {
                        confirmBackup().also { if (it) backedUpAt = SystemClock.elapsedRealtime() }
                    })
                    refreshMembership(state, log, ::check)
                    requireManager(log)
                    require(MobileAccountBackup.matchesKey(state, log))
                    requireNotNull(MobileAccountBackup.firstKey(state)).let { first ->
                        try {
                            markCommitted(genesis, first.kid)
                            MobileKeyRing.install(state, genesis, listOf(first))
                            identity.homeCheckpoint(station, state)
                        } finally { first.k.fill(0) }
                    }
                    if (MobileStationOwnership.serves(station)) tryRecordingOwner(state, log, current) {
                        // The answer for the backup covers this too, while it's fresh.
                        backedUpAt?.let { SystemClock.elapsedRealtime() - it < 25_000 } == true || confirmOwnership()
                    }
                    check()
                    reviewedMembership = state.getString("membership")
                    MobileRecoveryKit.text(kit, station)
                }
            } finally { secret.fill(0) }
        }
    }

    private suspend fun refreshMembership(state: JSONObject, log: MembershipLog, check: () -> Unit) {
        val genesis = log.genesisHash()
        fun persistHead() {
            val stored = log.storedJson()
            val lostAccess = state.optBoolean("recovery_active") && !isActiveDevice(log)
            if (lostAccess) state.put("recovery_active", false)
            if (lostAccess || state.optString("membership") != stored) identity.homeCheckpoint(station, state.put("membership", stored))
        }
        log.advance(now())
        persistHead()
        var pages = 0
        do {
            require(++pages <= 128)
            val page = auth.managerEntries(owner, genesis, log.head().seq)
            check()
            val entries = MobileMembershipPages.entries(page)
            val applied = log.extend(entries, now())
            persistHead()
            require(applied.stop == null && log.frozen() == null)
            if (!MobileMembershipPages.more(page)) {
                require(MobileMembershipPages.head(page) == log.head())
                if (state.has("restore_kit") && !state.optBoolean("recovery_active") && isActiveDevice(log)) {
                    identity.homeCheckpoint(station, state.put("recovery_active", true))
                }
                break
            }
            require(entries.isNotEmpty())
        } while (true)
    }

    private fun requireManager(log: MembershipLog) {
        require(isActiveManager(log))
    }

    private fun isActiveManager(log: MembershipLog): Boolean {
        val member = log.member(identity.deviceId) ?: return false
        return isActiveDevice(log) && "manage" in member.roles
    }

    private fun isActiveDevice(log: MembershipLog): Boolean = log.frozen() == null &&
        MobileMemberStatus.active(log.member(identity.deviceId), identity.authPublicKey, identity.encryptionPublicKey)

    /** The verified list on this phone removed it, read without refreshing. */
    suspend fun removed(current: () -> Boolean): Boolean = try {
        withList(current, managerRequired = false, refresh = false) { _, _ -> false }
    } catch (failure: MobileDeviceIdentityFailure) {
        if (failure.reason != "device_removed") throw failure
        true
    }

    suspend fun restore(kitText: String?, current: () -> Boolean, confirm: suspend (String) -> Boolean): MobileReplacementRecovery.Status {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        val recovery = MobileReplacementRecovery(identity, station, ::now, ::check,
            entries = { genesis, after -> auth.managerEntries(owner, genesis, after) },
            backup = { genesis, version -> canonicalJson(auth.accountBackup(owner, genesis, version).second.toString()) },
            probe = { genesis, host, frame -> auth.recoveryHostAccept(owner, genesis, host, frame) },
            append = { genesis, request -> auth.appendManagerEntry(owner, genesis, request) })
        return recovery.restore(kitText, confirm) { state, log ->
            refreshMembership(state, log, ::check)
            when (log.member(identity.deviceId)?.status) {
                MemberStatusKind.ACTIVE -> { require(isActiveDevice(log)); true }
                MemberStatusKind.PENDING -> false
                else -> throw MobileDeviceIdentityFailure("recovery_refused")
            }
        }
    }

    private suspend fun <T> withList(current: () -> Boolean, managerRequired: Boolean = true, refresh: Boolean = true,
        use: suspend (JSONObject, MembershipLog) -> T): T {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        check()
        val state = requireNotNull(identity.homeCheckpoint(station))
        val genesis = if (state.optBoolean("joined")) {
            MobileDeviceApplicant.validateJoined(state, identity, auth.config.issuer, owner, station)
            state.getString("genesis")
        } else {
            require(state.getBoolean("kit_saved") && state.getBoolean("committed"))
            requireNotNull(signedObjectInfo(state.getString("entry")).entryHash)
        }
        return MembershipLog.fromStored(state.getString("account"), genesis, state.getString("membership"), now()).use { log ->
            if (refresh) refreshMembership(state, log, ::check)
            if (MobileMemberStatus.removed(log.member(identity.deviceId), identity.authPublicKey)) {
                throw MobileDeviceIdentityFailure("device_removed")
            }
            if (managerRequired) requireManager(log)
            else if (!isActiveDevice(log)) {
                if (state.has("restore_kit") && log.member(identity.deviceId)?.status == MemberStatusKind.PENDING) {
                    throw MobileDeviceIdentityFailure("recovery_pending")
                }
                throw MobileDeviceIdentityFailure("context_changed")
            }
            check()
            use(state, log)
        }
    }

    data class Directory(val hosts: Map<String, Long>, val added: Map<String, MobileAddedHost>, val genesis: String,
        val head: String, val canPair: Boolean,
        val homeHosts: Set<String>, val keyCurrent: String?, val keyListed: Int, val keyDue: Boolean,
        val recoveryRequests: List<MobileRecoveryRequest>,
        val canInvite: Boolean, val managesList: Boolean, val trustedDevices: List<MobileTrustedDevice>, val localDevice: String,
        val recentChats: List<MobileRecentChat>, val canExportKit: Boolean, val managerRequestAvailable: Boolean,
        val managerRequestApproved: Boolean, val managerSetup: MobileManagerActivation?, val managerOffers: Boolean,
        val managerOfferMade: MobileManagerOfferMade?, val managerOfferReceived: Boolean?, val setupUnfinished: Boolean)

    private fun hasSavedKit(state: JSONObject) = state.optBoolean("kit_saved") && state.optBoolean("committed") &&
        !state.optBoolean("joined") && (state.has("secret") || state.optBoolean("recovery_active") && state.has("restore_kit"))

    private fun savedKit(state: JSONObject, log: MembershipLog): RecoveryKitHandle {
        require(hasSavedKit(state) && state.getString("account") == log.accountId() &&
            signedObjectInfo(state.getString("entry")).entryHash == log.genesisHash())
        if (state.has("restore_kit")) return MobileRecoveryKit.read(state.getString("restore_kit"))
        val secret = MobileDeviceEnrollment.bytes(state.getString("secret"), 32)
        return try { RecoveryKitHandle.make(secret, log.accountId(), log.genesisHash()) } finally { secret.fill(0) }
    }

    private suspend fun currentRecoveryKeys(state: JSONObject, log: MembershipLog, kit: RecoveryKitHandle,
        current: () -> Boolean): List<AccountKey> {
        val envelope = log.kBackup()?.let { canonicalJson(auth.accountBackup(owner, log.genesisHash(), it.blobVersion).second.toString()) }
        currentCoroutineContext().ensureActive()
        require(current() && auth.subject == owner)
        return MobileAccountBackup.currentKeys(state, log, kit, envelope)
    }

    suspend fun exportedRecoveryKit(genesis: String, current: () -> Boolean, confirm: suspend () -> Boolean): String {
        fun check(state: JSONObject, log: MembershipLog) {
            require(hasSavedKit(state) && log.genesisHash() == genesis)
        }
        withList(current) { state, log -> check(state, log) }
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val (text, backup, recoveryKey) = withList(current) { state, log ->
            check(state, log)
            savedKit(state, log).use { kit ->
                currentRecoveryKeys(state, log, kit, current).forEach { it.k.fill(0) }
                Triple(MobileRecoveryKit.text(kit, station), log.kBackup(), kit.recoveryKey().raw)
            }
        }
        return withList(current) { state, latest ->
            check(state, latest)
            require(MobileAccountBackup.sameCommit(backup, latest.kBackup()) && latest.recoveryKey().raw.contentEquals(recoveryKey) &&
                (backup != null || latest.head().seq == 1uL))
            text
        }
    }

    private fun historicalHosts(log: MembershipLog): List<String> =
        log.entries().mapNotNull { entry ->
            val body = JSONObject(signedObjectInfo(entry).bodyJcs)
            body.optJSONObject("host")?.getString("host_id")
        }.distinct().sorted()

    private fun hosts(log: MembershipLog): Map<String, Long> =
        historicalHosts(log).mapNotNull { id -> log.host(id)?.let { id to it.hostTrustGen.toLong() } }.toMap()

    suspend fun reviewIntegrations(genesis: String, current: () -> Boolean): Map<String, Any> {
        val head = withList(current) { _, log ->
            require(log.genesisHash() == genesis)
            log.head()
        }
        val overview = auth.integrationOverview(owner, current)
        val records = overview.selected
        return withList(current) { state, log ->
            require(log.genesisHash() == genesis && log.head() == head)
            val grants = approvedServiceGrants(records, log, now())
            val removals = MobileServiceRemoval.reviews(records, log)
            val completed = MobileServiceRemoval.completed(records, log)
            if (MobileServiceRemoval.saved(state) != null) {
                val signed = requireNotNull(MobileDecisionJournal.saved(state, log, identity.deviceId))
                if (signed.expected != log.head()) {
                    MobileDecisionJournal.reconcile(state, log, signed)
                    identity.homeCheckpoint(station, state)
                }
            }
            val pending = pendingIntegration(state, log, records)
            mapOf("pendingElsewhere" to overview.pendingElsewhere, "records" to records.map { row ->
                row.toMutableMap().apply {
                    val changes = serviceChangesFor(row, log, now().wallMs)
                    put("changeHead", head.hash)
                    put("canEnrollSDK", station == enrollmentTestStation && acceptsSDKKey(row))
                    put("canRenew", MobileIntegrationChange.renew in changes)
                    if (pending != null && pending.choice.integration == row["id"]) {
                        put("pendingApproval", pending.id)
                        put("pendingChange", pending.choice.change.name)
                    }
                    grants[row["id"]]?.let { grant ->
                        put("canRestrictSessions", MobileIntegrationChange.restrictSessions in changes)
                        put("approvedAccess", mapOf("hosts" to grant.scope.hosts, "operations" to grant.scope.ops,
                            "sessions" to grant.scope.sessions.orEmpty(), "groups" to grant.scope.groups.orEmpty(),
                            "expiresAtMs" to grant.expiresAt.toLong(), "head" to head.hash))
                    }
                    if (row["id"] in completed) put("removalComplete", true)
                    removals[row["id"]]?.let { put("removal", mapOf("service" to it.device, "fingerprint" to it.fingerprint, "head" to it.head)) }
                }
            })
        }
    }

    private fun pendingIntegration(state: JSONObject, log: MembershipLog, records: List<Map<String, Any>>): MobileIntegrationApproval? {
        val approval = MobileIntegrationApproval.saved(state) ?: return null
        require(approval.genesis == log.genesisHash() && approval.owner == owner && approval.station == station && approval.issuer == auth.config.issuer)
        if (log.head().hash != approval.head) {
            val signed = MobileDecisionJournal.saved(state, log, identity.deviceId)
            if (signed != null && signedObjectInfo(signed.entryJson).bodyJcs == approval.exact) {
                val included = MobileDecisionJournal.reconcile(state, log, signed)
                identity.homeCheckpoint(station, state)
                if (!included) return null
            }
            val record = records.singleOrNull { it["id"] == approval.choice.integration }
            if (record == null || record["state"] in listOf("revoked", "expired") || record["stationRemoved"] == true ||
                !approval.isCommitted(log, identity.deviceId, now().wallMs.toLong())) {
                state.remove("integration_approval")
                identity.homeCheckpoint(station, state)
                return null
            }
        }
        return approval
    }

    suspend fun removeRevokedIntegration(review: MobileServiceRemoval, current: () -> Boolean, confirm: suspend (String) -> Boolean) {
        suspend fun record() = auth.ownedIntegrations(owner, current).single(review::matchesRecord)
        val name = record().getValue("name")
        decideMembership(review, true, current, validateService = { record() }) {
            confirm("Remove revoked access for $name on $station?\nService: ${review.device}\nKey: ${review.fingerprint}")
        }
        withList(current) { _, log ->
            val member = requireNotNull(log.member(review.device))
            require(log.genesisHash() == review.genesis && member.kind == "service" && member.status == MemberStatusKind.REMOVED &&
                uniffi.atem_client_ffi.serviceKeyFingerprint(member.authKey) == review.fingerprint)
        }
    }

    suspend fun reviewIntegrationAccess(choice: MobileServiceAccess, current: () -> Boolean): Pair<MobileIntegrationApproval, Map<String, Any>> {
        val record = auth.ownedIntegrations(owner, current).single { it["id"] == choice.integration }
        require(MobilePortalIntegrations.expiryMillis(record.getValue("expiresAt") as String) > System.currentTimeMillis())
        val (stamp, draft) = withList(current) { state, log ->
            if (MobileIntegrationApproval.saved(state) != null) throw MobileDeviceIdentityFailure("integration_pending")
            val stamp = now().wallMs
            if (choice.change.enrolls) require(record["canReview"] == true)
            else {
                require(choice.change in serviceChangesFor(record, log, stamp))
                if (choice.change == MobileIntegrationChange.restrictSessions)
                    require(choice.integration in approvedServiceGrants(listOf(record), log, now()))
            }
            val draft = if (choice.change == MobileIntegrationChange.enrollSDK) {
                if (station != enrollmentTestStation) throw MobileDeviceIdentityFailure("service_enrollment_unavailable")
                choice.sdkDraft(record, auth.config.issuer, owner, station, log, identity.deviceId, stamp)
            } else if (choice.change == MobileIntegrationChange.restrictSessions) {
                require(log.genesisHash() == choice.genesis && log.head().hash == choice.head)
                val scope = requireNotNull(log.serviceGrant(choice.service)).scope.copy(sessions = choice.sessions.sorted())
                val action = log.serviceNarrowingAction(choice.service, scope, null, stamp)
                JSONObject().put("bodyJSON", log.draftEntry(identity.deviceId, stamp, action))
                    .put("issuer", auth.config.issuer).put("ownerAccount", owner).put("stationOrigin", station)
                    .put("genesisHash", choice.genesis).put("integrationId", choice.integration).put("fingerprint", record.getValue("r9Svc"))
            } else auth.provisionIntegration(owner, choice, choice.request(log, identity.deviceId, stamp), current)
            stamp to draft
        }
        require(record in auth.ownedIntegrations(owner, current))
        return withList(current) { _, log ->
            val approval = MobileIntegrationApproval.create(choice, auth.config.issuer, owner, station, draft, record, stamp)
            approval to approval.presentation(log, identity.deviceId, now().wallMs.toLong())
        }
    }

    suspend fun approveIntegration(integration: String, id: String, genesis: String, reviewed: MobileIntegrationApproval?,
        current: () -> Boolean, confirmConnections: suspend () -> Boolean, confirm: suspend (String) -> Boolean) {
        val (approval, needsAppend) = withList(current) { state, log ->
            val saved = MobileIntegrationApproval.saved(state)
            val approval = requireNotNull(saved ?: reviewed)
            if (approval.choice.change == MobileIntegrationChange.enrollSDK && station != enrollmentTestStation)
                throw MobileDeviceIdentityFailure("service_enrollment_unavailable")
            require(approval.id == id && approval.genesis == genesis && genesis == log.genesisHash() &&
                approval.choice.integration == integration && approval.station == station && approval.issuer == auth.config.issuer &&
                approval.owner == owner)
            if (log.head().hash == approval.head) {
                if (saved != null) require(MobileDecisionJournal.saved(state, log, identity.deviceId)?.let {
                    signedObjectInfo(it.entryJson).bodyJcs == approval.exact } == true)
                approval to true
            } else {
                // Reconcile the same signed append after a lost Station or Portal response.
                require(saved != null)
                MobileDecisionJournal.saved(state, log, identity.deviceId)?.takeIf {
                    signedObjectInfo(it.entryJson).bodyJcs == approval.exact
                }?.let {
                    val included = MobileDecisionJournal.reconcile(state, log, it)
                    identity.homeCheckpoint(station, state)
                    if (!included) throw MobileLoginFailure("integration_changed")
                }
                approval.checkCommitted(log, identity.deviceId, now().wallMs.toLong())
                approval to false
            }
        }
        suspend fun currentRecord() = auth.ownedIntegrations(owner, current).single { it["id"] == integration }
        if (needsAppend) {
            approval.checkPolicy(currentRecord())
            decideMembership(approval, true, current, confirmConnections, validateService = { approval.checkPolicy(currentRecord()) }) {
                val action = when (approval.choice.change) {
                    MobileIntegrationChange.approve -> "Approve the reviewed hosts and permissions"
                    MobileIntegrationChange.enrollSDK -> "Grant view access to the SDK key with fingerprint " + approval.fingerprint
                    MobileIntegrationChange.renew -> "Renew the reviewed grant until " + java.util.Date(approval.expiresAt.toLong())
                    MobileIntegrationChange.restrictSessions -> "Restrict access to these sessions: " + approval.choice.sessions.joinToString()
                }
                confirm(action + "\n" + approval.name + " on " + station)
            }
        }
        approval.finish(currentRecord(), checkMembership = {
            withList(current) { state, log ->
                require(MobileIntegrationApproval.saved(state)?.id == id)
                approval.checkCommitted(log, identity.deviceId, now().wallMs.toLong())
            }
        }, acknowledge = { auth.acknowledgeIntegration(approval, current) })
        withList(current) { state, log ->
            require(log.genesisHash() == genesis && MobileIntegrationApproval.saved(state)?.id == id)
            approval.checkCommitted(log, identity.deviceId, now().wallMs.toLong())
            state.remove("integration_approval")
            identity.homeCheckpoint(station, state)
        }
    }

    /** [saved]: as this phone keeps it, with nothing asked of Station. */
    suspend fun directory(saved: Boolean = false, current: () -> Boolean): Directory =
            withList(current, managerRequired = false, refresh = !saved) { state, log ->
        val job = currentCoroutineContext()
        val hosts = hosts(log)
        val manages = isActiveManager(log)
        if (manages && !saved && state.has(MobileStationOwnership.PROOF)) tryRecordingOwner(state, log, current, null)
        val offerable = !manages && log.frozen() == null &&
            log.member(identity.deviceId)?.let { it.kind == "native" && it.status == MemberStatusKind.ACTIVE } == true
        // An open offer to this phone, shown on Account; a failed check is answered null and keeps the last answer.
        val offered = if (!offerable) false else if (saved) null else try {
            auth.managerOffers(owner, current).open(MobileManagerList.of(log), identity.deviceId) {
                job.ensureActive()
                if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
            } != null
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        val made = if (!manages) null else runCatching { MobileManagerOfferMade.saved(state, identity.deviceId, station) }.getOrNull()
            ?.takeIf { it.accepted || it.blocks(log.head().hash) }
        val hasInvitationKeys = state.has("off_backup") || state.optBoolean("recovery_active") || state.optBoolean("joined")
        val requestable = state.optBoolean("joined") && !manages && log.member(identity.deviceId)?.let {
            it.kind == "native" && it.authKey.alg == KeyAlg.P256
        } == true
        Directory(hosts, MobileAddedHost.read(log.entries().map { JSONObject(signedObjectInfo(it).bodyJcs) }),
            log.genesisHash(), log.head().hash,
            canPair(state, log), if (manages) hosts.keys.filter { MobileHostPins.verifiedPin(it, state, log) != null }.toSet() else emptySet(),
            keyCurrentKid(log), keyListedKids(log).size, manages && MobileKeyRotation.due(log, now()),
            if (manages) MobileRecoveryRequest.pending(log, now()) else emptyList(),
            manages && log.kBackup() != null && hasInvitationKeys, manages,
            if (manages) MobileTrustedDevice.active(log, identity.deviceId) else emptyList(), identity.deviceId,
            runCatching { identity.recentChats(station, log.genesisHash()) }.getOrDefault(emptyList()),
            manages && hasSavedKit(state), requestable, requestable && MobileManagerAccessJournal.approved(
                state.optJSONObject(MobileManagerAccessJournal.KEY), log.genesisHash(), identity.deviceId, log.head().hash),
            managerSetup(state, log), offerable, made, offered, manages && MobileStationOwnership.missing(state, station))
    }

    suspend fun invitations(current: () -> Boolean): MobileDeviceInvitations {
        sendSaved(current) { place, _ -> place == "device_invitation" }
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return MobileDeviceInvitations(identity, auth.config.issuer, owner, station, auth.enrollmentTransport(owner, current),
            verified = { withList(current) { _, log -> log.snapshot() } },
            accountKeys = { list ->
                check()
                val state = requireNotNull(identity.homeCheckpoint(station))
                require(listGenesis(state) == list.genesisHash())
                requireNotNull(handoffKeys(state, list, current)?.takeIf { it.isNotEmpty() })
            }, append = { genesis, entry -> auth.appendManagerEntry(owner, genesis, entry) }, now = ::now, check = ::check)
    }

    /** Finish Setup: records the owner, which the setup couldn't. */
    suspend fun finishSetup(current: () -> Boolean, confirm: suspend () -> Boolean) = withList(current) { state, log ->
        if (MobileStationOwnership.missing(state, station)) recordOwner(state, log, current, confirm)
    }

    /**
     * Records this account at Station as its hosts' owner; until then hosts can't message each other. The signed proof is
     * saved before it's sent: one whose answer was lost goes again as it is, and without [confirm] only such a one goes.
     */
    private suspend fun recordOwner(state: JSONObject, log: MembershipLog, current: () -> Boolean, confirm: (suspend () -> Boolean)?) {
        val saved = state.has(MobileStationOwnership.PROOF)
        if (state.has(MobileStationOwnership.RECEIPT) || !saved && confirm == null) return
        val client = auth.stationOwnership(owner, current)
        val proof = if (saved) state.getString(MobileStationOwnership.PROOF)
            else client.prove(log, identity.deviceId, requireNotNull(confirm)) { identity.signStationBinding(it, log) }
                .also { identity.homeCheckpoint(station, state.put(MobileStationOwnership.PROOF, it)) }
        val receipt = try { client.submit(proof, log.accountId(), log.genesisHash(), saved) }
        catch (failure: MobileLoginFailure) {
            if (failure.code == "ownership_expired") {
                state.remove(MobileStationOwnership.PROOF)
                identity.homeCheckpoint(station, state)
            }
            throw failure
        }
        state.remove(MobileStationOwnership.PROOF)
        identity.homeCheckpoint(station, state.put(MobileStationOwnership.RECEIPT, receipt))
    }

    /** The record is never why a setup or a refresh fails: it's sent again, or Account offers Finish Setup. */
    private suspend fun tryRecordingOwner(state: JSONObject, log: MembershipLog, current: () -> Boolean, confirm: (suspend () -> Boolean)?) {
        try { recordOwner(state, log, current, confirm) }
        catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (failure: Exception) { Log.i("AstationAccount", "The hosts' owner isn't recorded at Station: ${failure.message}") }
    }

    private fun fields(entry: AppendRequest) = JSONObject(signedObjectInfo(entry.entryJson).bodyJcs)

    /**
     * Entries the owner confirmed on this phone whose answers were lost come before another decision: one still to be
     * sent goes on the list, as a second signed at its head would be its sibling, and one the list holds already is
     * settled. Nobody is asked again. [own] says which one to send (its place in the checkpoint, its fields) the caller
     * sends itself. Two aren't sent: an integration approval that ended or whose request changed is dropped, and a
     * device approval whose invitation expired waits in Add a trusted device. Answers the entries now on the list.
     */
    private suspend fun sendSaved(current: () -> Boolean, own: (String, JSONObject) -> Boolean = { _, _ -> false }): List<AppendRequest> {
        val sent = mutableListOf<AppendRequest>()
        val (place, entry, approval) = withList(current) { state, log ->
            val saved = MobileDeviceInvitations.savedEntries(state, log, identity.deviceId)
            saved["recovery_decision"]?.takeIf { it.expected != log.head() }?.let { if (reconcileDecision(state, log, it)) sent += it }
            saved.entries.firstOrNull { it.value.expected == log.head() }?.let { (place, entry) ->
                Triple(place, entry, MobileIntegrationApproval.saved(state)?.takeIf { it.matches(fields(entry), true) })
            }
        } ?: return sent
        if (approval != null && (now().wallMs >= approval.expiresAt ||
                auth.ownedIntegrations(owner, current).none { it["id"] == approval.choice.integration && approval.isPolicy(it) })) {
            withList(current, refresh = false) { state, _ ->
                state.remove("recovery_decision")
                state.remove("integration_approval")
                identity.homeCheckpoint(station, state)
            }
            return sent
        }
        if (own(place, fields(entry))) return sent
        val state = requireNotNull(identity.homeCheckpoint(station))
        if (place == "device_invitation" && MobileDeviceInvitations.expired(state, now().wallMs.toLong())) return sent
        currentCoroutineContext().ensureActive()
        require(current() && auth.subject == owner)
        auth.appendManagerEntry(owner, requireNotNull(listGenesis(state)), entry)
        return withList(current) { latest, log ->
            require(log.head().seq > entry.expected.seq)
            val landed = if (place == "recovery_decision") reconcileDecision(latest, log, entry)
                else MobileDecisionJournal.contains(log, entry).also { if (it) oweCredentials(log, entry) }
            if (landed) sent += entry
            sent
        }
    }

    /** What was read at the head an entry of [sent] was signed at goes on at the head it made. */
    private fun headAfter(sent: List<AppendRequest>, head: String) =
        sent.fold(head) { at, entry -> if (entry.expected.hash == at) entry.entryHash else at }

    /**
     * Signs and appends [asked]'s entry after [confirm], once a saved one is sent ([sendSaved]). An entry the core holds
     * for the device check (designs/groups/README.md, 5.2) passes it first: [confirmConnections] is asked only before
     * this phone connects to hosts, which are those it remembers no confirming answer of and an integration's own. Once
     * on the list, the entry's credentials change is made with [credentials]; [signAgain] comes before one that takes
     * `manage` away.
     */
    suspend fun decideMembership(asked: MobileMemberReview, allow: Boolean, current: () -> Boolean, confirmConnections: (suspend () -> Boolean)? = null,
        validateService: (suspend () -> Unit)? = null, reusing: HostClock? = null, credentials: MobileCredentialFollow? = null,
        confirm: suspend () -> Boolean) {
        val operation = currentCoroutineContext()
        if (asked is MobileIntegrationApproval || asked is MobileServiceRemoval) requireNotNull(validateService)
        val removal = MobileServiceRemoval.saved(requireNotNull(identity.homeCheckpoint(station)))
        fun same(entry: JSONObject) = removal == (asked as? MobileServiceRemoval) && entry.getString("prev_hash") == asked.head &&
            asked.matches(entry, allow)
        val sent = sendSaved(current) { place, entry -> place == "recovery_decision" && same(entry) }
        if (sent.any { same(fields(it)) }) {
            credentials?.let { follow(sent, it, current) }
            return
        }
        val review = asked.at(headAfter(sent, asked.head))
        val signed = withList(current) { state, log ->
            require(log.genesisHash() == review.genesis)
            MobileDecisionJournal.saved(state, log, identity.deviceId)?.let { saved ->
                require(saved.expected == log.head() && same(fields(saved)))
                return@withList saved
            }
            val stamp = now().wallMs
            val exact = review.body(log, identity.deviceId, allow, stamp)
            val required = membershipRequiredVersion(exact)
            val check by lazy { deviceCheck(log) }
            /** For an entry that waits for the device check: [lease] ends the Station's answer, [features] is an integration's host check. */
            suspend fun sign(lease: Long = 0, features: (MembershipLog) -> Unit = {}): AppendRequest {
                validateService?.invoke()
                var confirmed = MobileOwnerConfirmation.confirm(reusing, ::now, confirm)
                credentials?.confirmed(confirmed)
                val body = JSONObject(exact)
                if (credentials != null && MobileKeyRotation.takesManage(body) { "manage" in log.member(it)?.roles.orEmpty() }) {
                    signAgain(body.getString("device_id"), credentials, current)
                    // A large account's can outlast the owner's answer.
                    confirmed = MobileOwnerConfirmation.confirm(confirmed, ::now, confirm)
                    credentials.confirmed(confirmed)
                }
                // The Station's answer counts for its lease only: one that ran out while the owner confirmed is read again.
                val until = if (required == null || now().monoMs.toLong() < lease) lease else stationLease(check, log, required, current)
                validateService?.invoke()
                return withList(current) { freshState, latest ->
                    require(!freshState.has("recovery_decision") && latest.head() == log.head())
                    MobileDeviceInvitations.requireFreeSlot(freshState, latest, identity.deviceId, "recovery_decision")
                    EntryPublisher().use { publisher ->
                        publisher.prepare(latest, exact)
                        val signer = identity.memberDecisionSigner(review, allow, stamp, latest, exact, required?.let { {
                            features(latest)
                            requireDevices(freshState, latest, it, until)
                        } }) {
                            operation.ensureActive()
                            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
                            val time = now()
                            if (review is MobileIntegrationApproval) require(time.wallMs < review.expiresAt)
                            if (time.wallMs < stamp || !MobileOwnerConfirmation.signable(confirmed, time))
                                throw MobileDeviceIdentityFailure("confirmation_required")
                        }
                        publisher.sign(signer, identity.deviceId, null).also {
                            if (review is MobileServiceRemoval) freshState.put("integration_removal", review.checkpoint())
                            if (review is MobileIntegrationApproval) {
                                require(!freshState.has("integration_approval"))
                                freshState.put("integration_approval", review.checkpoint())
                            }
                            identity.homeCheckpoint(station, freshState.put("recovery_decision", it.entryJson))
                        }
                    }
                }
            }
            if (required == null) sign()
            else {
                val service = review as? MobileIntegrationApproval
                if (service == null) auth.requireHostMessagingEnrollment(owner, current)
                else require(service.station == station)
                // A host with no remembered answer that confirms is reached once. An integration's hosts show its features on a live channel.
                val silent = check.reaching(state, required)
                val reach = hosts(log).filterKeys { it in silent || service?.hosts?.contains(it) == true }
                withHostVerifierLinks(log, current, requireNotNull(confirmConnections), reach) { links ->
                    fun features(latest: MembershipLog) { service?.let { links.requireServiceFeatures(it, latest) } }
                    features(log)
                    sign(checkDevices(check, log, required, current), ::features)
                }
            }
        }
        operation.ensureActive()
        require(current() && auth.subject == owner)
        validateService?.invoke()
        if (review is MobileIntegrationApproval) require(now().wallMs < review.expiresAt)
        require(appendDecision(review.genesis, signed, current))
        credentials?.let { follow(sent + signed, it, current) }
    }

    /**
     * The credentials owe the list [entry]'s change until a follow makes it, so one that never starts is still made up
     * for on the Credentials page.
     */
    private fun oweCredentials(log: MembershipLog, entry: AppendRequest) {
        if (follows(log, entry)) oweCredentials(log, entry.expected.seq.toInt())
    }

    private fun follows(log: MembershipLog, entry: AppendRequest) = MobileCredentialFollow.follows(fields(entry)) {
        MobileKeyRotation.managedBefore(log, entry.expected.seq.toInt(), it, now())
    }

    private fun oweCredentials(log: MembershipLog, place: Int) {
        val storage = identity.credentialKeystore(log.genesisHash())
        // An unreadable keystore fails the follow itself, which says so.
        runCatching { storage.write(storage.keystore(log.accountId(), log.genesisHash(), identity.deviceId).owing(place).encode()) }
    }

    /** One change follows the last of [landed] that calls for it: it takes in what came before. */
    private suspend fun follow(landed: List<AppendRequest>, credentials: MobileCredentialFollow, current: () -> Boolean) {
        if (landed.isEmpty()) return
        credentials.attempt {
            withList(current, managerRequired = false, refresh = false) { _, log -> landed.filter { follows(log, it) } }
                .maxOfOrNull { it.expected.seq.toInt() }?.let { place -> follow(place, credentials, current) }
        }
    }

    /**
     * Makes the credentials follow the entry this phone signed after the list's first [place] ones
     * ([MobileCredentialCustodian.follow]), under the confirmation it was signed with while that covers it.
     */
    private suspend fun follow(place: Int, credentials: MobileCredentialFollow, current: () -> Boolean) =
        withCredentials(credentials, current) { it.follow(place) }

    /**
     * [MobileCredentialCustodian.signAgain] under the confirmation of the entry that takes `manage` from [device]. Only
     * a failure that [MobileCredentialFollow.holdsBack] throws, so that entry isn't signed.
     */
    private suspend fun signAgain(device: String, credentials: MobileCredentialFollow, current: () -> Boolean) {
        try {
            withCredentials(credentials, current) { it.signAgain(device) }
        } catch (failure: Exception) {
            if (MobileCredentialFollow.holdsBack(failure)) throw failure
        }
    }

    /** [MobileCredentialCustodian.startOver]: one confirmation covers the new directory and the hosts' keys. */
    suspend fun startCredentialsOver(credentials: MobileCredentialFollow, current: () -> Boolean) =
        withCredentials(credentials, current) { it.startOver() }

    private suspend fun withCredentials(credentials: MobileCredentialFollow, current: () -> Boolean,
        use: suspend (MobileCredentialCustodian) -> Unit) =
        withCredentials(current, credentials.inFront, { current() && credentials.confirm(it, ::now) }, credentials.keysChanged,
            activated = credentials.activated, name = credentials.name, use = use)

    /** The credentials change of [host]'s pairing. The Station gets the host's certificate first: keys are sealed to it. */
    suspend fun followPairing(host: String, credentials: MobileCredentialFollow, current: () -> Boolean) = credentials.attempt {
        val added = withList(current, refresh = false) { _, log ->
            log.entries().indexOfLast { entry ->
                val body = JSONObject(signedObjectInfo(entry).bodyJcs)
                body.opt("action") == "add_host" && body.optJSONObject("host")?.opt("host_id") == host
            }.also { oweCredentials(log, it) }
        }
        follow(added, credentials, current)
    }

    private suspend fun appendDecision(genesis: String, signed: AppendRequest, current: () -> Boolean): Boolean {
        currentCoroutineContext().ensureActive()
        require(current() && auth.subject == owner)
        auth.appendManagerEntry(owner, genesis, signed)
        return withList(current) { state, log ->
            require(log.genesisHash() == genesis && MobileDecisionJournal.saved(state, log, identity.deviceId) == signed)
            reconcileDecision(state, log, signed)
        }
    }

    private fun reconcileDecision(state: JSONObject, log: MembershipLog, signed: AppendRequest): Boolean {
        require(log.head().seq > signed.expected.seq)
        val satisfied = MobileDecisionJournal.reconcile(state, log, signed)
        if (satisfied) oweCredentials(log, signed)
        identity.homeCheckpoint(station, state)
        return satisfied
    }

    /** Verified, undecided manager requests against the refreshed list, with Station's notice schedule. */
    suspend fun managerInbox(current: () -> Boolean): MobileManagerInbox {
        val requests = auth.managerRequests(owner, current)
        val job = currentCoroutineContext()
        return MobileManagerRequestStation.latest {
            withList(current) { _, log ->
                requests.inbox(MobileManagerList.of(log), identity.deviceId) {
                    job.ensureActive()
                    if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
                }
            }
        }
    }

    suspend fun reportManagerSeen(review: MobileManagerReview, current: () -> Boolean) {
        val requests = auth.managerRequests(owner, current)
        withList(current, refresh = false) { _, log ->
            requests.seen(review, MobileManagerList.of(log), System.currentTimeMillis(), identity::signManagerReport)
        }
    }

    /**
     * Answers [review] (deny when [code] is null) after [confirm], the Mac's flow: the winner is read again after the
     * confirmation, against the same list head. A won approval also publishes `manage` for the device, under the same
     * confirmation while it covers the entry and after [confirmRole] otherwise. An approval saved for another request
     * must be finished or discarded first.
     */
    suspend fun decideManagerRequest(review: MobileManagerReview, code: String?, current: () -> Boolean,
        confirm: suspend () -> Boolean, confirmRole: suspend () -> Boolean): MobileManagerResolution {
        if (review.manager != identity.deviceId) throw MobileDeviceIdentityFailure("context_changed")
        // An approval signs its own entry. A saved one moves the list, so its request is then made again.
        if (code != null) sendSaved(current)
        val requests = auth.managerRequests(owner, current)
        var winner: MobileManagerResolution? = null
        val prepared = withList(current) { state, log ->
            val list = MobileManagerList.of(log)
            winner = requests.result(review, list)
            if (winner != null) return@withList null
            if (code != null) {
                // An approval that can't publish its role entry would leave the device approved without access.
                MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, "manager_promotion")
                MobileManagerPendingPromotion.blocking(state, review.id)?.let { throw MobileManagerPromotionPending(it) }
                MobileManagerPromotion.of(log, identity.deviceId, review.target)
            }
            review.prepare(code, list, now().wallMs.toLong()) { peer -> identity.managerOpeningSecret(peer, log) } to log.head().hash
        }
        winner?.let { return finishManagerDecision(it, review, code != null, null, current, confirmRole) }
        val (decision, head) = requireNotNull(prepared)
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmed = now()
        val result = withList(current) { state, latest ->
            if (latest.head().hash != head) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
            val list = MobileManagerList.of(latest)
            requests.result(review, list)?.let { return@withList it }
            if (now().wallMs.toLong() >= review.expires) throw MobileManagerRequestFailure(MobileManagerRequestFailure.EXPIRED)
            // Saved before the POST, so a lost reply still finishes the role entry once the approval is read back.
            if (decision.approves) {
                MobileManagerPendingPromotion.blocking(state, review.id)?.let { throw MobileManagerPromotionPending(it) }
                identity.homeCheckpoint(station, state.put(MobileManagerPendingPromotion.KEY,
                    MobileManagerPendingPromotion(review.id, review.target, review.name).json()))
            }
            requests.submit(decision, identity.signManagerDecision(decision, latest), list)
        }
        return finishManagerDecision(result, review, code != null, confirmed, current, confirmRole)
    }

    /**
     * Reports [result] only once the list agrees with it. An approval that won without the device's role is finished
     * here by an approving owner, whichever manager won, and is saved first so a failed entry is offered again.
     */
    private suspend fun finishManagerDecision(result: MobileManagerResolution, review: MobileManagerReview, approving: Boolean,
        confirmed: HostClock?, current: () -> Boolean, confirmRole: suspend () -> Boolean): MobileManagerResolution {
        val owed = withList(current, refresh = false) { state, log ->
            val saved = MobileManagerPendingPromotion.saved(state)?.takeIf { it.request == review.id }
            val owes = try { review.owesRole(result, approving, MobileManagerList.of(log)) }
            catch (unfinished: MobileManagerApprovalUnfinished) {
                // A denial leaves this phone's own approval owed, to publish or discard by name.
                if (!unfinished.denied) saved?.let { discard(state, it) }
                throw unfinished
            }
            if (!owes) {
                saved?.let { discard(state, it) }
                return@withList null
            }
            saved ?: MobileManagerPendingPromotion(review.id, review.target, review.name).also {
                MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, "manager_promotion")
                MobileManagerPendingPromotion.blocking(state, review.id)?.let { other -> throw MobileManagerPromotionPending(other) }
                try { MobileManagerPromotion.of(log, identity.deviceId, review.target) }
                catch (_: IllegalArgumentException) { throw MobileManagerApprovalUnfinished(review.name, denied = false) }
                identity.homeCheckpoint(station, state.put(MobileManagerPendingPromotion.KEY, it.json()))
            }
        } ?: return result
        try { promoteManager(review.target, confirmed, current, confirmRole) }
        catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (_: Exception) { throw MobileManagerPromotionPending(owed) }
        return result
    }

    /**
     * Publishes `set_roles` for [target] through the decision journal, so a lost append is retried with the same entry.
     * [confirmed], the owner's confirmation of the approval, covers it while [MobileOwnerConfirmation.covers] holds.
     */
    private suspend fun promoteManager(target: String, confirmed: HostClock?, current: () -> Boolean, confirm: suspend () -> Boolean) {
        var attempts = 0
        while (true) {
            val review = withList(current) { state, log ->
                if (!MobileManagerPromotion.promoted(log, target)) MobileManagerPromotion.of(log, identity.deviceId, target)
                else {
                    MobileManagerPendingPromotion.saved(state)?.takeIf { it.device == target }?.let { discard(state, it) }
                    null
                }
            } ?: return
            try {
                decideMembership(review, true, current, reusing = confirmed, confirm = confirm)
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (failure: Exception) {
                // Another manager may have published it first, moving the list: read it again once.
                if ((failure as? MobileDeviceIdentityFailure)?.reason == "confirmation_required" || ++attempts > 1) throw failure
            }
        }
    }

    /** The saved approval and how it stands at the current list head, or null when none is saved. */
    private suspend fun savedPromotion(current: () -> Boolean): Pair<MobileManagerPendingPromotion, MobileManagerPendingPromotion.State>? {
        val requests = auth.managerRequests(owner, current)
        return withList(current) { state, log ->
            val saved = MobileManagerPendingPromotion.saved(state) ?: return@withList null
            val list = MobileManagerList.of(log)
            val record = if (list.isManager(saved.device)) null else try { requests.record(log.genesisHash(), saved.request) }
            catch (failure: MobileManagerRequestFailure) {
                if (failure.reason == MobileManagerRequestFailure.UNAVAILABLE || failure.reason == MobileManagerRequestFailure.LIMIT)
                    throw failure
                null
            }
            saved to saved.judge(record, station, list)
        }
    }

    /**
     * The approval this phone still owes a role entry for, verified as an approved win at the current list head. One
     * already published, or still open because its decision never reached Station, is cleared; one that can't be
     * finished is cleared and answered with `approved` false.
     */
    suspend fun owedManagerPromotion(current: () -> Boolean): MobileManagerOwed? {
        val (saved, state) = savedPromotion(current) ?: return null
        if (state == MobileManagerPendingPromotion.State.APPROVED) return MobileManagerOwed(saved, approved = true)
        discardManagerPromotion(saved, current)
        return if (state == MobileManagerPendingPromotion.State.LOST) MobileManagerOwed(saved, approved = false) else null
    }

    /** Publishes [promotion]'s role entry after [confirm], only while it still verifies as owed. */
    suspend fun publishManagerPromotion(promotion: MobileManagerPendingPromotion, current: () -> Boolean, confirm: suspend () -> Boolean) {
        val (saved, state) = savedPromotion(current) ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
        if (saved != promotion) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
        when (state) {
            MobileManagerPendingPromotion.State.APPROVED -> promoteManager(promotion.device, null, current, confirm)
            MobileManagerPendingPromotion.State.PROMOTED -> discardManagerPromotion(promotion, current)
            else -> throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
        }
    }

    /** Forgets [promotion] if it is still the one saved; its device requests manager access again. */
    suspend fun discardManagerPromotion(promotion: MobileManagerPendingPromotion, current: () -> Boolean) =
        withList(current, refresh = false) { state, _ -> if (MobileManagerPendingPromotion.saved(state) == promotion) discard(state, promotion) }

    private fun discard(state: JSONObject, promotion: MobileManagerPendingPromotion) {
        require(MobileManagerPendingPromotion.saved(state) == promotion)
        identity.homeCheckpoint(station, state.apply { remove(MobileManagerPendingPromotion.KEY) })
    }

    private fun self() = MobileManagerSelf(identity.deviceId, identity.authPublicKey, identity.encryptionPublicKey)

    /** A promoted device holds the account keys only through a manager's handoff. The caller clears them. */
    private fun promotedAuthority(state: JSONObject): MobileManagerAuthority? =
        if (MobileManagerAuthority.promoted(state)) runCatching { MobileManagerAuthority.saved(state) }.getOrNull() else null

    /** A device restored from the Recovery Kit also holds the keys its Kit opened. The caller clears them. */
    private fun kitAuthority(state: JSONObject): MobileKitAuthority? =
        if (MobileManagerAuthority.restored(state)) runCatching { MobileKitAuthority.saved(state) }.getOrNull() else null

    /**
     * What this promoted or restored device's saved handoff, Kit keys and other held keys allow; null when it holds
     * neither a handoff nor Kit keys. Only the type is for the caller: a ready answer's keys are cleared.
     */
    private fun promotedReadiness(state: JSONObject, log: MembershipLog): MobileManagerReadiness? {
        val handed = promotedAuthority(state)
        val kit = kitAuthority(state)
        val held = heldKeys(state, log)
        try {
            if (handed == null && kit == null) return null
            val list = MobileHandoffList.of(log)
            val all = listOf(handed?.readiness(list, self(), held), kit?.readiness(list, self(), held))
            return MobileManagerReadiness.best(all).also { all.forEach { it?.clear() } }
        } finally { handed?.clear(); kit?.clear(); held.forEach { it.k.fill(0) } }
    }

    private fun managerSetup(state: JSONObject, log: MembershipLog): MobileManagerActivation? {
        if (!MobileManagerAuthority.promoted(state) || !isActiveManager(log)) return null
        return promotedReadiness(state, log)?.let(MobileManagerActivation::of) ?: MobileManagerActivation.WAITING_FOR_HANDOFF
    }

    /** A manager pairs hosts once it holds every key of the newest `k_backup`, which each new host gets a grant of. */
    private fun canPair(state: JSONObject, log: MembershipLog): Boolean {
        if (!isActiveManager(log)) return false
        val backup = log.kBackup() ?: return false
        if (!backup.recoveryKey.raw.contentEquals(log.recoveryKey().raw)) return false
        val held = heldKeys(state, log)
        return try { MobileManagerReadiness.currentKeys(backup.kids, held)?.onEach { it.k.fill(0) } != null }
        finally { held.forEach { it.k.fill(0) } }
    }

    /**
     * Copies of every key of [log]'s newest `k_backup` this phone holds: its ring, the setup's first key, a handoff,
     * its Kit's keys and the keys it joined or was restored with, each checked against its kid. The caller clears them.
     */
    private fun heldKeys(state: JSONObject, log: MembershipLog): List<AccountKey> {
        val listed = log.kBackup()?.kids?.toSet().orEmpty()
        val found = MobileKeyRing.keys(state, log.genesisHash()).toMutableList()
        MobileAccountBackup.firstKey(state)?.let(found::add)
        promotedAuthority(state)?.let { found += it.keys }
        kitAuthority(state)?.let { found += it.keys }
        found += joinedKeys(state)
        found += restoredKeys(state)
        val seen = mutableSetOf<String>()
        val kept = found.filter { key ->
            key.kid in listed && key.k.size == 32 && MobileManagerHandoff.kid(key.k) == key.kid && seen.add(key.kid)
        }
        found.filter { kept.none { held -> held === it } }.forEach { it.k.fill(0) }
        return kept
    }

    private fun restoredKeys(state: JSONObject): List<AccountKey> {
        val rows = state.optJSONArray("restore_keys") ?: return emptyList()
        return (0 until rows.length()).mapNotNull { index ->
            val row = rows.getJSONObject(index)
            runCatching { AccountKey(row.getString("kid"), MobileDeviceEnrollment.bytes(row.getString("key"), 32)) }.getOrNull()
        }
    }

    /** This phone holds no copy of some key the newest `k_backup` lists. */
    private fun lacking(state: JSONObject, log: MembershipLog): Boolean {
        val backup = log.kBackup() ?: return false
        val held = heldKeys(state, log)
        return try { MobileManagerReadiness.currentKeys(backup.kids, held)?.onEach { it.k.fill(0) } == null }
        finally { held.forEach { it.k.fill(0) } }
    }

    /** A rotation is due at [log], or a saved one waits to finish. */
    private fun dueOrPending(state: JSONObject, log: MembershipLog) =
        MobileKeyRotation.due(log, now()) || MobileKeyRing.pending(state, log.genesisHash()) != null

    /** What K rotation v2 wants at the stored list: the Kit's keys ([openKeysWithKit]), and a rotation due or pending. */
    data class KeyWork(val lacking: Boolean, val rotation: Boolean)

    suspend fun keyWork(current: () -> Boolean, refresh: Boolean = false): KeyWork =
        withList(current, refresh = refresh) { state, log ->
            KeyWork(hasSavedKit(state) && lacking(state, log), dueOrPending(state, log))
        }

    /**
     * A phone with its own Recovery Kit (the setup phone, or one restored from it) that lacks a key of the newest
     * `k_backup` (another manager's rotation retired its first key, say) opens it with the Kit at the refreshed list;
     * the ring's keys become the opened ones, a saved rotation left alone. False when there was nothing to open.
     */
    suspend fun openKeysWithKit(current: () -> Boolean): Boolean = withList(current) { state, log ->
        if (!hasSavedKit(state) || !lacking(state, log)) return@withList false
        val backup = requireNotNull(log.kBackup())
        val opened = savedKit(state, log).use { kit -> currentRecoveryKeys(state, log, kit, current) }
        try {
            val keys = requireNotNull(MobileManagerReadiness.currentKeys(backup.kids, opened))
            try {
                MobileKeyRing.install(state, log.genesisHash(), keys)
                identity.homeCheckpoint(station, state)
            } finally { keys.forEach { it.k.fill(0) } }
        } finally { opened.forEach { it.k.fill(0) } }
        true
    }

    /**
     * Changes the account key by rule, with no prompt, when at the refreshed list it is due or a saved rotation waits;
     * or whenever the owner asks, once they [confirm]. The next `k_backup` lists a new random key, then the listed kids
     * up to the newest one in [on], at most 8. The key is saved before anything is signed, so a restart finishes or
     * drops that exact key; a saved rotation is finished whatever the rule says. Once it commits, [markCommitted]
     * (genesis, kid) is on disk before the ring takes exactly the listed keys and the saved rotation is cleared. The
     * new kid, or null when nothing was wanted; the caller then announces it.
     */
    suspend fun rotateKey(on: Set<String>, current: () -> Boolean, confirm: (suspend () -> Boolean)? = null,
        markCommitted: (String, String) -> Unit): String? {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return withList(current) { state, log ->
            val genesis = log.genesisHash()
            val saved = MobileKeyRing.pending(state, genesis) ?: run {
                val backup = log.kBackup()
                if (backup == null || backup.kids.isEmpty()) return@withList null
                if (confirm == null && !dueOrPending(state, log)) return@withList null
                if (!backup.recoveryKey.raw.contentEquals(log.recoveryKey().raw) || lacking(state, log)) {
                    throw MobileKeyRotationError.KeysMissing()
                }
                if (confirm != null) {
                    if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
                    check()
                }
                val key = ByteArray(32).also(SecureRandom()::nextBytes)
                try {
                    val kid = MobileKeyRotation.kid(key)
                    require(kid !in backup.kids)
                    MobileKeyRing.begin(state, genesis, key, MobileKeyRotation.kids(kid, backup.kids, on), backup.kids)
                        .also { identity.homeCheckpoint(station, state) }
                } finally { key.fill(0) }
            }
            fun settle() {
                val listed = log.kBackup()?.kids.orEmpty()
                val held = heldKeys(state, log)
                val current = try { MobileKeyRing.settle(state, genesis, listed, held) } finally { held.forEach { it.k.fill(0) } }
                if (current) markCommitted(genesis, listed.first())
                identity.homeCheckpoint(station, state)
            }
            if (!saved.goesOn(log.kBackup()?.kids.orEmpty())) {
                settle()
                throw MobileKeyRotationError.Superseded()
            }
            val keys = mutableListOf<AccountKey>()
            try {
                val fresh = saved.key
                val kid = MobileKeyRotation.kid(fresh)
                keys += AccountKey(kid, fresh)
                require(saved.kids.firstOrNull() == kid)
                val held = heldKeys(state, log)
                try {
                    for (listed in saved.kids.drop(1)) {
                        val key = held.firstOrNull { it.kid == listed } ?: throw MobileKeyRotationError.KeysMissing()
                        keys += AccountKey(listed, key.k.copyOf())
                    }
                } finally { held.forEach { it.k.fill(0) } }
                val kids = keys.map { it.kid }
                try {
                    MobileAccountBackup.write(saved.value, log, keys, MobileKeyRotation.pruned(saved.replaces, kids), log.recoveryKey(),
                        identity.deviceId, auth, owner, ::now, ::check,
                        sign = { body, signing ->
                            // Another manager's rotation landed first: this one stops.
                            if (signing.kBackup()?.kids.orEmpty() != saved.replaces) throw MobileKeyRotationError.Superseded()
                            identity.rotationBackupSigner(body, signing, kids)
                        }) { identity.homeCheckpoint(station, state.put(MobileKeyRing.PENDING, saved.value)) }
                } catch (failure: Exception) {
                    if (failure is MobileKeyRotationError.Superseded ||
                        (failure as? MobileDeviceIdentityFailure)?.reason == MobileAccountBackup.BACKUP_FAILED) settle()
                    throw failure
                }
                require(log.kBackup()?.kids == kids)
                // The book's marker is on disk before the saved rotation is cleared, so its announcement is never lost.
                markCommitted(genesis, kid)
                MobileKeyRing.install(state, genesis, keys)
                state.remove(MobileKeyRing.PENDING)
                identity.homeCheckpoint(station, state)
                refreshMembership(state, log, ::check)
                kid
            } finally { keys.forEach { it.k.fill(0) } }
        }
    }

    /** Every account key this phone holds for the stored list, by kid, for K rotation v2's custodian. The caller clears them. */
    suspend fun accountKeys(current: () -> Boolean): Map<String, ByteArray> =
        withList(current, refresh = false) { state, log -> heldKeys(state, log).associate { it.kid to it.k } }

    /**
     * This joined device's own manager request, named [name] (see [MobileManagerAccessJournal.update]). Approved at
     * once when the list already names it a manager.
     */
    suspend fun managerAccess(action: MobileManagerAccessAction, name: String, current: () -> Boolean,
        confirm: suspend () -> Boolean): MobileManagerAccessState {
        val requests = auth.managerRequests(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return withList(current, managerRequired = false) { state, log ->
            if (!MobileManagerAuthority.promoted(state)) throw MobileDeviceIdentityFailure("context_changed")
            if (isActiveManager(log)) return@withList MobileManagerAccessState.Approved
            if (!state.optBoolean("joined")) throw MobileDeviceIdentityFailure("context_changed")
            val list = MobileManagerList.of(log)
            val self = self()
            MobileManagerAccessJournal.update(action, list, self, station, requests,
                load = { state.optJSONObject(MobileManagerAccessJournal.KEY) },
                save = { identity.homeCheckpoint(station, state.put(MobileManagerAccessJournal.KEY, it)) },
                now = { now().wallMs.toLong() }, check = ::check, confirm = confirm,
                create = {
                    MobileManagerAccessRequest.create(list, self, station, name, now().wallMs.toLong(), identity::sharedSecret,
                        sign = { identity.signManagerAccessRequest(it, log) })
                }, cancel = { identity.cancelManagerAccess(it.request) })
        }
    }

    /**
     * Offers [target] manager access after [confirm], as the Mac does: one confirmation signs the offer and the device's
     * `set_roles` entry, which is saved and appended only after the device accepts. An earlier offer is settled first;
     * one still open must end before another.
     */
    suspend fun offerManagerAccess(target: String, name: String, current: () -> Boolean,
        confirm: suspend () -> Boolean): MobileManagerOfferProgress {
        val earlier = managerOfferProgress(false, current)
        when (earlier.state) {
            MobileManagerOfferProgress.State.WAITING -> throw MobileDeviceIdentityFailure("offer_pending")
            MobileManagerOfferProgress.State.ADDED -> return earlier
            else -> {}
        }
        if (!MobileManagerReview.validName(name)) throw MobileDeviceIdentityFailure("context_changed")
        sendSaved(current)
        val offers = auth.managerOffers(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        val stamp = now().wallMs
        val (promotion, body) = withList(current) { state, log ->
            MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, MobileManagerOfferMade.KEY)
            // As an approved request promotes: manage comes with control, and nothing is dropped.
            val promotion = MobileManagerPromotion.of(log, identity.deviceId, target)
            promotion.body(log, identity.deviceId, true, stamp)
            promotion to MobileManagerOfferBody(station, log.accountId(), log.genesisHash(), log.head().hash,
                MobileManagerCoding.text(ByteArray(32).also(SecureRandom()::nextBytes)), identity.deviceId, target, name,
                stamp.toLong(), stamp.toLong() + MobileManagerOffer.LIFETIME_MS)
        }
        val confirmed = MobileOwnerConfirmation.confirm(null, ::now, confirm)
        val made = withList(current) { state, log ->
            if (log.head().hash != promotion.head) return@withList null
            MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, MobileManagerOfferMade.KEY)
            if (state.has(MobileManagerOfferMade.KEY)) throw MobileDeviceIdentityFailure("offer_pending")
            val exact = promotion.body(log, identity.deviceId, true, stamp)
            val signed = EntryPublisher().use { publisher ->
                publisher.prepare(log, exact)
                publisher.sign(identity.memberDecisionSigner(promotion, true, stamp, log, exact) {
                    check()
                    val time = now()
                    if (time.wallMs < stamp || !MobileOwnerConfirmation.signable(confirmed, time))
                        throw MobileDeviceIdentityFailure("confirmation_required")
                }, identity.deviceId, null)
            }
            val offer = MobileManagerOfferEnvelope(body, identity.signManagerOffer(body, log))
            MobileManagerOfferMade(offer, signed.entryJson, signed.entryHash, signed.expected.seq.toLong() + 1).also {
                require(it.request == signed)
                // Saved before the PUT: a lost reply is sent again while the offer can still be answered.
                identity.homeCheckpoint(station, state.put(MobileManagerOfferMade.KEY, it.json()))
            }
        } ?: return MobileManagerOfferProgress(MobileManagerOfferProgress.State.CHANGED, target)
        val record = try { offers.create(made.offer) }
        catch (failure: MobileManagerRequestFailure) {
            if (failure.reason == MobileManagerRequestFailure.UNAVAILABLE) throw failure
            withList(current, refresh = false) { state, _ ->
                if (MobileManagerOfferMade.saved(state, identity.deviceId, station) == made)
                    identity.homeCheckpoint(station, state.apply { remove(MobileManagerOfferMade.KEY) })
            }
            if (failure.reason == MobileManagerRequestFailure.CHANGED) return MobileManagerOfferProgress(MobileManagerOfferProgress.State.CHANGED, target)
            throw failure
        }
        if (record.decision != null) return managerOfferProgress(false, current)
        return MobileManagerOfferProgress(MobileManagerOfferProgress.State.WAITING, target, body.expires)
    }

    /**
     * Where this phone's offer stands, finishing an accepted one without a new confirmation. With [withdraw], an open
     * offer is withdrawn; an acceptance that won first still finishes. A device the list now names a manager gets the
     * account keys, as after an approved request.
     */
    suspend fun managerOfferProgress(withdraw: Boolean, current: () -> Boolean): MobileManagerOfferProgress {
        val offers = auth.managerOffers(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        val progress = withList(current) { state, log ->
            fun save(journal: MobileManagerOfferMade?) = identity.homeCheckpoint(station,
                if (journal == null) state.apply { remove(MobileManagerOfferMade.KEY) } else state.put(MobileManagerOfferMade.KEY, journal.json()))
            val made = MobileManagerOfferMade.saved(state, identity.deviceId, station)
                ?: return@withList MobileManagerOfferProgress(MobileManagerOfferProgress.State.NONE)
            if (made.offer.body.genesis != log.genesisHash()) {
                save(null)
                return@withList MobileManagerOfferProgress(MobileManagerOfferProgress.State.NONE)
            }
            MobileManagerOfferMaking.settle(made, MobileManagerList.of(log), offers, identity.deviceId, withdraw, now().wallMs.toLong(),
                cancel = { identity.signManagerOfferWithdrawal(it, log) }, save = ::save,
                append = { journal ->
                    check()
                    // A conflict means another entry took the slot; the refreshed list shows the role didn't land.
                    auth.appendManagerEntry(owner, log.genesisHash(), journal.request)
                    refreshMembership(state, log, ::check)
                    MobileManagerList.of(log)
                })
        }
        val device = progress.device
        if (progress.state != MobileManagerOfferProgress.State.ADDED || device == null) return progress
        val outcome = try { handOffManager(device, current, credentials = ::credentialHanding) }
        catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        // Sent, already at Station, or only another manager can send it: the offer is done. A failed send keeps it, so
        // checking the offer again, also after a restart, finishes it. The app sends the keys by itself.
        if (outcome != null) withList(current, refresh = false) { state, _ ->
            if (MobileManagerOfferMaking.finishes(MobileManagerOfferMade.saved(state, identity.deviceId, station), device))
                identity.homeCheckpoint(station, state.apply { remove(MobileManagerOfferMade.KEY) })
        }
        return when (outcome) {
            MobileHandoffOutcome.SENT, MobileHandoffOutcome.PRESENT -> progress
            MobileHandoffOutcome.NO_KEYS -> progress.copy(notice = "$device is now a manager, but this phone doesn't hold the " +
                "current account keys. They arrive by themselves once Astation is open on another manager.")
            null -> progress.copy(notice = "$device is now a manager, but its account keys weren't sent yet. This phone " +
                "sends them by itself.")
        }
    }

    /** On a phone that doesn't manage: its saved answer to a manager offer, settled, or else the open offer to it. */
    suspend fun managerOffer(current: () -> Boolean): MobileManagerOfferState {
        val offers = auth.managerOffers(owner, current)
        val job = currentCoroutineContext()
        return withList(current, managerRequired = false) { state, log ->
            val list = MobileManagerList.of(log)
            val saved = MobileManagerOfferAnswer.saved(state)
            if (list.isManager(identity.deviceId)) {
                if (saved != null) identity.homeCheckpoint(station, state.apply { remove(MobileManagerOffer.KEY) })
                return@withList MobileManagerOfferState.Manager
            }
            if (saved != null) return@withList settleOfferAnswer(state, saved, offers, list, sent = false)
            offers.open(list, identity.deviceId) {
                job.ensureActive()
                if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
            } ?: MobileManagerOfferState.None
        }
    }

    /**
     * Reads this promoted device's latest handoff, verifies it against the refreshed list and saves it opened. A device
     * restored from the Recovery Kit also opens the current keys with its Kit. [confirm] runs once, before this device
     * first accepts a handoff. An older or invalid handoff leaves the saved one.
     */
    suspend fun activateManager(current: () -> Boolean, confirm: suspend () -> Boolean): MobileManagerActivation {
        val handoffs = auth.managerHandoffs(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return withList(current, managerRequired = false) { state, log ->
            if (!MobileManagerAuthority.promoted(state)) throw MobileDeviceIdentityFailure("context_changed")
            if (!isActiveManager(log)) return@withList MobileManagerActivation.NOT_MANAGER
            val list = MobileHandoffList.of(log)
            var kitFailure: Exception? = null
            if (MobileManagerAuthority.restored(state)) {
                val (kit, failure) = MobileKitAuthority.readKept { readKitAuthority(state, log, current) }
                kitFailure = failure
                try {
                    check()
                    if (kit != null) identity.homeCheckpoint(station, state.put(MobileKitAuthority.KEY, kit.json()))
                } finally { kit?.clear() }
            }
            var handoffFailure: Exception? = null
            val saved = promotedAuthority(state)
            val latest = try {
                val (latest, failure) = MobileKitAuthority.readKept { handoffs.read(log.genesisHash(), identity.deviceId) }
                handoffFailure = failure
                check()
                if (latest != null && latest != saved?.handoff && latest.seq >= (saved?.handoff?.seq ?: 0) &&
                    runCatching { latest.verify(list) }.isSuccess) {
                    if (saved == null) {
                        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
                        check()
                    }
                    // One that doesn't open is kept like a failed read, as one that doesn't verify is passed over.
                    val (authority, unopened) = MobileKitAuthority.readKept { latest.open(list, self(), identity::open) }
                    handoffFailure = unopened
                    if (authority != null) {
                        try { identity.homeCheckpoint(station, state.put(MobileManagerAuthority.KEY, authority.json())) }
                        finally { authority.clear() }
                    }
                }
                latest
            } finally { saved?.clear() }
            // The handoff's failure first, as before the Kit could make the phone ready.
            val readiness = MobileKitAuthority.settle(promotedReadiness(state, log), handoffFailure ?: kitFailure)
                ?: return@withList if (latest == null) MobileManagerActivation.WAITING_FOR_HANDOFF else MobileManagerActivation.STALE_HANDOFF
            MobileManagerActivation.of(readiness)
        }
    }

    /** The current keys this restored phone's Kit opens. The caller clears them. */
    private suspend fun readKitAuthority(state: JSONObject, log: MembershipLog, current: () -> Boolean): MobileKitAuthority {
        if (log.kBackup() == null) return MobileKitAuthority(emptyList())
        return MobileKitAuthority(savedKit(state, log).use { kit -> currentRecoveryKeys(state, log, kit, current) })
    }

    fun isRestoredManager() = identity.homeCheckpoint(station)?.let(MobileManagerAuthority::restored) == true

    /**
     * Every key of [log]'s newest `k_backup`, its first kid first; none without one. Null when this phone doesn't hold
     * them all and has no Recovery Kit to open them, so another manager must hand them off. The caller clears them.
     */
    private suspend fun handoffKeys(state: JSONObject, log: MembershipLog, current: () -> Boolean): List<AccountKey>? {
        val backup = log.kBackup() ?: return emptyList()
        if (!backup.recoveryKey.raw.contentEquals(log.recoveryKey().raw)) return null
        val held = heldKeys(state, log)
        try { MobileManagerReadiness.currentKeys(backup.kids, held)?.let { return it } } finally { held.forEach { it.k.fill(0) } }
        if (!hasSavedKit(state)) return null
        val opened = savedKit(state, log).use { kit -> currentRecoveryKeys(state, log, kit, current) }
        return try { MobileManagerReadiness.currentKeys(backup.kids, opened) } finally { opened.forEach { it.k.fill(0) } }
    }

    private fun joinedKeys(state: JSONObject): List<AccountKey> {
        val rows = state.optJSONArray("keys") ?: return emptyList()
        return (0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            AccountKey(row.getString("kid"), MobileDeviceEnrollment.bytes(row.getString("k"), 32))
        }
    }

    /**
     * Hands [targets] (every other manager when null) the account keys, this phone's custody copies ([handover], read
     * through this open identity) and its credential keys ([credentials]; unset, or a null answer, hands none) at the
     * refreshed head, as [MobileManagerHandoffs] decides.
     */
    private suspend fun handOff(targets: List<String>?, current: () -> Boolean, handover: MobileCustodyHandoverReader?,
        credentials: MobileCredentialKeysReader?): Map<String, MobileHandoffOutcome> {
        val handoffs = auth.managerHandoffs(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return withList(current) { state, log ->
            val list = MobileHandoffList.of(log)
            val genesis = log.genesisHash()
            val handing = credentials?.invoke(log)
            check()
            MobileManagerHandoffs(handoffs, list, identity.deviceId, MobileHandoffMarkers.of(log.kBackup()?.backupHash, handing?.keys),
                contents = { handoffKeys(state, log, current) },
                sign = { identity.signManagerHandoff(it, log) },
                sealed = { MobileHandoffMarkers.sealed(state, genesis, it) },
                record = { target, marker ->
                    MobileHandoffMarkers.record(state, genesis, target, marker)
                    identity.homeCheckpoint(station, state)
                }, handover = { handover?.invoke(log, identity) }, credentials = handing
            ).handOff(targets ?: list.otherManagers(identity.deviceId), ::check)
        }
    }

    /** After an approval: [target], now a manager, gets the account keys unless Station holds a handoff for it. */
    suspend fun handOffManager(target: String, current: () -> Boolean, handover: MobileCustodyHandoverReader? = null,
        credentials: MobileCredentialKeysReader? = null): MobileHandoffOutcome =
        handOff(listOf(target), current, handover, credentials)[target] ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)

    /**
     * Every other manager without a handoff, or with this phone's under an older marker. False when one still lacks the
     * keys, because this phone doesn't hold them all.
     */
    suspend fun fillManagerHandoffs(current: () -> Boolean, handover: MobileCustodyHandoverReader? = null,
        credentials: MobileCredentialKeysReader? = null): Boolean =
        MobileHandoffOutcome.NO_KEYS !in handOff(null, current, handover, credentials).values

    /**
     * The credential keys handed to this phone: what [MobileCredentialCustodian]'s `handedKeys` asks for. One that became
     * a manager later reads its saved handoff. One that keeps none ([MobileManagerAuthority.keepsNoHandoff]) opens the
     * one the Station holds for it now, as the Mac does.
     */
    private suspend fun handedCredentialKeys(log: MembershipLog, current: () -> Boolean): List<MobileCredentialKeySet> {
        val state = requireNotNull(identity.homeCheckpoint(station))
        require(listGenesis(state) == log.genesisHash())
        if (MobileManagerAuthority.keepsNoHandoff(state)) return stationCredentialKeys(MobileHandoffList.of(log), self(),
            { auth.managerHandoffs(owner, current).read(log.genesisHash(), identity.deviceId) }, identity::open)
        val authority = promotedAuthority(state)
        try { return listOfNotNull(authority?.credentials) } finally { authority?.clear() }
    }

    /**
     * This phone's credentials client at [log]'s head, set up as native-remote's RemoteCredentialCustodian is on the Mac:
     * the Station under the owner's sign-in, the keystore in this identity's sealed storage, and the keys other managers
     * handed over. [keysChanged] runs once this phone's own key set changed.
     */
    private fun credentials(log: MembershipLog, current: () -> Boolean, signing: MobileCredentialSigning,
        name: (String) -> String?, keysChanged: (() -> Unit)? = null) =
        MobileCredentialCustodian(log.accountId(), log.genesisHash(), identity.deviceId, identity.deviceId,
            MobileCredentialHTTP(station) { auth.custodyToken(owner) }, identity.credentialKeystore(log.genesisHash()),
            membership = { log }, signing = signing, clock = ::now, listView = { list ->
                MobileCredentialFollow.view(MobileCredentialHostCheck.hosts(list), list.groups()) { group, reposHash ->
                    readGroupRepos(group, reposHash, current)?.keys?.sorted()
                }
            }, handedKeys = { handedCredentialKeys(it, current) }, keysChanged = keysChanged,
            certificates = identity.hostCertificates(log.genesisHash())::all, name = { id -> groupName(log, id) ?: name(id) })

    /** A group's name on [log], or the last one it had there. */
    private fun groupName(log: MembershipLog, id: String): String? = log.group(id)?.name
        ?: log.entries().asReversed().firstNotNullOfOrNull { entry ->
            JSONObject(signedObjectInfo(entry).bodyJcs).optJSONObject("group")?.takeIf { it.opt("id") == id }?.getString("name")
        }

    /** A client that signs nothing. */
    private fun credentials(log: MembershipLog, current: () -> Boolean) =
        credentials(log, current, identity.credentialSigner(log, { false }) { false }, name = { null })

    /**
     * Runs [use] on this phone's credentials client at the refreshed list; the client says itself when this phone isn't
     * a manager. A write's statements are signed after [confirm] shows its summary in the owner's device check, a
     * routine commit's with none while [inFront]. A page's read ([reading]) first offers the Station the certificates
     * of the hosts paired here that it lacks. [name] is a host's name by its id, for the summaries.
     *
     * A phone that keeps a handoff and waits for another manager's credential keys first reads its newer handoff, then
     * [use] runs once more. [activated] runs when this phone is ready after that read, so the app takes what else the
     * handoff carries; it runs inside this operation, so it only starts that work.
     */
    suspend fun <T> withCredentials(current: () -> Boolean, inFront: () -> Boolean, confirm: suspend (String) -> Boolean,
        keysChanged: () -> Unit, reading: Boolean = false, activated: () -> Unit = {}, name: (String) -> String?,
        use: suspend (MobileCredentialCustodian) -> T): T {
        var offer = reading
        suspend fun attempt() = withList(current, managerRequired = false) { state, log ->
            val custodian = credentials(log, current, identity.credentialSigner(log, inFront, confirm), name, keysChanged)
            if (offer) {
                offer = false
                // A change of the owner's whose answer was lost may be on the list by now: the credentials owe it.
                MobileDecisionJournal.saved(state, log, identity.deviceId)
                    ?.takeIf { it.expected != log.head() && follows(log, it) }
                    ?.let { reconcileDecision(state, log, it) }
                identity.hostCertificates(log.genesisHash()).offer(custodian)
            }
            use(custodian)
        }
        // A phone that keeps no handoff has just read the Station's.
        if (identity.homeCheckpoint(station)?.let(MobileManagerAuthority::keepsNoHandoff) != false) return attempt()
        return withNewerHandoff({
            // A first handoff isn't accepted here: the owner confirms its signer where manager access is taken.
            if (activateManager(current) { false } == MobileManagerActivation.READY) activated()
        }) { attempt() }
    }

    /**
     * Runs [use] on the account's memory and vaults ([MobileRowsStore]) at the refreshed list, as this manager. [name] is
     * a host's or device's name, and [seen] the repos the hosts named ([MobileHostRepos.names]). The Station's answers can
     * be large and [use] opens and seals many texts, so it runs off the main thread, where [auth] stays.
     */
    suspend fun <T> withRows(current: () -> Boolean, name: (String) -> String?, seen: Map<String, String>,
        use: suspend (MobileRowsStore) -> T): T =
        withList(current) { state, log ->
            val held = heldKeys(state, log)
            try {
                val kid = keyCurrentKid(log)
                val key = held.firstOrNull { it.kid == kid } ?: throw MobileRowsFailure(MobileRowsFailure.MISSING_KEY)
                val http = MobileRowsHTTP(station, identity.deviceId, log.genesisHash(), identity::signRowsRequest) {
                    withContext(Dispatchers.Main.immediate) { auth.custodyToken(owner) }
                }
                suspend fun labels() = withContext(Dispatchers.Main.immediate) { knownRepos(log, seen, current).values }
                withContext(Dispatchers.Default) { use(MobileRowsStore(http, identity.deviceId, key, held, name, ::labels)) }
            } finally { held.forEach { it.k.fill(0) } }
        }

    /** The repos this account knows, as Git spells them, by key: [seen] and those of every live group on [log]. */
    private suspend fun knownRepos(log: MembershipLog, seen: Map<String, String>, current: () -> Boolean): Map<String, String> =
        log.groups().fold(seen) { known, group ->
            val reposHash = group.reposHash ?: return@fold known
            MobileGroupRepos.merged(known,
                readGroupRepos(group.id, reposHash, current) ?: throw MobileGroupReposFailure("refused", 404))
        }

    /** [MobileKeyController.Environment.resealRows], at the refreshed list. [seen] is [withRows]'s. */
    suspend fun resealRows(kids: List<String>, delete: Int, seen: Map<String, String>, current: () -> Boolean): Int =
        withRows(current, { null }, seen) { it.reseal(kids, delete) }

    /**
     * This phone's credential keys at [log]'s head, for a handoff it seals ([MobileCredentialKeysReader]). Nothing is
     * signed. The handoff round that asks checks its own context.
     */
    suspend fun credentialHanding(log: MembershipLog): MobileCredentialHanding? = credentials(log, current = { true }).handing()

    /**
     * A promoted custodian's side of the bridge: [take] reads the copies its saved handoff handed on (with the handing
     * manager; none when there are none). The keys of the floors it reports bridged stay in this checkpoint until a copy
     * of its own replaces them; the copies then leave the saved handoff, unless a list behind them asks for them again.
     */
    fun takeCustodyBridge(log: MembershipLog, take: (String?, List<MobileCustodyBridge>) -> MobileCustodyReceipt): MobileCustodyReceipt {
        val state = requireNotNull(identity.homeCheckpoint(station))
        require(listGenesis(state) == log.genesisHash())
        val authority = promotedAuthority(state)
        try {
            val custody = authority?.custody.orEmpty()
            val receipt = take(authority?.handoff?.signer?.takeIf { custody.isNotEmpty() }, custody)
            var changed = MobileCustodyBridgeKeys.update(state, receipt.kept, receipt.bridged)
            if (authority != null && custody.isNotEmpty() && !receipt.retake) {
                state.put(MobileManagerAuthority.KEY, authority.withoutCustody().json())
                changed = true
            }
            if (changed) identity.homeCheckpoint(station, state)
            return receipt
        } finally { authority?.clear() }
    }

    /**
     * Accepts [review] after [confirm], the owner's device credential, or declines it. The signed answer is saved before
     * it is sent; [now] is Station's clock when the owner answered.
     */
    suspend fun answerManagerOffer(review: MobileManagerOfferReview, accept: Boolean, now: Long, current: () -> Boolean,
        confirm: suspend () -> Boolean): MobileManagerOfferState {
        if (review.device != identity.deviceId) throw MobileDeviceIdentityFailure("context_changed")
        val offers = auth.managerOffers(owner, current)
        val started = SystemClock.elapsedRealtime()
        fun stationNow() = now + SystemClock.elapsedRealtime() - started
        withList(current, managerRequired = false) { state, log ->
            val saved = MobileManagerOfferAnswer.saved(state)
            if (saved != null && saved.offer != review.envelope) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
            if (saved == null) review.prepare(accept, station, MobileManagerList.of(log), stationNow())
        }
        if (accept && !confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        return withList(current, managerRequired = false) { state, log ->
            val list = MobileManagerList.of(log)
            val saved = MobileManagerOfferAnswer.saved(state)
            // An answer already saved for this offer is sent again with the same bytes, never signed twice.
            if (saved != null) {
                if (saved.offer != review.envelope) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
                return@withList settleOfferAnswer(state, saved, offers, list, sent = false)
            }
            val draft = review.prepare(accept, station, list, stationNow())
            val answer = MobileManagerOfferAnswer(review.envelope, draft.signed(identity.signManagerOfferAnswer(draft, log), list))
            identity.homeCheckpoint(station, state.put(MobileManagerOffer.KEY, answer.json()))
            settleOfferAnswer(state, answer, offers, list, sent = true)
        }
    }

    /** Sends or reads back [saved] and judges it. Only an accepted answer stays saved, until the role arrives. */
    private suspend fun settleOfferAnswer(state: JSONObject, saved: MobileManagerOfferAnswer, offers: MobileManagerOfferStation,
        list: MobileManagerList, sent: Boolean): MobileManagerOfferState {
        val body = saved.offer.body
        var closed: String? = null
        val record = try {
            val read = if (sent) offers.send(saved) else offers.record(body.genesis, body.id)
            if (!sent && read.decision == null && read.offer == saved.offer) offers.send(saved) else read
        } catch (failure: MobileManagerRequestFailure) {
            if (failure.reason !in setOf(MobileManagerRequestFailure.NOT_FOUND, MobileManagerRequestFailure.EXPIRED,
                    MobileManagerRequestFailure.CHANGED)) throw failure
            closed = failure.reason
            null
        }
        val judged = MobileManagerOfferState.judge(saved, record, closed, list, identity.deviceId)
        if (judged !is MobileManagerOfferState.Accepted) identity.homeCheckpoint(station, state.apply { remove(MobileManagerOffer.KEY) })
        return judged
    }

    /** The custodian's list, stored or refreshed from the Station. The caller owns the snapshot. */
    suspend fun custodyMembership(refresh: Boolean, current: () -> Boolean): MembershipLog =
        withList(current, managerRequired = false, refresh = refresh) { _, log -> log.snapshot() }

    /** Deny and Revoke: `remove_host` at [generation], after its own confirmation. True once the list no longer
     * holds the host; false when it was paired again. */
    suspend fun revokeHost(host: String, generation: ULong, current: () -> Boolean, credentials: MobileCredentialFollow,
        confirm: suspend () -> Boolean): Boolean {
        val landed = mutableListOf<AppendRequest>()
        val listed = withList(current) { state, log ->
            val listed = log.host(host)?.hostTrustGen?.let { MobileHostRemoval(log.genesisHash(), log.head().hash, host, it.toLong()) }
            // Gone by this phone's own entry whose answer was lost: the credentials still follow it.
            if (listed == null) MobileDecisionJournal.saved(state, log, identity.deviceId)
                ?.takeIf { it.expected != log.head() && reconcileDecision(state, log, it) }?.let { landed += it }
            listed
        }
        if (listed == null) {
            follow(landed, credentials, current)
            return true
        }
        if (listed.trust.toULong() != generation) return false
        decideMembership(listed, true, current, credentials = credentials, confirm = confirm)
        return withList(current, refresh = false) { _, log -> log.host(host) == null }
    }

    /** A Deny and Revoke removal a failure left signed and saved, with the host's generation. */
    suspend fun pendingHostRemoval(current: () -> Boolean): Pair<String, ULong>? = withList(current, refresh = false) { state, log ->
        val saved = MobileDecisionJournal.saved(state, log, identity.deviceId)
        val body = saved?.takeIf { it.expected == log.head() }?.let { JSONObject(signedObjectInfo(it.entryJson).bodyJcs) }
        val host = body?.takeIf { it.opt("action") == "remove_host" }?.getString("host_id")
        host?.let { log.host(it)?.hostTrustGen?.let { generation -> it to generation } }
    }

    /** The owner gave up on a signed `remove_host`. */
    suspend fun cancelHostRemoval(host: String, current: () -> Boolean) = withList(current, refresh = false) { state, log ->
        val saved = MobileDecisionJournal.saved(state, log, identity.deviceId) ?: return@withList
        val body = JSONObject(signedObjectInfo(saved.entryJson).bodyJcs)
        if (body.opt("action") != "remove_host" || body.opt("host_id") != host) throw MobileDeviceIdentityFailure("decision_pending")
        state.remove("recovery_decision")
        identity.homeCheckpoint(station, state)
    }

    /**
     * The owner's AEK1 encryption recovery key for [kid], only while it is the newest `k_backup`'s first kid and this
     * phone holds its key, after [confirm].
     */
    suspend fun encryptionRecoveryKey(genesis: String, kid: String, current: () -> Boolean, confirm: suspend () -> Boolean): String {
        fun checkKey(state: JSONObject, log: MembershipLog) {
            require(log.genesisHash() == genesis && keyCurrentKid(log) == kid)
            val held = heldKeys(state, log)
            try { require(held.any { it.kid == kid }) } finally { held.forEach { it.k.fill(0) } }
        }
        val head = withList(current) { state, log -> checkKey(state, log); log.head() }
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        return withList(current) { state, log ->
            checkKey(state, log)
            require(log.head() == head)
            val held = heldKeys(state, log)
            try { MobileKeyRotation.recoveryKeyText(kid, held.single { it.kid == kid }.k) } finally { held.forEach { it.k.fill(0) } }
        }
    }

    private fun checkpoint() = requireNotNull(identity.homeCheckpoint(station))

    /** The device check at [log]'s head: its current hosts and every other active native member with its auth key. */
    private fun deviceCheck(log: MembershipLog) = MobileDeviceCheck(log.genesisHash(), identity.deviceId, hosts(log),
        log.members().filter { it.kind == "native" && it.status == MemberStatusKind.ACTIVE && it.deviceId != identity.deviceId }
            .associate { it.deviceId to MobileManagerCoding.hex(it.authKey.raw) })

    /** Saves what verifiers of [log]'s list last said, by slot, when that changes what this phone remembers. */
    private fun rememberAnswers(log: MembershipLog, answers: Map<String, VerifierInventory?>) {
        val state = checkpoint()
        require(listGenesis(state) == log.genesisHash())
        val check = deviceCheck(log)
        if (answers.map { (slot, answer) -> check.remember(state, slot, answer) }.any { it }) identity.homeCheckpoint(station, state)
    }

    /** What [host]'s verified welcome says of its verifier: its newest answer, also when it says nothing. */
    private fun hostAnswer(host: String, info: WelcomeInfo) =
        mapOf(MobileDeviceCheck.hostSlot(host, info.hostTrustGen.toLong()) to info.verifier.takeIf { info.revision == 9uL })

    /** Remembers [host]'s answer from a welcome a channel outside a device check got. */
    suspend fun rememberHost(host: String, info: WelcomeInfo, current: () -> Boolean) =
        withList(current, managerRequired = false, refresh = false) { _, log -> rememberAnswers(log, hostAnswer(host, info)) }

    /** A Station request of the device check: one it refuses, or answers with what doesn't read, is the Station not answering. */
    private suspend fun <T> fromStation(request: suspend () -> T): T = try { request() } catch (failure: Exception) {
        if (failure is kotlinx.coroutines.CancellationException || failure is MobileDeviceIdentityFailure ||
            failure is MobileDeviceCheckBlocked || (failure is MobileLoginFailure && failure.code != "unavailable")) throw failure
        throw MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.STATION)
    }

    /** One round ([MobileDeviceCheck.ask]) for [asked] at [log]'s head, with the core's challenges and its check of every report. */
    private suspend fun askDevices(check: MobileDeviceCheck, log: MembershipLog, asked: List<String>, current: () -> Boolean) = fromStation {
        check.ask(asked, log.head(), ::now,
            post = { path, body -> auth.verifierRequest(owner, log.genesisHash(), path, body, current) },
            mint = { member, at ->
                verifierReportChallenge("member:$member", MobileDeviceCheck.SLOT, station, 1uL, at, at + MobileDeviceCheck.LEASE_MS)
            },
            verify = { report, challenge, at ->
                verifyVerifierReport(log, canonicalJson(report).also { require(it.toByteArray().size <= 16_384) }, challenge, at)
            })
    }

    /**
     * The background round: the other member devices this phone remembers no answer of, at the stored list; null when
     * there are none. The answer runs the round without this identity, so the caller runs it outside the identity lock
     * and gives what it heard to [rememberDevices].
     */
    suspend fun deviceRound(current: () -> Boolean): (suspend () -> MobileDeviceCheck.Heard)? =
        withList(current, refresh = false) { state, log ->
            val check = deviceCheck(log)
            val asked = check.asking(state)
            if (asked.isEmpty()) return@withList null
            val list = log.snapshot()
            suspend { list.use { askDevices(check, it, asked, current) } }
        }

    /** Remembers what a background round heard, for the devices the stored list still names with the same key. */
    suspend fun rememberDevices(heard: MobileDeviceCheck.Heard, current: () -> Boolean) =
        withList(current, refresh = false) { _, log -> rememberAnswers(log, heard.answers) }

    /** The Station's own answer for this save, with the monotonic time it runs out at. */
    private suspend fun stationLease(check: MobileDeviceCheck, log: MembershipLog, required: VerifierRequirement,
        current: () -> Boolean): Long {
        val asked = now().monoMs.toLong()
        val reply = fromStation { auth.verifierRequest(owner, log.genesisHash(), "verifiers", null, current) }
        return check.stationLease(reply, station, log.accountId(), log.head(), required, asked)
    }

    /**
     * The device check before the owner confirms an entry that waits for it: the hosts' remembered answers, a round for
     * the member devices with none that confirms, then the Station's own answer. The first verifier that blocks is
     * thrown as a [MobileDeviceCheckBlocked]. Answers when the Station's answer runs out.
     */
    private suspend fun checkDevices(check: MobileDeviceCheck, log: MembershipLog, required: VerifierRequirement,
        current: () -> Boolean): Long {
        check.hostBlocker(checkpoint(), required)?.let { throw it }
        val asked = check.asking(checkpoint(), required)
        val heard = if (asked.isEmpty()) null else askDevices(check, log, asked, current)
        if (heard != null) rememberAnswers(log, heard.answers)
        check.deviceBlocker(checkpoint(), required, verifierInventory(), heard?.copies.orEmpty())?.let { throw it }
        return stationLease(check, log, required, current)
    }

    /** The device check as an entry is signed: every host and device confirms from what [state] remembers, inside the Station's [lease]. */
    private fun requireDevices(state: JSONObject, log: MembershipLog, required: VerifierRequirement, lease: Long) {
        val check = deviceCheck(log)
        (check.hostBlocker(state, required) ?: check.deviceBlocker(state, required, verifierInventory()))?.let { throw it }
        if (now().monoMs.toLong() >= lease) throw MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.STATION)
    }

    private suspend fun <T> withHostVerifierLinks(log: MembershipLog, current: () -> Boolean, confirm: suspend () -> Boolean,
        targets: Map<String, Long> = hosts(log), use: suspend (MobileHostVerifierInspection.Links) -> T): T {
        if (targets.isEmpty()) return use(MobileHostVerifierInspection.Links(emptyMap(), identity.deviceId, current))
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val approvedAt = SystemClock.elapsedRealtime()
        suspend fun refresh() {
            withList(current) { _, latest ->
                require(latest.accountId() == log.accountId() && latest.genesisHash() == log.genesisHash() && latest.head() == log.head())
            }
        }
        refresh()
        fun approved() = current() && SystemClock.elapsedRealtime() - approvedAt in 0 until 300_000
        val signer = identity.channelSigner(SystemClock::elapsedRealtime, current, ::approved)
        return try {
            MobileHostVerifierInspection.withLinks(targets, log, identity.deviceId, current, ::refresh,
                open = { host -> auth.memberRelay(owner, log.genesisHash(), host) },
                welcomed = { host, info -> rememberAnswers(log, hostAnswer(host, info)) },
                sign = { request -> check(approved()); signer.sign(request, current) },
                use = use)
        } finally { signer.invalidate() }
    }

    private fun groupList(log: MembershipLog): MobileGroupList {
        // The list answers no key for a host verified again since its last one.
        return MobileGroupList(log.head().hash, log.groups(), hosts(log).keys.filter { log.hostEncKey(it) != null }.toSet())
    }

    private fun groupRepos() = MobileGroupRepos(station, { auth.custodyToken(owner) })

    /** Opened documents by group and digest, for this operation: a digest never names another text. */
    private val openedRepos = mutableMapOf<Pair<String, String>, Map<String, String>>()

    private suspend fun readGroupRepos(group: String, reposHash: String, current: () -> Boolean): Map<String, String>? =
        openedRepos[group to reposHash] ?: withList(current, managerRequired = false, refresh = false) { state, log ->
            val held = heldKeys(state, log)
            try { groupRepos().read(group, reposHash, held, log.genesisHash(), identity.deviceId) }
            finally { held.forEach { it.k.fill(0) } }
        }?.also { openedRepos[group to reposHash] = it }

    /** [MobileKeyController.Environment.resealGroups], at the refreshed list. */
    suspend fun resealGroups(kid: String, current: () -> Boolean) = withList(current) { state, log ->
        require(keyCurrentKid(log) == kid)
        val held = heldKeys(state, log)
        try {
            val key = held.firstOrNull { it.kid == kid } ?: throw MobileGroupReposFailure("missing_key", kid = kid)
            groupRepos().resealAll(log.groups(), held, key, log.genesisHash(), identity.deviceId, System::currentTimeMillis,
                identity::signRowsRequest)
        } finally { held.forEach { it.k.fill(0) } }
    }

    /**
     * `accountGroups`: the groups on the refreshed device list, as the Groups page reads them. Any active device
     * reads them. The repos the hosts named ([seen]) are for a manager, who can add them to a group.
     */
    suspend fun accountGroups(seen: Map<String, String>, current: () -> Boolean): Map<String, Any> {
        val (list, manages) = withList(current, managerRequired = false) { _, log -> groupList(log) to isActiveManager(log) }
        return MobileGroupsPage.read(list, manages, if (manages) seen else emptyMap()) { group, reposHash ->
            readGroupRepos(group, reposHash, current)
        }
    }

    /**
     * `setAccountGroup` ([MobileGroupSaving]) of the page's [group], read at the list head [revision]. [confirm]
     * shows the owner what changes; one answer covers the entries signed while [MobileOwnerConfirmation.covers] holds.
     * It is asked before this phone connects to the hosts whose messaging key it needs, and `group_set` goes through
     * the device check of [decideMembership], which asks [confirmConnections] only before it connects to a host it
     * remembers no answer of. [credentials] follow it.
     */
    suspend fun setGroup(group: MobileAccountGroup, revision: String, current: () -> Boolean,
        confirmConnections: suspend () -> Boolean, credentials: MobileCredentialFollow, confirm: suspend () -> Boolean) {
        val sent = sendSaved(current)
        var confirmed: HostClock? = null
        suspend fun asked() = confirm().also { if (it) confirmed = now() }
        val signed = MobileGroupSaving(
            list = { withList(current) { _, log -> groupList(log) } },
            askKeys = { lacking ->
                withList(current) { _, log ->
                    val targets = hosts(log).filterKeys { it in lacking }
                    require(targets.size == lacking.size)
                    withHostVerifierLinks(log, current, ::asked, targets) { links -> lacking.map { links.messagingKey(it, log) } }
                }
            },
            setKey = { key ->
                val review = withList(current) { _, log -> MobileHostKeyReview(log.genesisHash(), log.head().hash, key) }
                decideMembership(review, true, current, reusing = confirmed, credentials = credentials, confirm = ::asked)
            },
            readRepos = { id, reposHash -> readGroupRepos(id, reposHash, current) },
            saveRepos = { id, repos ->
                withList(current, refresh = false) { state, log ->
                    val held = heldKeys(state, log)
                    try {
                        val kid = keyCurrentKid(log)
                        val key = held.firstOrNull { it.kid == kid } ?: throw MobileGroupReposFailure("missing_key", kid = kid)
                        groupRepos().save(id, repos, key, log.genesisHash(), identity.deviceId, System.currentTimeMillis(),
                            identity::signRowsRequest)
                    } finally { held.forEach { it.k.fill(0) } }
                }
            },
            setGroup = { info ->
                val review = withList(current) { _, log -> MobileGroupSet(log.genesisHash(), log.head().hash, info) }
                decideMembership(review, true, current, confirmConnections, reusing = confirmed, credentials = credentials,
                    confirm = ::asked)
            },
        ).save(group, headAfter(sent, revision))
        if (!signed) follow(sent, credentials, current)
    }

    /**
     * `removeAccountGroup` ([MobileGroupRemoving]) of [group], read at the list head [revision]. [confirm] shows
     * the owner what is deleted, before anything changes; it is asked again when its answer no longer covers the
     * `group_remove` ([MobileOwnerConfirmation.covers]), which is signed as [setGroup]'s entry is.
     */
    suspend fun removeGroup(group: String, revision: String, moveToGlobal: Boolean, current: () -> Boolean,
        confirmConnections: suspend () -> Boolean, credentials: MobileCredentialFollow, confirm: suspend () -> Boolean) {
        fun own(entry: JSONObject) = entry.opt("action") == "group_remove" && entry.opt("group_id") == group
        // Its own entry waits for the memory to be moved. On the list already, only its answer was lost.
        val sent = sendSaved(current) { _, entry -> own(entry) }
        if (sent.any { own(fields(it)) }) return follow(sent, credentials, current)
        var confirmed: HostClock? = null
        suspend fun asked() = confirm().also { if (it) confirmed = now() }
        MobileGroupRemoving(
            list = { withList(current) { _, log -> groupList(log) } },
            confirm = ::asked,
            moveToGlobal = { id -> withRows(current, name = { null }, seen = emptyMap()) { it.moveToGlobal(id) } },
            removeGroup = { id ->
                val review = withList(current) { _, log -> MobileGroupRemoval(log.genesisHash(), log.head().hash, id) }
                decideMembership(review, true, current, confirmConnections, reusing = confirmed, credentials = credentials,
                    confirm = ::asked)
            },
        ).remove(group, headAfter(sent, revision), keep = moveToGlobal)
    }

    suspend fun checkVerifierHead(run: MobileVerifierCheck, current: () -> Boolean) {
        withList(current, managerRequired = false, refresh = false) { _, log -> run.requireHead(log) }
    }

    /** The caller owns this verified snapshot after the identity file lock is released. */
    suspend fun verifierMembership(current: () -> Boolean): MembershipLog =
        withList(current, managerRequired = false) { _, log -> log.snapshot() }

    suspend fun agentMembership(host: String, trust: Long, current: () -> Boolean): MembershipLog = withList(current, managerRequired = false) { _, log ->
        require(isActiveDevice(log) && "view" in requireNotNull(log.member(identity.deviceId)).roles && trust >= 0 &&
            log.host(host)?.hostTrustGen == trust.toULong())
        MembershipLog.fromStored(log.accountId(), log.genesisHash(), log.storedJson(), now())
    }

    private fun hostSession(state: JSONObject, host: String, sessionID: String): JSONObject? {
        val session = state.optJSONObject("host_sessions")?.optJSONObject(host) ?: return null
        val time = System.currentTimeMillis()
        val used = session.getLong("last_used")
        return session.takeIf { it.get("session") == sessionID && used in 0..time && time - used < 7L * 24 * 60 * 60 * 1000 }
    }

    suspend fun stationRoute(host: String, sessionID: String, current: () -> Boolean,
        use: (MobileStationRoute.Scope, String) -> Unit) =
        withList(current, refresh = false) { state, log ->
            val pin = MobileHostPins.verifiedPin(host, state, log) ?: return@withList
            val session = hostSession(state, host, sessionID) ?: return@withList
            use(MobileStationRoute.Scope(station, identity.deviceId, host, sessionID, log.accountId(), log.genesisHash(),
                pin.getLong("generation")), session.getString("token"))
        }

    suspend fun authenticateHost(host: String, sessionID: String, challenge: String, proof: String, current: () -> Boolean): Boolean =
        withList(current) { state, log ->
            if (MobileHostPins.verifiedPin(host, state, log) == null) return@withList false
            val session = hostSession(state, host, sessionID) ?: return@withList false
            if (!MobileDeviceEnrollment.hash(challenge) || !Regex("[0-9a-fA-F]{64}").matches(proof)) return@withList false
            val message = listOf("astation-auth-v2", challenge, identity.deviceId, host, sessionID).joinToString("\n")
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(session.getString("token").toByteArray(), "HmacSHA256"))
            val supplied = proof.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            if (!MessageDigest.isEqual(mac.doFinal(message.toByteArray()), supplied)) return@withList false
            session.put("last_used", System.currentTimeMillis())
            identity.homeCheckpoint(station, state)
            true
        }

    suspend fun verification(commit: String, host: String, roomAccount: String, current: () -> Boolean) =
        withList(current) { state, log ->
            require(roomAccount == log.accountId() && canPair(state, log))
            MobileHostVerification(commit, host, roomAccount, log.genesisHash(), identity.authPublicKey,
                identity.encryptionPublicKey, log.recoveryKey().raw)
        }

    /**
     * Publishes the host's `add_host` after the safety-code comparison, then signs `deviceVerified` with
     * [keyItems]' K rotation v2 grants (and `on`, for a one-kid list) at the committed list.
     */
    suspend fun completeHost(host: String, review: MobileHostVerification.Reveal, keyItems: MobileKeyItems, current: () -> Boolean,
        credentials: MobileCredentialFollow, compare: suspend (String, Boolean) -> Boolean): JSONObject {
        sendSaved(current)
        val (reviewedHead, listed, body) = withList(current) { state, log ->
            val listed = keyListedKids(log)
            val head = log.head()
            val action = review.addHost()
            val target = action.getJSONObject("host")
            require(target.get("host_id") == host)
            val prior = log.host(host)
            if (prior != null && prior.hostTrustGen >= target.getLong("host_trust_gen").toULong()) {
                review.requirePublishedHost(log.entries(), identity.deviceId)
                return@withList Triple(head, listed, null)
            }
            val saved = state.optJSONObject("host_publication")
            // An unsigned draft can be replaced. An uncertain signed append retains its exact bytes.
            val pending = saved?.takeIf { it.getString("head") == head.hash }?.let {
                EntryPublisher.resume(it.getString("prepared")).use { publisher -> publisher.outstanding() }
            }
            val draft = pending?.let { signedObjectInfo(it.entryJson).bodyJcs }
                ?: log.draftEntry(identity.deviceId, now().wallMs, action.toString())
            review.requireHostEntry(JSONObject(draft), identity.deviceId)
            Triple(head, listed, draft)
        }
        if (!compare(review.safetyCode(), listed.isNotEmpty())) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmed = SystemClock.elapsedRealtime()
        credentials.confirmed(now())
        fun authorized() = current() && SystemClock.elapsedRealtime() - confirmed in 0 until 30_000
        withList(::authorized) { state, log ->
            require(log.head() == reviewedHead && keyListedKids(log) == listed)
            if (body == null) return@withList
            val saved = state.optJSONObject("host_publication")
            val resume = saved != null && saved.getString("head") == reviewedHead.hash && saved.getString("body") == body
            val publisher = if (resume) EntryPublisher.resume(saved.getString("prepared")) else EntryPublisher()
            publisher.use {
                fun persist() {
                    val journal = JSONObject().put("body", body).put("head", reviewedHead.hash)
                        .put("prepared", requireNotNull(publisher.preparedJson()))
                    identity.homeCheckpoint(station, state.put("host_publication", journal))
                }
                if (!resume) { publisher.prepare(log, body); persist() }
                require(authorized())
                MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, "host_publication")
                val entry = publisher.outstanding() ?: publisher.sign(identity.hostEntrySigner(review, body), identity.deviceId, null).also { persist() }
                require(entry.expected == reviewedHead && signedObjectInfo(entry.entryJson).bodyJcs == body && authorized())
                auth.appendManagerEntry(owner, log.genesisHash(), entry)
                // Refresh below also recovers a previously accepted identical append.
            }
        }
        return withList(::authorized) { state, log ->
            require(keyListedKids(log) == listed && authorized())
            val epoch = state.optLong("host_epoch", 0) + 1
            require(epoch in 1 until Long.MAX_VALUE)
            val held = heldKeys(state, log)
            val (keyState, grants) = try { keyItems(log, review.keyHost, held.associate { it.kid to it.k }, identity.keySigner()) }
                finally { held.forEach { it.k.fill(0) } }
            // Every new host gets a grant of the current key; a pairing without one would leave it unable to read.
            require(listed.isEmpty() || grants.isNotEmpty())
            val certificate = identity.hostCertificate(review, log, epoch, keyState, grants)
            val pins = state.optJSONObject("host_pins") ?: JSONObject()
            state.put("host_pins", pins.put(host, review.pin())).put("host_epoch", epoch)
            state.remove("host_publication")
            require(authorized())
            identity.homeCheckpoint(station, state)
            // Kept for the host's credentials; the pairing stands without it.
            runCatching { identity.hostCertificates(log.genesisHash()).keep(host, review.credentialCertificate(certificate)) }
            certificate
        }
    }

    fun markKitSaved() {
        val state = requireNotNull(identity.homeCheckpoint(station))
        require(auth.subject == owner && state.getBoolean("committed") && state.getString("membership") == reviewedMembership)
        identity.homeCheckpoint(station, state.put("kit_saved", true))
        reviewedMembership = null
    }

    suspend fun applicant(current: () -> Boolean): MobileDeviceApplicant {
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        return MobileDeviceApplicant(identity, auth.config.issuer, owner, station, auth.enrollmentTransport(owner, current),
            { genesis, after -> auth.managerEntries(owner, genesis, after) }, ::now, ::check)
    }

    companion object {
        /** The genesis of the device list a home checkpoint holds, or null before it holds one. */
        internal fun listGenesis(state: JSONObject): String? = when {
            state.optBoolean("joined") -> state.optString("genesis").takeIf(MobileDeviceEnrollment::hash)
            state.has("entry") -> signedObjectInfo(state.getString("entry")).entryHash
            else -> null
        }

        /**
         * The credential keys in the handoff [read] answers, sealed to [self]. One that doesn't verify or open gives
         * none, so the phone goes on waiting.
         */
        internal suspend fun stationCredentialKeys(list: MobileHandoffList, self: MobileManagerSelf,
            read: suspend () -> MobileManagerHandoff?, decrypt: (ByteArray, ByteArray, ByteArray, ByteArray) -> ByteArray,
            core: MobileCredentialCore = MobileCredentialCore()): List<MobileCredentialKeySet> {
            val handoff = read() ?: return emptyList()
            return listOfNotNull(runCatching { handoff.credentials(list, self, decrypt, core) }.getOrNull())
        }

        /**
         * One read or save of the Credentials page. When [work] says this phone waits for another manager's credential
         * keys, [readHandoff] reads the handoff the Station holds for it now, and [work] runs once more. A handoff that
         * isn't read or taken leaves the phone waiting.
         */
        internal suspend fun <T> withNewerHandoff(readHandoff: suspend () -> Unit, work: suspend () -> T): T =
            try { work() } catch (waiting: MobileCredentialFailure) {
                if (waiting.reason != MobileCredentialFailure.WAITING_FOR_KEYS) throw waiting
                try { readHandoff() } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (_: Exception) {}
                work()
            }
    }
}

/** K rotation v2's items for a new host at the committed list, from the keys and routine signer the caller holds. */
internal typealias MobileKeyItems = (MembershipLog, KeyHost, Map<String, ByteArray>, MobileKeySigner) ->
    Pair<KeySignedState?, List<KeyGrantWire>>

/** This phone's own member row: active with its exact keys, or removed with its auth key. */
internal object MobileMemberStatus {
    fun active(member: MemberInfo?, auth: ByteArray, encryption: ByteArray): Boolean =
        member != null && member.status == MemberStatusKind.ACTIVE && member.kind == "native" &&
            member.authKey.raw.contentEquals(auth) && member.encKey?.raw?.contentEquals(encryption) == true

    fun removed(member: MemberInfo?, auth: ByteArray): Boolean =
        member != null && member.status == MemberStatusKind.REMOVED && member.kind == "native" && member.authKey.raw.contentEquals(auth)
}

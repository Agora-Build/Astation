package build.agora.astation_mobile

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.HostSenderStateInfo
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.AppendRequest
import uniffi.atem_client_ffi.membershipRequiredVersion
import uniffi.atem_client_ffi.BindingAction
import uniffi.atem_client_ffi.EntryPublisher
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.signedObjectInfo

internal class MobileHomeManager(context: Context, private val auth: MobileAccountAuth,
    private val owner: String, private val identity: MobileDeviceIdentity) {
    private val station = auth.config.station
    private val enrollmentTestStation = context.getString(R.string.astation_enrollment_test_station)
    private var reviewedMembership: String? = null
    private val boot = Settings.Global.getString(context.contentResolver, Settings.Global.BOOT_COUNT)
        ?.let { "boot-$it" } ?: UUID.randomUUID().toString()
    private fun now() = HostClock(System.currentTimeMillis().toULong(), SystemClock.elapsedRealtime().toULong(), boot)

    suspend fun prepare(current: () -> Boolean, confirm: suspend () -> Boolean, confirmBackup: suspend () -> Boolean): String {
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
        val account = auth.registerManager(identity, owner, Build.MODEL, current, requireInitialEncryptionOff = requiresInitialOff)
        check()
        val state = identity.firstManagerGenesis(station, account, ::now, current, confirm)
        check()
        val entry = state.getString("entry")
        val genesis = requireNotNull(signedObjectInfo(entry).entryHash)
        val log = if (state.has("membership")) MembershipLog.fromStored(account, genesis, state.getString("membership"), now())
            else MembershipLog.verify(account, genesis, listOf(entry), now())
        return log.use {
            if (!state.getBoolean("committed")) {
                val reply = auth.managerEntries(owner, genesis, 0u, entry)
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
                    MobileAccountBackup.prepare(state, log, kit, identity, auth, owner, ::now, ::check, confirmBackup)
                    refreshMembership(state, log, ::check)
                    requireManager(log)
                    require(MobileAccountBackup.matchesKey(state, log))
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

    data class Directory(val hosts: Map<String, Long>, val genesis: String, val head: String, val canPair: Boolean,
        val homeHosts: Set<String>, val encryptionMode: String?, val recoveryRequests: List<MobileRecoveryRequest>,
        val canInvite: Boolean, val managesList: Boolean, val trustedDevices: List<MobileTrustedDevice>, val localDevice: String,
        val recentChats: List<MobileRecentChat>, val canExportKit: Boolean, val managerRequestAvailable: Boolean,
        val managerRequestApproved: Boolean, val managerSetup: MobileManagerActivation?, val managerOffers: Boolean,
        val managerOfferMade: MobileManagerOfferMade?, val managerOfferReceived: Boolean?)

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
        if (!auth.hasIntegrationAccess) return mapOf("needsConsent" to true)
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
                            "sessions" to grant.scope.sessions.orEmpty(), "projects" to grant.scope.projects.orEmpty(),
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
        require(auth.hasIntegrationAccess)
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
        current: () -> Boolean, confirmConnections: suspend () -> Boolean, reviewParticipants: suspend (String) -> Boolean,
        confirm: suspend (String) -> Boolean) {
        val (approval, needsAppend) = withList(current) { state, log ->
            val saved = MobileIntegrationApproval.saved(state)
            val approval = requireNotNull(saved ?: reviewed)
            if (approval.choice.change == MobileIntegrationChange.enrollSDK && station != enrollmentTestStation)
                throw MobileDeviceIdentityFailure("service_enrollment_unavailable")
            require(approval.id == id && approval.genesis == genesis && genesis == log.genesisHash() &&
                approval.choice.integration == integration && approval.station == station && approval.issuer == auth.config.issuer &&
                approval.owner == owner && auth.hasIntegrationAccess)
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
            decideMembership(approval, true, current, confirmConnections, validateService = { approval.checkPolicy(currentRecord()) },
                reviewParticipants = reviewParticipants) {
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

    suspend fun hostSenders(current: () -> Boolean) = withList(current) { state, log ->
        val peers = log.projects().flatMap { it.members }.toSet().filter { MobileMessagingProject.eligible(it, log) }
        val rows = historicalHosts(log).mapNotNull { host ->
            val entry = log.host(host)
            val key = log.hostEncKey(host)?.current?.takeIf { it.hostTrustGen == entry?.hostTrustGen }
            val peer = host in peers && peers.any { other ->
                other != host && log.projectOpsBetween(host, other).containsAll(MobileMessagingProject.defaultOps)
            }
            log.hostSenderState(host)?.let { sender -> mapOf("host" to host, "revoked" to (sender is HostSenderStateInfo.Revoked),
                "removed" to (entry == null), "keyId" to key?.encKid, "projects" to log.hostProjects(host), "hasMessagingPeer" to peer) }
        }
        val pending = MobileDecisionJournal.saved(state, log, identity.deviceId)?.let { MobileDecisionJournal.hostChange(it, state) }
        mapOf("genesis" to log.genesisHash(), "head" to log.head().hash, "rows" to rows, "pending" to pending)
    }

    suspend fun resumeHostChange(genesis: String, entryHash: String, current: () -> Boolean): Boolean = withList(current) { state, log ->
        require(log.genesisHash() == genesis)
        MobileDeviceInvitations.requireFreeSlot(state, log, identity.deviceId, "recovery_decision")
        val signed = requireNotNull(MobileDecisionJournal.saved(state, log, identity.deviceId))
        require(signed.entryHash == entryHash && MobileDecisionJournal.hostChange(signed, state) != null)
        if (log.head() == signed.expected) appendDecision(genesis, signed, current)
        else reconcileDecision(state, log, signed)
    }

    suspend fun checkHostMessaging(host: String, genesis: String, head: String, current: () -> Boolean,
        confirm: suspend () -> Boolean): String = withList(current) { _, log ->
        require(log.genesisHash() == genesis && log.head().hash == head)
        val trust = requireNotNull(log.host(host)).hostTrustGen.toLong()
        withHostVerifierLinks(log, current, confirm, targets = mapOf(host to trust)) { links ->
            val link = requireNotNull(links.authenticated(host, log))
            val setting = link.messagingSetting()
            withList(current) { _, latest ->
                require(latest.genesisHash() == genesis && latest.head() == log.head() && links.authenticated(host, latest) === link)
            }
            setting
        }
    }

    suspend fun messagingProjects(current: () -> Boolean) = withList(current) { state, log ->
        val pending = MobileDecisionJournal.saved(state, log, identity.deviceId)?.let { signed ->
            state.optString("project_decision_kind").takeIf { it.isNotEmpty() }?.let { kind ->
                MobileMessagingProject.fromSigned(log.genesisHash(), signed.expected.hash, kind,
                    JSONObject(signedObjectInfo(signed.entryJson).bodyJcs)).presentation()
            }
        }
        mapOf("station" to station, "genesis" to log.genesisHash(), "head" to log.head().hash, "pending" to pending,
            "hosts" to hosts(log).keys.filter { MobileMessagingProject.eligible(it, log) }.sorted(),
            "projects" to log.projects().sortedBy { it.name }.map { mapOf("name" to it.name, "hosts" to it.members, "ops" to it.ops) })
    }

    suspend fun changeProject(review: MobileMessagingProject, current: () -> Boolean, confirmConnections: suspend () -> Boolean,
        confirm: suspend (String) -> Boolean) {
        decideMembership(review, true, current, confirmConnections) {
            val question = withList(current) { _, log ->
                require(log.genesisHash() == review.genesis && log.head().hash == review.head)
                val old = if (review.kind == "remove") log.projects().single { it.name == review.name } else null
                val members = (old?.members ?: review.hosts).joinToString(", ")
                val permissions = (old?.ops ?: review.ops).joinToString(", ")
                "${review.kind.replaceFirstChar { it.uppercase() }} ${review.name} on $station? Hosts: $members. Permissions: $permissions."
            }
            confirm(question)
        }
    }

    suspend fun directory(current: () -> Boolean): Directory = withList(current, managerRequired = false) { state, log ->
        val job = currentCoroutineContext()
        val hosts = hosts(log)
        val manages = isActiveManager(log)
        val offerable = !manages && log.frozen() == null &&
            log.member(identity.deviceId)?.let { it.kind == "native" && it.status == MemberStatusKind.ACTIVE } == true
        // An open offer to this phone, shown on Account; a failed check is answered null and keeps the last answer.
        val offered = if (!offerable) false else try {
            auth.managerOffers(owner, current).open(MobileManagerList.of(log), identity.deviceId) {
                job.ensureActive()
                if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
            } != null
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        val made = if (!manages) null else runCatching { MobileManagerOfferMade.saved(state, identity.deviceId, station) }.getOrNull()
            ?.takeIf { it.accepted || it.blocks(log.head().hash) }
        val policy = if (manages) pairingEncryption(state, log)?.policy() else null
        // A promoted manager shows the mode it was handed until it signs its own.
        val mode = policy?.mode?.takeIf { policy.signed != null || policy.grantsKey && MobileManagerAuthority.promoted(state) }
        val hasInvitationKeys = state.has("off_backup") || state.optBoolean("recovery_active") || state.optBoolean("joined")
        val requestable = state.optBoolean("joined") && !manages && log.member(identity.deviceId)?.let {
            it.kind == "native" && it.authKey.alg == KeyAlg.P256
        } == true
        Directory(hosts, log.genesisHash(), log.head().hash,
            policy != null, if (manages) hosts.keys.filter { MobileHostPins.verifiedPin(it, state, log) != null }.toSet() else emptySet(),
            mode, if (manages) MobileRecoveryRequest.pending(log, now()) else emptyList(),
            manages && log.kBackup() != null && hasInvitationKeys, manages,
            if (manages) MobileTrustedDevice.active(log, identity.deviceId) else emptyList(), identity.deviceId,
            runCatching { identity.recentChats(station, log.genesisHash()) }.getOrDefault(emptyList()),
            manages && hasSavedKit(state), requestable, requestable && MobileManagerAccessJournal.approved(
                state.optJSONObject(MobileManagerAccessJournal.KEY), log.genesisHash(), identity.deviceId, log.head().hash),
            managerSetup(state, log), offerable, made, offered)
    }

    suspend fun invitations(current: () -> Boolean): MobileDeviceInvitations {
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
                val backup = requireNotNull(list.kBackup())
                if (state.optBoolean("joined")) {
                    require(backup.kids.size in 1..32 && backup.recoveryKey.raw.contentEquals(list.recoveryKey().raw))
                    // The keys a manager handed off follow rotations; the enrolled ones are as old as this phone's join.
                    val held = promotedAuthority(state)?.keys.orEmpty() + joinedKeys(state)
                    try { requireNotNull(MobileManagerHandoff.currentKeys(backup.kids, held)) } finally { held.forEach { it.k.fill(0) } }
                } else if (MobileAccountBackup.matchesKey(state, list)) {
                    require(hasSavedKit(state) && state.getString("account") == list.accountId() &&
                        signedObjectInfo(state.getString("entry")).entryHash == list.genesisHash())
                    val raw = MobileDeviceEnrollment.bytes(state.getJSONObject("off_backup").getString("key"), 32)
                    listOf(AccountKey(backup.kids.single(), raw))
                } else {
                    savedKit(state, list).use { kit -> currentRecoveryKeys(state, list, kit, current) }
                }
            }, append = { genesis, entry -> auth.appendManagerEntry(owner, genesis, entry) }, now = ::now, check = ::check)
    }

    private fun ownership(state: JSONObject, log: MembershipLog) = MobileOwnershipView(state, log, station, owner, identity.deviceId)

    suspend fun stationOwnership(current: () -> Boolean) = withList(current) { state, log -> ownership(state, log).presentation() }

    suspend fun changeStationOwnership(action: String, revision: String, reference: String?, current: () -> Boolean,
        confirm: suspend (String) -> Boolean): Map<String, Any?> {
        val client = auth.stationOwnership(owner, current)
        val (before, snapshot) = withList(current) { state, log -> ownership(state, log) to log.snapshot() }
        val proof = snapshot.use { log ->
            require(before.revision == revision)
            val pending = before.proof
            if (pending != null) {
                require(action == "retry" && reference == null)
                pending
            } else {
                val previous = before.previous(reference)
                val operation = BindingAction.valueOf(action.uppercase())
                val wire = client.challenge(operation, previous, log, identity.deviceId)
                val question = when (operation) {
                    BindingAction.BIND -> "Bind ${before.account} to $owner?"
                    BindingAction.UNBIND -> "Unbind ${before.account} from $owner?"
                    BindingAction.TRANSFER -> "Transfer ${before.account} from ${previous?.owner} to $owner?"
                }
                val consequence = "This decides which account controls whether $station serves these hosts."
                val roomConsent = if (previous == null)
                    " Rooms owned by other Agora.Build accounts move only with their owners' consent." else ""
                if (!confirm("$question $consequence$roomConsent")) {
                    throw MobileDeviceIdentityFailure("confirmation_required")
                }
                withList(current) { state, latest ->
                    require(ownership(state, latest).revision == revision)
                    client.signConfirmed(wire, latest, identity).also {
                        identity.homeCheckpoint(station, state.put("binding_proof", it))
                    }
                }
            }
        }
        val receipt = try { client.submit(proof, before, before.proof != null) }
        catch (failure: MobileLoginFailure) {
            if (failure.code == "ownership_expired_without_commit") {
                withList(current) { state, _ ->
                    require(state.getString("binding_proof") == proof)
                    state.remove("binding_proof")
                    identity.homeCheckpoint(station, state)
                }
            }
            throw failure
        }
        return withList(current) { state, log ->
            require(state.getString("binding_proof") == proof)
            if (receipt != null) {
                state.remove("binding_proof")
                identity.homeCheckpoint(station, state.put("binding_receipt", receipt.json))
            }
            ownership(state, log).presentation()
        }
    }

    suspend fun confirmHostMessagingKey(host: String, genesis: String, head: String, current: () -> Boolean,
        replacing: String? = null, retirePrevious: Boolean = false,
        confirmConnections: suspend () -> Boolean, confirmKey: suspend (String) -> Boolean) = withList(current) { state, log ->
        require(genesis == log.genesisHash())
        val pending = MobileDecisionJournal.saved(state, log, identity.deviceId)?.takeIf { it.expected.hash == head }
        val saved = pending?.let { JSONObject(signedObjectInfo(it.entryJson).bodyJcs) }
        if (replacing == null && !retirePrevious && !state.has("key_rotation_from") &&
            saved?.opt("action") == "host_enc_key" && saved.opt("host_id") == host) {
            decideMembership(MobileHostKeyReview(genesis, head, MobileHostMessagingKey.fields(saved)), true, current) { false }
            return@withList
        }
        val generation = requireNotNull(log.host(host)).hostTrustGen
        val installed = log.hostEncKey(host)?.current
        require(log.head().hash == head && installed?.encKid == replacing && (installed == null || installed.hostTrustGen == generation) &&
            (replacing != null || !retirePrevious) && pending == null)
        auth.requireHostMessagingEnrollment(owner, current)
        withHostVerifierLinks(log, current, confirmConnections) { links ->
            val rotation = replacing?.let { previous ->
                withList(current) { latestState, latest ->
                    require(latest.head() == log.head() && latest.genesisHash() == genesis)
                    MobileHostMessagingKey.rotationRequest(latestState, latest, host, generation, previous) {
                        identity.homeCheckpoint(station, latestState)
                    }
                }
            }
            val key = links.messagingKey(host, log, rotation)
            val kid = uniffi.atem_client_ffi.encKid(key.publicKey)
            val review = MobileHostKeyReview(genesis, head, key, replacing, retirePrevious, rotation)
            decideMembership(review, true, current, reviewedLinks = links) {
                if (replacing == null) confirmKey("Confirm messaging key $kid for $host?")
                else {
                    val stamp = now().wallMs
                    val change = log.changeAdvisories(review.action(stamp), stamp)
                    require(change.refusal == null)
                    val question = buildString {
                        append("Rotate the messaging key for $host from $replacing to $kid?")
                        if (retirePrevious) append(" Atem will immediately refuse messages and replies sealed to $replacing.")
                        else append(" Atem can accept messages for $replacing for up to 24 hours.")
                        for (advisory in change.advisories) when (advisory) {
                            is uniffi.atem_client_ffi.ChangeAdvisoryInfo.PreviousKeyWindow ->
                                append(" Rotating now also ends the remaining delivery window for ${advisory.previousEncKid}.")
                        }
                    }
                    confirmKey(question)
                }
            }
        }
    }

    suspend fun decideMembership(review: MobileMemberReview, allow: Boolean, current: () -> Boolean, confirmConnections: (suspend () -> Boolean)? = null,
        reviewedLinks: MobileHostVerifierInspection.Links? = null,
        validateService: (suspend () -> Unit)? = null, reviewParticipants: (suspend (String) -> Boolean)? = null,
        reusing: HostClock? = null, confirm: suspend () -> Boolean) {
        val operation = currentCoroutineContext()
        if (review is MobileIntegrationApproval || review is MobileServiceRemoval) requireNotNull(validateService)
        val signed = withList(current) { state, log ->
            require(log.genesisHash() == review.genesis)
            val saved = MobileDecisionJournal.saved(state, log, identity.deviceId)
            if (saved != null) {
                val fields = JSONObject(signedObjectInfo(saved.entryJson).bodyJcs)
                val sameRemoval = MobileServiceRemoval.saved(state) == (review as? MobileServiceRemoval)
                val sameKey = review !is MobileHostKeyReview || review.replacing == state.opt("key_rotation_from")
                val same = sameRemoval && sameKey && saved.expected.hash == review.head && (review !is MobileMessagingProject ||
                    state.optString("project_decision_kind") == review.kind) && review.matches(fields, allow)
                if (saved.expected == log.head()) {
                    if (!same) throw MobileDeviceIdentityFailure("decision_pending")
                    return@withList saved
                } else {
                    val satisfied = MobileDecisionJournal.reconcile(state, log, saved)
                    identity.homeCheckpoint(station, state)
                    if (satisfied && same) return@withList null
                }
            }
            val stamp = now().wallMs
            val exact = review.body(log, identity.deviceId, allow, stamp)
            val required = membershipRequiredVersion(exact)
            suspend fun sign(evidence: MobileHostGrantEvidence?, links: MobileHostVerifierInspection.Links? = null): AppendRequest {
                validateService?.invoke()
                val confirmed = MobileOwnerConfirmation.confirm(reusing, ::now, confirm)
                if (evidence != null) withList(current) { _, latest ->
                    if (review is MobileHostKeyReview) require(requireNotNull(reviewedLinks).messagingKey(review.device, latest, review.rotationId) == review.key)
                    evidence.refresh(latest)
                    if (review is MobileMessagingProject && review.kind == "create") requireNotNull(links).requireMessagingEnabled(review.hosts, latest)
                }
                validateService?.invoke()
                return withList(current) { freshState, latest ->
                    require(!freshState.has("recovery_decision") && latest.head() == log.head())
                    MobileDeviceInvitations.requireFreeSlot(freshState, latest, identity.deviceId, "recovery_decision")
                    EntryPublisher().use { publisher ->
                        publisher.prepare(latest, exact)
                        val signer = identity.memberDecisionSigner(review, allow, stamp, latest, exact, evidence) {
                            operation.ensureActive()
                            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
                            val time = now()
                            if (review is MobileIntegrationApproval) require(time.wallMs < review.expiresAt)
                            if (time.wallMs < stamp || !MobileOwnerConfirmation.signable(confirmed, time))
                                throw MobileDeviceIdentityFailure("confirmation_required")
                        }
                        publisher.sign(signer, identity.deviceId, null).also {
                            if (review is MobileHostKeyReview && review.replacing != null) freshState.put("key_rotation_from", review.replacing)
                            if (review is MobileServiceRemoval) freshState.put("integration_removal", review.checkpoint())
                            if (review is MobileMessagingProject) freshState.put("project_decision_kind", review.kind)
                            if (review is MobileIntegrationApproval) {
                                require(!freshState.has("integration_approval"))
                                freshState.put("integration_approval", review.checkpoint())
                            }
                            identity.homeCheckpoint(station, freshState.put("recovery_decision", it.entryJson))
                        }
                    }
                }
            }
            if (required == null) {
                require(review !is MobileHostSenderReview && review !is MobileHostKeyReview && review !is MobileMessagingProject)
                sign(null)
            } else {
                val service = review as? MobileIntegrationApproval
                suspend fun enrollment() {
                    if (service == null) auth.requireHostMessagingEnrollment(owner, current)
                    else if (station != enrollmentTestStation) throw MobileDeviceIdentityFailure("service_enrollment_unavailable")
                }
                enrollment()
                suspend fun withEvidence(links: MobileHostVerifierInspection.Links): AppendRequest {
                    val sameGrants = auth.verifierSession(owner)
                    val evidence = MobileHostGrantEvidence(station, identity, log, exact, links.hosts, links::inventory, ::now,
                        { current() && sameGrants() }, enrollment = ::enrollment,
                        post = { origin, path, payload ->
                            auth.verifierRequestAt(origin, owner, log.genesisHash(), path, payload) { current() && sameGrants() }
                        },
                        service = service, selectedHosts = { latest -> if (service != null) links.requireServiceFeatures(service, latest) },
                        custodyOrigin = MobileOAuthConfig.builtInStation(auth.config.development),
                        custodyRecords = if (auth.hasIntegrationAccess) suspend {
                            auth.ownedIntegrations(owner, current, MobileOAuthConfig.builtInStation(auth.config.development))
                        } else null)
                    evidence.refresh(log)
                    if (service != null && !requireNotNull(reviewParticipants)(evidence.participants()))
                        throw MobileDeviceIdentityFailure("confirmation_required")
                    if (review is MobileMessagingProject && review.kind == "create") links.requireMessagingEnabled(review.hosts, log)
                    return sign(evidence, links)
                }
                if (reviewedLinks != null) withEvidence(reviewedLinks)
                else withHostVerifierLinks(log, current, requireNotNull(confirmConnections), use = ::withEvidence)
            }
        } ?: return
        operation.ensureActive()
        require(current() && auth.subject == owner)
        validateService?.invoke()
        if (review is MobileIntegrationApproval) require(now().wallMs < review.expiresAt)
        require(appendDecision(review.genesis, signed, current))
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
     * What this promoted or restored device's saved handoff and Kit keys allow, with its own signed mode first; null
     * when it holds neither. A ready key's bytes are cleared: [heldKey] reads it again.
     */
    private fun promotedReadiness(state: JSONObject, log: MembershipLog): MobileManagerReadiness? {
        val handed = promotedAuthority(state)
        val kit = kitAuthority(state)
        try {
            if (handed == null && kit == null) return null
            val list = MobileHandoffList.of(log)
            val own = ownMode(state, log)
            val all = listOf(handed?.readiness(list, self(), own), kit?.readiness(list, self(), own))
            all.forEach { (it as? MobileManagerReadiness.Ready)?.key?.k?.fill(0) }
            return MobileManagerReadiness.best(all)
        } finally { handed?.clear(); kit?.clear() }
    }

    /** A copy of the current key [kid] from the saved handoff or the Kit's keys. The caller clears it. */
    private fun heldKey(state: JSONObject, kid: String): ByteArray {
        fun matching(keys: List<AccountKey>) = keys.any { it.kid == kid && MobileManagerHandoff.kid(it.k) == kid }
        promotedAuthority(state)?.let { handed -> try { if (matching(handed.keys)) return handed.key(kid) } finally { handed.clear() } }
        val kit = requireNotNull(kitAuthority(state))
        try { require(matching(kit.keys)); return kit.key(kid) } finally { kit.clear() }
    }

    /** This phone's own signed mode for the newest `k_backup`'s first kid, read without the key its readiness decides. */
    private fun ownMode(state: JSONObject, log: MembershipLog): String? {
        val kid = log.kBackup()?.kids?.firstOrNull() ?: return null
        if (!state.has("account_encryption")) return null
        val unkeyed = MobileAccountEncryption.Source(kid, null) { throw MobileDeviceIdentityFailure("context_changed") }
        return runCatching { identity.encryption(state, log, unkeyed).policy() }.getOrNull()?.takeIf { it.signed != null }?.mode
    }

    private fun managerSetup(state: JSONObject, log: MembershipLog): MobileManagerActivation? {
        if (!MobileManagerAuthority.promoted(state) || !isActiveManager(log)) return null
        return promotedReadiness(state, log)?.let(MobileManagerActivation::of) ?: MobileManagerActivation.WAITING_FOR_HANDOFF
    }

    /**
     * Where this manager's account key and starting mode come from: its own `off_backup`, or for a promoted manager
     * the handoff it opened, or for a restored one its Kit's keys and a Station copy (Atem's interim rule). Null when it
     * can't pair hosts.
     */
    private fun encryptionSource(state: JSONObject, log: MembershipLog): MobileAccountEncryption.Source? {
        if (MobileManagerAuthority.promoted(state)) {
            val ready = promotedReadiness(state, log) as? MobileManagerReadiness.Ready ?: return null
            val kid = ready.key?.kid
            return MobileAccountEncryption.Source(kid, ready.mode) { heldKey(state, requireNotNull(kid)) }
        }
        if (!MobileAccountBackup.matchesKey(state, log)) return null
        return MobileAccountEncryption.Source(log.kBackup()?.kids?.single(), null) {
            MobileDeviceEnrollment.bytes(state.getJSONObject("off_backup").getString("key"), 32)
        }
    }

    /** This manager's encryption when it can pair hosts and its own signed state, if any, is for the current key. */
    private fun pairingEncryption(state: JSONObject, log: MembershipLog): MobileAccountEncryption? {
        if (!isActiveManager(log)) return null
        val source = encryptionSource(state, log) ?: return null
        return identity.encryption(state, log, source).takeIf { runCatching { it.policy() }.isSuccess }
    }

    private fun encryption(state: JSONObject, log: MembershipLog) = requireNotNull(pairingEncryption(state, log))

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
        val outcome = try { handOffManager(device, current) }
        catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (_: Exception) { null }
        return when (outcome) {
            MobileHandoffOutcome.SENT, MobileHandoffOutcome.PRESENT -> progress
            MobileHandoffOutcome.NO_KEYS -> progress.copy(notice = "$device is now a manager, but this phone doesn't hold the " +
                "current account keys. Open Review Manager Requests on another manager to send them.")
            null -> progress.copy(notice = "$device is now a manager, but its account keys weren't sent. Open Review Manager " +
                "Requests again to send them.")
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
     * restored from the Recovery Kit also opens the current keys with its Kit and reads the other managers' signed states
     * the Station keeps. Once ready from a handed or kept state, the phone signs that mode as its own at once. [confirm]
     * runs once, before this device first accepts a handoff. An older or invalid handoff leaves the saved one.
     */
    suspend fun activateManager(current: () -> Boolean, confirm: suspend () -> Boolean): MobileManagerActivation {
        val handoffs = auth.managerHandoffs(owner, current)
        val states = auth.managerStates(owner, current)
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
                val (kit, failure) = MobileKitAuthority.readKept { readKitAuthority(state, log, list, states, current) }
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
            if (readiness is MobileManagerReadiness.Ready && readiness.mode != "off") {
                adoptMode(state, log)
                publishAccountState(state, log, states)
            }
            MobileManagerActivation.of(readiness)
        }
    }

    /**
     * The current keys this restored phone's Kit opens, and another current manager's signed state the Station keeps
     * that verifies here, if any. The caller clears the keys.
     */
    private suspend fun readKitAuthority(state: JSONObject, log: MembershipLog, list: MobileHandoffList,
        states: MobileManagerStateStation, current: () -> Boolean): MobileKitAuthority {
        if (log.kBackup() == null) return MobileKitAuthority(emptyList(), null, null)
        val keys = savedKit(state, log).use { kit -> currentRecoveryKeys(state, log, kit, current) }
        try {
            val chosen = MobileKitAuthority.read(list, self()) { states.read(log.genesisHash(), it) }
            return MobileKitAuthority(keys.map { AccountKey(it.kid, it.k.copyOf()) }, chosen?.first, chosen?.second)
        } finally { keys.forEach { it.k.fill(0) } }
    }

    /**
     * Signs the mode a handoff or another manager's Station copy vouched for as this phone's own (see
     * [MobileAccountEncryption.adopt]). No host is needed.
     */
    private fun adoptMode(state: JSONObject, log: MembershipLog) {
        if (!isActiveManager(log)) return
        val source = encryptionSource(state, log) ?: return
        identity.encryption(state, log, source).adopt { identity.homeCheckpoint(station, it) }
    }

    /** This phone's own signed Enabling or On state for the newest `k_backup`'s first kid, as the Station keeps it. */
    private fun ownState(state: JSONObject, log: MembershipLog): MobileSignedState? {
        val kid = log.kBackup()?.kids?.firstOrNull() ?: return null
        if (!isActiveManager(log) || !state.has("account_encryption")) return null
        val unkeyed = MobileAccountEncryption.Source(kid, null) { throw MobileDeviceIdentityFailure("context_changed") }
        val policy = runCatching { identity.encryption(state, log, unkeyed).policy() }.getOrNull() ?: return null
        if (policy.mode !in setOf("enabling", "on") || policy.kid != kid) return null
        return policy.signed?.let(MobileSignedState::policy)
    }

    /**
     * Stores this phone's own signed Enabling or On state at the Station unless it already keeps that copy, so a manager
     * restored from the Recovery Kit can read the account's mode once this phone is lost. Best effort: a later start,
     * the reviewer or an encryption change tries again.
     */
    private suspend fun publishAccountState(state: JSONObject, log: MembershipLog, states: MobileManagerStateStation) {
        try {
            val own = ownState(state, log) ?: return
            if (states.read(log.genesisHash(), identity.deviceId) == own) return
            states.publish(log.genesisHash(), identity.deviceId, own)
        } catch (cancelled: CancellationException) { throw cancelled } catch (failure: Exception) {
            Log.d("AstationManagerStates", "Couldn't store this phone's account state at the Station: ${failure.javaClass.simpleName}")
        }
    }

    fun isRestoredManager() = identity.homeCheckpoint(station)?.let(MobileManagerAuthority::restored) == true

    /** On start: the Station keeps this manager's latest signed account state for a restored manager to read. */
    suspend fun publishAccountState(current: () -> Boolean) {
        val states = auth.managerStates(owner, current)
        withList(current) { state, log -> publishAccountState(state, log, states) }
    }

    /**
     * Every key of [log]'s newest `k_backup` this phone holds, its first kid first; none without one. Null when it
     * doesn't hold them all, so another manager must hand them off. The caller clears them.
     */
    private suspend fun handoffKeys(state: JSONObject, log: MembershipLog, current: () -> Boolean): List<AccountKey>? {
        val backup = log.kBackup() ?: return emptyList()
        if (!backup.recoveryKey.raw.contentEquals(log.recoveryKey().raw)) return null
        val held = when {
            // A promoted phone's handoff is newer than the keys it enrolled with.
            state.optBoolean("joined") -> promotedAuthority(state)?.keys.orEmpty() + joinedKeys(state)
            MobileAccountBackup.matchesKey(state, log) -> listOf(AccountKey(backup.kids.single(),
                MobileDeviceEnrollment.bytes(state.getJSONObject("off_backup").getString("key"), 32)))
            hasSavedKit(state) -> savedKit(state, log).use { kit -> currentRecoveryKeys(state, log, kit, current) }
            else -> return null
        }
        return try { MobileManagerHandoff.currentKeys(backup.kids, held) } finally { held.forEach { it.k.fill(0) } }
    }

    private fun joinedKeys(state: JSONObject): List<AccountKey> {
        val rows = state.optJSONArray("keys") ?: return emptyList()
        return (0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            AccountKey(row.getString("kid"), MobileDeviceEnrollment.bytes(row.getString("k"), 32))
        }
    }

    /**
     * The mode this phone vouches for in a handoff, for the newest `k_backup`'s first kid: its own signed Enabling or On,
     * or for a promoted phone without one, the mode handed to it.
     */
    private fun handoffMode(state: JSONObject, log: MembershipLog): String? {
        val kid = log.kBackup()?.kids?.firstOrNull() ?: return null
        val encryption = pairingEncryption(state, log) ?: return null
        val policy = encryption.policy()
        return policy.mode.takeIf {
            it in setOf("enabling", "on") && policy.kid == kid && (policy.signed != null || encryption.inherited != null)
        }
    }

    /**
     * This phone's signed state for [mode]. A promoted phone without one signs the mode handed to it under its next
     * epoch, as pairing would, without adopting it.
     */
    private fun handoffState(state: JSONObject, log: MembershipLog, mode: String?): MobileSignedState? {
        mode ?: return null
        encryption(state, log).policy().signed?.let { return MobileSignedState.policy(it) }
        val epoch = state.optLong("host_epoch", 0)
        require(epoch in 0 until MobileManagerCoding.MAX_SAFE)
        identity.homeCheckpoint(station, state.put("host_epoch", epoch + 1))
        return identity.signAccountState(log, mode, requireNotNull(log.kBackup()).kids.first(), epoch + 1)
    }

    /**
     * Hands [targets] (every other manager when null) the account keys and this phone's custody copies ([handover], read
     * through this open identity) at the refreshed head, as [MobileManagerHandoffs] decides.
     */
    private suspend fun handOff(targets: List<String>?, current: () -> Boolean,
        handover: MobileCustodyHandoverReader?): Map<String, MobileHandoffOutcome> {
        val handoffs = auth.managerHandoffs(owner, current)
        val job = currentCoroutineContext()
        fun check() {
            job.ensureActive()
            if (!current() || auth.subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        val states = auth.managerStates(owner, current)
        return withList(current) { state, log ->
            val list = MobileHandoffList.of(log)
            val genesis = log.genesisHash()
            val mode = handoffMode(state, log)
            MobileManagerHandoffs(handoffs, list, identity.deviceId, MobileHandoffMarkers.of(log.kBackup()?.backupHash, mode),
                contents = { handoffKeys(state, log, current)?.let { it to handoffState(state, log, mode) } },
                sign = { identity.signManagerHandoff(it, log) },
                sealed = { MobileHandoffMarkers.sealed(state, genesis, it) },
                record = { target, marker ->
                    MobileHandoffMarkers.record(state, genesis, target, marker)
                    identity.homeCheckpoint(station, state)
                }, handover = { handover?.invoke(log, identity) }
            ).handOff(targets ?: list.otherManagers(identity.deviceId), ::check).also { publishAccountState(state, log, states) }
        }
    }

    /** After an approval: [target], now a manager, gets the account keys unless Station holds a handoff for it. */
    suspend fun handOffManager(target: String, current: () -> Boolean,
        handover: MobileCustodyHandoverReader? = null): MobileHandoffOutcome =
        handOff(listOf(target), current, handover)[target] ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)

    /** On opening the reviewer: every other manager without a handoff, or with this phone's under an older marker. */
    suspend fun fillManagerHandoffs(current: () -> Boolean, handover: MobileCustodyHandoverReader? = null) {
        handOff(null, current, handover)
    }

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
    suspend fun revokeHost(host: String, generation: ULong, current: () -> Boolean, confirm: suspend () -> Boolean): Boolean {
        val listed = withList(current) { _, log -> log.host(host)?.hostTrustGen?.let { MobileHostRemoval(log.genesisHash(), log.head().hash, host, it.toLong()) } }
            ?: return true
        if (listed.trust.toULong() != generation) return false
        decideMembership(listed, true, current, confirm = confirm)
        return withList(current, refresh = false) { _, log -> log.host(host) == null }
    }

    /** A Deny and Revoke removal a failure left signed and saved, with the host's generation. */
    suspend fun pendingHostRemoval(current: () -> Boolean): Pair<String, ULong>? = withList(current, refresh = false) { state, log ->
        val saved = MobileDecisionJournal.saved(state, log, identity.deviceId)
        val body = saved?.takeIf { it.expected == log.head() }?.let { JSONObject(signedObjectInfo(it.entryJson).bodyJcs) }
        val host = body?.takeIf { it.opt("action") == "remove_host" }?.getString("host_id")
        host?.let { log.host(it)?.hostTrustGen?.let { generation -> it to generation } }
    }

    /** The owner gave up on a signed `remove_host`. It is kept as evidence: the Station may hold it. */
    suspend fun cancelHostRemoval(host: String, current: () -> Boolean) = withList(current, refresh = false) { state, log ->
        val saved = MobileDecisionJournal.saved(state, log, identity.deviceId) ?: return@withList
        val body = JSONObject(signedObjectInfo(saved.entryJson).bodyJcs)
        if (body.opt("action") != "remove_host" || body.opt("host_id") != host) throw MobileDeviceIdentityFailure("decision_pending")
        val archive = state.optJSONObject("superseded_host_decisions") ?: JSONObject()
        state.put("superseded_host_decisions", archive.put(saved.entryHash, saved.entryJson))
        state.remove("recovery_decision")
        identity.homeCheckpoint(station, state)
    }

    suspend fun encryptionRecoveryKey(genesis: String, mode: String, current: () -> Boolean, confirm: suspend () -> Boolean): String {
        val (head, reviewed) = withList(current) { state, log ->
            require(log.genesisHash() == genesis)
            log.head() to encryption(state, log).policy()
        }
        require(reviewed.grantsKey && reviewed.mode == mode)
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        return withList(current) { state, log ->
            require(log.genesisHash() == genesis && log.head() == head)
            encryption(state, log).recoveryKey(reviewed)
        }
    }

    suspend fun changeEncryption(from: String, current: () -> Boolean, confirm: suspend () -> Boolean) {
        val (head, reviewed) = withList(current) { state, log -> log.head() to encryption(state, log).policy() }
        require(from in setOf("off", "on") && from == reviewed.mode && reviewed.signed != null)
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val states = auth.managerStates(owner, current)
        withList(current) { state, log ->
            require(log.head() == head)
            encryption(state, log).beginChange(reviewed)
            identity.homeCheckpoint(station, state)
            publishAccountState(state, log, states)
        }
    }

    suspend fun <T> encryption(current: () -> Boolean, action: (MobileAccountEncryption) -> T): T =
        withList(current) { state, log -> action(encryption(state, log)) }

    // Capture the authenticated socket's report before waiting on a Station fetch. A fresh list gates the final signature.
    fun acceptEncryption(host: String, data: JSONObject, current: () -> Boolean): Boolean {
        require(current() && auth.subject == owner)
        val state = requireNotNull(identity.homeCheckpoint(station))
        if (state.optBoolean("joined")) MobileDeviceApplicant.validateJoined(state, identity, auth.config.issuer, owner, station)
        else require(state.getBoolean("kit_saved") && state.getBoolean("committed"))
        val genesis = requireNotNull(listGenesis(state))
        return MembershipLog.fromStored(state.getString("account"), genesis, state.getString("membership"), now()).use { log ->
            val capture = encryption(state, log).accept(host, data)
            if (capture) identity.homeCheckpoint(station, state)
            capture
        }
    }

    /** False when nothing waits, or a promoted manager's handoff no longer lets it finish. */
    suspend fun finishEncryption(current: () -> Boolean): Boolean {
        if (identity.homeCheckpoint(station)?.has("encryption_completion") != true) return false
        val states = auth.managerStates(owner, current)
        return withList(current) { state, log ->
            val encryption = pairingEncryption(state, log) ?: return@withList false
            val finished = encryption.finishAccepted()
            identity.homeCheckpoint(station, state)
            if (finished) publishAccountState(state, log, states)
            finished
        }
    }

    suspend fun processMembers(current: () -> Boolean) = withList(current) { state, log ->
        MobileProcessReview.members(station, identity.deviceId, log, state, now().wallMs)
    }

    suspend fun checkMemberProcesses(member: String, current: () -> Boolean) = withList(current) { state, log ->
        val servers = requireNotNull(MobileStationServers.saved(state))
        val row = requireNotNull(MobileProcessReview.saved(state, member, station, log))
        require(row.getLong("sequence").toULong() == log.head().seq)
        val target = requireNotNull(log.member(member))
        require(target.status == MemberStatusKind.ACTIVE && (target.kind == "native" ||
            (target.kind == "service" && (target.expiresAt ?: 0uL) > now().wallMs)))
        val reviewed = canonicalJson(row.toString())
        val head = log.head()
        suspend fun refresh() = withList(current) { latestState, latest ->
            require(latest.accountId() == log.accountId() && latest.genesisHash() == log.genesisHash() && latest.head() == head &&
                MobileStationServers.saved(latestState) == servers &&
                MobileProcessReview.saved(latestState, member, station, latest)?.let { canonicalJson(it.toString()) } == reviewed)
        }
        val incidents = MobileMemberReportHistory.incidents(state, member)
        val history = MobileMemberReportHistory(member, state) { previous, ledger ->
            synchronized(identity) {
                check(current() && auth.subject == owner)
                val latest = requireNotNull(identity.homeCheckpoint(station))
                require(MobileMemberReportHistory.snapshot(latest) == previous)
                identity.homeCheckpoint(station, latest.put("process_report_history", ledger))
            }
        }
        val lines = MobileProcessReview.lines(row)
        val reporter = if (member == identity.deviceId && row.optString("localReporterSlot") == "phone")
            MobileVerifierCheck(member, station, log) else null
        val results = mutableListOf<Map<String, Any>>()
        for (batch in lines.chunked(8)) {
            refresh()
            val rounds = batch.map { line ->
                val slot = line.substringBefore(' ')
                val marker = row.optJSONObject("reviewedIncidents")?.opt(slot)
                if (marker != incidents[slot]?.marker) throw MobileDeviceIdentityFailure("process_conflict")
                MobileMemberReportRound(member, slot, line.substringAfter(' '), station, log, ::now)
            }
            suspend fun poll(issue: Boolean): List<Boolean> = coroutineScope {
                rounds.map { round -> async {
                    val path = if (issue) "verifier-reports" else "verifier-reports/" + round.nonce
                    val receipt = auth.verifierRequest(owner, log.genesisHash(), path, if (issue) round.request() else null, current)
                    ensureActive()
                    round.read(receipt, history)
                } }.awaitAll()
            }
            poll(issue = true)
            if (reporter != null && rounds.any { it.slot == reporter.slot }) {
                reporter.answer(log, ::refresh, { now().wallMs },
                    post = { path, body -> auth.verifierRequest(owner, log.genesisHash(), path, body, current) },
                    sign = { challenge ->
                        refresh()
                        identity.verifierReport(log, reporter.anchor, challenge, reporter.slot, station, now().wallMs, current)
                    })
            }
            delay(5_000)
            for ((round, answered) in rounds.zip(poll(issue = false))) {
                results.add(mapOf("slot" to round.slot, "process" to round.process, "answered" to answered))
            }
        }
        refresh()
        results
    }

    suspend fun reviewMemberProcesses(member: String, current: () -> Boolean) = withList(current) { state, log ->
        MobileProcessReview(member, identity.deviceId, station, log, state, now().wallMs)
    }

    suspend fun acceptMemberProcesses(review: MobileProcessReview, lines: List<String>, current: () -> Boolean,
        confirm: suspend () -> Boolean) {
        val candidate = review.candidate(lines)
        val started = SystemClock.elapsedRealtime()
        withList(current) { state, log -> review.check(identity.deviceId, station, log, state, now().wallMs) }
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmed = SystemClock.elapsedRealtime()
        withList(current) { state, log ->
            review.check(identity.deviceId, station, log, state, now().wallMs)
            val end = SystemClock.elapsedRealtime()
            require(end - started in 0 until 300_000 && end - confirmed in 0 until 30_000)
            identity.verifierOrigins(log.genesisHash(), station, retain = true)
            MobileProcessReview.store(state, candidate)
            identity.homeCheckpoint(station, state)
        }
    }

    suspend fun reviewStationServers(current: () -> Boolean): MobileStationServerReview = withList(current) { state, log ->
        val snapshot = auth.verifierRequest(owner, log.genesisHash(), "verifiers", null, current)
        MobileStationServerReview(station, identity.deviceId, log, MobileStationServers.saved(state),
            MobileStationServers.snapshot(snapshot, station, log).roster, identity.verifierOrigins(log.genesisHash(), station).filter { it != station })
    }

    suspend fun authorizeVerifierStation(review: MobileStationServerReview, origin: String, current: () -> Boolean,
        browser: suspend (android.content.Intent) -> android.content.Intent?) {
        require(origin in review.otherStations && origin != station)
        auth.authorizeVerifierStation(origin, owner, review = {
            withList(current) { state, log ->
                review.check(station, identity.deviceId, log, state)
                require(origin in identity.verifierOrigins(log.genesisHash(), station))
            }
        }, browser = browser)
    }

    suspend fun inspectHostVerifiers(current: () -> Boolean, confirm: suspend () -> Boolean): List<Map<String, Any?>> =
        withList(current) { _, log ->
            withHostVerifierLinks(log, current, confirm) { links ->
                links.hosts.sorted().map { host ->
                    val report = links.inventory(host, log)
                    mapOf("host" to host, "version" to report?.version?.toLong(), "actions" to report?.actions.orEmpty())
                }
            }
        }

    private suspend fun <T> withHostVerifierLinks(log: MembershipLog, current: () -> Boolean, confirm: suspend () -> Boolean,
        targets: Map<String, Long> = hosts(log),
        use: suspend (MobileHostVerifierInspection.Links) -> T): T {
        if (targets.isEmpty()) return use(MobileHostVerifierInspection.Links(emptySet(), emptyMap(), identity.deviceId, current))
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
                sign = { request -> check(approved()); signer.sign(request, current) },
                use = use)
        } finally { signer.invalidate() }
    }

    suspend fun acceptStationServers(review: MobileStationServerReview, current: () -> Boolean,
        confirm: suspend () -> Boolean) {
        withList(current) { state, log -> review.check(station, identity.deviceId, log, state) }
        if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmedAt = android.os.SystemClock.elapsedRealtime()
        withList(current) { state, log ->
            review.check(station, identity.deviceId, log, state)
            val snapshot = auth.verifierRequest(owner, log.genesisHash(), "verifiers", null, current)
            review.check(station, identity.deviceId, log, state)
            require(review.candidate == MobileStationServers.snapshot(snapshot, station, log).roster && current() &&
                android.os.SystemClock.elapsedRealtime() - confirmedAt in 0 until 30_000)
            identity.verifierOrigins(log.genesisHash(), station, retain = true)
            identity.homeCheckpoint(station, state.put("station_servers", review.candidate.toJson()))
        }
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
            require(roomAccount == log.accountId() && pairingEncryption(state, log) != null)
            MobileHostVerification(commit, host, roomAccount, log.genesisHash(), identity.authPublicKey,
                identity.encryptionPublicKey, log.recoveryKey().raw)
        }

    suspend fun completeHost(host: String, review: MobileHostVerification.Reveal, current: () -> Boolean,
        compare: suspend (String, Boolean) -> Boolean): JSONObject {
        val (reviewedHead, policy, body) = withList(current) { state, log ->
            val policy = encryption(state, log).policy()
            val head = log.head()
            val action = review.addHost()
            val target = action.getJSONObject("host")
            require(target.get("host_id") == host)
            val prior = log.host(host)
            if (prior != null && prior.hostTrustGen >= target.getLong("host_trust_gen").toULong()) {
                review.requirePublishedHost(log.entries(), identity.deviceId)
                return@withList Triple(head, policy, null)
            }
            val saved = state.optJSONObject("host_publication")
            // An unsigned draft can be replaced. An uncertain signed append retains its exact bytes.
            val pending = saved?.takeIf { it.getString("head") == head.hash }?.let {
                EntryPublisher.resume(it.getString("prepared")).use { publisher -> publisher.outstanding() }
            }
            val draft = pending?.let { signedObjectInfo(it.entryJson).bodyJcs }
                ?: log.draftEntry(identity.deviceId, now().wallMs, action.toString())
            review.requireHostEntry(JSONObject(draft), identity.deviceId)
            Triple(head, policy, draft)
        }
        if (!compare(review.safetyCode(), policy.grantsKey)) throw MobileDeviceIdentityFailure("confirmation_required")
        val confirmed = SystemClock.elapsedRealtime()
        fun authorized() = current() && SystemClock.elapsedRealtime() - confirmed in 0 until 30_000
        withList(::authorized) { state, log ->
            require(log.head() == reviewedHead && encryption(state, log).policy() == policy)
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
            val lastEpoch = state.optLong("host_epoch", 0)
            require(lastEpoch in 0 until Long.MAX_VALUE - 1 && authorized())
            val certificate = identity.hostCertificate(review, log, lastEpoch + 1, policy, encryption(state, log))
            val pins = state.optJSONObject("host_pins") ?: JSONObject()
            state.put("host_pins", pins.put(host, review.pin().put("verified_at", lastEpoch + 1))).put("host_epoch", lastEpoch + 2)
            if (state.optJSONObject("encryption_completion")?.opt("host") == host) state.remove("encryption_completion")
            state.remove("host_publication")
            require(authorized())
            identity.homeCheckpoint(station, state)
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
    }
}

/** This phone's own member row: active with its exact keys, or removed with its auth key. */
internal object MobileMemberStatus {
    fun active(member: MemberInfo?, auth: ByteArray, encryption: ByteArray): Boolean =
        member != null && member.status == MemberStatusKind.ACTIVE && member.kind == "native" &&
            member.authKey.raw.contentEquals(auth) && member.encKey?.raw?.contentEquals(encryption) == true

    fun removed(member: MemberInfo?, auth: ByteArray): Boolean =
        member != null && member.status == MemberStatusKind.REMOVED && member.kind == "native" && member.authKey.raw.contentEquals(auth)
}

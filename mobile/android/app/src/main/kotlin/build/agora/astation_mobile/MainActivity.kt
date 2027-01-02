package build.agora.astation_mobile

import android.app.KeyguardManager
import android.content.Intent
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import android.widget.EditText
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import org.json.JSONObject
import uniffi.atem_client_ffi.uniffiEnsureInitialized

/** What the owner is asked before Activity connects to a host whose agents aren't shown. */
private const val READ_ACTIVITY = "Read this group's activity"
/** So long a sign-out waits until the Portal knows that a discussion's room has ended. */
private const val ROOM_ENDS = 3_000L
/** What listens or shows the screen can always be stopped, also while the account changes. */
private val HUSHING = setOf("endTalk", "muteTalk", "stopTalkScreen", "endSession", "leaveSession", "muteSession", "stopSessionScreen", "keepAwake")
/** What the user called themselves last, as a guest. */
private const val SESSION_NAME = "sessionName"

class MainActivity : FlutterActivity(), EventChannel.StreamHandler {
    private var events: EventChannel.EventSink? = null
    private var contextId = UUID.randomUUID().toString()
    private var revision = 0L
    private var environment = "production"
    private var developmentBuild = false
    private val appVersion by lazy { packageManager.getPackageInfo(packageName, 0).versionName }
    /** The development launch's `astation_open` screen, handed to Flutter once. */
    private var openTarget: String? = null
    private var restored = false
    /** False when the earlier list's state would not go: no list is then read or set up. */
    private var listEraBegun = false
    private val accountScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var account: MobileAccountAuth? = null
    private var loginResult: MethodChannel.Result? = null
    private var loginRequest: Int? = null
    private var nextLoginRequest = 3200
    private var notice: String? = null
    private var managerJob: Job? = null
    /** Reads the saved sign-in as the app starts. */
    private var restoring: Job? = null
    /** Taking the account keys by itself, and whether this opening of the app already asked the owner. */
    private var managerKeysJob: Job? = null
    private var managerKeysAsked = false
    private var managerDialog: MobileSheet? = null
    private val managerActivity = MobileActivityResult(this)
    private val recoveryKitExport = MobileRecoveryKitExport(this, managerActivity)
    private val filePickerActivity = MobileActivityResult(this)
    private val screenActivity = MobileActivityResult(this)
    private val filePicker by lazy { MobileChatFilePicker(this, filePickerActivity, ::requestScanPermission) }
    private val fileRows by lazy { MobileChatFileRows({ filePicker.pictures.original(it) != null }, filePicker.pictures::path) }
    /** The files in the message boxes, by their ID. */
    private val pickedFiles = mutableMapOf<String, MobileChatFile>()
    private var fileEvents: EventChannel.EventSink? = null
    private var talkAsks: MethodChannel? = null
    private var signaling: MobileSignaling? = null
    private val fileSender by lazy {
        val fetcher = MobileChatFileFetcher(filePicker.pictures, filePicker.pieceBytes, android.os.SystemClock::elapsedRealtime) { id, percent ->
            fileEvents?.success(mapOf("fileId" to id, "percent" to percent))
        }
        MobileChatFileSender(filePicker.pieceBytes, android.os.SystemClock::elapsedRealtime, fetcher, filePicker.pictures::rename,
            changed = { publish() },
            progressed = { fileEvents?.success(mapOf("requestId" to it.id, "sent" to it.received, "total" to it.total)) })
    }
    private val shownRecoveryKey by lazy {
        MobileRecoveryKeyShown({ getPreferences(MODE_PRIVATE).getString(it, null) },
            { name, kid -> getPreferences(MODE_PRIVATE).edit().putString(name, kid).apply() })
    }
    private var credential: CancellableContinuation<Boolean>? = null
    private var credentialRequest: Int? = null
    private var nextCredentialRequest = 4382
    private var credentialAnswer: Boolean? = null
    private var permissionAnswer: CancellableContinuation<Boolean>? = null
    private var managerAccess = "notEnrolled"
    private var managerContext: Pair<MobileAccountAuth, String>? = null
    private var hostDirectory = emptyMap<String, Long>()
    private var addedHosts = emptyMap<String, MobileAddedHost>()
    private val hostNames by lazy { MobileHostNames(this) }
    private var deviceListGenesis: String? = null
    private var deviceListHead: String? = null
    /** The hosts' connections by host ID, the one used longest ago first. One that ended stays for its notice. */
    private val agentWorkspaces = linkedMapOf<String, MobileAgentWorkspace>()
    /** Each host's newest connection's job, which its next connection waits for. */
    private val agentJobs = mutableMapOf<String, Job>()
    /** Each host's tasks in this run, by its ID and trust generation. */
    private val hostTasks = mutableMapOf<Pair<String, Long>, MobileHostTasks>()
    /** Each host's schedules in this run, by the same. */
    private val hostSchedules = mutableMapOf<Pair<String, Long>, MobileHostSchedules>()
    /** What each host's agents need from a person, by the same. */
    private val hostNeeds = mutableMapOf<Pair<String, Long>, MobileAgentNeeds>()
    /** The repos the hosts named in this run. */
    private var hostRepos = MobileHostRepos()
    private var recentChats = emptyList<MobileRecentChat>()
    private var recentChatsChange = 0L
    private val readAloud = MobileReadAloud(this)
    private val discussion: MobileDiscussion = MobileDiscussion(accountScope, object : MobileDiscussion.App {
        override suspend fun open(target: Map<*, *>, allowed: Boolean) =
            requireNotNull(talkAsks).asked("open", mapOf("target" to target, "allowed" to allowed)) as? Map<*, *>
        override fun chat(target: Map<*, *>, about: Map<*, *>) = discussed(target, about)
        override fun switched(chat: String) = MobileTalkService.rename(this@MainActivity, chat)
        override fun ended() {
            MobileTalkService.stop(this@MainActivity)
            agentWorkspaces.values.forEach { it.forgetDiscussed() }
            linger.begin()
            updatePresencePolling()
        }
    })
    private val meeting = MobileSessionBridge(accountScope) { MobileTalkService.stop(this) }
    private val commands = MobileCommands(accountScope, android.os.SystemClock::elapsedRealtime, sign = ::signCommand)
    private var endedSessionsJob: Job? = null
    /** Sessions went that [endedSessionsJob] hasn't followed yet. */
    private var endedSessions = false
    private var hostPairingAvailable = false
    private var deviceInvitationAvailable = false
    private var recoveryKitAvailable = false
    private var setupUnfinished = false
    private var verifierCheck: MobileVerifierCheck? = null
    private var verifierGeneration = UUID.randomUUID()
    /** The list head the background device round last ran at, since the app last came to the foreground. */
    private var deviceRoundHead: String? = null
    private var deviceRoundJob: Job? = null
    /** The list head the other managers last got their keys at ([handOnKeys]), since the app started. */
    private var keysHandedHead: String? = null
    private var integrationReview: MobileIntegrationApproval? = null
    private var integrationChangeId: Int? = null
    private var managesList = false
    private var managerRequestAvailable = false
    private var managerRequestApproved = false
    private var managerSetup: MobileManagerActivation? = null
    private var managerAccessScreen: MobileManagerAccessScreen? = null
    /** An enrolled member that doesn't manage, so it can answer a manager offer. */
    private var managerOfferAvailable = false
    /** A manager's open offer to this phone, seen at the last directory refresh. */
    private var managerOfferReceived = false
    /** This manager phone's own offer while it's open, or accepted and not yet finished. */
    private var managerOfferMade: MobileManagerOfferMade? = null
    private var managerOfferJob: Job? = null
    private var localDeviceID = ""
    private var trustedDevices = emptyList<MobileTrustedDevice>()
    /** Station's word on the account's devices, by device ID, from the last home link. Shown only. */
    private var stationDevices = emptyMap<String, MobileStationDevice>()
    /** The repos' names as Git spells them, by key, as the groups were last read. */
    private var repoLabels: Map<*, *> = emptyMap<String, String>()
    private var recoveryRequests = emptyList<MobileRecoveryRequest>()
    /** The newest `k_backup`'s first kid and kid count, and whether a rotation is due, at the last directory. */
    private var keyCurrent: String? = null
    private var keyListed = 0
    private var keyDue = false
    private val keyRotation = MobileKeyRotationRunner(System::currentTimeMillis)
    private val directoryUnavailable = "Could not verify the device list. Refresh to try again."
    private var directoryJob: Job? = null
    private val identityLock = Mutex()
    private var homeJob: Job? = null
    private var homeHosts = emptySet<String>()
    private var homeRelay: MobileHomeRelay? = null
    private val custody: MobileCustody by lazy { MobileCustody(custodyEnvironment(), accountScope) }
    private val channelApproval = MobileChannelApproval(accountScope, android.os.SystemClock::elapsedRealtime)
    private var custodyLog: Pair<String, uniffi.atem_client_ffi.MembershipLog>? = null
    /** The last directory's custody scope; a failed refresh keeps it, so open prompts and removals stay. */
    private var custodyKnown: MobileCustody.Scope? = null
    private var foreground = false
    /** In front and interactive: when a manager request on screen counts as seen and the inbox is polled. */
    private var resumed = false
    private val managerRequests = MobileManagerRequestPoller(::managerRequestInbox) { revision++; events?.success(snapshot()) }
    private var managerRequestJob: Job? = null
    /** Flutter shows a host list, for this context. */
    private var hostListShown = false
    private data class PresenceScope(val account: MobileAccountAuth, val owner: String, val genesis: String)
    private var presence: Pair<PresenceScope, MobileHostPresence>? = null
    private var presenceJob: Job? = null

    private val managerSetupAvailable get() = listEraBegun

    override fun onCreate(savedInstanceState: Bundle?) {
        // FlutterActivity configures the engine inside onCreate.
        restored = savedInstanceState != null
        // A session's link is opened once, not each time Android brings Astation back.
        if (restored || (intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) intent?.data = null
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        uniffiEnsureInitialized()
        try { MobileListEra(this).begin(); listEraBegun = true }
        catch (_: Exception) { notice = "Astation could not finish updating. Close it, then open it again." }
        developmentBuild = applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
        openTarget = MobileOpenTarget.requested(developmentBuild, restored, intent?.flags ?: 0,
            intent?.getStringExtra(MobileOpenTarget.EXTRA))
        environment = if (developmentBuild) getPreferences(MODE_PRIVATE)
            .getString("environment", "development") ?: "development" else "production"
        val station = savedStation(environment)
        if (MobileOAuthConfig.validOrigin(station)) {
            account = MobileAccountAuth(this, MobileOAuthConfig(environment == "development", station))
        } else notice = "Choose a valid registered Station to sign in."
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "build.agora.astation/mobile.v1").setMethodCallHandler(::handle)
        EventChannel(messenger, "build.agora.astation/workspace.v1").setStreamHandler(this)
        EventChannel(messenger, "build.agora.astation/files.v1").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { fileEvents = sink }
            override fun onCancel(arguments: Any?) { fileEvents = null }
        })
        EventChannel(messenger, "build.agora.astation/talk.v1").setStreamHandler(discussion)
        EventChannel(messenger, "build.agora.astation/session.v1").setStreamHandler(meeting)
        flutterEngine.platformViewsController.registry.registerViewFactory("build.agora.astation/screen", MobileScreenViews(meeting::picture))
        talkAsks = MethodChannel(messenger, "build.agora.astation/talk-asks.v1")
        signaling = MobileSignaling(MethodChannel(messenger, "build.agora.astation/canvas.v1"), accountScope)
        EventChannel(messenger, "build.agora.astation/commands.v1").setStreamHandler(commands)
        accountScope.launch(Dispatchers.IO) { filePicker.removeLeftovers() }
        val active = account ?: return
        restoring = accountScope.launch {
            val failure = try { active.restore(); null } catch (error: Exception) { error }
            if (account !== active) return@launch
            notice = failure?.let(::safeError)
            publish(reset = true)
            // Not here: Flutter waits for this job before it shows anything.
            if ((failure as? MobileLoginFailure)?.code == "unavailable") accountScope.launch { restoreOnceReached(active) }
        }
    }

    private suspend fun restoreOnceReached(active: MobileAccountAuth) {
        val failure = try {
            if (!onceReached({ account === active && active.subject == null }, { foreground && !active.authorizing }, active::restore)) return
            null
        } catch (error: Exception) { error }
        if (account !== active || active.authorizing) return
        notice = failure?.let(::safeError)
        publish(reset = true)
    }

    private fun savedStation(environment: String) = getPreferences(MODE_PRIVATE).getString("station.$environment", null)
        ?: MobileOAuthConfig.builtInStation(environment == "development")

    private fun selectServer(selected: String, station: String, result: MethodChannel.Result) {
        if (!MobileOAuthConfig.validOrigin(station)) {
            result.error("invalid_station", "Enter the registered HTTPS Station origin.", null)
            return
        }
        if (selected == environment && station == account?.config?.station) { result.success(null); return }
        val development = selected == "development"
        val next = MobileAccountAuth(this, MobileOAuthConfig(development, station))
        cancelPendingLogin()
        managerJob?.cancel()
        val active = account
        accountScope.launch {
            try {
                discussion.finish(ROOM_ENDS)
                meeting.accountLeaves(ROOM_ENDS)
                if (account !== active) throw MobileLoginFailure("changed")
                active?.signOut()
                next.signOut()
                filePicker.pictures.removeOriginals()
                val edit = getPreferences(MODE_PRIVATE).edit().putString("environment", selected)
                if (station == MobileOAuthConfig.builtInStation(development)) edit.remove("station.$selected")
                else edit.putString("station.$selected", station)
                if (!edit.commit()) throw MobileLoginFailure("storage")
                active?.dispose()
                environment = selected
                account = next
            } catch (error: Exception) {
                next.dispose()
                notice = safeError(error)
                publish(reset = true)
                result.error("account_error", notice, null)
                return@launch
            }
            notice = null
            publish(reset = true)
            result.success(null)
        }
    }

    private fun snapshot(): Map<String, Any?> {
        val present = hostPresence()
        val workspaces = hostDirectory.mapNotNull { (id, trust) -> agentWorkspaces[id]?.takeIf { it.trust == trust } }
        val access = workspaces.mapNotNull { it.access }
        return mapOf(
            "bridgeVersion" to 1, "context" to contextId, "revision" to revision, "appVersion" to appVersion,
            "groupsFolded" to getPreferences(MODE_PRIVATE).getBoolean("groupsFolded", false),
            "canChangeEnvironment" to developmentBuild,
            "station" to (account?.config?.station ?: savedStation(environment)),
            "environment" to environment, "account" to account?.let { active ->
                active.subject?.let { mapOf("id" to it, "name" to active.profile?.name, "picture" to active.profile?.picture) }
            },
            "access" to (access.find { it == "control" } ?: access.firstOrNull() ?: managerAccess),
            "deviceName" to MobilePhoneName.current(this), "deviceId" to localDeviceID, "deviceListGenesis" to deviceListGenesis,
            "deviceListHead" to deviceListHead,
            "loginAvailable" to (account != null),
            "enrollmentAvailable" to managerSetupAvailable,
            "hostPairingAvailable" to hostPairingAvailable,
            "keyStatus" to keyStatus()?.presentation, "recoveryKeyStale" to recoveryKeyStale(),
            "deviceInvitationAvailable" to deviceInvitationAvailable,
            "recoveryKitAvailable" to recoveryKitAvailable,
            "managesDeviceList" to managesList, "trustedDevices" to trustedDevices.map { it.presentation(stationDevices[it.device]) },
            "managerRequestAvailable" to (managerSetupAvailable && managerAccess == "enrolled" &&
                (managerRequestAvailable || managerOfferAvailable)),
            "managerRequestApproved" to managerRequestApproved, "managerSetup" to managerSetup?.wire,
            "setupUnfinished" to (managerSetupAvailable && managerAccess == "enrolled" && setupUnfinished),
            "managerOffer" to managerOfferMade?.takeIf { managesList }?.let {
                mapOf("device" to it.target, "expires" to it.offer.body.expires, "accepted" to it.accepted)
            },
            "managerOfferReceived" to (managerSetupAvailable && managerAccess == "enrolled" && managerOfferAvailable && managerOfferReceived),
            "integrationReviewAvailable" to managesList,
            "hosts" to hostDirectory.map { (id, trust) ->
                val workspace = agentWorkspaces[id]?.takeIf { it.trust == trust }
                if (workspace?.welcomed == true) hostNames.put(id, workspace.hostName)
                mapOf("id" to id, "name" to id, "hostName" to hostNames.get(id), "platform" to "Atem host", "trustGeneration" to trust,
                    // No status until Station first answers; with no poller, no host is present.
                    "status" to MobileHostStatus.of(open = workspace?.online == true, opening = workspace?.connecting == true,
                        failed = workspace?.failed == true, present = if (present == null) false else present.present(id))?.wire,
                    "attachment" to workspace?.attachment, "activityChanges" to (workspace?.activityChanges ?: 0),
                    "load" to workspace?.takeIf { it.online }?.load?.presentation,
                    "schedules" to hostSchedules[id to trust]?.presentation().orEmpty(),
                    "schedulesRead" to (hostSchedules[id to trust]?.isRead == true), "canSchedule" to (workspace?.canSchedule == true),
                    "workspaceLaunchAvailable" to (workspace?.supportsWorkspaces == true),
                    "lastLaunch" to workspace?.lastLaunch,
                    "connectionNotice" to workspace?.notice, "profileNotice" to workspace?.profileNotice,
                    "profileReconnectRequired" to (workspace?.profileReconnectRequired == true),
                    "pairedOn" to addedHosts[id]?.by?.let { if (it == localDeviceID) "this phone" else stationDevices[it]?.name },
                    "machineProof" to addedHosts[id]?.machine)
            },
            "agents" to workspaces.flatMap { it.agents() }, "profiles" to workspaces.flatMap { it.profiles },
            "savedChats" to account?.subject?.takeIf { managerAccess == "enrolled" && agentsInUse }?.let { owner ->
                recentChats.filter { hostDirectory[it.target.host] == it.target.trust }.map { it.presentation(owner) }
            }.orEmpty(),
            "approvals" to workspaces.flatMap { it.approvals() }, "recoveryRequests" to recoveryRequests.map { it.presentation() },
            "managerRequests" to if (managesList && managerAccess == "enrolled") managerRequests.due.map { it.presentation() } else emptyList(),
            "conversations" to workspaces.flatMap { it.conversations() } + fileRows.waitingChats(fileSender.messages,
                workspaces.mapNotNull { it.followedChat }.toSet(), hostDirectory, account?.subject.orEmpty()) { agentWorkspaces[it]?.online == true },
            "rules" to workspaces.flatMap { it.rules() },
            "notice" to (notice ?: if (managerAccess == "notEnrolled") "Verify this device before connecting to your agents." else null)
        ) + custody.presentation()
    }

    /** Station's host presence for the signed-in list, kept while the list stays the same. */
    private fun hostPresence(): MobileHostPresence? {
        val active = account
        val owner = active?.subject
        val genesis = deviceListGenesis
        if (active == null || owner == null || genesis == null || managerAccess != "enrolled") {
            presenceJob?.cancel()
            presenceJob = null
            presence = null
            return null
        }
        val scope = PresenceScope(active, owner, genesis)
        if (presence?.first != scope) {
            presenceJob?.cancel()
            presenceJob = null
            presence = scope to MobileHostPresence(read = {
                fun current() = inUse && account === active && active.subject == owner && deviceListGenesis == genesis
                val answer = active.hostPresence(owner, genesis, ::current)
                if (managesList) accountScope.launch { if (current()) custody.secondCopies(answer.copies) }
                answer.connected
            }, now = android.os.SystemClock::elapsedRealtime, changed = { revision++; events?.success(snapshot()) })
        }
        updatePresencePolling()
        return presence?.second
    }

    /** Polls only while Flutter needs it and Astation is in use. */
    private fun updatePresencePolling() {
        val polled = presence?.second
        if (polled == null || !hostListShown || !inUse || account?.authorizing == true) {
            presenceJob?.cancel()
            presenceJob = null
            return
        }
        if (presenceJob?.isActive == true) return
        // Dispatched, not immediate: a poll that announces at once would re-enter snapshot() before presenceJob is set.
        presenceJob = accountScope.launch(Dispatchers.Main) { while (isActive) delay(polled.poll()) }
    }

    private fun publish(reset: Boolean = false) {
        if (reset) {
            contextId = UUID.randomUUID().toString()
            hostListShown = false
        }
        val active = account
        val owner = active?.subject
        val changed = reset || managerContext != (active to owner)
        if (changed) {
            integrationReview = null
            retireVerifierCheck()
            deviceRoundJob?.cancel()
            deviceRoundHead = null
            discussion.end()
            meeting.accountLeft()
            disconnectAgents()
            commands.forget()
            hostTasks.clear()
            hostSchedules.clear()
            hostNeeds.clear()
            fileSender.clear()
            dropFiles(pickedFiles.keys.toList())
            // A new one, so nothing a closing connection still hears is kept for the next account.
            hostRepos = MobileHostRepos()
            recentChats = emptyList()
            directoryJob?.cancel()
            homeJob?.cancel()
            homeHosts = emptySet()
            stationDevices = emptyMap()
            repoLabels = emptyMap<String, String>()
            custodyKnown = null
            custody.reset()
            channelApproval.clear()
            custodyLog = null
            managerRequestJob?.cancel()
            managerRequestJob = null
            managerRequests.clear()
            hostDirectory = emptyMap()
            deviceListGenesis = null
            deviceListHead = null
            recoveryRequests = emptyList()
            trustedDevices = emptyList()
            localDeviceID = ""
            hostPairingAvailable = false
            deviceInvitationAvailable = false
            recoveryKitAvailable = false
            setupUnfinished = false
            managesList = false
            managerRequestAvailable = false
            managerRequestApproved = false
            managerSetup = null
            managerOfferAvailable = false
            managerOfferReceived = false
            managerOfferMade = null
            managerOfferJob?.cancel()
            keyCurrent = null
            keyListed = 0
            keyDue = false
        }
        if (active == null || owner == null || !managerSetupAvailable) {
            managerContext = null
            managerAccess = "notEnrolled"
        } else if (managerContext != (active to owner) || reset) {
            managerAccess = try {
                MobileDeviceIdentity.open(this, active.config.issuer, owner, existingOnly = true).use { identity ->
                    val saved = identity.homeCheckpoint(active.config.station)
                    when {
                        saved == null -> "notEnrolled"
                        saved.has("join_invitation") -> if (MobileDeviceApplicant.expired(saved, System.currentTimeMillis())) "notEnrolled" else "pending"
                        saved.optBoolean("joined") -> {
                            MobileDeviceApplicant.validateJoined(saved, identity, active.config.issuer, owner, active.config.station)
                            "enrolled"
                        }
                        saved.has("restore_kit") -> if (saved.optBoolean("recovery_active")) "enrolled" else "pending"
                        saved.getBoolean("kit_saved") -> "enrolled"
                        else -> "pending"
                    }
                }
            } catch (error: MobileDeviceIdentityFailure) {
                if (error.reason == "missing_identity") "notEnrolled" else "unavailable"
            } catch (_: Exception) { "unavailable" }
            managerContext = if (managerAccess == "unavailable") null else active to owner
        }
        if (foreground && managerAccess == "enrolled" && deviceListGenesis != null) updateRecentChats()
        updateManagerRequestPolling()
        discussion.refresh()
        revision++
        events?.success(snapshot())
        if (changed) refreshHosts()
    }

    /** Polls the manager request inbox while a manager phone is resumed; otherwise stops and closes the cards.
     * True when cards closed, for a caller that doesn't publish anyway. */
    private fun updateManagerRequestPolling(): Boolean {
        if (resumed && managerSetupAvailable && managerAccess == "enrolled" && managesList && account?.subject != null) {
            if (managerRequestJob?.isActive != true) managerRequestJob = accountScope.launch {
                // A manager operation holds the device list; the reviewer reads the inbox itself meanwhile.
                while (isActive) delay(if (managerJob != null) MobileManagerRequestPoller.POLL_MS else managerRequests.poll())
            }
            return false
        }
        managerRequestJob?.cancel()
        managerRequestJob = null
        return managerRequests.clear()
    }

    private suspend fun managerRequestInbox(): MobileManagerInbox {
        val active = account
        val owner = active?.subject
        val context = contextId
        fun current() = resumed && contextId == context && account === active && active?.subject == owner && managesList &&
            managerAccess == "enrolled" && !isFinishing && !isDestroyed
        if (active == null || owner == null || !current()) throw MobileDeviceIdentityFailure("context_changed")
        return identityLock.withLock {
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            MobileDeviceIdentity.open(this, active.config.issuer, owner, existingOnly = true).use { identity ->
                MobileHomeManager(this, active, owner, identity).managerInbox(::current)
            }
        }
    }

    private fun refreshHosts(refreshProfiles: Boolean = false) {
        val active = account ?: return
        if (active.authorizing) return
        val owner = active.subject ?: return
        val pending = managerAccess == "pending"
        if (!foreground || (managerAccess != "enrolled" && !pending) || managerJob?.isActive == true) return
        val context = contextId
        directoryJob?.cancel()
        val chatChange = recentChatsChange
        directoryJob = accountScope.launch {
            fun current() = foreground && contextId == context && account === active && active.subject == owner
            suspend fun read(saved: Boolean) = identityLock.withLock {
                MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                    if (pending) {
                        val checkpoint = identity.homeCheckpoint(active.config.station)
                        if (checkpoint?.has("restore_kit") != true || !checkpoint.optBoolean("committed")) return@use null
                    }
                    MobileHomeManager(this@MainActivity, active, owner, identity).directory(saved, ::current)
                }
            }
            fun show(directory: MobileHomeManager.Directory) {
                managerAccess = "enrolled"
                hostDirectory = directory.hosts
                addedHosts = directory.added
                if (chatChange == recentChatsChange || deviceListGenesis != directory.genesis || localDeviceID != directory.localDevice)
                    recentChats = directory.recentChats
                deviceListGenesis = directory.genesis
                deviceListHead = directory.head
                localDeviceID = directory.localDevice
                custodyKnown = directory.localDevice.takeIf { it.isNotEmpty() }
                    ?.let { MobileCustody.Scope(owner, directory.genesis, it, active.config.station) }
                trustedDevices = directory.trustedDevices
                recoveryRequests = directory.recoveryRequests
                disconnectAgents(agentWorkspaces.values.filter {
                    hostDirectory[it.host] != it.trust || (it.head != null && it.head != directory.head)
                }.map { it.host })
                if (refreshProfiles) agentWorkspaces.values.forEach { it.refreshHostDetails() }
                hostPairingAvailable = directory.canPair
                deviceInvitationAvailable = directory.canInvite
                recoveryKitAvailable = directory.canExportKit
                setupUnfinished = directory.setupUnfinished
                managesList = directory.managesList
                managerRequestAvailable = directory.managerRequestAvailable
                managerRequestApproved = directory.managerRequestApproved
                managerSetup = directory.managerSetup
                managerOfferAvailable = directory.managerOffers
                directory.managerOfferReceived?.let { managerOfferReceived = it }
                managerOfferMade = directory.managerOfferMade
                keyCurrent = directory.keyCurrent
                keyListed = directory.keyListed
                keyDue = directory.keyDue
                if (notice == directoryUnavailable) notice = null
                publish()
                startHome(active, owner, directory.homeHosts)
                if (foreground) custody.startPolling()
            }
            try {
                // An opening app shows its hosts and connects them while Station is asked for the newest list.
                if (hostDirectory.isEmpty() && !pending) try { read(saved = true)?.takeIf { current() }?.let(::show) }
                catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (_: Exception) {}
                val directory = read(saved = false) ?: return@launch
                if (current()) {
                    show(directory)
                    if (directory.managesList) {
                        startDeviceRound(active, owner, directory.head)
                        handOnKeys(directory.head)
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (pending && failure is MobileDeviceIdentityFailure && failure.reason == "recovery_pending") return@launch
                // Without the network the verified list stays: its hosts are connected again under a newly read one.
                if (current() && hostDirectory.isNotEmpty() && MobileEnrollmentTransportFailure.stationAway(failure)) return@launch
                if (current()) {
                    // Removed from the verified list: stop reaching hosts and custody until set up again as a new device.
                    val removed = failure is MobileDeviceIdentityFailure && failure.reason == "device_removed"
                    if (removed) {
                        managerAccess = "revoked"
                        homeJob?.cancel()
                        custody.reset()
                    }
                    disconnectAgents()
                    recentChats = emptyList()
                    hostDirectory = emptyMap()
                    deviceListGenesis = null
                    deviceListHead = null
                    recoveryRequests = emptyList()
                    trustedDevices = emptyList()
                    localDeviceID = ""
                    hostPairingAvailable = false
                    deviceInvitationAvailable = false
                    recoveryKitAvailable = false
                    setupUnfinished = false
                    managesList = false
                    managerRequestAvailable = false
                    managerRequestApproved = false
                    managerSetup = null
                    managerOfferAvailable = false
                    managerOfferReceived = false
                    managerOfferMade = null
                    keyCurrent = null
                    keyListed = 0
                    keyDue = false
                    notice = if (removed) null else directoryUnavailable
                    publish()
                }
            }
        }
    }

    private fun startHome(active: MobileAccountAuth, owner: String, hosts: Set<String>, paired: MobileHomeRelay.Connection? = null,
        relink: Boolean = false) {
        if (!relink && paired == null && homeHosts == hosts && homeJob?.isActive == true) return
        val previous = homeJob
        previous?.cancel()
        homeHosts = hosts
        val context = contextId
        fun current() = (agentsInUse || credential != null) && contextId == context && managerSetupAvailable &&
            managerAccess == "enrolled" && managerJob == null && account === active && active.subject == owner && !isDestroyed && !isFinishing
        if (!current() || hosts.isEmpty()) { paired?.room?.close(); return }
        val relay = MobileHomeRelay(this, active, owner, identityLock, ::current, custody) { devices ->
            if (current() && stationDevices != devices) { stationDevices = devices; publish() }
        }
        homeRelay = relay
        homeJob = accountScope.launch {
            previous?.join()
            var initial = paired
            var retry = 2_000L
            val reconnecting = "Reconnecting to Station for host unlock requests."
            // Not again behind another app: hosts end their agents' channels as a new home link greets them, and a discussion
            // needs those.
            while (current() && (foreground || credential != null)) {
                val started = android.os.SystemClock.elapsedRealtime()
                try { relay.serve(hosts, initial) { if (current() && notice == reconnecting) { notice = null; publish() } } }
                catch (cancelled: kotlinx.coroutines.TimeoutCancellationException) { /* Retry a timed-out registration. */ }
                catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (_: Exception) { /* A new socket must authenticate before hosting resumes. */ }
                initial = null
                if (current()) {
                    if (notice != reconnecting) { notice = reconnecting; publish() }
                    if (android.os.SystemClock.elapsedRealtime() - started >= 60_000) retry = 2_000
                    delay(retry)
                    retry = (retry * 2).coerceAtMost(30_000)
                }
            }
        }.also { job -> job.invokeOnCompletion { paired?.room?.close() } }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "takeOpenTarget") { result.success(openTarget); openTarget = null; return }
        if (call.method == "watchHostPresence") {
            if (call.argument<String>("context") == contextId) {
                hostListShown = call.argument<Boolean>("visible") == true
                updatePresencePolling()
            }
            result.success(null)
            return
        }
        if (account?.authorizing == true && call.method !in HUSHING) {
            if (call.method == "refresh" || call.method == "setForeground") { result.success(null); return }
            if (call.method !in listOf("readState", "signOut", "selectEnvironment", "selectStation")) {
                result.error("busy", "Finish the current sign-in first.", null); return
            }
        }
        when (call.method) {
            // Before the saved sign-in is read it would show the sign-in page.
            "readState" -> accountScope.launch { restoring?.join(); result.success(snapshot()) }
            "refresh", "setForeground" -> {
                if (account?.subject == null || (call.method == "setForeground" && call.argument<Boolean>("foreground") != true)) result.success(null)
                else accountOperation(result) { it.refresh(); refreshHosts(refreshProfiles = call.method == "refresh"); null }
            }
            "signIn", "switchAccount" -> {
                if (loginResult != null || account?.authorizing == true) { result.error("busy", "Finish the current sign-in first.", null); return }
                val active = account ?: run { result.error("unavailable", "Sign-in is unavailable.", null); return }
                loginResult = result
                accountScope.launch {
                    try {
                        if (call.method == "switchAccount") {
                            discussion.finish(ROOM_ENDS)
                            meeting.accountLeaves(ROOM_ENDS)
                            directoryJob?.cancel(); homeJob?.cancel(); managerJob?.cancel(); disconnectAgents()
                            retireVerifierCheck()
                        }
                        val intent = active.signInIntent(call.method == "switchAccount")
                        if (account !== active || loginResult !== result) throw MobileLoginFailure("changed")
                        val code = nextLoginRequest
                        nextLoginRequest = if (code == 4379) 3200 else code + 1
                        loginRequest = code
                        startActivityForResult(intent, code)
                    }
                    catch (error: Exception) {
                        if (loginResult === result) {
                            loginResult = null
                            loginRequest = null
                            val failure = runCatching { active.cancelSignIn() }.exceptionOrNull() as? Exception ?: error
                            notice = safeError(failure); publish()
                            refreshHosts()
                            result.error("account_error", safeError(failure), null)
                        }
                    }
                }
            }
            "signOut" -> {
                cancelPendingLogin()
                accountOperation(result, reset = true) { discussion.finish(ROOM_ENDS); meeting.accountLeaves(ROOM_ENDS); it.signOut(); filePicker.pictures.removeOriginals(); null }
            }
            "verifyLogin" -> {
                if (!developmentBuild) result.notImplemented()
                else accountOperation(result) { it.verifyLogin() }
            }
            "selectEnvironment" -> {
                val selected = call.argument<String>("environment")
                if (!developmentBuild || selected !in listOf("development", "production")) {
                    result.error("invalid_environment", "Server selection is available in development builds.", null)
                    return
                }
                selectServer(selected!!, savedStation(selected), result)
            }
            "selectStation" -> {
                val station = call.argument<String>("station")
                if (call.argument<String>("context") != contextId || station == null) {
                    result.error("context_changed", "Open Station settings again.", null)
                    return
                }
                selectServer(environment, station, result)
            }
            // A backgrounded Android app keeps its host connection, so a sign-in
            // page may open in the browser like any other link.
            "openExternal", "openSignIn" -> {
                val uri = call.argument<String>("url")?.let(Uri::parse)
                val web = uri?.scheme == "https" || (uri?.scheme == "http" && call.method == "openExternal")
                if (uri == null || !web || uri.host.isNullOrEmpty() || uri.userInfo != null) {
                    result.error("invalid_url", "This link cannot be opened safely.", null)
                    return
                }
                try { startActivity(Intent(Intent.ACTION_VIEW, uri)); result.success(null) }
                catch (_: android.content.ActivityNotFoundException) {
                    result.error("browser_unavailable", "Install a browser to open this link.", null)
                }
            }
            "enrollDevice" -> startManagerSetup(result)
            "renameDevice" -> {
                val name = call.argument<String>("name")
                if (call.argument<String>("context") != contextId || name == null) {
                    result.error("context_changed", "Open This Phone again.", null); return
                }
                if (!MobilePhoneName.save(this, name)) {
                    result.error("invalid_name", "Use a shorter name, without tabs, line breaks or other control characters.", null)
                    return
                }
                // The home link registers again, so Station shows the new name.
                val active = account
                val owner = active?.subject
                if (active != null && owner != null && homeJob?.isActive == true) startHome(active, owner, homeHosts, relink = true)
                publish()
                result.success(null)
            }
            "foldGroups" -> {
                getPreferences(MODE_PRIVATE).edit().putBoolean("groupsFolded", call.argument<Boolean>("folded") == true).apply()
                publish()
                result.success(null)
            }
            "forgetRemovedDevice" -> {
                val active = account
                val owner = active?.subject
                if (active == null || owner == null || !managerSetupAvailable || managerAccess != "revoked" ||
                    call.argument<String>("account") != owner || call.argument<String>("context") != contextId) {
                    result.error("context_changed", "Open Account again and retry.", null); return
                }
                val context = contextId
                accountOperation(result, reset = true) { selected ->
                    fun current() = contextId == context && account === selected && selected.subject == owner
                    identityLock.withLock {
                        MobileDeviceIdentity.open(this@MainActivity, selected.config.issuer, owner, existingOnly = true).use { identity ->
                            require(MobileHomeManager(this@MainActivity, selected, owner, identity).removed(::current))
                            identity.forget()
                        }
                    }
                    null
                }
            }
            "pairHost" -> startHostPairing(call.argument<String>("context"), result)
            "inviteDevice" -> inviteDevice(call, result)
            "reviewManagerRequests" -> reviewManagerRequests(call, result)
            "requestManagerAccess" -> requestManagerAccess(call, result)
            "takeManagerKeys" -> takeManagerKeys(call, result)
            "showRecoveryKit", "showEncryptionRecoveryKey" -> showRecoveryDocument(call, result)
            "dismissCustodyNotice" -> {
                val id = call.argument<String>("id")
                if (call.argument<String>("context") != contextId || custodyScope() == null || id == null || id.toByteArray().size > 64) {
                    result.error("context_changed", "This request has ended.", null); return
                }
                custody.dismissNotice(id)
                result.success(null)
            }
            "hostLock", "lockHost", "endHostSessions", "unlockHost", "denyHostUnlock", "setAutomaticUnlock" -> hostLock(call, result)
            "agentRequests", "answerAgentRequest", "replyToAgentRequest" -> agentRequests(call, result)
            "sessionAccesses", "removeSessionAccess" -> sessionAccess(call, result)
            "retryHostRemoval", "cancelHostRemoval", "dismissHostRemoval" -> {
                val host = call.argument<String>("host")
                if (call.argument<String>("context") != contextId || custodyScope() == null || host == null || host.toByteArray().size > 128) {
                    result.error("context_changed", "This removal has ended.", null); return
                }
                when (call.method) {
                    "retryHostRemoval" -> custody.retryRemoval(host)
                    "cancelHostRemoval" -> { accountScope.launch { custody.cancelRemoval(host); result.success(null) }; return }
                    else -> custody.dismissRemoval(host)
                }
                result.success(null)
            }
            "changeAccountKey" -> changeAccountKey(call, result)
            // The owner confirmed in the app; no biometric prompt.
            "deleteUnreadableRows" -> {
                val kid = call.argument<String>("kid")
                val count = call.argument<Int>("count")
                if (call.argument<String>("context") != contextId || custodyScope() == null || !managesList || kid == null ||
                    kid.toByteArray().size > 64 || count == null || count < 1) {
                    result.error("context_changed", "Open Account again and retry.", null); return
                }
                accountScope.launch {
                    if (custody.keyController.deleteUnreadableRows(kid, count)) result.success(null)
                    else result.error("rows_left", "Some items weren't deleted. Check how many are left, then try again.", null)
                }
            }
            "readIntegrationRevocation" -> accountScope.launch {
                try {
                    val active = requireNotNull(account)
                    val owner = requireNotNull(active.subject)
                    val id = requireNotNull(call.argument<String>("integration"))
                    val key = requireNotNull(call.argument<String>("fingerprint"))
                    fun current() = foreground && !isDestroyed && !isFinishing && account === active && active.subject == owner &&
                        managerSetupAvailable && managesList && managerAccess == "enrolled" &&
                        contextId == call.argument<String>("context") && owner == call.argument<String>("account") &&
                        deviceListGenesis != null && deviceListGenesis == call.argument<String>("genesis") &&
                        deviceListHead != null && deviceListHead == call.argument<String>("head")
                    val row = active.ownedIntegrations(owner, ::current).single { it["id"] == id && it["r9Svc"] == key }
                    require(current() && row["state"] in setOf("revoking", "revoked"))
                    result.success(mapOf("state" to row.getValue("state"), "pendingHostRevocation" to (row["pendingHostRevocation"] == true),
                        "stationRemoved" to (row["stationRemoved"] == true)))
                } catch (error: Exception) {
                    val temporary = (error as? MobileLoginFailure)?.code == "unavailable"
                    result.error(if (temporary) "portal_unavailable" else "revocation_unavailable",
                        "Refresh integrations to check Station cleanup.", null)
                }
            }
            "beginVerifierCheck", "pollVerifierCheck" -> verifierOperation(call, result)
            "reviewIntegrations", "reviewIntegrationAccess", "approveIntegrationAccess", "removeRevokedIntegration" ->
                stationCompatibility(call, result)
            "cancelIntegrationChange" -> {
                val id = call.argument<Int>("id")
                if (id != null && integrationChangeId == id && contextId == call.argument<String>("context")) managerJob?.cancel()
                result.success(null)
            }
            "endVerifierCheck" -> {
                if (verifierCheck?.id == call.argument<String>("id")) retireVerifierCheck()
                result.success(null)
            }
            "decideRecovery", "changeDeviceRole", "removeTrustedDevice", "removeHost" -> decideMembership(call, result)
            "offerManagerAccess" -> offerManagerAccess(call, result)
            "checkManagerOffer", "withdrawManagerOffer" -> managerOfferStatus(call, result)
            "finishSetup" -> finishSetup(call, result)
            "connectHost" -> connectAgents(call, result)
            "listWorkspaces", "browseWorkspace" -> accountScope.launch {
                try {
                    val workspace = requireNotNull(agentWorkspaces[call.argument<String>("host")])
                    val trust = call.argument<Number>("trustGeneration")?.toLong()
                    fun current() = foreground && isKept(workspace) && workspace.supportsWorkspaces &&
                        contextId == call.argument<String>("context") && account?.subject == workspace.owner &&
                        workspace.trust == trust &&
                        hostDirectory[workspace.host] == trust && workspace.attachment == call.argument<String>("attachment") &&
                        workspace.head == deviceListHead && workspace.head == call.argument<String>("deviceListHead")
                    require(current())
                    val folder = if (call.method == "browseWorkspace") requireNotNull(call.argument<String>("root")) to
                        requireNotNull(call.argument<String>("path")) else null
                    val page = workspace.readWorkspaces(folder)
                    require(current())
                    result.success(page)
                } catch (error: Exception) {
                    if ((error as? HostWorkRefused)?.reason == "busy") result.error("workspace_busy", "Atem is reading its folders.", null)
                    else result.error("workspace_unavailable", "Could not read workspaces on this connection.", null)
                }
            }
            "askAI" -> {
                val active = account
                val owner = active?.subject
                val ask = call.argument<Map<*, *>>("ask")
                val context = contextId
                if (call.argument<String>("context") != context || active == null || owner == null || ask == null) {
                    result.error("context_changed", null, null); return
                }
                accountScope.launch {
                    try {
                        result.success(active.askAI(owner, JSONObject(ask)) { account === active && contextId == context })
                    } catch (error: Exception) {
                        result.error(MobileMessageAI.code(error), null, null)
                    }
                }
            }
            "checkTask" -> {
                val active = account
                val owner = active?.subject
                val task = call.argument<String>("task")
                val language = call.argument<String>("language")
                val everyHours = call.argument<Int>("everyHours")
                val context = contextId
                if (call.argument<String>("context") != context || active == null || owner == null || task == null || language == null) {
                    result.error("context_changed", null, null); return
                }
                accountScope.launch {
                    try {
                        result.success(active.checkTask(owner, task, language, everyHours) { account === active && contextId == context })
                    } catch (error: Exception) {
                        result.error(MobileMessageAI.code(error), null, null)
                    }
                }
            }
            "share" -> {
                val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, call.argument<String>("text"))
                // Android takes a megabyte at most.
                try { startActivity(Intent.createChooser(send, null)); result.success(null) }
                catch (_: RuntimeException) { result.error("share_unavailable", null, null) }
            }
            "savePicture" -> accountScope.launch {
                try { savePicture(requireNotNull(call.argument<String>("name")), requireNotNull(call.argument<ByteArray>("bytes"))); result.success(null) }
                catch (_: Exception) { result.error("share_unavailable", null, null) }
            }
            "pickFiles" -> accountScope.launch {
                addFiles(call, result) {
                    check(!filePickerActivity.waiting)
                    filePicker.pick(call.argument<String>("source").orEmpty())
                }
            }
            "addFile" -> accountScope.launch {
                addFiles(call, result) {
                    listOf(filePicker.add(call.argument<String>("name").orEmpty(), requireNotNull(call.argument<ByteArray>("bytes"))))
                }
            }
            "canPasteFiles" -> result.success(filePicker.canPaste())
            "openFile" -> try { result.success(filePicker.open(call.argument<String>("id").orEmpty())) }
                catch (refusal: MobileChatFileRefusal) { result.error("file_unavailable", refusal.message, null) }
            "getFile" -> getFile(call, result)
            "stopFile" -> { fileSender.fetcher.stop(); result.success(null) }
            "dropFiles" -> { dropFiles(call.argument<List<String>>("ids").orEmpty()); result.success(null) }
            "cancelFiles" -> {
                val id = call.argument<String>("requestId").orEmpty()
                val message = fileSender.cancel(id, fileHost(id))
                if (message == null) {
                    // It waits on its host, which says whether it still has it. Then it comes back by itself.
                    val request = fileSender.messages.find { it.id == id }?.request ?: id
                    fileSender.askBack(request, agentWorkspaces.values.find { it.kept(request) != null })
                }
                message?.files?.associateByTo(pickedFiles) { it.id }
                result.success(message?.let { mapOf("text" to it.text, "files" to it.files.map(fileRows::row)) })
            }
            "retryFiles" -> {
                val id = call.argument<String>("requestId").orEmpty()
                fileSender.retry(id, call.argument<Boolean>("takeover") == true, fileHost(id))
                result.success(null)
            }
            "speak" -> readAloud.speak(call.argument<String>("text").orEmpty(), call.argument<String>("language").orEmpty(),
                call.argument<Double>("speed")?.toFloat() ?: 1f, result)
            "stopSpeaking" -> { readAloud.stop(); result.success(null) }
            "talkRepo" -> result.success(call.argument<String>("host")?.let { host ->
                call.argument<String>("folder")?.let { hostRepos.repo(it, host) }
            })
            "offersTalk" -> offersTalk(result)
            "startTalk" -> accountScope.launch { askForHeadphones(); startTalk(call, result) }
            "endTalk" -> { discussion.end(); result.success(null) }
            "muteTalk" -> { discussion.setMuted(call.argument<Boolean>("muted") == true); result.success(null) }
            "sendTalkCard" -> { discussion.sendCard(); result.success(null) }
            "editTalkCard" -> { discussion.edit(call.argument<String>("text")); result.success(null) }
            "dropTalkCard" -> { discussion.dropCard(); result.success(null) }
            "useTalkCanvas" -> { discussion.usesCanvas(); result.success(null) }
            "leaveOutTalkCanvas" -> { discussion.leaveOutCanvas(); result.success(null) }
            "tellTalkAgents" -> { discussion.tellAgents(call.argument<List<*>>("agents").orEmpty()); result.success(null) }
            "switchTalk" -> { call.argument<Map<*, *>>("target")?.let(discussion::switchTo); result.success(null) }
            "rememberTalk" -> { discussion.remember(call.argument<List<*>>("rounds").orEmpty()); result.success(null) }
            "allowTalkChat" -> { discussion.allowChat(call.argument<Boolean>("allowed") == true); result.success(null) }
            "showCommands", "hideCommands", "typeCommand", "askCommand", "askInChat", "confirmCommand", "cancelCommand", "turnCommandsOff", "stopCommand",
            "commandAppeared", "commandMessage", "commandText" -> commands(call, result)
            "addTalkPeople" -> { discussion.addPeople(); result.success(null) }
            "hearInTalk" -> { discussion.letHear(call.argument<Number>("person")?.toLong()); result.success(null) }
            "refuseTalkWish" -> { call.argument<Number>("person")?.let { discussion.notNow(it.toLong()) }; result.success(null) }
            "takeOutOfTalk" -> { call.argument<Number>("person")?.let { discussion.takeOut(it.toLong()) }; result.success(null) }
            "turnTalkLinkOff" -> { discussion.turnLinkOff(); result.success(null) }
            "bringVoiceAIBack" -> { discussion.bringVoiceAIBack(); result.success(null) }
            "drawTogether" -> { discussion.drawTogether(); result.success(null) }
            "drawAlone" -> { discussion.drawAlone(); result.success(null) }
            "shareTalkScreen" -> { discussion.shareScreen(); result.success(null) }
            "stopTalkScreen" -> { discussion.stopScreen(); result.success(null) }
            "sessionName" -> result.success(getPreferences(MODE_PRIVATE).getString(SESSION_NAME, null))
            "findSession", "endFoundSession", "startSession" -> session(call, result)
            "endSession", "leaveSession", "muteSession", "askInSession", "addSessionPeople", "turnSessionLinkOff", "takeOutOfSession", "shareSessionScreen",
            "stopSessionScreen" -> { meeting.handle(call.method, call.arguments<Map<*, *>>().orEmpty()); result.success(null) }
            "folder" -> when (val name = call.argument<String>("name")) {
                "speech", "earlier" -> result.success(File(noBackupFilesDir, name).apply { mkdirs() }.path)
                else -> result.error("unavailable", null, null)
            }
            "keepAwake" -> {
                val screen = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                if (call.argument<Boolean>("on") == true) window.addFlags(screen) else window.clearFlags(screen)
                result.success(null)
            }
            "repoKey" -> result.success(call.argument<String>("remote")?.let { MobileRepoKey.read(it) })
            "scopedItems", "saveScopedItem", "finishCredentials", "startCredentialsOver" -> scopedItems(call, result)
            "accountConnections", "saveAccountConnections" -> accountConnections(call, result)
            "agentTools", "saveAgentTools", "mcpServers", "saveMcpServer", "changeMcpKey", "deleteMcpServer" -> agentTools(call, result)
            "readMcpSettings" -> result.success(MobileCredentialCore().mcpPasted(call.argument<String>("text").orEmpty()))
            "accountGroups", "setAccountGroup", "removeAccountGroup" -> accountGroups(call, result)
            "groupActivity", "sendWorkRequest" -> accountScope.launch {
                val host = call.argument<String>("host").orEmpty()
                val workspace = agentWorkspaces[host]?.takeIf { it.online }
                fun page() = foreground && call.argument<String>("context") == contextId &&
                    account?.subject == call.argument<String>("account")
                fun current() = page() && host in hostDirectory && (workspace == null || isKept(workspace) && workspace.online &&
                    account?.subject == workspace.owner && hostDirectory[host] == workspace.trust && workspace.head == deviceListHead)
                if (!page()) {
                    result.error("context_changed", "Open the page again.", null); return@launch
                }
                try {
                    require(current())
                    // A connected host answers there; any other one over this phone's own channel to it.
                    val answer = if (call.method == "groupActivity") {
                        val group = requireNotNull(call.argument<String>("group"))
                        val after = requireNotNull(call.argument<Number>("after")).toLong()
                        (workspace?.activity(group, after) ?: custody.withHost(host, READ_ACTIVITY) { it.items.activity(group, after) })
                            .also { require(current()) }
                    } else {
                        // Once the host answers, the decision is made.
                        val id = requireNotNull(call.argument<String>("id"))
                        val request = requireNotNull(call.argument<String>("request"))
                        if (workspace != null) workspace.decide(id, request)
                        else custody.withHost(host, READ_ACTIVITY) { it.items.decide(id, request) }
                        null
                    }
                    result.success(answer)
                } catch (_: MobileCustody.Declined) {
                    result.error("owner_declined", "The request wasn’t confirmed.", null)
                } catch (error: Exception) {
                    val (code, message) = MobileHostItems.failure(error)
                    result.error(code, message, null)
                }
            }
            "schedule", "saveSchedule", "actOnSchedule" -> accountScope.launch {
                val host = call.argument<String>("host").orEmpty()
                try {
                    val workspace = requireNotNull(agentWorkspaces[host])
                    require(call.argument<String>("context") == contextId && foreground && isKept(workspace) &&
                        workspace.owner == account?.subject && call.argument<String>("account") == workspace.owner &&
                        workspace.head == deviceListHead && hostDirectory[host] == workspace.trust)
                    result.success(when (call.method) {
                        "schedule" -> workspace.schedule(requireNotNull(call.argument<String>("id")))
                        "saveSchedule" -> workspace.saveSchedule(call.arguments as Map<*, *>)
                        else -> workspace.actOnSchedule(requireNotNull(call.argument<String>("id")),
                            requireNotNull(call.argument<Number>("rev")).toLong(), requireNotNull(call.argument<String>("act")))
                    })
                } catch (error: Exception) {
                    val (code, message) = MobileHostSchedules.failure(error)
                    result.error(code, message, null)
                }
            }
            "sendTask", "removeTask" -> accountScope.launch {
                try {
                    val target = requireNotNull(call.argument<Map<*, *>>("target"))
                    val workspace = agentWorkspace(target)
                    require(call.argument<String>("context") == contextId && foreground && workspace != null &&
                        workspace.owner == account?.subject && workspace.head == deviceListHead &&
                        hostDirectory[workspace.host] == workspace.trust)
                    result.success(if (call.method == "sendTask") mapOf("taskId" to workspace.sendTask(target,
                        requireNotNull(call.argument<String>("text")), requireNotNull(call.argument<Number>("deadline")).toLong()))
                    else {
                        workspace.removeTask(target, requireNotNull(call.argument<String>("taskId")))
                        null
                    })
                } catch (error: Exception) {
                    val (code, message) = MobileHostItems.failure(error)
                    result.error(code, message, null)
                }
            }
            "launchAgent", "queryLaunch" -> {
                val workspace = agentWorkspaces[call.argument<String>("host")]
                val trust = call.argument<Any>("trustGeneration")
                try {
                    require(workspace != null && foreground && workspace.online && workspace.owner == account?.subject &&
                        call.argument<String>("context") == contextId &&
                        (trust == workspace.trust || (trust as? Int)?.toLong() == workspace.trust) &&
                        hostDirectory[workspace.host] == workspace.trust && workspace.head == deviceListHead)
                    if (call.method == "launchAgent") {
                        require(workspace.attachment != null && call.argument<String>("attachment") == workspace.attachment &&
                            call.argument<String>("deviceListHead") == workspace.head)
                        val revision = call.argument<Any>("profileRevision")
                        val auth = call.argument<Any>("auth")
                        val model = call.argument<Any>("model")
                        val group = call.argument<Any>("group")
                        require((revision is Int || revision is Long) && (auth == null || auth is String) && (model == null || model is String) &&
                            (group == null || group is String))
                        result.success(workspace.launch(requireNotNull(call.argument<String>("profileId")), (revision as Number).toLong(),
                            requireNotNull(call.argument<Map<*, *>>("workspace")), auth, model, group))
                    } else {
                        result.success(workspace.checkLaunch(requireNotNull(call.argument<String>("requestId"))))
                    }
                } catch (_: Exception) {
                    result.error("launch_unavailable", if (call.method == "launchAgent")
                        "Refresh the host and choose an agent and workspace again."
                        else "Reconnect to this host to check the saved launch.", null)
                }
            }
            "signInStart", "signInCode", "signInCancel" -> accountScope.launch {
                val workspace = agentWorkspaces[call.argument<String>("host")]
                val trust = call.argument<Any>("trustGeneration")
                fun current() = workspace != null && isKept(workspace) && foreground && workspace.online &&
                    workspace.owner == account?.subject && call.argument<String>("context") == contextId &&
                    (trust == workspace.trust || (trust as? Int)?.toLong() == workspace.trust) &&
                    hostDirectory[workspace.host] == workspace.trust && workspace.head == deviceListHead
                try {
                    require(current())
                    val (action, value) = when (call.method) {
                        "signInStart" -> "start" to requireNotNull(call.argument<String>("kind"))
                        "signInCode" -> "code" to requireNotNull(call.argument<String>("code"))
                        else -> "cancel" to null
                    }
                    val receipt = requireNotNull(workspace).signIn(requireNotNull(call.argument<String>("requestId")), action, value)
                    require(current())
                    result.success(receipt)
                } catch (error: Exception) {
                    result.error("sign_in_unavailable", (error as? AgentRequestRefused)?.message
                        ?: "Reconnect to this host to continue the sign-in.", null)
                }
            }
            "markApprovalSeen" -> {
                val target = call.argument<Map<*, *>>("target").orEmpty()
                val workspace = agentWorkspace(target)
                if (workspace != null && foreground && hasWindowFocus() && call.argument<String>("context") == contextId &&
                    managerAccess == "enrolled" && workspace.owner == account?.subject &&
                    hostDirectory[workspace.host] == workspace.trust && workspace.head == deviceListHead) {
                    try {
                        workspace.markApprovalSeen(target, call.arguments as Map<*, *>)
                    } catch (_: Exception) { /* Attendance is best effort. The approval stays pending. */ }
                }
                result.success(null)
            }
            "sendPrompt", "interruptTurn", "requestControl", "releaseControl", "stopAgent", "answerApproval", "revokeRule",
            "setModel", "sendAnyway" -> accountScope.launch {
                try {
                    val target = requireNotNull(call.argument<Map<*, *>>("target"))
                    val workspace = agentWorkspace(target)
                    check(call.argument<String>("context") == contextId && foreground && workspace != null)
                    val answer = if (call.method == "sendPrompt") {
                        val text = requireNotNull(call.argument<String>("text"))
                        val files = call.argument<List<String>>("files").orEmpty()
                        require(files.size <= 10 && workspace.owner == account?.subject)
                        workspace.send(target, text, files.map { requireNotNull(pickedFiles[it]) })
                        pickedFiles -= files.toSet()
                        null
                    } else if (call.method == "interruptTurn") {
                        workspace.interrupt(target, requireNotNull(call.argument<String>("review")))
                    } else if (call.method == "requestControl") {
                        check(workspace.owner == account?.subject && workspace.head == deviceListHead && hostDirectory[workspace.host] == workspace.trust)
                        workspace.requestControl(target, requireNotNull(call.argument<String>("attachment")))
                    } else if (call.method == "releaseControl" || call.method == "stopAgent") {
                        check(workspace.owner == account?.subject && workspace.head == deviceListHead && hostDirectory[workspace.host] == workspace.trust)
                        val lease = requireNotNull(call.argument<String>("lease"))
                        if (call.method == "stopAgent") workspace.stopAgent(target, lease) else {
                            workspace.releaseControl(target, lease)
                            null
                        }
                    } else if (call.method == "sendAnyway") {
                        workspace.sendAnyway(target)
                    } else if (call.method == "setModel") {
                        check(workspace.owner == account?.subject && workspace.head == deviceListHead && hostDirectory[workspace.host] == workspace.trust)
                        workspace.setModel(target, requireNotNull(call.argument<String>("model")))
                    } else {
                        workspace.decide(target, call.arguments as Map<*, *>, call.method == "revokeRule")
                    }
                    check(isKept(workspace) && call.argument<String>("context") == contextId && foreground)
                    result.success(answer)
                } catch (error: Exception) {
                    val message = (error as? AgentRequestRefused)?.message ?: (error as? MobileChatFileRefusal)?.message
                        ?: "Could not confirm this request. Check the connection and the agent's activity."
                    result.error("request_unavailable", message, null)
                }
            }
            "watchConversation", "loadEarlier", "leaveConversation" -> accountScope.launch {
                try {
                    require(call.argument<String>("context") == contextId && inUse)
                    val target = requireNotNull(call.argument<Map<*, *>>("target"))
                    if (call.method == "leaveConversation") agentWorkspace(target)?.leave(target)
                    else {
                        val workspace = requireNotNull(agentWorkspace(target))
                        // Only one chat is open at a time. A connection that can't send its leaving is ending.
                        if (call.method == "watchConversation") agentWorkspaces.values.filter { it !== workspace }
                            .forEach { runCatching { it.leaveChat() } }
                        workspace.watch(target, call.method == "loadEarlier")
                        if (call.method == "watchConversation") workspace.openedConversation?.let { opened ->
                            markUsed(workspace)
                            val write = updateRecentChats(opened)
                            publish()
                            write?.join()
                        }
                    }
                    result.success(null)
                } catch (_: Exception) { result.error("chat_unavailable", "Refresh the agent list and reopen the chat.", null) }
            }
            else -> result.error("not_authenticated", "Sign in and verify this device before connecting to an Atem.", null)
        }
    }

    private fun offersTalk(result: MethodChannel.Result) {
        val context = contextId
        val active = account
        accountScope.launch {
            try {
                val owner = active?.subject ?: throw MobileLoginFailure("sign_in_required")
                result.success(active.offersTalk(owner) { contextId == context && account === active })
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (error: Exception) { result.error("talk_refused", MobileTalk.problem(MobileTalkSocket.code(error)), null) }
        }
    }

    /** Without the permission a discussion's voice stays on the phone's speaker, so its answer doesn't matter here. */
    private suspend fun askForHeadphones() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val headphones = setOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLE_HEADSET)
        if (getSystemService(AudioManager::class.java).getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in headphones })
            requestPermission(android.Manifest.permission.BLUETOOTH_CONNECT)
    }

    private fun startTalk(call: MethodCall, result: MethodChannel.Result) {
        if (!foreground) return result.error("talk_refused", MobileTalk.problem(""), null)
        try {
            val context = contextId
            require(call.argument<String>("context") == context)
            val active = requireNotNull(account)
            val owner = requireNotNull(active.subject)
            val target = requireNotNull(call.argument<Map<*, *>>("target"))
            val about = requireNotNull(call.argument<Map<*, *>>("about"))
            val workspace = requireNotNull(agentWorkspace(target))
            require(workspace.canSend(workspace.target(target)))
            val voice = MobileAgoraVoice(this, screenActivity::open)
            discussion.start(requireNotNull(call.argument<Int>("id")), discussed(target, about), call.argument<List<*>>("agents").orEmpty(), voice, voice,
                MobileTalkSocket(accountScope) { active.talkLine(owner, it) }, call.argument<String>("language") ?: "en",
                active.talkRooms(owner, voice) { contextId == context && account === active })
            if (discussion.isRunning) MobileTalkService.start(this, MobileTalkService.Kind.DISCUSSION, about["chat"] as? String, discussion::end)
            result.success(null)
        } catch (_: RuntimeException) { result.error("talk_refused", MobileAgentTalkChat.REFUSED, null) }
    }

    /** Where Android's own window says. */
    private suspend fun savePicture(name: String, bytes: ByteArray) {
        val place = screenActivity.open(Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/png")
            .putExtra(Intent.EXTRA_TITLE, name))?.data ?: return
        withContext(Dispatchers.IO) { checkNotNull(contentResolver.openOutputStream(place, "wt")).use { it.write(bytes) } }
    }

    /** A session without an agent. What becomes of it shows on its own channel. */
    private fun session(call: MethodCall, result: MethodChannel.Result) {
        val context = contextId
        val active = account
        accountScope.launch {
            try {
                if (active == null) throw MobileLoginFailure("sign_in_required")
                fun owner() = active.subject ?: throw MobileLoginFailure("sign_in_required")
                fun sessions() = active.sessions(owner()) { contextId == context && account === active }
                result.success(when (call.method) {
                    "findSession" -> sessions().open()?.let { mapOf("session" to it.id, "voiceAI" to it.voiceAI, "people" to it.people) }
                    "endFoundSession" -> { sessions().end(requireNotNull(call.argument<String>("session"))); null }
                    else -> {
                        val door = requireNotNull(MobileSession.Door.of(call.argument<Map<*, *>>("door").orEmpty()))
                        if (door is MobileSession.Door.Link) getPreferences(MODE_PRIVATE).edit().putString(SESSION_NAME, door.name).apply()
                        askForHeadphones()
                        val voice = MobileAgoraVoice(this@MainActivity, screenActivity::open)
                        meeting.start(requireNotNull(call.argument<Int>("id")), door, call.argument<Boolean>("muted") == true,
                            if (door is MobileSession.Door.Link) active.guestSessions() else sessions(), voice, voice, voice)
                        if (meeting.isRunning) MobileTalkService.start(this@MainActivity, MobileTalkService.Kind.SESSION, null, meeting::close)
                        null
                    }
                })
            } catch (error: Exception) { result.error("session_refused", MobileRoomFailure.inSession(error), null) }
        }
    }

    /** An agent's chat, and its canvas on Flutter's side, for a discussion about them. */
    private fun discussed(target: Map<*, *>, about: Map<*, *>): MobileDiscussion.Chat {
        fun name(key: String) = about[key] as? String ?: ""
        val agent = requireNotNull(agentWorkspace(target)).target(target)
        val names = MobileTalkContext(name("agent"), name("chat"), about["repo"] as? String, name("host"), status = "", messages = emptyList())
        val chat = MobileAgentTalkChat(agent, names, fileSender) { agentWorkspaces[agent.host] }
        val canvas = MobileFlutterCanvas(requireNotNull(talkAsks), target) { text, ids ->
            chat.send(text, ids.mapNotNull(pickedFiles::get)).also { pickedFiles -= ids.toSet() }
        }
        return MobileDiscussion.Chat(target, chat, canvas)
    }

    /** The CMD tab and its switch. What becomes of a call shows on [commands]' own channel. */
    private fun commands(call: MethodCall, result: MethodChannel.Result) {
        val host = requireNotNull(call.argument<String>("host"))
        val session = call.argument<String>("session").orEmpty()
        val run = call.argument<String>("run").orEmpty()
        when (call.method) {
            "showCommands" -> commands.show(host, session, call.argument<String>("name").orEmpty())
            "hideCommands" -> commands.hide(host, session)
            "typeCommand" -> commands.type(host, session, call.argument<String>("text").orEmpty(), call.argument<Int>("number") ?: 0)
            "askCommand" -> commands.ask(host, call.argument<String>("session"))
            "askInChat" -> {
                val name = call.argument<String>("name").orEmpty()
                val again = call.argument<String>("again")
                val workspace = agentWorkspaces[host]?.takeIf { it.online }
                val chat = runCatching {
                    workspace?.command(requireNotNull(call.argument<Map<*, *>>("target")), call.argument<String>("text").orEmpty(),
                        name, call.argument<String>("agent").orEmpty(), call.argument<Boolean>("files") == true, again)
                }.getOrNull()
                if (chat != null) return result.success(commands.askInChat(host, chat))
                val why = if (workspace == null) "Not connected to $name." else MobileSessionCommands.STOPPED
                again?.let { fileSender.notRun(it, why) }
                return result.success(why)
            }
            "confirmCommand" -> {
                val names = MobileCommands.Names(call.argument<String>("name").orEmpty(), call.argument<String>("chat").orEmpty())
                accountScope.launch { commands.confirm(host, call.argument<String>("question").orEmpty(), names) }
            }
            "cancelCommand" -> commands.host(host).cancelQuestion()
            "turnCommandsOff" -> commands.host(host).turnOff()
            "stopCommand" -> commands.host(host).stop(run, session)
            "commandAppeared" -> commands.host(host).appeared(run, session)
            "commandMessage" -> return result.success(commands.run(host, session, run)?.let {
                val (text, file) = MobileSessionCommands.message(it, call.argument<String>("before").orEmpty())
                mapOf("text" to text, "file" to file, "name" to MobileSessionCommands.OUTPUT_FILE)
            })
            "commandText" -> return result.success(commands.run(host, session, run)?.let(MobileSessionCommands::text))
        }
        result.success(null)
    }

    /** One question for each command, whatever the phone was unlocked for before. */
    private suspend fun signCommand(request: uniffi.atem_client_ffi.SignRequest, asked: MobileSessionCommands.Question,
        names: MobileCommands.Names): ByteArray? {
        val active = requireNotNull(account)
        val owner = requireNotNull(active.subject)
        val context = contextId
        val host = MobileHostName.isolate(names.host)
        val approved = if (asked.run == null) confirmOwner("Turn on Run Commands", "Let Astation run commands on $host.")
            else confirmOwner("Run on $host?", "“${MobileHostName.isolate(asked.start)}” in ${MobileHostName.isolate(names.session)}")
        if (!approved) return null
        return identityLock.withLock {
            if (contextId != context || account !== active || active.subject != owner || !foreground) throw MobileDeviceIdentityFailure("context_changed")
            MobileDeviceIdentity.open(this, active.config.issuer, owner, existingOnly = true).use { it.signCommand(request, confirmed = true) }
        }
    }

    /** Files for the message being written, and why others can't be sent. */
    private suspend fun addFiles(call: MethodCall, result: MethodChannel.Result, pick: suspend () -> List<Result<MobileChatFile>>) {
        val context = call.argument<String>("context")
        try {
            check(context == contextId && inUse)
            val picked = pick()
            val files = picked.mapNotNull { it.getOrNull() }
            files.associateByTo(pickedFiles) { it.id }
            // Another account's message has no use for them.
            if (context != contextId) dropFiles(files.map { it.id })
            result.success(if (context != contextId) emptyList() else picked.map { one ->
                one.fold(fileRows::row) { mapOf("name" to "", "refusal" to ((it as? MobileChatFileRefusal)?.message ?: "This file can’t be read.")) }
            })
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (error: Exception) {
            result.error("files_unavailable", (error as? MobileChatFileRefusal)?.message ?: "Couldn’t add files. Try again.", null)
        }
    }

    /** The answer says why a message's file isn't here, or that it is and opens. */
    private fun getFile(call: MethodCall, result: MethodChannel.Result) {
        val asked = try {
            MobileSentFile.read(call.argument<Map<*, *>>("file").orEmpty()) to MobileChatTarget.named(call.argument<Map<*, *>>("target").orEmpty())
        } catch (_: RuntimeException) { result.success(MobileChatFileFetcher.Outcome.NOT_FOUND.wire); return }
        val (file, target) = asked
        fileSender.fetcher.get(file, target, agentWorkspaces[target.host]) { outcome ->
            accountScope.launch {
                // Astation itself shows a picture that has its small copy.
                if (outcome == MobileChatFileFetcher.Outcome.HERE && file.isPicture && filePicker.pictures.path(file.id) == null) {
                    withContext(Dispatchers.IO) { filePicker.pictures.keepSmall(file) }
                    publish()
                }
                result.success(outcome.wire)
            }
        }
    }

    private fun dropFiles(ids: List<String>) = ids.mapNotNull(pickedFiles::remove).forEach { filePicker.pictures.remove(it.id) }

    /** The connection to the host of a message with files. */
    private fun fileHost(id: String) = fileSender.messages.find { it.id == id }?.let { agentWorkspaces[it.target.host] }

    /** A host's lock, on its page. */
    private fun hostLock(call: MethodCall, result: MethodChannel.Result) {
        val host = call.argument<String>("host")
        fun current() = foreground && managesList && custodyScope() != null && call.argument<String>("context") == contextId &&
            call.argument<String>("account") == account?.subject
        if (!current() || host == null || host !in hostDirectory) {
            result.error("context_changed", "Open the page again.", null); return
        }
        accountScope.launch {
            try {
                when (call.method) {
                    "hostLock" -> { result.success(custody.hostLock(host)); return@launch }
                    // End Now is a lock by hand: no call ends one session's unlock alone.
                    "lockHost", "endHostSessions" -> custody.lockHost(host)
                    "unlockHost" -> custody.unlockHost(host, call.argument<String>("session"),
                        requireNotNull(call.argument<String>("reason")))
                    "denyHostUnlock" -> custody.denyHostUnlock(host, requireNotNull(call.argument<String>("request")))
                    else -> {
                        val on = requireNotNull(call.argument<Boolean>("on"))
                        val reason = call.argument<String>("reason")
                        custody.setAutomaticUnlock(host, on) {
                            current() && confirmOwner("Unlock automatically", requireNotNull(reason)) && current()
                        }
                    }
                }
                result.success(null)
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (error: Exception) {
                val (code, message) = MobileHostLocks.failure(error)
                result.error(code, message, null)
            }
        }
    }

    /** Agents' requests for access and what else they need ([MobileCredRequests], [MobileAgentNeeds]), and the owner's answers. */
    private fun agentRequests(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val replying = call.method == "replyToAgentRequest"
        val answering = call.method == "answerAgentRequest"
        val request = call.argument<Map<*, *>>("request")
        val id = request?.get("id") as? String
        val host = request?.get("host") as? String
        val answer = if (answering) MobileCredRequests.answer(call.argument<String>("answer")) else null
        val writes = answer != null && answer != uniffi.atem_client_ffi.CredAnswer.DENIED
        fun current() = context == contextId && account === active && active?.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        if (active == null || owner == null || !current() || call.argument<String>("account") != owner || !managesList ||
            custodyScope() == null || (answering && answer == null) ||
            ((answering || replying) && (id == null || host == null || host !in hostDirectory)) || (writes && managerJob != null)) {
            result.error(MobileCredentialStore.CONTEXT_CHANGED, "Review the request again.", null); return
        }
        val job = accountScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                if (answering) {
                    val outcome = custody.answerCredRequest(requireNotNull(host), requireNotNull(id), requireNotNull(answer)) { open ->
                        homeJob?.cancelAndJoin()
                        directoryJob?.cancelAndJoin()
                        withCredentials(active, owner, ::current, reading = false, confirm = { summary ->
                            // The answer may need a channel of its own: this confirmation counts for it too.
                            current() && foreground && channelApproval.fresh { confirmOwner("Change Atem credentials", summary) }
                        }) { custodian ->
                            val store = MobileCredentialStore(custodian)
                            suspend fun <T> agora(use: suspend (MobileConnectionsPage) -> T): T =
                                use(MobileConnectionsPage(store, active.agoraPortal(owner, ::current)))
                            store.approve(open.request, open.host, answer, { appId -> agora { it.projectName(appId) } }) { reference ->
                                agora { it.key(reference) }
                            }
                        }
                    }
                    result.success(MobileCredRequests.outcome(outcome))
                } else if (replying) {
                    val session = requireNotNull(request?.get("session") as? String)
                    val text = requireNotNull(call.argument<String>("text"))
                    val workspace = agentWorkspaces[host]?.takeIf { it.online }
                    if (workspace != null) workspace.reply(requireNotNull(id), session, text)
                    else custody.withHost(requireNotNull(host), "Reply to an agent") { it.reply(requireNotNull(id), session, text) }
                    result.success(null)
                } else {
                    val rows = agentRequestRows()
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    result.success(mapOf("requests" to rows))
                }
            } catch (error: Exception) {
                val (code, message) = MobileAgentRequests.failure(error, replying)
                result.error(code, message, null)
            } finally {
                if (writes) {
                    managerJob = null
                    refreshHosts()
                }
            }
        }
        // Set before the job runs, so one that fails before it first suspends still clears it.
        if (writes) managerJob = job
        job.start()
    }

    /** What the cards show, oldest first. */
    private suspend fun agentRequestRows(): List<Map<String, Any>> {
        val asked = custody.credRequests().filter { it.host in hostDirectory }.map { row ->
            row.request.createdAt.toLong() to MobileAgentRequests.row(row, row.request.sessionId?.let { sessionName(row.host, it) })
        }
        val needs = hostNeeds.filterKeys { (host, trust) -> hostDirectory[host] == trust }.flatMap { (key, needs) ->
            val (host, trust) = key
            val workspace = agentWorkspaces[host]?.takeIf { it.trust == trust && it.online }
            needs.open().filter { workspace == null || workspace.runs(it.session) }
                .map { it.createdAt to MobileAgentRequests.row(host, it, sessionName(host, it.session)) }
        }
        return (asked + needs).sortedBy { it.first }.map { it.second }
    }

    /** What single sessions can use, and Remove, which only takes access away, so nobody is asked. */
    private fun sessionAccess(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val removing = call.method == "removeSessionAccess"
        val removed = if (removing) MobileCredentialStore.SessionAccess.parse(call.argument<Map<*, *>>("access")?.get("id") as? String) else null
        fun current() = context == contextId && account === active && active?.subject == owner && foreground && !isFinishing && !isDestroyed
        if (active == null || owner == null || !current() || call.argument<String>("account") != owner || !managesList ||
            custodyScope() == null || (removing && removed == null)) {
            result.error(MobileCredentialStore.CONTEXT_CHANGED, "Go back and open this page again.", null); return
        }
        accountScope.launch {
            try {
                if (removing) {
                    withCredentials(active, owner, ::current, reading = false) { MobileCredentialStore(it).endSessionAccesses { row -> row == removed } }
                    result.success(null)
                } else {
                    val rows = withCredentials(active, owner, ::current, reading = true) { MobileCredentialStore(it).sessionAccesses() }
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    result.success(mapOf("accesses" to rows.map { MobileAgentRequests.row(it, sessionName(it.host, it.session)) }))
                }
            } catch (error: Exception) {
                val (code, message) = MobileCredentialStore.failure(error, removing)
                result.error(code, message, null)
            }
        }
    }

    /**
     * Sessions of a connected host went: what they had for themselves alone goes too, with nobody asked. A try that
     * fails is made again when the sessions are next listed.
     */
    private fun endSessionAccess() {
        val active = account ?: return
        val owner = active.subject ?: return
        if (!managesList || custodyScope() == null) return
        endedSessions = true
        if (endedSessionsJob?.isActive == true) return
        fun current() = account === active && active.subject == owner && foreground && !isFinishing && !isDestroyed
        endedSessionsJob = accountScope.launch {
            while (endedSessions && current()) {
                endedSessions = false
                try {
                    withCredentials(active, owner, ::current, reading = true) { custodian ->
                        MobileCredentialStore(custodian).endSessionAccesses { row ->
                            agentWorkspaces[row.host]?.keptSessions()?.contains(row.session) == false
                        }
                    }
                } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (_: Exception) {}
            }
        }
    }

    private suspend fun <T> withCredentials(active: MobileAccountAuth, owner: String, current: () -> Boolean, reading: Boolean,
        confirm: suspend (String) -> Boolean = { false }, use: suspend (MobileCredentialCustodian) -> T): T = identityLock.withLock {
        if (!current()) throw MobileDeviceIdentityFailure("context_changed")
        MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
            MobileHomeManager(this@MainActivity, active, owner, identity).withCredentials(current, inFront = { current() && foreground },
                confirm = confirm, keysChanged = ::handOnCredentialKeys, reading = reading,
                activated = { accountScope.launch { custody.receiveBridge(); custody.keyController.resync() } }, name = ::nameOf, use = use)
        }
    }

    /** A session by what this phone knows of its host now, or of its chats. */
    private fun sessionName(host: String, id: String): MobileSessionName? =
        agentWorkspaces[host]?.sessionName(id)
            ?: recentChats.firstOrNull { it.target.host == host && it.target.session == id }
                ?.let { MobileSessionName(MobileAgentRequests.agent(it.provider), it.name, null) }

    private fun custodyScope(): MobileCustody.Scope? {
        val active = account ?: return null
        val scope = custodyKnown ?: return null
        if (!managerSetupAvailable || managerAccess != "enrolled" || isDestroyed || active.subject != scope.owner ||
            active.config.station != scope.station) return null
        return scope
    }

    private fun custodyEnvironment() = object : MobileCustody.Environment {
        override fun scope() = custodyScope()

        private fun scoped(): Pair<MobileCustody.Scope, MobileAccountAuth> =
            (custodyScope() ?: throw MobileDeviceIdentityFailure("context_changed")) to requireNotNull(account)

        private fun current(scope: MobileCustody.Scope, active: MobileAccountAuth) =
            account === active && active.subject == scope.owner && custodyScope() == scope && !isFinishing && !isDestroyed

        private suspend fun <T> withManager(scope: MobileCustody.Scope, active: MobileAccountAuth,
            operation: suspend (MobileHomeManager, MobileDeviceIdentity) -> T): T = identityLock.withLock {
            check(current(scope, active))
            MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, scope.owner, existingOnly = true).use { identity ->
                require(identity.deviceId == scope.device)
                operation(MobileHomeManager(this@MainActivity, active, scope.owner, identity), identity)
            }
        }

        // The stored list, read again whenever the directory shows a new head.
        private suspend fun membership(refresh: Boolean): uniffi.atem_client_ffi.MembershipLog {
            val (scope, active) = scoped()
            val head = deviceListHead
            if (!refresh) custodyLog?.let { (saved, log) -> if (saved == head) return log }
            val log = withManager(scope, active) { manager, _ -> manager.custodyMembership(refresh) { current(scope, active) } }
            check(current(scope, active) && log.genesisHash() == scope.genesis)
            if (head != null && deviceListHead == head) custodyLog = head to log
            return log
        }

        override suspend fun log() = membership(false)
        override suspend fun refreshLog() = membership(true)

        override fun station(scope: MobileCustody.Scope): MobileCustodyStationApi {
            val active = requireNotNull(account)
            return MobileCustodyStation(scope.station) {
                check(current(scope, active))
                active.custodyToken(scope.owner)
            }
        }

        override suspend fun keys(scope: MobileCustody.Scope): MobileCustodyKeys {
            val active = requireNotNull(account)
            val (auth, enc) = withManager(scope, active) { _, identity -> identity.authPublicKey to identity.encryptionPublicKey }
            return MobileCustodyKeyProvider(scope.device, auth, enc, scope.station) {
                check(current(scope, active))
                MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, scope.owner, existingOnly = true)
            }
        }

        override fun store(scope: MobileCustody.Scope): MobileCustody.Store {
            val active = account?.takeIf { it.subject == scope.owner } ?: throw MobileDeviceIdentityFailure("context_changed")
            return MobileCustodyStore(this@MainActivity, MobileCustodyStore.slot(active.config.issuer, scope))
        }

        override suspend fun <T> withKeys(keys: MobileCustodyKeys, block: () -> T): T =
            identityLock.withLock { (keys as MobileCustodyKeyProvider).attach(block) }

        override suspend fun accountKeys(scope: MobileCustody.Scope): Map<String, ByteArray> {
            val active = requireNotNull(account)
            return withManager(scope, active) { manager, _ -> manager.accountKeys { current(scope, active) } }
        }

        override fun keyBook(scope: MobileCustody.Scope): MobileCustody.Store {
            val active = account?.takeIf { it.subject == scope.owner } ?: throw MobileDeviceIdentityFailure("context_changed")
            return MobileCustodyStore(this@MainActivity, MobileCustodyStore.keyBookSlot(active.config.issuer, scope))
        }

        override suspend fun <T> withKeySigner(scope: MobileCustody.Scope, block: (MobileKeySigner) -> T): T {
            val active = requireNotNull(account)
            return withManager(scope, active) { _, identity -> block(identity.keySigner()) }
        }

        override suspend fun resealGroups(scope: MobileCustody.Scope, kid: String) {
            val active = requireNotNull(account)
            withManager(scope, active) { manager, _ -> manager.resealGroups(kid) { current(scope, active) } }
        }

        override suspend fun resealRows(scope: MobileCustody.Scope, kids: List<String>, delete: Int): Int {
            val active = requireNotNull(account)
            return withManager(scope, active) { manager, _ ->
                manager.resealRows(kids, delete, hostRepos.names) { current(scope, active) }
            }
        }

        override suspend fun rotateKeys() = rotateKeysByRule(refresh = false)

        override fun sendLink(link: String, unlockId: String, body: uniffi.atem_client_ffi.UnlockAnswerBody) =
            homeRelay?.sendCustody(link, unlockId, body) == true

        override suspend fun connect(host: String, reason: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
            if (!channelApproval.live) {
                // Another prompt is up: that isn't the owner's no.
                if (credential != null || !foreground) throw java.io.IOException("The phone is busy.")
                if (!channelApproval.confirm { confirmOwner(reason, "Allow this phone to connect to your hosts.") })
                    throw MobileCustody.Declined()
            }
            return open(host, { foreground || credential != null }, { channelApproval.live }, events)
        }

        override suspend fun connectQuietly(host: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
            channelApproval.quietly()
            return open(host, { foreground || credential != null }, { channelApproval.live }, events)
        }

        // The one channel that is signed with no confirmation, and it leaves [channelApproval] as it is. Custody reaches it
        // only through MobileUnlockOnlyChannel.
        override suspend fun connectForUnlock(host: String, events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel =
            open(host, { foreground && !getSystemService(KeyguardManager::class.java).isDeviceLocked }, { true }, events)

        private suspend fun open(host: String, inUse: () -> Boolean, approved: () -> Boolean,
            events: (MobileCustody.ChannelEvent) -> Unit): MobileUnlockChannel {
            val (scope, active) = scoped()
            val trust = hostDirectory[host] ?: throw MobileDeviceIdentityFailure("context_changed")
            fun current() = current(scope, active) && inUse()
            check(current())
            val log = withManager(scope, active) { manager, _ -> manager.agentMembership(host, trust, ::current) }
            val relay = active.memberRelay(scope.owner, log.genesisHash(), host)
            val client = uniffi.atem_client_ffi.ClientConnection(host,
                uniffi.atem_client_ffi.ClientIdentity(uniffi.atem_client_ffi.PrincipalKind.NATIVE, scope.device, scope.device, null), null)
            try {
                val (info, receivedAt) = relay.authenticate(client, log, scope.device, host, trust.toULong(), ::current,
                    welcomed = { rememberHost(active, scope.owner, host, it, ::current) }) { request ->
                    withManager(scope, active) { _, identity ->
                        val signer = identity.channelSigner(android.os.SystemClock::elapsedRealtime, ::current) { approved() }
                        try { signer.sign(request, ::current) } finally { signer.invalidate() }
                    }
                }
                check(current())
                val items = MobileHostItems({ MobileHostItems.seal(client, info, it, android.os.SystemClock.elapsedRealtime().toULong()) },
                    relay::frame, tasks(scope.owner, host, trust), lists = false, agentNeeds = needs(host, trust))
                val channel = MobileCustodyChannel(relay, client, info, scope.device, items)
                events(MobileCustody.ChannelEvent.Ready(info.displayName, info.features, info.cred))
                accountScope.launch { channel.serve(receivedAt + info.authorizationMsLeft.toLong(), events) }
                return channel
            } catch (failure: Exception) {
                try { client.disconnect() } catch (_: Exception) {}
                relay.close()
                throw failure
            }
        }

        override fun hostName(host: String): String? =
            agentWorkspaces[host]?.takeIf { it.welcomed }?.hostName ?: hostNames.get(host)

        // It counts for the channel that the unlock may still need too.
        override suspend fun authenticate(reason: String) = foreground && channelApproval.fresh { confirmOwner("Approve unlock", reason) }

        override suspend fun releaseOldKey(host: String, stale: uniffi.atem_client_ffi.UnlockStaleKey) =
            foreground && dialog("Unlock $host?", MobileCustody.display(stale.text, 1000), "Release Old Key")

        override fun inFront() = foreground

        override suspend fun signHostLock(scope: MobileCustody.Scope, request: uniffi.atem_client_ffi.SignRequest,
            log: uniffi.atem_client_ffi.MembershipLog, confirmed: Boolean): ByteArray =
            withManager(scope, requireNotNull(account)) { _, identity ->
                if (!foreground) throw MobileDeviceIdentityFailure("context_changed")
                identity.signHostLock(request, log, confirmed)
            }

        override fun messageHinted(message: MobileAstationMessage) {
            needs(message.host, message.generation.toLong()).hinted(message)
            custody.needsChanged()
        }

        override fun taskHinted(hint: MobileTaskHint) {
            agentWorkspaces[hint.host]?.takeIf { it.trust.toULong() == hint.generation }?.taskHinted(hint.task)
        }

        override fun session(host: String, id: String) = sessionName(host, id)

        override suspend fun revoke(host: String, generation: ULong): Boolean {
            val (scope, active) = scoped()
            if (managerJob != null) throw MobileDeviceIdentityFailure("busy")
            fun current() = current(scope, active) && (foreground || credential != null)
            val credentials = credentialFollow(::current)
            val job = accountScope.async {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                withManager(scope, active) { manager, _ ->
                    manager.revokeHost(host, generation, ::current, credentials) {
                        current() && foreground && confirmOwner("Review device access", removeQuestion(host))
                    }
                }
            }
            managerJob = job
            try {
                val removed = try { job.await() } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    if (!job.isCancelled) throw cancelled
                    throw MobileDeviceIdentityFailure("interrupted")
                }
                if (removed && current()) {
                    credentials.missed?.let { notice = "The host was removed. $it" }
                    disconnectAgents(listOf(host))
                    hostDirectory = hostDirectory - host
                    homeHosts = homeHosts - host
                    deviceListHead = null
                    accountScope.launch { rotateKeysByRule(refresh = true) }
                }
                return removed
            } finally {
                if (managerJob === job) managerJob = null
                publish()
                refreshHosts()
            }
        }

        override suspend fun pendingRemoval(): Pair<String, ULong>? {
            val (scope, active) = scoped()
            return withManager(scope, active) { manager, _ -> manager.pendingHostRemoval { current(scope, active) } }
        }

        override suspend fun cancelRemoval(host: String) {
            val (scope, active) = scoped()
            if (managerJob != null) throw MobileDeviceIdentityFailure("busy")
            withManager(scope, active) { manager, _ -> manager.cancelHostRemoval(host) { current(scope, active) } }
        }

        override suspend fun bridge(log: uniffi.atem_client_ffi.MembershipLog,
            take: (String?, List<MobileCustodyBridge>) -> MobileCustodyReceipt): MobileCustodyReceipt {
            val (scope, active) = scoped()
            return withManager(scope, active) { manager, _ -> manager.takeCustodyBridge(log, take) }
        }

        override fun changed() {
            revision++
            events?.success(snapshot())
        }

        override fun after(delayMs: Long, work: () -> Unit) {
            accountScope.launch { delay(delayMs); work() }
        }

        override fun wall() = System.currentTimeMillis()
        override fun elapsed() = android.os.SystemClock.elapsedRealtime()
    }

    /**
     * K rotation v2 by rule, silently ([MobileKeyRotationRunner]): from custody's poll at most once a minute, and right
     * after this phone removes a device or host or takes `manage` away ([refresh] reads the list from the Station
     * first). A phone with its own Recovery Kit first opens a key it lacks with it. After a commit the new keys go to
     * the other managers. True when the next poll may try again at once.
     */
    private suspend fun rotateKeysByRule(refresh: Boolean): Boolean =
        rotateKeys(refresh, stopped = { custody.keyController.rotationStopped(it) }).retryAtOnce

    /** With [confirm] it is the owner's own change: wanted whether or not a rule asks, once they confirm. */
    private suspend fun rotateKeys(refresh: Boolean, stopped: suspend (Throwable) -> Unit,
        confirm: (suspend () -> Boolean)? = null): MobileKeyRotationRunner.Outcome {
        val skipped = MobileKeyRotationRunner.Outcome.Skipped
        val active = account ?: return skipped
        val owner = active.subject ?: return skipped
        val scope = custodyScope() ?: return skipped
        if (!managesList) return skipped
        fun current() = account === active && active.subject == owner && custodyScope() == scope &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        suspend fun <T> withManager(operation: suspend (MobileHomeManager) -> T): T = identityLock.withLock {
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                if (identity.deviceId != scope.device) throw MobileDeviceIdentityFailure("context_changed")
                operation(MobileHomeManager(this@MainActivity, active, owner, identity))
            }
        }
        val keys = custody.keyController
        val outcome = keyRotation.run(
            wanted = {
                val work = withManager { it.keyWork(::current, refresh) }
                if (work.lacking) withManager { it.openKeysWithKit(::current) }
                confirm != null || work.lacking || work.rotation
            },
            onKids = { keys.onKids() },
            rotate = { on ->
                withManager { manager ->
                    manager.rotateKey(on, ::current, confirm) { genesis, kid ->
                        if (genesis != scope.genesis) throw MobileDeviceIdentityFailure("context_changed")
                        keys.markCommitted(kid, scope)
                    }
                }
            },
            committed = { kid ->
                // The custodian reads the refreshed list, not the directory's.
                custodyLog = null
                deviceListHead = null
                keys.committed(kid)
            },
            stopped = stopped)
        if (outcome is MobileKeyRotationRunner.Outcome.Rotated && current()) {
            try { withManager { it.fillManagerHandoffs(::current, custody::handover, it::credentialHanding) } }
            catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (_: Exception) {}
            publish()
            refreshHosts()
        }
        return outcome
    }

    /** Devices and Security's Change: the rotation a removal starts, after the owner confirms. */
    private fun changeAccountKey(call: MethodCall, result: MethodChannel.Result) {
        val context = call.argument<String>("context")
        val owner = account?.subject
        if (context != contextId || owner == null || call.argument<String>("account") != owner || custodyScope() == null ||
            !managesList || !foreground || managerJob != null) {
            result.error("context_changed", "Open Devices and Security again and retry.", null); return
        }
        accountScope.launch {
            var stop: Throwable? = null
            val outcome = rotateKeys(refresh = true, stopped = { stop = it }) {
                context == contextId && foreground && managerJob == null &&
                    confirmOwner("Change the account key", "Your hosts and other managers move to the new key.")
            }
            val notice = outcome.ownersNotice(stop)
            if (notice == null) result.success(null) else result.error("key_change", notice, null)
        }
    }

    /** Closes the connections to [hosts], by default all of them. */
    private fun disconnectAgents(hosts: List<String> = agentWorkspaces.keys.toList()) {
        agentWorkspaces -= hosts
        hosts.forEach { agentJobs[it]?.cancel() }
    }

    /** In front, or left with a discussion running, which goes on needing the agents. */
    private val inUse get() = foreground || discussion.isRunning

    /** Or stopped only by the device credential screen that asks for the connections, or by the window in which the
     * owner picks files for a chat. */
    private val agentsInUse get() = inUse || linger.runs || channelApproval.asking || filePickerActivity.waiting

    private val deviceLocked get() = getSystemService(KeyguardManager::class.java).isDeviceLocked

    private val linger = MobileLinger(accountScope, android.os.SystemClock::elapsedRealtime, { inUse }, ::closeLinks)

    private fun closeLinks() {
        if (!agentsInUse) { disconnectAgents(); publish() }
        if (credential == null) homeJob?.cancel()
    }

    /** The connection to the host of [target], as the pages name an agent. */
    private fun agentWorkspace(target: Map<*, *>) = agentWorkspaces[target["host"] as? String]

    /** Neither closed nor replaced. */
    private fun isKept(workspace: MobileAgentWorkspace) = agentWorkspaces[workspace.host] === workspace

    /** The owner connected to [workspace]'s host or opened its chat: it goes to the end of [agentWorkspaces]. */
    private fun markUsed(workspace: MobileAgentWorkspace) {
        agentWorkspaces.remove(workspace.host)
        agentWorkspaces[workspace.host] = workspace
    }

    private fun updateRecentChats(opened: MobileRecentChat? = null): Job? {
        val active = account ?: return null
        val owner = active.subject ?: return null
        val context = contextId
        val genesis = deviceListGenesis ?: return null
        val device = localDeviceID
        val previous = recentChats
        val online = agentWorkspaces.values.filter { it.online && hostDirectory[it.host] == it.trust }.associate { it.host to it.recentChats }
        val next = listOfNotNull(opened).andNew(MobileRecentChat.current(previous.filter { hostDirectory[it.target.host] == it.target.trust }, online))
        if (next == previous) return null
        val change = ++recentChatsChange
        recentChats = next
        return accountScope.launch {
            try {
                identityLock.withLock {
                    if (contextId != context || account !== active || active.subject != owner ||
                        deviceListGenesis != genesis || localDeviceID != device) return@withLock
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        if (identity.deviceId != device) return@use
                        // Reconcile with entries saved by another activity under the identity lock.
                        val disk = identity.recentChats(active.config.station, genesis)
                        val byTarget = next.associateBy { it.target }
                        val old = previous.associateBy { it.target }
                        val kept = disk.mapNotNull { chat ->
                            if (chat.target == opened?.target) null
                            else if (old[chat.target] == chat) byTarget[chat.target] else chat
                        }
                        val merged = listOfNotNull(opened).andNew(kept).andNew(next.filter { it.target !in old })
                        identity.saveRecentChats(active.config.station, genesis, merged)
                        if (change == recentChatsChange) recentChats = merged
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (opened != null && contextId == context && change == recentChatsChange) {
                    recentChats = recentChats.filter { it.target != opened.target }
                    notice = "Chat opened. This phone could not save it for next time."
                    publish()
                }
            }
        }
    }

    private fun connectAgents(call: MethodCall, result: MethodChannel.Result) {
        val context = call.argument<String>("context")
        val host = call.argument<String>("host")
        val generation = call.argument<Any>("trustGeneration")
        val trust = when (generation) { is Int -> generation.toLong(); is Long -> generation; else -> null }
        try {
            connectAgents(requireNotNull(context), requireNotNull(host), requireNotNull(trust))
            result.success(null)
        } catch (_: Exception) { result.error("host_changed", "Refresh Agents and choose the host again.", null) }
    }

    private fun tasks(owner: String, host: String, trust: Long) =
        hostTasks.getOrPut(host to trust) { MobileHostTasks(this, owner, host) }

    private fun schedules(host: String, trust: Long) = hostSchedules.getOrPut(host to trust) { MobileHostSchedules() }

    private fun needs(host: String, trust: Long) = hostNeeds.getOrPut(host to trust) { MobileAgentNeeds() }

    private fun connectAgents(context: String, host: String, trust: Long): MobileAgentWorkspace {
        val active = requireNotNull(account)
        val owner = requireNotNull(active.subject)
        require(context == contextId && hostDirectory[host] == trust && inUse && managerSetupAvailable &&
            managerAccess == "enrolled" && managerJob == null)
        agentWorkspaces[host]?.takeIf { it.trust == trust && !it.profileReconnectRequired && (it.online || it.connecting) }
            ?.let { markUsed(it); return it }
        disconnectAgents(listOf(host))
        val connected = agentWorkspaces.values.filter { it.online || it.connecting }
        MobileAgentLimit.toClose(connected.map { it.host },
            chats = listOfNotNull(connected.find { it.openedConversation != null }?.host, discussion.host))
            ?.let { disconnectAgents(listOf(it)) }
        val previous = agentJobs[host]
        lateinit var workspace: MobileAgentWorkspace
        fun current() = isKept(workspace) && contextId == context && account === active && active.subject == owner &&
            agentsInUse && !isFinishing && !isDestroyed && (discussion.isRunning || !deviceLocked)
        workspace = MobileAgentWorkspace(owner, host, trust, tasks(owner, host, trust), schedules(host, trust), needs(host, trust),
            hostRepos, commands.host(host), fileSender, fileRows, ::current, object : MobileAgentWorkspace.Listener {
            override fun changed() = publish()
            override fun creds(event: MobileCustody.ChannelEvent) {
                accountScope.launch { custody.agentEvent(host, workspace, event) }
            }
            override fun needsChanged() = custody.needsChanged()
            override fun sessionsEnded() {
                custody.needsChanged()
                endSessionAccess()
            }
            override fun discusses(target: MobileChatTarget) = discussion.discusses(target)
        })
        markUsed(workspace)
        publish()
        agentJobs[host] = accountScope.launch {
            var failure = "The host disconnected. Select the host to reconnect."
            var recheck = false
            var confirmed = false
            try {
                val approved = channelApproval.confirm {
                    foreground && confirmOwner("Connect to agents", "Allow this phone to connect to your hosts.")
                }
                if (!approved || !current()) { failure = "Connection cancelled. Select the host to try again."; return@launch }
                confirmed = true
                // After the prompt, so that one answer covers this host too.
                previous?.join()
                val (device, log, journal) = identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val membership = MobileHomeManager(this@MainActivity, active, owner, identity).agentMembership(host, trust, ::current)
                        try {
                            Triple(identity.deviceId, membership, identity.promptJournal(active.config.station, membership, host, trust) { deviceLocked })
                        } catch (failure: Exception) { membership.close(); throw failure }
                    }
                }
                log.use { journal.use { MobileHostBusy.retrying({ workspace.welcomed }) {
                    check(current())
                    active.memberRelay(owner, log.genesisHash(), host).use { relay ->
                        workspace.serve(relay, log, device, journal, welcomed = { rememberHost(active, owner, host, it, ::current) }) { request ->
                            identityLock.withLock {
                                check(current())
                                MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                                    require(identity.deviceId == device)
                                    val signer = identity.channelSigner(android.os.SystemClock::elapsedRealtime, ::current) {
                                        channelApproval.live
                                    }
                                    try { signer.sign(request, ::current) } finally { signer.invalidate() }
                                }
                            }
                        }
                    }
                } } }
            } catch (_: kotlinx.coroutines.TimeoutCancellationException) {
                failure = "The host did not answer in time. Select the host to reconnect."
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (error: Exception) {
                val waiting = MobileHostRecoveryWait.message(error)
                failure = waiting ?: "Could not confirm the host connection. Refresh Agents to reconnect."
                recheck = waiting == null
            }
            finally {
                // Not a failure: the owner didn't confirm, or the app left the front, locked or changed account.
                if (isKept(workspace)) { workspace.disconnected(failure, failed = confirmed && current()); publish() }
                // A host fence or a refused list may mean this phone was removed; the refreshed list says so.
                if (recheck) refreshHosts()
            }
        }
        return workspace
    }

    private fun finishSetup(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        if (active == null || owner == null || call.argument<String>("account") != owner || context != contextId ||
            !foreground || !managerSetupAvailable || managerAccess != "enrolled" || managerJob != null) {
            result.error("context_changed", "Open Account again to finish setup.", null); return
        }
        fun current() = account === active && active.subject == owner && context == contextId &&
            (foreground || credential != null) && !isDestroyed && !isFinishing
        managerJob = accountScope.launch {
            try {
                directoryJob?.cancelAndJoin()
                identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).finishSetup(::current) {
                            current() && foreground && confirmHostOwner()
                        }
                    }
                }
                if (!current()) throw MobileLoginFailure("changed")
                result.success(null)
            } catch (error: Exception) {
                result.error("setup_incomplete", when {
                    error is MobileLoginFailure -> error.message
                    error is MobileDeviceIdentityFailure && error.reason == "confirmation_required" ->
                        "Device confirmation was cancelled. You can finish setup later."
                    else -> "Setup isn’t finished. Unlock this phone and retry."
                }, null)
            } finally {
                managerJob = null
                refreshHosts()
            }
        }
    }

    private suspend fun confirmHostOwner() = confirmOwner("Finish setup", "Record this account as your hosts’ owner.")

    private fun showRecoveryDocument(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val genesis = call.argument<String>("genesis")
        val encryptionKey = call.method == "showEncryptionRecoveryKey"
        val kid = call.argument<String>("kid")
        val title = if (encryptionKey) "Encryption Recovery Key" else "Recovery Kit"
        // Only the newest `k_backup`'s first kid is shown.
        val available = if (encryptionKey) managesList && kid != null && kid == keyCurrent else recoveryKitAvailable
        if (active == null || owner == null || call.argument<String>("account") != owner || context != contextId ||
            genesis == null || genesis != deviceListGenesis || !foreground || !available ||
            !managerSetupAvailable || managerAccess != "enrolled" || managerJob != null) {
            result.error("context_changed", "Refresh Account to show your $title.", null); return
        }
        fun current() = foreground && account === active && active.subject == owner && context == contextId &&
            deviceListGenesis == genesis && !isFinishing && !isDestroyed
        disconnectAgents()
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                val text = identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                        val confirm: suspend () -> Boolean = {
                            current() && confirmOwner("Show $title", "Show the $title for this device list.")
                        }
                        if (encryptionKey) manager.encryptionRecoveryKey(genesis, requireNotNull(kid), ::current, confirm)
                        else manager.exportedRecoveryKit(genesis, ::current, confirm)
                    }
                }
                val review: suspend () -> Boolean = { recoveryKitExport.review(text, ::current, alreadySaved = true, title = title) }
                if (encryptionKey) shownRecoveryKey.show(owner, requireNotNull(kid), ::current, review) else review()
                result.success(null)
            } catch (_: kotlinx.coroutines.CancellationException) { result.success(null) }
            catch (error: Exception) {
                if ((error as? MobileDeviceIdentityFailure)?.reason == "confirmation_required") result.success(null)
                else result.error("kit_unavailable", "Could not verify the $title. Refresh Account and try again.", null)
            } finally {
                managerJob = null
                refreshHosts()
            }
        }
    }

    private fun recoveryKeyStale(): Boolean {
        val owner = account?.subject ?: return false
        if (!managesList) return false
        return shownRecoveryKey.stale(owner, keyCurrent)
    }

    /** The Account screen's key status, for a phone that manages the list. */
    private fun keyStatus(): MobileKeyStatus? {
        if (!managesList || managerAccess != "enrolled" || deviceListGenesis == null) return null
        val book = custody.keyController.savedBook()
        return MobileKeyStatus.read(keyCurrent, keyListed, book, hostDirectory.mapValues { it.value.toULong() }, keyDue)
    }

    private fun inviteDevice(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            !foreground || !managerSetupAvailable || !deviceInvitationAvailable || managerJob != null) {
            result.error("context_changed", "Open Devices and Security again to add a device.", null)
            return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        disconnectAgents()
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity).invitations(::current)
                        val screen = MobileDeviceInvitationScreen(this@MainActivity,
                            { title, message, button -> current() && foreground && dialog(title, message, button) },
                            { title, message -> current() && foreground && confirmOwner(title, message) })
                        val message = screen.run(manager)
                        if (current() && message != null) notice = message
                    }
                }
                result.success(null)
            } catch (_: kotlinx.coroutines.CancellationException) { result.success(null) }
            catch (failure: Exception) {
                val message = when ((failure as? MobileDeviceIdentityFailure)?.reason) {
                    "offer_pending" -> MobileManagerOfferMade.PENDING
                    "confirmation_required" -> "Device approval cancelled."
                    else -> "Check the Station connection and reopen Add a trusted device to resume."
                }
                result.error("device_invitation", message, null)
            } finally {
                managerJob = null
                publish()
                refreshHosts()
            }
        }
    }

    private fun reviewManagerRequests(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val request = call.argument<String>("request")
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            !foreground || !managerSetupAvailable || managerAccess != "enrolled" || !managesList || managerJob != null ||
            request == null || MobileManagerCoding.bytes(request, 32) == null) {
            result.error("context_changed", "Refresh Account to review manager requests.", null)
            return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        // The identity is opened per step, so custody keeps polling while the owner reads a request.
        suspend fun <T> withManager(operation: suspend (MobileHomeManager) -> T): T = identityLock.withLock {
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                operation(MobileHomeManager(this@MainActivity, active, owner, identity))
            }
        }
        val reviewer = object : MobileManagerReviewFlow.Reviewer {
            override suspend fun owed() = withManager { it.owedManagerPromotion(::current) }

            override suspend fun publish(promotion: MobileManagerPendingPromotion) = withManager { manager ->
                manager.publishManagerPromotion(promotion, ::current) {
                    current() && foreground && confirmOwner("Add manager",
                        "Publish manager access for ${promotion.name} (${promotion.device}).")
                }
            }

            override suspend fun discard(promotion: MobileManagerPendingPromotion) =
                withManager { it.discardManagerPromotion(promotion, ::current) }

            override suspend fun inbox() = withManager { it.managerInbox(::current) }

            override suspend fun seen(review: MobileManagerReview) = withManager { it.reportManagerSeen(review, ::current) }

            override suspend fun handOff(target: String) =
                withManager { it.handOffManager(target, ::current, custody::handover, it::credentialHanding) }

            override suspend fun fillHandoffs() {
                withManager { it.fillManagerHandoffs(::current, custody::handover, it::credentialHanding) }
            }

            override suspend fun decide(review: MobileManagerReview, code: String?) = withManager { manager ->
                val action = if (code == null) "Deny" else "Approve"
                manager.decideManagerRequest(review, code, ::current, confirm = {
                    current() && foreground && confirmOwner("$action manager access",
                        "$action manager access for ${review.name} (${review.target}).")
                }, confirmRole = {
                    current() && foreground && confirmOwner("Add manager", "Publish manager access for ${review.name} (${review.target}).")
                })
            }
        }
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                MobileManagerReviewScreen(this@MainActivity, reviewer) { resumed && current() }.run(request)
                result.success(null)
            } catch (_: kotlinx.coroutines.CancellationException) { result.success(null) }
            catch (_: Exception) {
                result.error("manager_review", "Check the Station connection, then open the request again.", null)
            } finally {
                managerJob = null
                // Read the inbox again at once: a decision closes its card.
                managerRequestJob?.cancel()
                managerRequestJob = null
                publish()
                refreshHosts()
            }
        }
    }

    private fun managerRequestName(): String = MobilePhoneName.current(this)

    /**
     * Devices and Security > Devices on a phone that doesn't manage, or a promoted one finishing setup. A saved answer or an
     * open offer to this phone shows the offer; otherwise, or once an accepted offer's role arrives, the phone's own
     * request and its activation.
     */
    private fun requestManagerAccess(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            !foreground || !managerSetupAvailable || managerAccess != "enrolled" || managerJob != null) {
            result.error("context_changed", "Reopen manager access for this account.", null)
            return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        suspend fun <T> withDevice(operation: suspend (MobileHomeManager) -> T): T = identityLock.withLock {
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                operation(MobileHomeManager(this@MainActivity, active, owner, identity))
            }
        }
        val name = managerRequestName()
        // The screen shows the offer itself; the next refresh brings the notice back if it's still open.
        managerOfferReceived = false
        // The owner confirmed asking for, or accepting, manager access on these screens, so taking the keys that
        // follow doesn't ask again.
        var confirmed = false
        val access = object : MobileManagerAccessScreen.Access {
            override suspend fun update(action: MobileManagerAccessAction) = withDevice { device ->
                device.managerAccess(action, name, ::current) {
                    (current() && foreground && confirmOwner("Request manager access", "Request manager access for this device."))
                        .also { if (it) confirmed = true }
                }
            }

            override suspend fun activate() = withDevice { device ->
                device.activateManager(::current) {
                    current() && foreground &&
                        (confirmed || confirmOwner("Accept manager access", "Accept manager access for this device."))
                }
            }.also {
                custody.receiveBridge()
                custody.keyController.resync()
            }

            override suspend fun restored() = withDevice { it.isRestoredManager() }
        }
        val target = object : MobileManagerOfferFlow.Target {
            /** The state read to choose this screen, used once so the offer opens without a second read. */
            var first: MobileManagerOfferState? = null

            override suspend fun status() = first?.also { first = null } ?: withDevice { it.managerOffer(::current) }

            override suspend fun answer(review: MobileManagerOfferReview, accept: Boolean, now: Long) = withDevice { device ->
                device.answerManagerOffer(review, accept, now, ::current) {
                    (current() && foreground && confirmOwner("Accept manager access", "Accept manager access offered by ${review.name}."))
                        .also { if (it) confirmed = true }
                }
            }
        }
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                // Station refuses an offer while this phone's own request is open, so an offer or a saved answer
                // comes first. A failed read falls back to the request, which reports the connection itself.
                val offered = try { target.status() }
                catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (_: Exception) { null }
                val offer = offered != null && offered != MobileManagerOfferState.None && offered != MobileManagerOfferState.Manager
                if (offer) target.first = offered
                if (!offer || MobileManagerOfferScreen(this@MainActivity, target, android.os.SystemClock::elapsedRealtime) { resumed }.run()) {
                    // Also where an accepted offer's role leads: the role is on the list, so the request screen
                    // goes straight to opening the handoff.
                    val screen = MobileManagerAccessScreen(this@MainActivity, access, ::current)
                    managerAccessScreen = screen
                    screen.run()
                }
                result.success(null)
            } catch (_: kotlinx.coroutines.CancellationException) { result.success(null) }
            catch (_: Exception) {
                result.error("manager_access", "Check the Station connection and reopen manager access.", null)
            } finally {
                managerAccessScreen = null
                managerJob = null
                publish()
                refreshHosts()
            }
        }
    }

    /**
     * A manager phone without the account keys reads what another manager sent it and takes them, with no screen.
     * Before it first accepts a handoff the owner confirms, as on the manager access screen: asked once each time
     * the app is opened.
     */
    private fun takeManagerKeys(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val waiting = managerSetup
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            !foreground || !managerSetupAvailable || managerAccess != "enrolled" || managerJob != null ||
            managerKeysJob != null ||
            (waiting != MobileManagerActivation.WAITING_FOR_HANDOFF && waiting != MobileManagerActivation.STALE_HANDOFF)) {
            result.success(null)
            return
        }
        fun current() = context == contextId && account === active && active.subject == owner && managerJob == null &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        managerKeysJob = accountScope.launch {
            var activation: MobileManagerActivation? = null
            try {
                activation = identityLock.withLock {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).activateManager(::current) {
                            // A prompt that couldn't show is asked again; the owner's own answer stands until
                            // the app is reopened.
                            if (managerKeysAsked || !current() || !foreground || credential != null) false
                            else {
                                managerKeysAsked = true
                                confirmOwner("Accept manager access", "Accept manager access for this device.")
                            }
                        }
                    }
                }
                if (activation == MobileManagerActivation.READY && current()) {
                    custody.receiveBridge()
                    custody.keyController.resync()
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (_: Exception) {
                // The next try is its own.
            } finally {
                managerKeysJob = null
                if (activation != null && activation != waiting && current()) refreshHosts()
                result.success(null)
            }
        }
    }

    /**
     * The device check's background round, once per head of the list each time the app comes to the foreground: asks
     * the other member devices this phone remembers no answer of. It shows nothing; a save asks again.
     */
    private fun startDeviceRound(active: MobileAccountAuth, owner: String, head: String) {
        if (deviceRoundHead == head) return
        deviceRoundHead = head
        deviceRoundJob?.cancel()
        val context = contextId
        fun current() = foreground && contextId == context && account === active && active.subject == owner &&
            managerAccess == "enrolled" && !isFinishing && !isDestroyed
        suspend fun <T> manager(operation: suspend (MobileHomeManager) -> T): T = identityLock.withLock {
            check(current())
            MobileDeviceIdentity.open(this, active.config.issuer, owner, existingOnly = true).use { identity ->
                operation(MobileHomeManager(this, active, owner, identity))
            }
        }
        deviceRoundJob = accountScope.launch {
            try {
                val heard = manager { it.deviceRound(::current) }?.invoke() ?: return@launch
                if (heard.answers.isNotEmpty()) manager { it.rememberDevices(heard, ::current) }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (_: Exception) {}
        }
    }

    /** Remembers what [host]'s welcome says of its verifier, without holding up the channel it came on. */
    private fun rememberHost(active: MobileAccountAuth, owner: String, host: String, welcome: uniffi.atem_client_ffi.WelcomeInfo,
        current: () -> Boolean) {
        accountScope.launch {
            try {
                identityLock.withLock {
                    check(current())
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).rememberHost(host, welcome, current)
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (_: Exception) {}
        }
    }

    /** A blocked device check in its sentence, with the host's own name or the Station's label for the device. */
    private fun deviceCheckSentence(blocked: MobileDeviceCheckBlocked) = blocked.sentence(
        (if (blocked.host) hostNames.get(blocked.id)?.let(MobileHostName::isolate) else stationDevices[blocked.id]?.name) ?: blocked.id)

    private fun stationCompatibility(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val epoch = call.argument<String>("context")
        val changingIntegration = call.method in setOf("approveIntegrationAccess", "removeRevokedIntegration")
        val changeId = if (changingIntegration) call.argument<Int>("id") else null
        if (active == null || owner == null || !managerSetupAvailable || !managesList || managerAccess != "enrolled" ||
            managerJob != null || !foreground || contextId != epoch || owner != call.argument<String>("account") ||
            (changingIntegration && changeId == null)) {
            result.error("context_changed", "Reopen integrations.", null); return
        }
        integrationChangeId = changeId
        fun current() = account === active && active.subject == owner && contextId == epoch && (foreground || credential != null) &&
            !isDestroyed && !isFinishing && managerAccess == "enrolled"
        managerJob = accountScope.launch {
            try {
                if (changingIntegration) homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                val answer = identityLock.withLock {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                        when (call.method) {
                          "reviewIntegrations" -> manager.reviewIntegrations(requireNotNull(call.argument<String>("genesis")), ::current)
                          "removeRevokedIntegration" -> {
                              val removal = MobileServiceRemoval(requireNotNull(call.argument<String>("genesis")), requireNotNull(call.argument<String>("head")),
                                  requireNotNull(call.argument<String>("integration")), requireNotNull(call.argument<String>("service")),
                                  requireNotNull(call.argument<String>("fingerprint")))
                              manager.removeRevokedIntegration(removal, ::current) { current() && foreground && confirmOwner("Remove revoked access", it) }
                              null
                          }
                          "reviewIntegrationAccess" -> manager.reviewIntegrationAccess(MobileServiceAccess(
                              requireNotNull(call.argument<String>("integration")), requireNotNull(call.argument<String>("genesis")),
                              requireNotNull(call.argument<String>("head")), requireNotNull(call.argument<List<String>>("hosts")),
                              requireNotNull(call.argument<List<String>>("sessions")), requireNotNull(call.argument<List<String>>("groups")),
                              requireNotNull(call.argument<Boolean>("markTasks")),
                              MobileIntegrationChange.valueOf(call.argument<String>("change") ?: "approve"),
                              call.argument<String>("sdkPublicKey")), ::current).let { (approval, data) ->
                              require(current() && foreground)
                              integrationReview = approval
                              data
                          }
                          else -> {
                              manager.approveIntegration(requireNotNull(call.argument<String>("integration")),
                                  requireNotNull(call.argument<String>("approvalId")), requireNotNull(call.argument<String>("genesis")),
                                  integrationReview.takeUnless { call.argument<Boolean>("resume") == true }, ::current, confirmConnections = {
                                      current() && foreground && confirmOwner("Check host compatibility", "Connect to the paired Atem hosts to review this integration.")
                                  }) { current() && foreground && confirmOwner("Approve integration access", it) }
                              integrationReview = null
                              null
                          }
                        }
                    }
                }
                result.success(answer)
            } catch (error: Exception) {
                val reason = (error as? MobileDeviceIdentityFailure)?.reason
                val message = when {
                    error is MobileDeviceCheckBlocked -> deviceCheckSentence(error)
                    reason == "confirmation_required" || error is kotlinx.coroutines.CancellationException -> "Confirmation cancelled."
                    reason == "integration_pending" -> "Finish the saved integration approval first."
                    (error as? MobileLoginFailure)?.code == "renewal_too_soon" -> "Renewal is available 24 hours after the last grant."
                    reason == "invalid_sdk_key" -> "Enter the SDK holder's R9 public signing key as JSON with alg and pub."
                    reason == "service_enrollment_unavailable" -> "This build has not enabled delegated enrollment for this Station."
                    reason == "service_host_unsupported" -> "A selected host needs a live control connection with the requested features."
                    reason == "approval_pending" -> MobileDeviceInvitations.PENDING
                    call.method == "reviewIntegrations" -> (error as? MobileLoginFailure)?.message ?: "Could not read integrations for this account and Station."
                    call.method == "reviewIntegrationAccess" -> "Could not verify this access request. Refresh the integrations and check the selected hosts and restrictions."
                    call.method == "approveIntegrationAccess" -> (error as? MobileLoginFailure)?.message ?: "Refresh integrations and continue any saved approval."
                    else -> "Refresh integrations to check the current access on this device list."
                }
                result.error("server_review", message, null)
            } finally {
                integrationChangeId = null
                managerJob = null
                refreshHosts()
            }
        }
    }

    private fun retireVerifierCheck() {
        verifierCheck = null
        verifierGeneration = UUID.randomUUID()
    }

    private fun verifierOperation(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val epoch = call.argument<String>("context")
        if (!managerSetupAvailable || active == null || owner == null || call.argument<String>("account") != owner ||
            managerAccess != "enrolled" || contextId != epoch || !foreground) {
            result.error("context_changed", "Reopen the check from Account.", null); return
        }
        val starting = call.method == "beginVerifierCheck"
        if (starting) retireVerifierCheck()
        else if (verifierCheck?.id != call.argument<String>("id") || verifierCheck == null) {
            result.error("context_changed", "Reopen the check from Account.", null); return
        }
        val generation = verifierGeneration
        fun sameContext() = verifierGeneration == generation && !isFinishing && !isDestroyed &&
            contextId == epoch && account === active && active.subject == owner && managerAccess == "enrolled"
        fun current() = sameContext() && foreground && !getSystemService(KeyguardManager::class.java).isDeviceLocked
        fun checkCurrent() {
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
        }
        accountScope.launch {
            try {
                val (member, snapshot) = identityLock.withLock {
                    checkCurrent()
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        identity.deviceId to MobileHomeManager(this@MainActivity, active, owner, identity).verifierMembership(::current)
                    }
                }
                snapshot.use { log ->
                    checkCurrent()
                    if (starting) {
                        val run = MobileVerifierCheck(member, active.config.station, log)
                        verifierCheck = run
                        result.success(run.presentation())
                    } else {
                        val run = verifierCheck
                        if (run == null || run.member != member || run.station != active.config.station || run.id != call.argument<String>("id"))
                            throw MobileDeviceIdentityFailure("context_changed")
                        suspend fun checkHead() {
                            checkCurrent()
                            identityLock.withLock {
                                checkCurrent()
                                MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { device ->
                                    if (device.deviceId != member) throw MobileDeviceIdentityFailure("context_changed")
                                    MobileHomeManager(this@MainActivity, active, owner, device).checkVerifierHead(run, ::current)
                                }
                            }
                        }
                        val total = run.answer(log, ::checkHead, { System.currentTimeMillis().toULong() },
                            post = { path, body -> active.verifierRequest(owner, log.genesisHash(), path, body, ::current) },
                            sign = { challenge ->
                                identityLock.withLock {
                                    checkCurrent()
                                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { device ->
                                        val manager = MobileHomeManager(this@MainActivity, active, owner, device)
                                        manager.verifierMembership(::current).use { latest ->
                                            run.requireHead(latest)
                                            require(device.deviceId == member)
                                            device.verifierReport(latest, run.anchor, challenge, run.slot, run.station,
                                                System.currentTimeMillis().toULong(), ::current)
                                        }
                                    }
                                }
                            })
                        checkCurrent()
                        result.success(total)
                    }
                }
            } catch (failure: Exception) {
                // Leaving the foreground can beat Flutter's lifecycle event here; the screen pauses and reopens, so it isn't a change.
                val away = sameContext() && !current()
                val retired = !away && (!current() || (failure as? MobileDeviceIdentityFailure)?.reason in setOf("context_changed", "device_removed"))
                if (retired && generation == verifierGeneration) retireVerifierCheck()
                result.error(if (retired) "context_changed" else "verifier_unavailable",
                    when {
                        retired -> "The device or list changed. Reopen the check from Account."
                        away -> "Paused while Astation is in the background."
                        else -> verifierFailureText(failure)
                    }, null)
            }
        }
    }

    private fun removeQuestion(host: String) = "Remove ${hostNames.get(host)?.let(MobileHostName::isolate) ?: host}?"

    private fun membershipQuestion(row: MobileDeviceReview, allow: Boolean) = when (row) {
        is MobileDeviceRemoval -> "Remove all Atem access for ${row.device} on this device list?"
        is MobileHostRemoval -> removeQuestion(row.device)
        is MobileRecoveryRequest -> if (allow) "Approve recovery for ${row.device} with ${row.roles.joinToString(", ")} access?"
            else "Decline recovery for ${row.device}?"
        is MobileTrustedDevice -> if ("manage" in row.roles) "Remove manager access from ${row.device} and let it " +
                (if (allow) "control agents and answer their approval requests?" else "only view agents?")
            else if (allow) "Allow ${row.device} to control agents and answer their approval requests?"
            else "Remove ${row.device}'s permission to control agents and answer their approval requests?"
    }

    private fun decideMembership(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val removing = call.method == "removeTrustedDevice" || call.method == "removeHost"
        val allow = if (removing) true else call.argument<Boolean>("allow")
        val row: MobileDeviceReview? = if (call.method == "removeHost") {
            val host = call.argument<String>("host")
            val head = deviceListHead
            val genesis = deviceListGenesis
            val trust = hostDirectory[host]
            val supplied = call.argument<Any>("trustGeneration")
            if (managesList && host != null && trust != null && (supplied == trust || (supplied as? Int)?.toLong() == trust) &&
                head != null && head == call.argument<String>("head") && genesis != null && genesis == call.argument<String>("genesis"))
                MobileHostRemoval(genesis, head, host, trust) else null
        } else if (call.method == "decideRecovery") {
            recoveryRequests.singleOrNull { it.target == call.argument<String>("target") &&
                it.genesis == call.argument<String>("genesis") && it.head == call.argument<String>("head") }
        } else {
            val trusted = trustedDevices.singleOrNull { it.device == call.argument<String>("device") && it.genesis == call.argument<String>("genesis") &&
                it.head == call.argument<String>("head") }
            if (removing) trusted?.let(::MobileDeviceRemoval) else trusted
        }
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            allow == null || row == null || !foreground || !managerSetupAvailable || managerAccess != "enrolled" || managerJob != null) {
            result.error("context_changed", "Refresh the device list and review the change again.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val credentials = credentialFollow(::current)
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).decideMembership(row, allow, ::current, credentials = credentials) {
                            current() && foreground && confirmOwner("Review device access", membershipQuestion(row, allow))
                        }
                    }
                }
                // A removal or a demotion makes the key change at once, by rule.
                val rotates = row is MobileHostRemoval || row is MobileDeviceRemoval ||
                    (row is MobileTrustedDevice && "manage" in row.roles)
                if (rotates) accountScope.launch { rotateKeysByRule(refresh = true) }
                if (current()) {
                    if (row is MobileRecoveryRequest) recoveryRequests = recoveryRequests.filterNot { it == row }
                    if (row is MobileTrustedDevice || row is MobileDeviceRemoval) trustedDevices = trustedDevices.filterNot { it.device == row.device }
                    if (row is MobileHostRemoval) {
                        disconnectAgents(listOf(row.device))
                        hostDirectory = hostDirectory - row.device
                        homeHosts = homeHosts - row.device
                        deviceListHead = null
                    }
                }
                val missed = credentials.missed
                if (missed != null) result.error("credentials_unchanged", "The device list was changed. $missed", null)
                else result.success(null)
            } catch (failure: Exception) {
                val message = when ((failure as? MobileDeviceIdentityFailure)?.reason) {
                    "confirmation_required" -> "Device access change cancelled."
                    "approval_pending" -> MobileDeviceInvitations.PENDING
                    "offer_pending" -> MobileManagerOfferMade.PENDING
                    else -> when (failure) {
                        is MobileCredentialFailure, is MobileCredentialStationFailure ->
                            MobileCredentialStore.failure(failure, saving = true).second
                        else -> "Refresh the signed device list and check the request before retrying."
                    }
                }
                result.error("device_decision", message, null)
            } finally {
                managerJob = null
                publish()
                refreshHosts()
            }
        }
    }

    /** How the credentials follow a device-list change made here: asked and handed on as the Credentials page's own. */
    private fun credentialFollow(current: () -> Boolean): MobileCredentialFollow = MobileCredentialFollow(
        inFront = { current() && foreground }, keysChanged = ::handOnCredentialKeys,
        activated = { accountScope.launch { custody.receiveBridge(); custody.keyController.resync() } }, name = ::nameOf) { summary ->
        current() && foreground && confirmOwner("Change Atem credentials", summary)
    }

    /**
     * The Credentials, Memory and Vaults pages' lists and their changes, made by this phone as a manager. A credential's
     * change is signed after one device check that shows what changes ([MobileCredentialStore]); a fact's or a vault's
     * is saved at once ([MobileRowsStore]). `finishCredentials` makes the credentials follow what they missed of the
     * hosts and groups. `startCredentialsOver` deletes the ones nobody can open.
     */
    private fun scopedItems(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val finishing = call.method == "finishCredentials"
        val startingOver = call.method == "startCredentialsOver"
        val saving = finishing || startingOver || call.method == "saveScopedItem"
        val change = if (call.method == "saveScopedItem") MobileScopedChange.parse(call.argument<Any>("change")) else null
        val kind = if (finishing || startingOver) MobileScopedItem.Kind.CREDENTIAL else if (saving) change?.item?.kind
            else MobileScopedItem.Kind.entries.find { it.wire == call.argument<String>("kind") }
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner || !foreground ||
            !managerSetupAvailable || !managesList || managerAccess != "enrolled" || kind == null || (saving && managerJob != null)) {
            result.error(MobileCredentialStore.CONTEXT_CHANGED, "Open the page again.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val job = accountScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                if (saving) {
                    homeJob?.cancelAndJoin()
                    directoryJob?.cancelAndJoin()
                }
                val answer = identityLock.withLock {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                        if (kind != MobileScopedItem.Kind.CREDENTIAL) manager.withRows(::current, ::nameOf, hostRepos.names) { store ->
                            if (change != null) {
                                store.save(change)
                                null
                            } else mapOf("items" to store.items(kind, ::fetchTime).map { it.json() })
                        } else if (startingOver) {
                            manager.startCredentialsOver(credentialFollow(::current), ::current)
                            null
                        } else manager.withCredentials(::current,
                            inFront = { current() && foreground },
                            confirm = { summary -> current() && foreground && confirmOwner("Change Atem credentials", summary) },
                            keysChanged = ::handOnCredentialKeys, reading = !saving,
                            activated = { accountScope.launch { custody.receiveBridge(); custody.keyController.resync() } },
                            name = ::nameOf) { custodian ->
                            val store = MobileCredentialStore(custodian)
                            if (finishing) {
                                store.finish()
                                null
                            } else if (change != null) {
                                store.save(change)
                                null
                            } else store.read(::fetchTime)
                        }
                    }
                }
                if (!saving && !current()) throw MobileDeviceIdentityFailure("context_changed")
                result.success(answer)
            } catch (error: Exception) {
                val (code, message) = if (kind == MobileScopedItem.Kind.CREDENTIAL) MobileCredentialStore.failure(error, saving)
                    else MobileRowsStore.failure(error, kind, saving)
                result.error(code, message, null)
            } finally {
                if (saving) {
                    managerJob = null
                    refreshHosts()
                }
            }
        }
        // Set before the job runs, so one that fails before it first suspends still clears it.
        if (saving) managerJob = job
        job.start()
    }

    /**
     * The Connections page's list and its changes, as on the Mac ([MobileConnectionsPage]): this phone reads Agora
     * Console's projects through the Portal and keeps what is chosen for them in Atem's credentials. A change is signed
     * after one device check; a read brings the saved certificates up to date with none.
     */
    private fun accountConnections(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val saving = call.method == "saveAccountConnections"
        val connections = if (saving) call.argument<List<Any?>>("connections")?.map(MobileAccountConnection::parse) else null
        val names = if (saving) MobileConnectionNames.parse(call.argument<Any>("names")) else null
        val revision = if (saving) call.argument<String>("revision") else null
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner || !foreground ||
            !managerSetupAvailable || !managesList || managerAccess != "enrolled" ||
            (saving && (connections == null || null in connections || names == null || revision == null || managerJob != null))) {
            result.error(MobileCredentialStore.CONTEXT_CHANGED, "Open the page again.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val job = accountScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                if (saving) {
                    homeJob?.cancelAndJoin()
                    directoryJob?.cancelAndJoin()
                }
                // Before the identity is held: custody may still have to open it.
                val hostDefaults = if (saving) emptyList() else custody.hostDefaults()
                val answer = identityLock.withLock {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).withCredentials(::current,
                            inFront = { current() && foreground },
                            confirm = { summary -> saving && current() && foreground && confirmOwner("Change Atem credentials", summary) },
                            keysChanged = ::handOnCredentialKeys,
                            activated = { accountScope.launch { custody.receiveBridge(); custody.keyController.resync() } },
                            name = ::nameOf) { custodian ->
                            val page = MobileConnectionsPage(MobileCredentialStore(custodian), active.agoraPortal(owner, ::current))
                            if (saving) {
                                page.save(connections.orEmpty().filterNotNull(), requireNotNull(names), requireNotNull(revision))
                                null
                            } else page.read() + ("hostDefaults" to hostDefaults)
                        }
                    }
                }
                if (!saving && !current()) throw MobileDeviceIdentityFailure("context_changed")
                result.success(answer)
            } catch (error: Exception) {
                val (code, message) = MobileConnectionsPage.failure(error, saving)
                result.error(code, message, null)
            } finally {
                if (saving) {
                    managerJob = null
                    refreshHosts()
                }
            }
        }
        // Set before the job runs, so one that fails before it first suspends still clears it.
        if (saving) managerJob = job
        job.start()
    }

    /**
     * The Agent Tools page ([MobileAgentTool]) and the Connections page's MCP servers ([MobileMcpServer]), kept in Atem's
     * credentials. The core says which change asks the owner: a tick doesn't.
     */
    private fun agentTools(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val saving = call.method != "agentTools" && call.method != "mcpServers"
        val revision = call.argument<String>("revision")
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner || !foreground ||
            !managerSetupAvailable || !managesList || managerAccess != "enrolled" ||
            (saving && (revision == null || managerJob != null))) {
            result.error(MobileCredentialStore.CONTEXT_CHANGED, "Open the page again.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val job = accountScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                if (saving) {
                    homeJob?.cancelAndJoin()
                    directoryJob?.cancelAndJoin()
                }
                // Before the identity is held: custody may still have to open it.
                val hosts = if (call.method == "agentTools") custody.hostTools() else emptyMap()
                val answer = withCredentials(active, owner, ::current, reading = !saving,
                    confirm = { summary -> saving && current() && foreground && confirmOwner("Change Atem credentials", summary) }) { custodian ->
                    val store = MobileCredentialStore(custodian)
                    // The page's revision is a string, so the empty one says there is none yet.
                    val read = revision?.ifEmpty { null }
                    fun ref() = requireNotNull(call.argument<String>("ref"))
                    when (call.method) {
                        "agentTools" -> store.agentTools() + ("hosts" to hosts)
                        "mcpServers" -> store.mcpServers().let { (servers, at) ->
                            mapOf("servers" to servers.map { it.json() }, "revision" to at.orEmpty())
                        }
                        "saveAgentTools" -> store.saveAgentTools(requireNotNull(call.argument<List<Any?>>("entries"))
                            .map { requireNotNull(MobileAgentTool.parse(it)) }, read)
                        "saveMcpServer" -> store.saveMcpServer(requireNotNull(MobileMcpServer.parse(call.argument<Any>("server"))), read)
                        "changeMcpKey" -> store.changeMcpKey(ref(), requireNotNull(MobileMcpKey.kind(call.argument<String>("kind"))),
                            requireNotNull(call.argument<String>("name")), requireNotNull(call.argument<String>("value")), read)
                        else -> store.deleteMcpServer(ref(), read)
                    }
                }
                if (!saving && !current()) throw MobileDeviceIdentityFailure("context_changed")
                result.success(if (saving) null else answer)
            } catch (refusal: MobileToolsRefusal) {
                result.error("tools_refused", refusal.message, refusal.details)
            } catch (refusal: MobileMcpRefusal) {
                result.error("mcp_refused", refusal.message, refusal.details)
            } catch (error: Exception) {
                val (code, message) = MobileCredentialStore.failure(error, saving)
                result.error(code, message, null)
            } finally {
                if (saving) {
                    managerJob = null
                    refreshHosts()
                }
            }
        }
        // Set before the job runs, so one that fails before it first suspends still clears it.
        if (saving) managerJob = job
        job.start()
    }

    /**
     * The Groups page's read and its changes ([MobileGroupsPage], [MobileHomeManager.setGroup],
     * [MobileHomeManager.removeGroup]): the groups are the device list's, and a change signs one entry once the
     * owner's device check showing its reason passes. A change the credentials didn't follow says so, though it is made.
     */
    private fun accountGroups(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val removing = call.method == "removeAccountGroup"
        val saving = call.method != "accountGroups"
        val group = if (saving && !removing) MobileAccountGroup.parse(call.argument<Any>("group")) else null
        val removed = if (removing) call.argument<String>("id")?.takeIf { it.isNotEmpty() } else null
        val moveToGlobal = if (removing) call.argument<Boolean>("moveToGlobal") else null
        val reason = if (saving) call.argument<String>("reason")?.takeIf { it.isNotBlank() } else null
        val revision = if (saving) call.argument<String>("revision") else null
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner || !foreground ||
            !managerSetupAvailable || (saving && !managesList) || managerAccess != "enrolled" ||
            (removing && (removed == null || moveToGlobal == null)) ||
            (saving && ((group == null && !removing) || reason == null || revision == null || managerJob != null))) {
            result.error(MobileGroupsPage.CONTEXT_CHANGED, "Open the page again.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val credentials = credentialFollow(::current)
        val job = accountScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                if (saving) {
                    homeJob?.cancelAndJoin()
                    directoryJob?.cancelAndJoin()
                }
                val answer = identityLock.withLock {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                        suspend fun confirmConnections() =
                            current() && foreground && confirmOwner("Check host compatibility", "Connect to your paired Atem hosts.")
                        suspend fun confirm() = current() && foreground && confirmOwner("Change groups", requireNotNull(reason))
                        if (removing) {
                            manager.removeGroup(requireNotNull(removed), requireNotNull(revision), requireNotNull(moveToGlobal),
                                ::current, ::confirmConnections, credentials, ::confirm)
                            null
                        } else if (saving) {
                            manager.setGroup(requireNotNull(group), requireNotNull(revision), ::current, ::confirmConnections,
                                credentials, ::confirm)
                            null
                        } else manager.accountGroups(hostRepos.names, ::current).also { repoLabels = it["names"] as Map<*, *> }
                    }
                }
                if (!saving && !current()) throw MobileDeviceIdentityFailure("context_changed")
                val missed = credentials.missed
                if (missed != null) result.error(MobileGroupsPage.CREDENTIALS_UNCHANGED, "The group was ${if (removing) "deleted" else "saved"}. $missed", null)
                else result.success(answer)
            } catch (error: Exception) {
                val (code, message) = MobileGroupsPage.failure(error, saving, ::deviceCheckSentence)
                result.error(code, message, null)
            } finally {
                if (saving) {
                    managerJob = null
                    refreshHosts()
                }
            }
        }
        // Set before the job runs, so one that fails before it first suspends still clears it.
        if (saving) managerJob = job
        job.start()
    }

    /** A host's, a device's or a repo's name as this phone shows it; null without one. */
    private fun nameOf(id: String): String? =
        repoLabels[id] as String? ?: hostNames.get(id)?.let(MobileHostName::isolate) ?: stationDevices[id]?.name

    /** When something was last read or written, as the Mac says it: "at 21:40" today, "on Dec 24" before. */
    private fun fetchTime(at: Long): String {
        val date = java.util.Date(at)
        return if (android.text.format.DateUtils.isToday(at)) "at " + android.text.format.DateFormat.getTimeFormat(this).format(date)
            else "on " + android.text.format.DateFormat.format("MMM d", date)
    }

    /** This phone's credential keys changed. Called inside a credentials operation, so it only starts the round. */
    private fun handOnCredentialKeys() {
        keysHandedHead = null
        handOnKeys(deviceListHead)
    }

    /**
     * Gives the other managers the keys they lack: once at each [head] of the list this phone reads, and after its
     * credential keys changed. Quiet when it fails: the next read of the list tries again.
     */
    private fun handOnKeys(head: String?) {
        val active = account ?: return
        val owner = active.subject ?: return
        fun current() = account === active && active.subject == owner && managerSetupAvailable && managesList &&
            managerAccess == "enrolled" && (foreground || credential != null) && !isFinishing && !isDestroyed
        accountScope.launch {
            try {
                identityLock.withLock {
                    if (!current() || (head != null && head == keysHandedHead)) return@withLock
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                        if (manager.fillManagerHandoffs(::current, custody::handover, manager::credentialHanding)) keysHandedHead = head
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (_: Exception) {}
        }
    }

    /** Devices and Security > Devices on a manager phone: offer a device manager access, as the Mac does. */
    private fun offerManagerAccess(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        val row = trustedDevices.singleOrNull { it.device == call.argument<String>("device") &&
            it.genesis == call.argument<String>("genesis") && it.head == call.argument<String>("head") && "manage" !in it.roles }
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner || row == null ||
            !foreground || !managerSetupAvailable || !managesList || managerAccess != "enrolled" || managerJob != null ||
            managerOfferJob?.isActive == true) {
            result.error("context_changed", "Open Account again to review manager access.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        val name = managerRequestName()
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                val progress = identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).offerManagerAccess(row.device, name, ::current) {
                            current() && foreground && confirmOwner("Offer manager access", "Offer manager access to ${row.device}.")
                        }
                    }
                }
                result.success(progress.presentation())
            } catch (_: kotlinx.coroutines.CancellationException) {
                result.error("context_changed", "Open Account again to review manager access.", null)
            } catch (failure: Exception) {
                result.error("manager_offer_failed", managerOfferFailure(failure, "The offer wasn't sent. Check the connection and try again."), null)
            } finally {
                managerJob = null
                publish()
                refreshHosts()
            }
        }
    }

    /** Where this phone's offer stands; withdraws it on request. No prompt, so the home link keeps running. */
    private fun managerOfferStatus(call: MethodCall, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        val context = call.argument<String>("context")
        if (context != contextId || active == null || owner == null || call.argument<String>("account") != owner ||
            !foreground || !managerSetupAvailable || !managesList || managerAccess != "enrolled") {
            result.error("context_changed", "Open Account again to review manager access.", null); return
        }
        if (managerJob != null || managerOfferJob?.isActive == true) {
            result.error("manager_offer_failed", "Another change is in progress. Try again in a moment.", null); return
        }
        fun current() = context == contextId && account === active && active.subject == owner && foreground && !isFinishing && !isDestroyed
        val withdraw = call.method == "withdrawManagerOffer"
        managerOfferJob = accountScope.launch {
            try {
                val progress = identityLock.withLock {
                    MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                        MobileHomeManager(this@MainActivity, active, owner, identity).managerOfferProgress(withdraw, ::current)
                    }
                }
                result.success(progress.presentation())
                if (current()) {
                    if (progress.state == MobileManagerOfferProgress.State.WAITING) publish()
                    else {
                        managerOfferMade = null
                        publish()
                        refreshHosts()
                    }
                }
            } catch (_: kotlinx.coroutines.CancellationException) {
                result.error("context_changed", "Open Account again to review manager access.", null)
            } catch (failure: Exception) {
                result.error("manager_offer_failed", managerOfferFailure(failure,
                    if (withdraw) "The offer wasn't withdrawn. Check the connection and try again."
                    else "Couldn't check the offer. Check the connection and try again."), null)
            } finally {
                managerOfferJob = null
            }
        }
    }

    private fun managerOfferFailure(failure: Exception, fallback: String) =
        when ((failure as? MobileManagerRequestFailure)?.reason ?: (failure as? MobileDeviceIdentityFailure)?.reason) {
            "confirmation_required" -> "The offer wasn't confirmed."
            "offer_pending" -> MobileManagerOfferMade.PENDING
            "approval_pending" -> MobileDeviceInvitations.PENDING
            "context_changed" -> "Open Account again to review manager access."
            MobileManagerRequestFailure.REQUEST_OPEN ->
                "This device asked for manager access. Review its request at the top of Devices instead."
            MobileManagerRequestFailure.LIMIT -> "Too many open offers on this account. Try again later."
            else -> fallback
        }

    private fun startHostPairing(context: String?, result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        if (context != contextId || active == null || owner == null || !foreground || !managerSetupAvailable ||
            !hostPairingAvailable || managerJob != null) {
            result.error("pairing_unavailable", "Refresh Agents on your home manager and try again.", null)
            return
        }
        fun current() = context == contextId && account === active && active.subject == owner &&
            (foreground || credential != null) && !isFinishing && !isDestroyed
        disconnectAgents()
        val credentials = credentialFollow(::current)
        managerJob = accountScope.launch {
            var waiting: MobileSheet? = null
            var paired: MobileHomeRelay.Connection? = null
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                val field = MobileSheet.field(this@MainActivity, mono = true).apply {
                    isSingleLine = true
                    hint = "ABCD-2345"
                    inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS or
                        android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                    addTextChangedListener(object : android.text.TextWatcher {
                        override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                        override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
                        override fun afterTextChanged(s: android.text.Editable) {
                            val formatted = MobilePairingCode.formatted(s)
                            if (formatted == s.toString()) return
                            val at = MobilePairingCode.caret(s, android.text.Selection.getSelectionEnd(s).takeIf { it >= 0 } ?: s.length)
                            s.replace(0, s.length, formatted)
                            android.text.Selection.setSelection(s, at)
                        }
                    })
                }
                // Atem uses the released Station by itself.
                val station = if (active.config.station == "https://station.agora.build") "" else
                    "\n\nThis app uses another Station, so first run this there:\n" +
                        "atem config set astation_relay_url '${active.config.station}'"
                if (dialog("Pair host", "Run atem pair on the host, then type its code.$station", "Continue", field)) {
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    waiting = MobileSheet.Builder(this@MainActivity).setTitle("Pair host")
                        .setMessage("Waiting for the host…")
                        .setNegativeButton("Cancel") { _, _ -> managerJob?.cancel() }
                        .setOnCancelListener { managerJob?.cancel() }.show()
                    // Held for the whole pairing: custody's keys wait here rather than finding the identity busy.
                    identityLock.withLock {
                        MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner, existingOnly = true).use { identity ->
                            val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                            val pairing = MobileHostPairing(active, owner, identity, manager, custody.keyController::pairingItems,
                                credentials, clearLock = { host ->
                                    // Approved with the pairing. One that can't be cleared leaves the host locked, as its page shows.
                                    try {
                                        manager.custodyMembership(refresh = false, ::current).use { log ->
                                            custody.clearPairedLock(host, log) { request, _, confirmed ->
                                                check(current() && foreground)
                                                identity.signHostLock(request, log, confirmed)
                                            }
                                        }
                                    } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                                    catch (_: Exception) {}
                                }, ::current)
                            paired = pairing.pair(field.text.toString(), homeHosts, { name, id ->
                                waiting.setMessage("Waiting for the safety code…")
                                dialog("Pair $name?", "Host ID: $id", "Pair")
                            }, { name, id, code, grantsKey ->
                                val policy = if (grantsKey) " Pairing shares your account key with it." else ""
                                dialog("Do the codes match?", "The host must show the same safety code. Confirm it there too.$policy", "They match", code = code) &&
                                    current() && confirmOwner("Verify Atem", "Approve the host whose safety code you just compared.")
                            })
                            notice = "This phone confirmed the code for ${requireNotNull(paired.paired).host}. Confirm it in atem pair too." +
                                credentials.missed?.let { " $it" }.orEmpty()
                        }
                    }
                }
                result.success(paired?.paired?.host)
            } catch (_: kotlinx.coroutines.TimeoutCancellationException) {
                result.error("pairing_expired", "Pairing expired. Ask Atem for a fresh code and try again.", null)
            } catch (_: kotlinx.coroutines.CancellationException) {
                result.success(null)
            } catch (failure: Exception) {
                result.error("pairing_incomplete", when ((failure as? MobileDeviceIdentityFailure)?.reason) {
                    "offer_pending" -> MobileManagerOfferMade.PENDING
                    "approval_pending" -> MobileDeviceInvitations.PENDING
                    else -> "Pairing did not finish. Check the code and the connection, then try again."
                }, null)
            } finally {
                waiting?.dismiss()
                managerJob = null
                publish()
                paired?.let { joined ->
                    val host = requireNotNull(joined.paired).host
                    startHome(active, owner, homeHosts + host, joined)
                    custody.hostPaired(host)
                }
                refreshHosts()
            }
        }
    }

    private fun startManagerSetup(result: MethodChannel.Result) {
        val active = account
        val owner = active?.subject
        if (active == null || owner == null || !managerSetupAvailable || !foreground || managerJob != null) {
            result.error("setup_unavailable", "Return to your signed-in account to set up this phone.", null)
            return
        }
        disconnectAgents()
        val context = contextId
        fun current() = foreground && contextId == context && account === active && active.subject == owner && !isFinishing && !isDestroyed
        managerJob = accountScope.launch {
            try {
                homeJob?.cancelAndJoin()
                directoryJob?.cancelAndJoin()
                MobileDeviceIdentity.open(this@MainActivity, active.config.issuer, owner).use { identity ->
                    val manager = MobileHomeManager(this@MainActivity, active, owner, identity)
                    var saved = identity.homeCheckpoint(active.config.station)
                    if (saved != null && MobileDeviceApplicant.expired(saved, System.currentTimeMillis())) {
                        identity.discardJoinRequest(active.config.station, saved.getString("join_request"))
                        saved = null
                    }
                    val setup = when {
                        saved == null -> chooseSetup()
                        saved.has("join_invitation") -> Setup.JOIN
                        saved.optBoolean("joined") -> { notice = "This phone is enrolled. Open Agents to choose a host."; return@use }
                        saved.has("restore_kit") -> Setup.RESTORE
                        else -> Setup.CREATE
                    }
                    if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                    if (setup == Setup.JOIN) {
                        val screen = MobileDeviceJoinScreen(this@MainActivity, ::current, ::requestScanPermission, ::confirmOwner)
                        val message = screen.run(manager.applicant(::current))
                        if (current() && message != null) notice = message
                    } else if (setup == Setup.RESTORE) {
                        val kit = if (saved == null) {
                            val field = MobileSheet.field(this@MainActivity).apply {
                                hint = "Recovery Kit"
                                inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE or
                                    android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD or android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                                    importantForAutofill = android.view.View.IMPORTANT_FOR_AUTOFILL_NO
                                filters = arrayOf(android.text.InputFilter.LengthFilter(16_384))
                            }
                            if (!dialog("Use your Recovery Kit", "Enter the complete kit.", "Continue", field)) return@use
                            field.text.toString().also { field.text.clear() }
                        } else null
                        var status: MobileReplacementRecovery.Status
                        do {
                            status = manager.restore(kit, ::current) { dataAccount ->
                                confirmOwner("Add this phone to your account", "Approve control, manage, and view access to $dataAccount.")
                            }
                        } while (status == MobileReplacementRecovery.Status.WAITING_FOR_HOST && current() &&
                            dialog("Waiting for an Atem host", "Turn on one of your Atem hosts to confirm the recovery.", "Retry"))
                        notice = when (status) {
                            MobileReplacementRecovery.Status.ACTIVE -> "Account restored. Open Agents to choose an Atem host."
                            MobileReplacementRecovery.Status.AWAITING_APPROVAL -> "Recovery requested for ${identity.deviceId}. Compare this ID on a trusted manager to approve now. Otherwise each host waits 24 hours."
                            MobileReplacementRecovery.Status.WAITING_FOR_HOST -> "Turn on one of your Atem hosts, then retry recovery."
                            MobileReplacementRecovery.Status.RETRY_CHANGED_LIST -> "Your account's devices changed. Continue recovery to check again."
                        }
                        if (status == MobileReplacementRecovery.Status.AWAITING_APPROVAL && current())
                            dialog("Waiting for device approval", requireNotNull(notice), "Done")
                    } else if (setup == Setup.CREATE && dialog("Start with this phone?",
                        "Account: $owner\n\nThis phone becomes your account's first manager, and this account will own your hosts. If you use Astation on another device, scan a setup code from it instead.", "Continue") && current()) {
                        val kit = manager.prepare(::current, ::confirmOwner, {
                            confirmOwner("Back up the account key",
                                "Protect this account's data key with your Recovery Kit, and record this account as your hosts’ owner.")
                        }, ::confirmHostOwner) { genesis, kid ->
                            custody.keyController.markCommitted(kid, MobileCustody.Scope(owner, genesis, identity.deviceId, active.config.station))
                        }
                        if (!current()) throw MobileDeviceIdentityFailure("context_changed")
                        if (recoveryKitExport.review(kit, ::current) && current()) {
                            manager.markKitSaved()
                        }
                    }
                }
                result.success(null)
            } catch (_: kotlinx.coroutines.CancellationException) { result.success(null) }
            catch (failure: MobileDeviceIdentityFailure) {
                val message = when (failure.reason) {
                    "invalid_kit" -> "Check the complete Recovery Kit and try again."
                    "recovery_refused" -> "The signed device list could not authorize this replacement. Check it with a trusted manager."
                    "confirmation_required", "owner_denied" -> "Device confirmation was cancelled. You can continue setup later."
                    "camera_permission" -> "Allow camera access in Android settings to scan a setup code."
                    "camera_unavailable" -> "The camera could not start. Close other camera apps and try again."
                    "invalid_invitation" -> "Scan a current Astation setup code for this Agora.Build account and Station."
                    "invitation_expired" -> "Setup code expired. Show a new code on your trusted device and scan again."
                    "unverified_list" -> "Station could not confirm your account's devices. Reopen setup to check again."
                    else -> "Device setup was interrupted. Unlock this phone and retry."
                }
                result.error("setup_incomplete", message, null)
            } catch (failure: MobileLoginFailure) {
                result.error("setup_incomplete", failure.message, null)
            } catch (failure: MobileEnrollmentTransportFailure) {
                result.error("setup_incomplete", MobileEnrollmentTransportFailure.setupText(failure.reason), null)
            } catch (_: Exception) {
                result.error("setup_incomplete", "Manager setup is incomplete. Unlock this phone and continue setup to retry.", null)
            } finally {
                managerJob = null
                managerContext = null
                publish()
            }
        }
    }

    private enum class Setup(val label: String) {
        JOIN("Scan a setup code\nShown on your Mac or another phone."),
        CREATE("Start with this phone\nOnly if this is your first device."),
        RESTORE("Use your Recovery Kit\nOnly if you've lost all your other devices.")
    }

    private suspend fun chooseSetup(): Setup? = suspendCancellableCoroutine { waiter ->
        val dialog = MobileSheet.Builder(this).setTitle("Set up this phone")
            .setItems(Setup.entries.map { it.label }.toTypedArray()) { _, index ->
                if (waiter.isActive) waiter.resume(Setup.entries[index])
            }
            .setNegativeButton("Cancel") { _, _ -> if (waiter.isActive) waiter.resume(null) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(null) }.create()
        managerDialog = dialog
        dialog.setOnDismissListener { if (managerDialog === dialog) managerDialog = null }
        dialog.show()
        waiter.invokeOnCancellation { runOnUiThread { dialog.dismiss() } }
    }

    private suspend fun requestScanPermission() = requestPermission(android.Manifest.permission.CAMERA)

    private suspend fun requestPermission(permission: String): Boolean {
        if (checkSelfPermission(permission) == android.content.pm.PackageManager.PERMISSION_GRANTED) return true
        return suspendCancellableCoroutine { waiter ->
            permissionAnswer = waiter
            waiter.invokeOnCancellation { runOnUiThread { if (permissionAnswer === waiter) permissionAnswer = null } }
            requestPermissions(arrayOf(permission), 3181)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 3181) {
            val waiter = permissionAnswer
            permissionAnswer = null
            // Empty when Android cancelled the request.
            if (waiter?.isActive == true) waiter.resume(grantResults.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED)
        }
    }

    private suspend fun dialog(title: String, message: String, accept: String, field: EditText? = null, code: String? = null): Boolean = suspendCancellableCoroutine { waiter ->
        val dialog = MobileSheet.Builder(this).setTitle(title).setMessage(message)
            .apply { field?.let(::setView); code?.let(::setCode) }
            .setPositiveButton(accept) { _, _ -> if (waiter.isActive) waiter.resume(true) }
            .setNegativeButton("Cancel") { _, _ -> if (waiter.isActive) waiter.resume(false) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(false) }.create()
        managerDialog = dialog
        dialog.setOnDismissListener { if (managerDialog === dialog) managerDialog = null }
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
        waiter.invokeOnCancellation { runOnUiThread { dialog.dismiss() } }
    }

    @Suppress("DEPRECATION")
    private suspend fun confirmOwner(): Boolean = confirmOwner("Confirm manager setup", "Authorize this phone's manager setup and its Recovery Kit.")

    @Suppress("DEPRECATION")
    private suspend fun confirmOwner(title: String, description: String): Boolean {
        if (credential != null) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && Build.MANUFACTURER.equals("Xiaomi", ignoreCase = true)) {
            return confirmWithBiometricPrompt(title, description)
        }
        val prompt = getSystemService(KeyguardManager::class.java).createConfirmDeviceCredentialIntent(title, description) ?: return false
        return suspendCancellableCoroutine { waiter ->
            val request = nextCredentialRequest
            nextCredentialRequest = if (request == 65534) 4382 else request + 1
            credentialRequest = request
            credentialAnswer = null
            credential = waiter
            waiter.invokeOnCancellation { runOnUiThread {
                if (credential === waiter) { credential = null; credentialRequest = null; credentialAnswer = null }
            } }
            startActivityForResult(prompt, request)
        }
    }

    /**
     * The same check through BiometricPrompt, for HyperOS: it draws a description (the credential intent's or
     * BiometricPrompt's) in a one-line slot above the title that a longer one runs over, and a subtitle below the
     * title with room for several lines. Stock Android keeps a subtitle to one scrolling line, so it keeps the intent.
     */
    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private suspend fun confirmWithBiometricPrompt(title: String, description: String): Boolean {
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (!keyguard.isDeviceSecure) return false
        return suspendCancellableCoroutine { waiter ->
            val cancel = android.os.CancellationSignal()
            credential = waiter
            fun finish(approved: Boolean) {
                if (credential === waiter) credential = null
                if (waiter.isActive) waiter.resume(approved && !keyguard.isDeviceLocked)
            }
            waiter.invokeOnCancellation { runOnUiThread {
                if (credential === waiter) credential = null
                cancel.cancel()
            } }
            try {
                android.hardware.biometrics.BiometricPrompt.Builder(this).setTitle(title).setSubtitle(description)
                    .setAllowedAuthenticators(android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG or
                        android.hardware.biometrics.BiometricManager.Authenticators.DEVICE_CREDENTIAL)
                    .build()
                    .authenticate(cancel, mainExecutor, object : android.hardware.biometrics.BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(result: android.hardware.biometrics.BiometricPrompt.AuthenticationResult) =
                            finish(true)
                        // A finger that doesn't match leaves the prompt open; an error or cancel ends it.
                        override fun onAuthenticationError(errorCode: Int, errString: CharSequence) = finish(false)
                    })
            } catch (failure: RuntimeException) {
                // Not shown, so no prompt is open: later ones may ask.
                if (credential === waiter) credential = null
                throw failure
            }
        }
    }

    override fun onStart() {
        super.onStart()
        linger.stop()
        foreground = true
        channelApproval.cameBack()
        updatePresencePolling()
        refreshHosts()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        updateManagerRequestPolling()
        managerAccessScreen?.resume()
    }

    override fun onPause() {
        resumed = false
        // The device credential prompt pauses this activity; its request keeps running.
        if (credential == null) managerAccessScreen?.pause()
        if (updateManagerRequestPolling()) { revision++; events?.success(snapshot()) }
        super.onPause()
    }

    override fun onPostResume() {
        super.onPostResume()
        managerActivity.onPostResume()
        filePickerActivity.onPostResume()
        screenActivity.onPostResume()
        // Not in onActivityResult: before Android 13 it runs while this activity still counts as stopped.
        credentialAnswer?.let { approved ->
            credentialAnswer = null
            val waiter = credential
            credential = null
            credentialRequest = null
            if (waiter?.isActive == true) waiter.resume(approved && !getSystemService(KeyguardManager::class.java).isDeviceLocked)
        }
    }

    override fun onStop() {
        // The device credential screen stops this activity too.
        if (credential == null) { integrationReview = null; managerKeysAsked = false }
        retireVerifierCheck()
        deviceRoundJob?.cancel()
        deviceRoundHead = null
        foreground = false
        linger.begin()
        directoryJob?.cancel()
        updatePresencePolling()
        channelApproval.left()
        if (credential == null) {
            custody.stopPolling()
            if (!managerActivity.waiting) managerJob?.cancel()
        }
        super.onStop()
    }

    private fun accountOperation(result: MethodChannel.Result, reset: Boolean = false, accountSelection: Boolean = false,
                                 operation: suspend (MobileAccountAuth) -> Any?) {
        val active = account ?: run { result.error("account_error", "Sign-in is unavailable.", null); return }
        val previous = active.subject
        accountScope.launch {
            try {
                val value = operation(active)
                if (account !== active) throw MobileLoginFailure("changed")
                if (previous != null && active.subject != previous) filePicker.pictures.removeOriginals()
                val sameAccount = accountSelection && active.subject == previous
                notice = null; publish(reset && !sameAccount)
                if (sameAccount) refreshHosts()
                result.success(value)
            } catch (error: Exception) {
                if (accountSelection && account === active && (error as? MobileLoginFailure)?.code == "cancelled") {
                    notice = null; publish(); refreshHosts(); result.success(null); return@launch
                }
                if (account === active) { notice = safeError(error); publish(accountSelection && active.subject == null) }
                result.error("account_error", safeError(error), null)
            }
        }
    }

    private fun safeError(error: Exception): String {
        if (developmentBuild) {
            val frame = error.stackTrace.firstOrNull { it.className.startsWith("build.agora.astation_mobile.") }
            // Exception messages and data can contain OAuth credentials; log only type and location.
            Log.w("AstationAccount", "Account failure: ${error.javaClass.simpleName} at ${frame?.methodName}:${frame?.lineNumber}")
        }
        return (error as? MobileLoginFailure)?.message
            ?: "The account operation could not be completed. Try signing in again."
    }

    private fun cancelPendingLogin() {
        loginResult?.error("cancelled", "Account sign-in was cancelled.", null)
        loginResult = null
        loginRequest = null
    }

    @Deprecated("AppAuth callback")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (listOf(managerActivity, filePickerActivity, screenActivity).any { it.onResult(requestCode, resultCode, data) }) return
        if (requestCode == credentialRequest) {
            credentialAnswer = resultCode == RESULT_OK
            return
        }
        if (requestCode != loginRequest) return
        val pending = loginResult ?: return
        loginResult = null
        loginRequest = null
        accountOperation(pending, reset = true, accountSelection = account?.selectingAccount == true) { active ->
            active.finishSignIn(if (resultCode == RESULT_OK) data else null)
            null
        }
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { events = sink; sink.success(snapshot()) }
    override fun onCancel(arguments: Any?) { events = null }
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        events = null
        fileEvents = null
        discussion.end()
        meeting.close()
        signaling?.close()
        readAloud.close()
        // Others may still have to be told.
        accountScope.launch {
            discussion.finish(ROOM_ENDS)
            meeting.finish(ROOM_ENDS)
            account?.dispose(); account = null
            accountScope.cancel()
        }
        loginResult?.error("cancelled", "Account sign-in was cancelled.", null); loginResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}

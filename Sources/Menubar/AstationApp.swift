import Cocoa
import Combine
import Foundation
import AstationRemote
import CStationCore

class AstationApp: NSObject, NSApplicationDelegate {
    static let relayOnlyTest: Bool = {
        #if !DEBUG
        guard Bundle.main.object(forInfoDictionaryKey: "AstationIsolatedTestManager") as? Bool == true else { return false }
        #endif
        return CommandLine.arguments.contains("--relay-only-test")
    }()
    var statusBarController: StatusBarController!
    var hubManager: AstationHubManager!
    private var hotkeyManager: HotkeyManager?
    private var androidDeviceManager: AndroidDeviceManager?
    private var audioRecordingManager: AudioRecordingManager?
    private var transcriptionToast: TranscriptionToastController?
    private var dictationReview: DictationReviewController?
    private var voiceDictationManager: VoiceDictationManager?
    private var approvalNotifications: ApprovalNotifications?
    private var pausedTasks: AnyCancellable?
    private var scheduleNotices: AnyCancellable?
    private var signInEnded: AnyCancellable?
    private var managerRequestWatcher: ManagerRequestWatcher?
    private var certificateSync: CertificateSync?
    private var localAPIServer: LocalAPIServer?
    /// A link that opened the app.
    private var sessionLink: String?
    
    /// Two copies would both act as this Mac. The first holds a lock file until its process ends.
    static func isOnlyCopy(in directory: URL) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let file = Darwin.open(directory.appendingPathComponent("running.lock").path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { return true }
        return flock(file, LOCK_EX | LOCK_NB) == 0
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("Initializing Astation components...")

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !Self.relayOnlyTest, !Self.isOnlyCopy(in: support.appendingPathComponent("Astation")) {
            Log.error("Another copy of Astation is running")
            let alert = NSAlert()
            alert.messageText = "Astation Is Already Running"
            alert.informativeText = "Quit the other copy, then open Astation again."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        ChatPictures.folder = caches.appendingPathComponent("Astation/chat-pictures")
        // The copies could be the other copy's, which runs beside a test one.
        if !Self.relayOnlyTest {
            DispatchQueue.global(qos: .utility).async { ChatFileSource.removeLeftovers(); ChatPictures.removeOld() }
        }

        // Set up a main menu with Edit submenu so Cmd+C/V/X work in text fields.
        // Accessory apps don't get a default menu bar, so we create one manually.
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu

        hubManager = AstationHubManager(earlierMessages: EarlierMessages(folder: EarlierMessages.standardFolder))
        // The hub is loading its projects already, so this is wired before they arrive.
        let certificates = CertificateSync(hub: hubManager)
        hubManager.projectsDidLoad = { [weak certificates] in certificates?.run() }
        certificates.start()
        certificateSync = certificates

        // Initialize status bar
        let androidDevices = AndroidDeviceManager()
        androidDeviceManager = androidDevices
        let shortcuts = HotkeyManager()
        hotkeyManager = shortcuts
        let recorder = AudioRecordingManager()
        audioRecordingManager = recorder
        transcriptionToast = TranscriptionToastController(manager: recorder.transcription)
        recorder.transcription.cloudEngineFactory = { [weak hubManager] settings in
            guard let hubManager, let project = hubManager.effectiveProject, !project.signKey.isEmpty else {
                throw TranscriptionError.message("Sign in and select an Agora project with an App Certificate and Real-Time STT enabled.")
            }
            let channel = "astation-caption-\(UUID().uuidString)"
            let projectID = project.id
            let hubReference = WeakTranscriptionHub(hubManager)
            return AgoraCloudTranscriber(settings: settings, tokenProvider: {
                try await MainActor.run {
                    guard let hubManager = hubReference.value, let project = hubManager.getProjects().first(where: { $0.id == projectID }), !project.signKey.isEmpty else {
                        throw TranscriptionError.message("Agora project access expired. Sign in again.")
                    }
                    func token(uid: UInt32) throws -> String {
                        guard let ptr = astation_rtc_build_token(project.vendorKey, project.signKey, channel, uid, 1, 3600, 3600) else {
                            throw TranscriptionError.message("Could not generate an Agora caption token.")
                        }
                        defer { astation_token_free(ptr) }
                        let value = String(cString: ptr)
                        guard value.hasPrefix("007") else { throw TranscriptionError.message("Agora caption token generation failed.") }
                        return value
                    }
                    return AgoraTranscriptionTokens(appID: project.vendorKey, channel: channel, publisherUID: 101,
                                                     botUID: 201, publisherToken: try token(uid: 101), botToken: try token(uid: 201))
                }
            })
        }
        statusBarController = StatusBarController(hubManager: hubManager, androidDeviceManager: androidDevices,
                                                hotkeyManager: shortcuts, recordingManager: recorder)
        voiceDictationManager = statusBarController.dictationManager
        transcriptionToast?.attachDictation(statusBarController.dictationManager)
        dictationReview = DictationReviewController(dictation: statusBarController.dictationManager,
            shortcut: { shortcuts.bindings[.voice]?.displayName ?? "" }, askAI: { [hubManager] in
                guard let hubManager else { throw AccountLoginError.signInRequired }
                return try await hubManager.askAI($0)
            })
        
        // Connect the saved global shortcuts to voice and video actions.
        hotkeyManager?.onVoiceKeyDown = { [weak self] in
            let vcm = self?.voiceDictationManager
            if vcm?.mode == .off {
                vcm?.startPTT()
            }
            self?.statusBarController.showStatus()
        }
        hotkeyManager?.onVoiceKeyUp = { [weak self] in
            let vcm = self?.voiceDictationManager
            if vcm?.mode == .ptt {
                vcm?.stopPTT()
            }
            self?.statusBarController.showStatus()
        }
        hotkeyManager?.onVideoToggle = { [weak self] in
            self?.hubManager.toggleVideo()
            self?.statusBarController.showStatus()
        }
        if !Self.relayOnlyTest { hotkeyManager?.registerHotkeys() }
        hotkeyManager?.onRecordingToggle = { [weak recorder] in recorder?.toggleRecording() }
        hotkeyManager?.onRecordingPause = { [weak recorder] in recorder?.togglePause() }
        hotkeyManager?.onFloatingCaptionsToggle = { [weak recorder] in recorder?.transcription.toggleFloatingCaptions() }
        hotkeyManager?.onHandsFreeDictationToggle = { [weak self] in
            guard let manager = self?.voiceDictationManager else { return }
            if manager.mode == .handsFree { manager.stopHandsFree() }
            else if manager.mode == .off { manager.startHandsFree() }
        }

        // Connect to relay using this Astation's identity, so Atem TUI can auto-reconnect
        // after the first `atem pair` without needing to pair again.
        hubManager.startIdentityRelay()
        hubManager.atemCustody.startPolling()

        let notifications = ApprovalNotifications(inbox: hubManager.approvalInbox,
            register: { [weak hubManager] in hubManager?.setApprovalPushRegistration($0) },
            unregister: { [weak hubManager] in hubManager?.unregisterApprovalPush(platform: $0) },
            open: { [weak self] _ in
                self?.hubManager.startIdentityRelay()
                for client in self?.hubManager.connectedClients ?? [] {
                    self?.hubManager.requestAgentList(from: client.id)
                }
            }, verifyPush: { [weak hubManager] userInfo, tapped in
                hubManager?.verifyApprovalPush(userInfo, tapped: tapped)
            }, otherPush: { [weak hubManager] userInfo in
                if hubManager?.handleUnlockPush(userInfo) != true { _ = hubManager?.handleTaskPush(userInfo) }
            })
        approvalNotifications = notifications
        if let file = ProcessInfo.processInfo.environment["ASTATION_LOCAL_API_TOKEN_FILE"] {
            do {
                let server = LocalAPIServer(api: hubManager.localControlAPI(key: try LocalAPIKey(file: file), inbox: notifications.inbox))
                try server.start()
                localAPIServer = server
                Log.info("[Local API] Authenticated loopback automation enabled")
            } catch {
                Log.error("[Local API] Disabled: \(error). It needs port 8080 and a token file that is a same-user regular file with mode 0600 and a 32-byte hex token")
            }
        }
        hubManager.approvalSessionDidChange = { [weak notifications] source, client, host in
            notifications?.sessionChanged(sourceID: source, client: client, host: host)
        }
        pausedTasks = hubManager.activity.$list.map { $0.entries.filter(\.needsDecision) }.removeDuplicates()
            .sink { [weak notifications, weak hubManager] tasks in
                guard let hubManager else { return }
                notifications?.pausedTasksChanged(tasks, name: hubManager.activityName)
            }
        scheduleNotices = hubManager.schedules.$notices.removeDuplicates().sink { [weak notifications, weak hubManager] notices in
            guard let hubManager else { return }
            notifications?.scheduleNoticesChanged(notices) { hubManager.activityName("host:" + $0) }
        }
        notifications.dismissSchedule = { [weak hubManager] in hubManager?.schedules.dismiss($0) }
        notifications.openSchedule = { [weak self] in self?.statusBarController.show($0) }
        notifications.signIn = { [weak self] in self?.statusBarController.signIn() }
        signInEnded = hubManager.$signInEnded.removeDuplicates().sink { [weak notifications] ended in
            MainActor.assumeIsolated { notifications?.signInEnded(ended) }
        }
        notifications.openTask = { [weak self] in self?.statusBarController.showTask($0) }
        notifications.openChat = { [weak self] entry in MainActor.assumeIsolated { self?.statusBarController.showChat(entry) } }
        hubManager.controlReviewsDidChange = { [weak notifications, weak hubManager] notice in
            guard let hubManager else { return }
            notifications?.controlReviewsChanged(notice, hub: hubManager)
        }
        hubManager.controlReviewNotificationsEnabled = { [weak notifications] in notifications?.inAppEnabled == true }
        statusBarController.approvalNotificationSettings = { [weak notifications] in notifications?.showPreferences() }
        statusBarController.approvalPendingCount = { [weak notifications] in MainActor.assumeIsolated { notifications?.pendingCount ?? 0 } }
        notifications.agentRequests = hubManager.agentRequests
        notifications.pairedHosts = { [weak hubManager] in hubManager?.pairedHosts ?? [] }
        notifications.openRequests = { [weak self] in self?.statusBarController.showRequests($0) }
        notifications.openManagerRequests = { [weak self] in self?.statusBarController.showManagerRequests() }
        notifications.start()

        let watcher = ManagerRequestWatcher(context: { [weak hubManager] in hubManager?.managerRequestContext() },
            notifier: ManagerRequestNotices(open: { [weak self] in self?.statusBarController.showManagerRequests() }),
            pauses: ManagerRequestWatcher.sessionPauses)
        hubManager.accountWillClear = { [weak watcher] in await watcher?.finish(within: .seconds(3)) }
        watcher.openRequestsChanged = { [weak hubManager] in hubManager?.managerRequests = $0 }
        watcher.observeSession()
        watcher.start()
        managerRequestWatcher = watcher

        if let sessionLink { statusBarController.join(link: sessionLink) }
        Log.info("Astation fully operational!")
        Log.info("Global hotkeys: \(shortcuts.shortcutLabel(for: .voice)) (PTT voice dictation), \(shortcuts.shortcutLabel(for: .video)) (video)")
        Log.info("Log file: \(Log.logFile.path)")
    }

    /// Ends the discussion or session and this Mac's manager presence at once, so that nobody waits for them to lapse.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let watcher = managerRequestWatcher.flatMap { $0.isPresent ? $0 : nil }
        let discussion = MainActor.assumeIsolated { hubManager?.discussion.flatMap { $0.isRunning ? $0 : nil } }
        let session = MainActor.assumeIsolated { hubManager?.session.flatMap { $0.isRunning ? $0 : nil } }
        guard watcher != nil || discussion != nil || session != nil else { return .terminateNow }
        Task { @MainActor in
            async let ended: Void? = discussion?.finish(within: .seconds(2))
            async let left: Void? = session?.finish(within: .seconds(2))
            await watcher?.finish(within: .seconds(2))
            _ = await (ended, left)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("Shutting down Astation...")
        hotkeyManager?.unregisterAll()
        voiceDictationManager?.cancel()
        hubManager?.rtcManager.stopMicrophoneCapture()
        audioRecordingManager?.shutdown()
        androidDeviceManager?.shutdown()
        localAPIServer?.stop()
        hubManager?.earlierMessages.finishWriting()
        Log.info("Astation terminated")
    }
    
    /// "Open in Astation" on the page of a session.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let link = urls.map(\.absoluteString).first(where: { RemoteSession.Door.token(in: $0) != nil }) else { return }
        if let statusBarController { MainActor.assumeIsolated { statusBarController.join(link: link) } } else { sessionLink = link }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusBarController?.showStatus()
        return false
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        approvalNotifications?.registered(deviceToken: deviceToken)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        approvalNotifications?.registrationFailed()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        approvalNotifications?.received(userInfo: userInfo)
    }
}

/// The reference is only read on MainActor when refreshing cloud credentials.
private final class WeakTranscriptionHub: @unchecked Sendable {
    weak var value: AstationHubManager?
    init(_ value: AstationHubManager) { self.value = value }
}

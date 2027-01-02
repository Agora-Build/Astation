import Cocoa
import Foundation
import AstationRemote

class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let hubManager: AstationHubManager
    private let androidDeviceManager: AndroidDeviceManager
    private var statusMenu: NSMenu!
    private lazy var settingsWindowController: SettingsWindowController = {
        let settings = SettingsWindowController(hubManager: hubManager, hotkeyManager: hotkeyManager,
                                                recordingManager: recordingManager, dictationManager: dictationManager,
                                                signIn: { [weak self] in self?.signIn() })
        return settings
    }()
    private lazy var devConsoleController = DevConsoleController(hubManager: hubManager)
    private lazy var projectsWindowController = ProjectsWindowController(hubManager: hubManager)
    private lazy var joinChannelWindowController = JoinChannelWindowController(hubManager: hubManager)
    private lazy var pairingWindowController = MainActor.assumeIsolated {
        PairRemoteAtemWindowController(hub: hubManager) { [weak self] in self?.agentsWindowController.showAndFocus() }
    }
    private lazy var agentsWindowController = MainActor.assumeIsolated {
        AgentsWindowController(hubManager: hubManager, pages: settingsWindowController.credentialPages,
            signIn: { [weak self] in self?.signIn() }, pairHost: { [weak self] in self?.pairRemoteAtem() },
            showConnections: { [weak self] in self?.settingsWindowController.showRequests(.connections) })
    }
    private lazy var sessionWindowController = MainActor.assumeIsolated { SessionWindowController(session) }
    private lazy var session = MainActor.assumeIsolated {
        let session = OpenSession(.real(hubManager))
        hubManager.session = session
        return session
    }
    private lazy var deviceSharingWindowController = DeviceSharingWindowController(androidDeviceManager: androidDeviceManager)
    let hotkeyManager: HotkeyManager
    let recordingManager: AudioRecordingManager
    let dictationManager: VoiceDictationManager
    private var headerTapCount = 0
    private var lastHeaderTapTime: Date?
    var approvalNotificationSettings: (() -> Void)?
    var approvalPendingCount: (() -> Int)?

    init(hubManager: AstationHubManager, androidDeviceManager: AndroidDeviceManager,
         hotkeyManager: HotkeyManager, recordingManager: AudioRecordingManager = AudioRecordingManager(),
         dictationManager: VoiceDictationManager? = nil) {
        self.hubManager = hubManager
        self.androidDeviceManager = androidDeviceManager
        self.hotkeyManager = hotkeyManager
        self.recordingManager = recordingManager
        self.dictationManager = dictationManager ?? VoiceDictationManager(transcription: recordingManager.transcription)
        hubManager.rtcManager.microphoneDeviceUID = { [weak recordingManager] in recordingManager?.settings.microphoneUID }
        super.init()
        setupStatusBar()
        hubManager.showAgentsWindow = { [weak self] in self?.agentsWindowController.showAndFocus() }
        recordingManager.onStateChanged = { [weak self] in self?.updateRecordingIndicator() }
        hotkeyManager.additionalMenus = { [weak self] in
            guard let menu = self?.statusMenu else { return [] }
            // Reserve contextual commands even while their menu items are hidden.
            let contextual = NSMenu()
            for (title, key) in [("Join Channel", "j"), ("Leave Channel", "l"),
                                 ("Toggle Mic", "m"), ("Create Share Link", "s")] {
                contextual.addItem(withTitle: title, action: nil, keyEquivalent: key)
            }
            return [menu, contextual]
        }
    }
    
    private func setupStatusBar() {
        // Create status item in menu bar
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        // Set the status bar button image
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: "Astation")
            button.toolTip = "Astation - AI Work Suite Hub"
        }
        
        // Create menu (rebuilt on every open via NSMenuDelegate)
        statusMenu = NSMenu()
        // Availability depends on capture/RTC state, not just the presence of an action.
        statusMenu.autoenablesItems = false
        statusMenu.delegate = self
        setupMenu()
        statusItem.menu = statusMenu
        
        Log.info(" Status bar controller initialized")
    }
    
    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        Log.info("Menu opening — isInChannel=\(hubManager.rtcManager.isInChannel), channel=\(hubManager.rtcManager.currentChannel ?? "nil"), uid=\(hubManager.rtcManager.currentUid)")
        setupMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        setupMenu()
    }

    private func setupMenu() {
        statusMenu.removeAllItems()
        
        // Header (clickable — 5 taps opens Dev Console)
        let headerItem = NSMenuItem(title: "🚀 Astation", action: #selector(handleHeaderTap), keyEquivalent: "")
        headerItem.target = self
        statusMenu.addItem(headerItem)

        let pendingApprovals = approvalPendingCount?() ?? 0
        let notificationsTitle = pendingApprovals > 0 ? "🔔 Approval Notifications (\(pendingApprovals))..." : "🔔 Approval Notifications..."
        let notifications = NSMenuItem(title: notificationsTitle, action: #selector(showApprovalNotificationSettings), keyEquivalent: "")
        notifications.target = self
        notifications.isEnabled = approvalNotificationSettings != nil
        statusMenu.addItem(notifications)
        
        statusMenu.addItem(NSMenuItem.separator())
        
        // System Status Section
        let systemStatus = hubManager.getSystemStatus()

        if let relayIdentityWarning = hubManager.relayIdentityMenuMessage {
            let relayIdentityItem = NSMenuItem(
                title: "⚠️ \(relayIdentityWarning)",
                action: #selector(openSecuritySettings),
                keyEquivalent: ""
            )
            relayIdentityItem.target = self
            statusMenu.addItem(relayIdentityItem)
        }

        let projectTitle: String
        if let selected = hubManager.selectedProject {
            projectTitle = "📋 Project: \(selected.name)"
        } else {
            projectTitle = "📋 Projects: \(systemStatus.projects) loaded"
        }
        let projectsItem = NSMenuItem(
            title: projectTitle,
            action: nil,
            keyEquivalent: ""
        )
        projectsItem.isEnabled = false
        statusMenu.addItem(projectsItem)
        
        let uptimeHours = systemStatus.uptimeSeconds / 3600
        let uptimeMinutes = (systemStatus.uptimeSeconds % 3600) / 60
        let uptimeItem = NSMenuItem(
            title: "⏱️ Uptime: \(uptimeHours)h \(uptimeMinutes)m",
            action: nil,
            keyEquivalent: ""
        )
        uptimeItem.isEnabled = false
        statusMenu.addItem(uptimeItem)
        
        statusMenu.addItem(NSMenuItem.separator())

        // Local audio recording
        let recordingItem = NSMenuItem(title: recordingManager.isRecording ? "Stop Audio Recording" : "Start Audio Recording",
                                       action: #selector(toggleAudioRecording), keyEquivalent: "")
        recordingItem.target = self
        recordingItem.isEnabled = recordingManager.state != .starting
        recordingItem.image = NSImage(systemSymbolName: recordingManager.isRecording ? "stop.circle.fill" : "record.circle", accessibilityDescription: "Audio Recording")
        statusMenu.addItem(recordingItem)
        if recordingManager.isRecording {
            let pause = NSMenuItem(title: recordingManager.state == .paused ? "Resume Audio Recording" : "Pause Audio Recording",
                                   action: #selector(pauseAudioRecording), keyEquivalent: "")
            pause.target = self
            statusMenu.addItem(pause)
        }
        let audioSettings = NSMenuItem(title: "Audio & Recording...", action: #selector(openRecordingSettings), keyEquivalent: "")
        audioSettings.target = self
        statusMenu.addItem(audioSettings)
        statusMenu.addItem(.separator())

        // Voice Dictation Section
        let vcm = dictationManager
        let dictationSettings = NSMenuItem(title: "Voice Dictation Settings", action: #selector(openDictationSettings), keyEquivalent: "")
        dictationSettings.target = self
        dictationSettings.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Voice Dictation Settings")
        statusMenu.addItem(dictationSettings)

        let captionsTitle = recordingManager.transcription.floatingCaptionsVisible ? "Hide Floating Captions" : "Show Floating Captions"
        let showCaptions = NSMenuItem(title: captionsTitle, action: #selector(toggleFloatingCaptions), keyEquivalent: "")
        showCaptions.target = self
        showCaptions.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "Floating Captions")
        statusMenu.addItem(showCaptions)

        switch vcm.mode {
        case .off:
            statusMenu.addItem(StatusBarMediaMenu.dictationHint(shortcut: hotkeyManager.bindings.voice?.displayName,
                                                              unavailableReason: vcm.unavailableReason))

            if hotkeyManager.voiceHotkeyFailed {
                let warn = NSMenuItem(title: "  ⚠ \(hotkeyManager.shortcutLabel(for: .voice)) unavailable - check Settings", action: nil, keyEquivalent: "")
                warn.isEnabled = false
                statusMenu.addItem(warn)
            }

            let handsFreeItem = NSMenuItem(
                title: "Start Hands-Free Mode",
                action: #selector(startHandsFreeMode),
                keyEquivalent: ""
            )
            handsFreeItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Hands-Free")
            handsFreeItem.target = self
            handsFreeItem.isEnabled = vcm.isAvailable
            handsFreeItem.toolTip = vcm.unavailableReason ?? "Listen to the local microphone continuously. Outputs: \(vcm.settings.outputSummary)."
            statusMenu.addItem(handsFreeItem)

        case .ptt:
            let pttItem = NSMenuItem(
                title: vcm.isPolishing ? "Dictation (PTT): Polishing..." : vcm.isWaitingForResponse ? "Dictation (PTT): Finishing..." : "Dictation (PTT): Listening",
                action: nil,
                keyEquivalent: ""
            )
            pttItem.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "PTT Active")
            pttItem.isEnabled = false
            statusMenu.addItem(pttItem)

        case .handsFree:
            let hfItem = NSMenuItem(
                title: vcm.isWaitingForResponse ? "Hands-Free Dictation: Finishing..." : "Hands-Free Dictation: Listening",
                action: nil,
                keyEquivalent: ""
            )
            hfItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Hands-Free Active")
            hfItem.isEnabled = false
            statusMenu.addItem(hfItem)

            let stopItem = NSMenuItem(
                title: "Stop Hands-Free Mode",
                action: #selector(stopHandsFreeMode),
                keyEquivalent: ""
            )
            stopItem.target = self
            statusMenu.addItem(stopItem)
        }

        statusMenu.addItem(NSMenuItem.separator())

        // RTC Status Section
        let rtcHeader = NSMenuItem(title: "RTC Media", action: nil, keyEquivalent: "")
        rtcHeader.image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: "RTC Media")
        rtcHeader.isEnabled = false
        statusMenu.addItem(rtcHeader)

        let rtc = hubManager.rtcManager
        let micStatus = rtc.isMicMuted ? "Not publishing" : rtc.microphonePublisher.isCapturing
            ? (rtc.isInChannel ? "Publishing" : "Listening (RTC disconnected)") : "Off"
        let micIndicator = hubManager.rtcManager.isMicMuted ? "mic.slash" : "mic.fill"
        let micItem = NSMenuItem(
            title: "RTC Mic: \(micStatus)",
            action: nil,
            keyEquivalent: ""
        )
        micItem.image = NSImage(systemSymbolName: micIndicator, accessibilityDescription: "Microphone")
        micItem.isEnabled = false
        statusMenu.addItem(micItem)

        let rtcMicToggle = NSMenuItem(title: rtc.isMicMuted || !rtc.microphonePublisher.isCapturing ? "Enable RTC Mic Publishing" : "Mute RTC Mic Publishing",
            action: #selector(toggleMic), keyEquivalent: "m")
        rtcMicToggle.target = self
        rtcMicToggle.toolTip = "Only changes RTC publishing. Local transcription and original recording continue."
        statusMenu.addItem(rtcMicToggle)
        if rtc.microphonePublisher.isCapturing || rtc.microphonePublisher.isPreparing {
            let stopCapture = NSMenuItem(title: "Release RTC Microphone", action: #selector(releaseRTCMicrophone), keyEquivalent: "")
            stopCapture.target = self
            stopCapture.toolTip = "Release RTC's microphone capture. Other audio features retain their own capture."
            statusMenu.addItem(stopCapture)
        }
        let noise = NSMenuItem(title: "RTC Noise Reduction", action: nil, keyEquivalent: "")
        let noiseMenu = NSMenu()
        for mode in RTCNoiseReduction.allCases {
            let option = NSMenuItem(title: mode.title, action: #selector(changeRTCNoiseReduction(_:)), keyEquivalent: "")
            option.target = self; option.tag = Int(mode.rawValue)
            option.state = mode == rtc.noiseReduction ? .on : .off
            noiseMenu.addItem(option)
        }
        noise.submenu = noiseMenu; statusMenu.addItem(noise)
        if let message = rtc.audioProcessingMessage {
            let warning = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            warning.isEnabled = false; statusMenu.addItem(warning)
        }

        statusMenu.addItem(StatusBarMediaMenu.screenShareItem(shortcut: hotkeyManager.bindings.video?.displayName,
            isInChannel: rtc.isInChannel, isSharing: rtc.isScreenSharing, isStarting: rtc.isScreenShareStarting,
            target: self, startAction: #selector(startScreenShare), stopAction: #selector(stopScreenShare)))
        if hotkeyManager.videoHotkeyFailed {
            let warn = NSMenuItem(title: "Screen Share shortcut (\(hotkeyManager.shortcutLabel(for: .video))) unavailable - check Settings",
                                  action: nil, keyEquivalent: "")
            warn.isEnabled = false
            statusMenu.addItem(warn)
        }

        let channelStatus = hubManager.rtcManager.isInChannel ? "Connected" : "Not Connected"
        let channelIndicator = hubManager.rtcManager.isInChannel ? "phone.fill" : "phone"
        let channelItem = NSMenuItem(
            title: "Channel: \(channelStatus)",
            action: nil,
            keyEquivalent: ""
        )
        channelItem.image = NSImage(systemSymbolName: channelIndicator, accessibilityDescription: "Channel")
        channelItem.isEnabled = false
        statusMenu.addItem(channelItem)

        // RTC Action Items
        if hubManager.rtcManager.isInChannel {
            let leaveItem = NSMenuItem(
                title: "Leave Channel",
                action: #selector(leaveRTCChannel),
                keyEquivalent: "l"
            )
            leaveItem.target = self
            statusMenu.addItem(leaveItem)

            // Share Session Section
            let linkManager = hubManager.sessionLinkManager
            let linkCount = linkManager.activeLinks.count
            let shareHeader = NSMenuItem(
                title: "Share Links (\(linkCount)/\(linkManager.maxLinks))",
                action: nil,
                keyEquivalent: ""
            )
            shareHeader.isEnabled = false
            statusMenu.addItem(shareHeader)

            if linkManager.canCreateMore {
                let createLinkItem = NSMenuItem(
                    title: "Create Share Link",
                    action: #selector(createShareLink),
                    keyEquivalent: "s"
                )
                createLinkItem.target = self
                statusMenu.addItem(createLinkItem)
            }

            for link in linkManager.activeLinks {
                let linkSubmenu = NSMenu()

                let copyItem = NSMenuItem(
                    title: "Copy URL",
                    action: #selector(copyShareLinkURL(_:)),
                    keyEquivalent: ""
                )
                copyItem.target = self
                copyItem.representedObject = link.url
                linkSubmenu.addItem(copyItem)

                let revokeItem = NSMenuItem(
                    title: "Revoke",
                    action: #selector(revokeShareLink(_:)),
                    keyEquivalent: ""
                )
                revokeItem.target = self
                revokeItem.representedObject = link.id
                linkSubmenu.addItem(revokeItem)

                let linkItem = NSMenuItem(
                    title: "  \(link.id.prefix(8))...",
                    action: nil,
                    keyEquivalent: ""
                )
                linkItem.submenu = linkSubmenu
                statusMenu.addItem(linkItem)
            }

            if !linkManager.activeLinks.isEmpty {
                let revokeAllItem = NSMenuItem(
                    title: "Revoke All Links",
                    action: #selector(revokeAllShareLinks),
                    keyEquivalent: ""
                )
                revokeAllItem.target = self
                statusMenu.addItem(revokeAllItem)
            }
        } else {
            let joinItem = NSMenuItem(
                title: "Join Channel...",
                action: #selector(joinRTCChannel),
                keyEquivalent: "j"
            )
            joinItem.target = self
            statusMenu.addItem(joinItem)
        }

        statusMenu.addItem(NSMenuItem.separator())

        // Agents Section
        let agentsHeader = NSMenuItem(title: "Agents", action: nil, keyEquivalent: "")
        agentsHeader.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Agents")
        agentsHeader.isEnabled = false
        statusMenu.addItem(agentsHeader)

        let onlineCount = hubManager.supportedAtemClients.count
        let agentsTitle = onlineCount > 0
            ? "🤖 Agents (\(onlineCount) Atem online)"
            : "🤖 Agents"
        let showAgentsItem = NSMenuItem(
            title: agentsTitle,
            action: #selector(showAgents),
            keyEquivalent: "k"
        )
        showAgentsItem.target = self
        statusMenu.addItem(showAgentsItem)

        let pairRemoteItem = NSMenuItem(
            title: "📡 Pair Host",
            action: #selector(pairRemoteAtem),
            keyEquivalent: "r"
        )
        pairRemoteItem.keyEquivalentModifierMask = [.control]
        pairRemoteItem.target = self
        statusMenu.addItem(pairRemoteItem)

        let newSessionItem = NSMenuItem(title: "👥 New Session", action: #selector(newSession), keyEquivalent: "")
        newSessionItem.target = self
        statusMenu.addItem(newSessionItem)
        let joinSessionItem = NSMenuItem(title: "🔗 Join Session…", action: #selector(joinSession), keyEquivalent: "")
        joinSessionItem.target = self
        statusMenu.addItem(joinSessionItem)

        statusMenu.addItem(NSMenuItem.separator())

        // Tools Section
        let toolsHeader = NSMenuItem(title: "Tools", action: nil, keyEquivalent: "")
        toolsHeader.image = NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: "Tools")
        toolsHeader.isEnabled = false
        statusMenu.addItem(toolsHeader)

        // Show Projects
        let showProjectsItem = NSMenuItem(
            title: "📋 Show Projects",
            action: #selector(showProjects),
            keyEquivalent: "p"
        )
        showProjectsItem.target = self
        statusMenu.addItem(showProjectsItem)

        let tokenTools = NSMenuItem(title: "🔑 Token Tools...", action: #selector(openTokenTools), keyEquivalent: "")
        tokenTools.target = self
        statusMenu.addItem(tokenTools)

        let deviceSharingItem = NSMenuItem(title: "📱 Device Sharing...", action: #selector(showDeviceSharing), keyEquivalent: "")
        deviceSharingItem.target = self
        statusMenu.addItem(deviceSharingItem)

        statusMenu.addItem(NSMenuItem.separator())
        
        // Server Info Section
        let serverHeader = NSMenuItem(title: "Server Info", action: nil, keyEquivalent: "")
        serverHeader.isEnabled = false
        statusMenu.addItem(serverHeader)

        let stationUrl = SettingsWindowController.currentAstationRelayUrl
        let stationItem = NSMenuItem(
            title: "📡 Station: \(stationUrl)",
            action: #selector(copyStationURL),
            keyEquivalent: ""
        )
        stationItem.target = self
        statusMenu.addItem(stationItem)

        let portalUrl = hubManager.portalSettings?.portalURL
        let portalItem = NSMenuItem(
            title: "🏛️ Portal: \(portalUrl ?? "Not configured")",
            action: #selector(copyPortalURL),
            keyEquivalent: ""
        )
        portalItem.target = self
        portalItem.isEnabled = portalUrl != nil
        statusMenu.addItem(portalItem)
        
        statusMenu.addItem(NSMenuItem.separator())

        let acctTitle = hubManager.accountSignInInProgress ? "Signing in to Agora.Build..."
            : hubManager.needsAccountSignIn
                ? (hubManager.signedInAccount == nil ? "Sign in to Agora.Build..." : "Sign in again to Agora.Build...")
                : hubManager.signedInAccount.map { "Agora.Build (\(Self.accountLabel(name: hubManager.signedInName, id: $0)))..." }
                    ?? "Sign in to Agora.Build..."
        let acctItem = NSMenuItem(title: acctTitle, action: #selector(openAccount), keyEquivalent: "")
        acctItem.target = self
        acctItem.isEnabled = !hubManager.accountSignInInProgress
        statusMenu.addItem(acctItem)
        statusMenu.addItem(NSMenuItem.separator())

        // Settings
        let settingsItem = NSMenuItem(
            title: "Settings...",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        statusMenu.addItem(settingsItem)
        
        statusMenu.addItem(NSMenuItem.separator())
        
        // Quit
        let quitItem = NSMenuItem(
            title: "Quit Astation",
            action: #selector(quitApplication),
            keyEquivalent: "q"
        )
        quitItem.target = self
        statusMenu.addItem(quitItem)
    }
    
    @objc private func showProjects() {
        Log.info(" Show projects requested from status bar")
        projectsWindowController.showWindow()
    }

    @objc private func showAgents() {
        Log.info(" Show agents requested from status bar")
        agentsWindowController.showAndFocus()
    }

    @objc private func showDeviceSharing() {
        deviceSharingWindowController.showAndFocus()
    }

    @objc private func openTokenTools() {
        projectsWindowController.showTokenTools()
    }

    @objc private func showApprovalNotificationSettings() { approvalNotificationSettings?() }

    @MainActor @objc private func pairRemoteAtem() {
        pairingWindowController.showWindow()
    }

    @MainActor @objc private func newSession() {
        _ = sessionWindowController
        session.new()
    }

    @MainActor @objc private func joinSession() { join(link: nil) }

    /// Somebody's link only fills in the form.
    @MainActor func join(link: String?) {
        _ = sessionWindowController
        session.join(link)
    }

    @objc private func copyStationURL() {
        let url = SettingsWindowController.currentAstationRelayUrl
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url, forType: .string)

        Log.info(" Station URL copied to clipboard: \(url)")

        let alert = NSAlert()
        alert.messageText = "URL Copied"
        alert.informativeText = "Station relay URL has been copied to clipboard:\n\(url)"
        alert.alertStyle = .informational
        alert.runModal()
    }

    @objc private func copyPortalURL() {
        guard let url = hubManager.portalSettings?.portalURL else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url, forType: .string)

        let alert = NSAlert()
        alert.messageText = "URL Copied"
        alert.informativeText = "Portal URL has been copied to clipboard:\n\(url)"
        alert.alertStyle = .informational
        alert.runModal()
    }
    
    // MARK: - RTC Actions

    @objc private func joinRTCChannel() {
        let projects = hubManager.getProjects()
        guard !projects.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "No Projects"
            alert.informativeText = "No Agora projects available. Configure credentials in Settings and ensure you have at least one project."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        joinChannelWindowController.showWindow()
    }

    @objc private func leaveRTCChannel() {
        hubManager.leaveRTCChannel()
        setupMenu()
    }

    @objc private func toggleMic() {
        let newState = !hubManager.rtcManager.isMicMuted && hubManager.rtcManager.microphonePublisher.isCapturing
        hubManager.rtcManager.muteMic(newState)
        setupMenu()
    }

    @objc private func releaseRTCMicrophone() { hubManager.rtcManager.stopMicrophoneCapture(); setupMenu() }
    @objc private func changeRTCNoiseReduction(_ sender: NSMenuItem) {
        guard let mode = RTCNoiseReduction(rawValue: Int32(sender.tag)) else { return }
        hubManager.rtcManager.setNoiseReduction(mode); setupMenu()
    }

    @objc private func startScreenShare() {
        promptForScreenShareOptions { [weak self] source, useRegion, options in
            guard let self = self else { return }
            if useRegion {
                guard let screen = self.matchNSScreen(for: source) else {
                    let alert = NSAlert()
                    alert.messageText = "Display Not Found"
                    alert.informativeText = "Unable to match the selected display. Try again."
                    alert.alertStyle = .warning
                    alert.runModal()
                    return
                }
                let scale = self.screenPixelScale(for: screen, source: source)
                ScreenRegionSelector.selectRegion(
                    on: screen,
                    displayId: source.id,
                    pixelsPerPoint: scale
                ) { regionPixels, regionPoints in
                    guard let regionPixels, let regionPoints else { return }
                    _ = ScreenRegionSelector.showOverlay(
                        on: screen,
                        displayId: source.id,
                        rectPoints: regionPoints
                    )
                    Task { @MainActor in
                        let started = await self.hubManager.rtcManager.startScreenShare(
                            displayId: source.id, regionPixels: regionPixels, options: options
                        )
                        if !started, !self.hubManager.rtcManager.isScreenSharing,
                           !self.hubManager.rtcManager.isScreenShareStarting {
                            ScreenRegionSelector.hideOverlay()
                        }
                        self.setupMenu()
                    }
                }
            } else {
                Task { @MainActor in
                    await self.hubManager.rtcManager.startScreenShare(displayId: source.id, options: options)
                    self.setupMenu()
                }
            }
        }
    }

    @objc private func stopScreenShare() {
        hubManager.rtcManager.stopScreenShare()
        setupMenu()
    }

    private func promptForScreenShareOptions(completion: @escaping (ScreenShareSource, Bool, ScreenShareOptions) -> Void) {
        let sources = hubManager.rtcManager.screenSources()
        guard !sources.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "No Displays Available"
            alert.informativeText = "Unable to fetch screen capture sources. Ensure the app has Screen Recording permission."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Start Screen Share"
        alert.informativeText = "Share at native resolution. 60 fps targets smoother motion; actual frame rate depends on your Mac and connection."

        let accessoryWidth: CGFloat = 320
        let accessoryHeight: CGFloat = 118
        let savedOptions = ScreenShareOptions.load()
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: accessoryHeight - 24, width: accessoryWidth, height: 24))
        popup.controlSize = .regular
        let primaryIndex = sources.firstIndex { $0.isPrimary } ?? 0
        for (index, source) in sources.enumerated() {
            var label = "Display \(index + 1)"
            if source.isPrimary {
                label += " (Primary)"
            }
            if let size = displayPixelSize(for: source) {
                label += " — \(Int(size.width))x\(Int(size.height))"
            }
            popup.addItem(withTitle: label)
        }
        popup.selectItem(at: primaryIndex)

        let checkbox = NSButton(checkboxWithTitle: "Share region only", target: nil, action: nil)
        checkbox.state = .off
        checkbox.frame = NSRect(x: 0, y: 66, width: accessoryWidth, height: 18)

        let audioCheckbox = NSButton(checkboxWithTitle: "Include system audio", target: nil, action: nil)
        audioCheckbox.state = savedOptions.captureAudio ? .on : .off
        audioCheckbox.frame = NSRect(x: 0, y: 40, width: accessoryWidth, height: 18)
        audioCheckbox.toolTip = "Shares other apps' audio. Your microphone has a separate mute control."
        let frameRateLabel = NSTextField(labelWithString: "Frame rate:")
        frameRateLabel.frame = NSRect(x: 0, y: 3, width: 90, height: 20)
        let frameRatePopup = NSPopUpButton(frame: NSRect(x: 92, y: 0, width: 220, height: 26))
        frameRatePopup.addItems(withTitles: ["60 fps", "30 fps"])
        frameRatePopup.selectItem(at: savedOptions.frameRate == 30 ? 1 : 0)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: accessoryWidth, height: accessoryHeight))
        popup.autoresizingMask = [.width]
        checkbox.autoresizingMask = [.width]
        container.addSubview(popup)
        container.addSubview(checkbox)
        container.addSubview(audioCheckbox)
        container.addSubview(frameRateLabel)
        container.addSubview(frameRatePopup)

        alert.accessoryView = container
        alert.addButton(withTitle: "Start")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let options = ScreenShareOptions(
                captureAudio: audioCheckbox.state == .on,
                frameRate: frameRatePopup.indexOfSelectedItem == 1 ? 30 : 60
            )
            options.save()
            completion(sources[popup.indexOfSelectedItem], checkbox.state == .on, options)
        }
    }

    private func displayPixelSize(for source: ScreenShareSource) -> CGSize? {
        if source.rectPixels.width > 0 && source.rectPixels.height > 0 {
            return source.rectPixels.size
        }
        return nil
    }

    private func screenPixelScale(for screen: NSScreen, source: ScreenShareSource) -> CGSize {
        let pointsSize = screen.frame.size
        if pointsSize.width > 0,
           pointsSize.height > 0,
           source.rectPixels.width > 0,
           source.rectPixels.height > 0 {
            let scaleX = source.rectPixels.width / pointsSize.width
            let scaleY = source.rectPixels.height / pointsSize.height
            if scaleX > 0.5, scaleY > 0.5 {
                return CGSize(width: scaleX, height: scaleY)
            }
        }
        let scale = screen.backingScaleFactor
        return CGSize(width: scale, height: scale)
    }

    private func screenForDisplayId(_ displayId: Int64) -> NSScreen? {
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                if number.int64Value == displayId {
                    return screen
                }
            }
        }
        return nil
    }

    private func matchNSScreen(for source: ScreenShareSource) -> NSScreen? {
        if let screen = screenForDisplayId(source.id) {
            return screen
        }
        let target = source.rectPixels
        if target.width <= 0 || target.height <= 0 {
            return NSScreen.main
        }
        for screen in NSScreen.screens {
            let scale = screen.backingScaleFactor
            let frame = screen.frame
            let pixelRect = CGRect(
                x: frame.origin.x * scale,
                y: frame.origin.y * scale,
                width: frame.size.width * scale,
                height: frame.size.height * scale
            )
            let deltaX = abs(pixelRect.origin.x - target.origin.x)
            let deltaY = abs(pixelRect.origin.y - target.origin.y)
            let deltaW = abs(pixelRect.size.width - target.size.width)
            let deltaH = abs(pixelRect.size.height - target.size.height)
            if deltaX < 2 && deltaY < 2 && deltaW < 2 && deltaH < 2 {
                return screen
            }
        }
        return NSScreen.main
    }

    @objc private func createShareLink() {
        Task {
            do {
                let link = try await hubManager.sessionLinkManager.createLink()
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(link.url, forType: .string)

                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "Share Link Created"
                    alert.informativeText = "Link copied to clipboard:\n\(link.url)"
                    alert.alertStyle = .informational
                    alert.runModal()
                    setupMenu()
                }
            } catch {
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "Failed to Create Link"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }

    @objc private func copyShareLinkURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url, forType: .string)
    }

    @objc private func revokeShareLink(_ sender: NSMenuItem) {
        guard let linkId = sender.representedObject as? String else { return }
        guard let link = hubManager.sessionLinkManager.activeLinks.first(where: { $0.id == linkId }) else { return }
        Task {
            await hubManager.sessionLinkManager.revokeLink(link)
            await MainActor.run { setupMenu() }
        }
    }

    @objc private func revokeAllShareLinks() {
        Task {
            await hubManager.sessionLinkManager.revokeAll()
            await MainActor.run { setupMenu() }
        }
    }

    @objc private func startHandsFreeMode() {
        dictationManager.startHandsFree()
        setupMenu()
    }

    @objc private func stopHandsFreeMode() {
        dictationManager.stopHandsFree()
        setupMenu()
    }

    @objc private func handleHeaderTap() {
        let now = Date()
        if let lastTap = lastHeaderTapTime, now.timeIntervalSince(lastTap) > 2.0 {
            headerTapCount = 0
        }
        headerTapCount += 1
        lastHeaderTapTime = now

        if headerTapCount >= 5 {
            headerTapCount = 0
            Log.info("[StatusBar] Dev Console activated via 5-tap")
            devConsoleController.showWindow()
        }
    }

    /// The account's name when Auth provides one, else its ID. The menu shortens a long name.
    static func accountLabel(name: String?, id: String, full: Bool = false) -> String {
        guard let name else { return id }
        if full { return "\(name) (\(id))" }
        return name.count > 40 ? String(name.prefix(39)) + "…" : name
    }

    @objc private func openAccount() {
        guard !hubManager.accountSignInInProgress else { return }
        if !hubManager.needsAccountSignIn {
            settingsWindowController.showAccount()
            return
        }
        signIn()
    }

    /// Opens the browser to sign in.
    func signIn() {
        Task { @MainActor [weak self] in
            guard let self, !hubManager.accountSignInInProgress else { return }
            defer { setupMenu() }
            do {
                if hubManager.signedInAccount != nil, !hubManager.accountSignInRequired {
                    try await hubManager.prepareAccountSecurityAccess()
                } else { try await hubManager.signInAccount() }
            }
            catch {
                guard !(error is CancellationError), error as? AccountLoginError != .cancelled else { return }
                let alert = NSAlert()
                alert.messageText = "Could not sign in to Agora.Build"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func openSettings() {
        settingsWindowController.showWindow()
    }

    func showRecordingSettings() { settingsWindowController.showRecording() }
    @objc private func openRecordingSettings() { showRecordingSettings() }
    @objc private func openSecuritySettings() { settingsWindowController.showSecurity(.thisMac) }
    @MainActor func showTask(_ task: ActivityEntry) { agentsWindowController.show(task) }
    @MainActor func show(_ notice: ScheduleNotice) { agentsWindowController.show(notice) }
    @MainActor func showChat(_ entry: ApprovalInboxEntry) { agentsWindowController.show(entry) }
    @MainActor func showManagerRequests() { settingsWindowController.openManagerRequests() }
    func showRequests(_ page: AgentRequests.Page) { settingsWindowController.showRequests(page) }
    @objc private func openDictationSettings() { settingsWindowController.showDictation() }
    @objc private func toggleFloatingCaptions() { recordingManager.transcription.toggleFloatingCaptions() }
    @objc private func toggleAudioRecording() {
        if recordingManager.isRecording { recordingManager.stopRecording() }
        else { settingsWindowController.showRecording(); recordingManager.startRecording() }
        setupMenu()
    }
    @objc private func pauseAudioRecording() { recordingManager.togglePause(); setupMenu() }

    private func updateRecordingIndicator() {
        guard let button = statusItem.button else { return }
        let recording = recordingManager.isRecording
        button.image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "antenna.radiowaves.left.and.right", accessibilityDescription: recording ? "Astation recording audio" : "Astation")
        button.contentTintColor = recording ? (recordingManager.state == .paused ? .systemOrange : .systemRed) : nil
        button.toolTip = recording ? "Astation - audio recording \(recordingManager.state == .paused ? "paused" : "active")" : "Astation - AI Work Suite Hub"
    }

    @objc private func quitApplication() {
        Log.info(" Quit requested from status bar")
        NSApp.terminate(nil)
    }
    
    func showStatus() {
        Log.info(" Status bar menu opened")
        setupMenu() // Refresh menu with current data
    }
}

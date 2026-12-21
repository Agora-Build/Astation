import Cocoa
import Foundation
import AstationRemote

class SettingsWindowController: NSObject, NSWindowDelegate, NSTabViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let astationRelayUrlKey = "AstationRelayUrl"

    static let defaultStationURL = StationRelayURL.builtInBase

    /// Returns the persisted Station relay URL.
    /// Env var ASTATION_RELAY_URL takes priority over UserDefaults.
    static var currentAstationRelayUrl: String {
        StationRelayURL.selectedBase(
            saved: UserDefaults.standard.string(forKey: astationRelayUrlKey),
            environmentOverride: ProcessInfo.processInfo.environment["ASTATION_RELAY_URL"])
    }

    private var window: NSWindow?
    private var tabView: NSTabView?
    private var sidebarTable: NSTableView?
    private let hubManager: AstationHubManager
    private lazy var accountController = AccountSettingsViewController(hub: hubManager)
    private lazy var integrationController = MainActor.assumeIsolated {
        IntegrationApprovalViewController(hub: hubManager, openSecurity: { [weak self] in
            self?.tabView?.selectTabViewItem(withIdentifier: "security")
        })
    }
    private let shortcutsController: KeyboardShortcutsViewController
    private let recordingController: AudioRecordingViewController
    private let transcriptionController: TranscriptionViewController
    private let dictationController: VoiceDictationViewController?
    private lazy var credentialsController = CredentialsViewController(
        backend: { [weak hubManager] in MainActor.assumeIsolated { hubManager?.atemCredentials } },
        reportedProjects: { [weak self] in self?.hubManager.credentialProjectSuggestions ?? [] },
        requestProjects: { [weak self] in self?.hubManager.requestCredentialProjects() },
        projectUpdates: hubManager.$credentialProjectSuggestions.eraseToAnyPublisher()
    )
    private var portalUrlField = NSTextField()
    private var accountServerStatus = NSTextField(wrappingLabelWithString: "")
    private var stationUrlField: NSTextField!
    private let stationChoice = NSPopUpButton()
    private let stationSelectionHint = NSTextField(wrappingLabelWithString: "")
    private var previewBuiltInStation = StationRelayURL.builtInBase
    #if DEBUG
    private var serverEnvironmentChoice: NSSegmentedControl?
    #endif
    private var serverInfoLabel: NSTextField!
    private var recoveryStatusLabel: NSTextField?
    private var recoverySetupButton: NSButton?
    private var deviceEnrollmentWindow: DeviceEnrollmentWindowController?
    private var managerAccessWindow: ManagerAccessWindowController?
    private var managerOfferWindow: ManagerOfferWindowController?
    private var removeDeviceButton: NSButton?
    private var trustedDeviceStatusLabel: NSTextField?
    private var finishHostRemovalButton: NSButton?
    private var hostSenderAccessWindow: HostSenderAccessWindowController?
    private var controlActivityWindow: ControlActivityWindowController?
    private var relayIdentityKeyStatusLabel: NSTextField?
    private var relayIdentityKeyRetryButton: NSButton?
    private var relayIdentityKeyRepairButton: NSButton?
    private var relayIdentityTrustResetButton: NSButton?
    private var relayIdentityKeyReconnectButton: NSButton?
    private var relayIdentityKeyAuthorizationPending = false
    private var relayIdentityKeyActionMessage: String?
    private var relayAccountStack: NSStackView?
    private var relayAccountStatusLabel: NSTextField?
    private var leaveGroupButton: NSButton?
    private var encryptionStatusLabel: NSTextField?
    private var encryptionOnButton: NSButton?
    private var encryptionRotateButton: NSButton?
    private var encryptionShowButton: NSButton?
    private weak var pendingEncryptionAlert: NSAlert?
    private var pendingEncryptionRecoveryKey: String?
    private var pendingEncryptionKid: String?
    private var pendingEncryptionKey: AccountDataKey?

    init(hubManager: AstationHubManager, hotkeyManager: HotkeyManager,
         recordingManager: AudioRecordingManager = AudioRecordingManager(), dictationManager: VoiceDictationManager? = nil) {
        self.hubManager = hubManager
        self.shortcutsController = KeyboardShortcutsViewController(manager: hotkeyManager)
        self.recordingController = AudioRecordingViewController(manager: recordingManager, hotkeys: hotkeyManager)
        self.transcriptionController = TranscriptionViewController(recorder: recordingManager)
        self.dictationController = dictationManager.map { VoiceDictationViewController(manager: $0) }
        super.init()
        dictationController?.onConfigureTranscription = { [weak self] in self?.tabView?.selectTabViewItem(withIdentifier: "transcription") }
        NotificationCenter.default.addObserver(
            self, selector: #selector(networkChanged),
            name: .networkChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(relayAccountChanged),
            name: .relayAccountChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(relayEncryptionChanged),
            name: .relayEncryptionChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(relayIdentityKeyChanged),
            name: .relayIdentityKeyChanged, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func showWindow() {
        if let existingWindow = window {
            shortcutsController.refresh()
            if tabView?.selectedTabViewItem?.identifier as? String == "credentials" { credentialsController.refreshForDisplay() }
            if tabView?.selectedTabViewItem?.identifier as? String == "integrations" {
                MainActor.assumeIsolated { integrationController.refreshForDisplay() }
            }
            renderRelayAccountState()
            hubManager.requestRelayAccountState()
            renderEncryptionState()
            renderRelayIdentityKeyState()
            hubManager.requestRelayEncryptionState()
            MainActor.assumeIsolated { renderTrustedDeviceRemoval(); renderHostRemoval() }
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Astation Settings"
        window.contentMinSize = NSSize(width: 720, height: 520)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false

        let tabs = NSTabView()
        tabs.tabViewType = .noTabsNoBorder
        tabs.delegate = self
        tabView = tabs
        let general = NSTabViewItem(identifier: "general")
        general.label = "General"
        general.view = makeGeneralView()
        tabs.addTabViewItem(general)
        let account = NSTabViewItem(identifier: "account")
        account.label = "Account"
        account.view = makeAccountView()
        tabs.addTabViewItem(account)
        let integrations = NSTabViewItem(identifier: "integrations")
        integrations.label = "Integrations"
        integrations.viewController = integrationController
        tabs.addTabViewItem(integrations)
        let credentials = NSTabViewItem(identifier: "credentials")
        credentials.label = "Credentials"
        credentials.viewController = credentialsController
        tabs.addTabViewItem(credentials)
        let shortcuts = NSTabViewItem(identifier: "shortcuts")
        shortcuts.label = "Keyboard Shortcuts"
        shortcuts.viewController = shortcutsController
        tabs.addTabViewItem(shortcuts)
        for item in Self.audioTabItems(recording: recordingController, transcription: transcriptionController) {
            tabs.addTabViewItem(item)
        }
        if let dictationController {
            let dictation = NSTabViewItem(identifier: "dictation")
            dictation.label = "Voice Dictation"; dictation.viewController = dictationController
            tabs.addTabViewItem(dictation)
        }
        let security = NSTabViewItem(identifier: "security")
        security.label = "Security"
        security.view = makeSecurityView()
        tabs.addTabViewItem(security)
        let about = NSTabViewItem(identifier: "about")
        about.label = "About"
        about.view = makeAboutView()
        tabs.addTabViewItem(about)
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        let table = NSTableView()
        table.headerView = nil
        table.style = .sourceList
        table.backgroundColor = .clear
        table.rowHeight = 36
        table.allowsEmptySelection = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Settings categories")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("settingsCategory"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        sidebarTable = table
        let sidebarScroll = NSScrollView()
        sidebarScroll.drawsBackground = false
        sidebarScroll.documentView = table
        sidebar.addSubview(sidebarScroll)
        let divider = NSBox()
        divider.boxType = .separator
        let root = window.contentView!
        for child in [sidebar, divider, tabs] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 200),
            sidebarScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            sidebarScroll.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 16),
            sidebarScroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -16),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            tabs.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: root.topAnchor),
            tabs.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.window = window
    }

    private func makeAboutView() -> NSView {
        let view = NSView()
        let icon = NSImageView(image: NSApplication.shared.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let title = NSTextField(labelWithString: "Astation")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let version = Bundle.main.object(forInfoDictionaryKey: "AstationBuildVersion") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "Development"
        let timestamp = Bundle.main.object(forInfoDictionaryKey: "AstationBuildTimestamp") as? String
            ?? "Unavailable in this build"
        let rows = [("Version", version), ("Build timestamp", timestamp)].map { entry -> [NSView] in
            let label = NSTextField(labelWithString: entry.0)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            let value = NSTextField(wrappingLabelWithString: entry.1)
            value.font = .systemFont(ofSize: 12)
            value.isSelectable = true
            value.toolTip = entry.1
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            value.setContentCompressionResistancePriority(.required, for: .vertical)
            return [label, value]
        }
        let buildInfo = NSGridView(views: rows)
        buildInfo.columnSpacing = 16
        buildInfo.rowSpacing = 8
        buildInfo.rowAlignment = .firstBaseline
        buildInfo.column(at: 0).width = 105
        buildInfo.column(at: 0).xPlacement = .trailing
        buildInfo.column(at: 1).xPlacement = .fill
        let stack = NSStackView(views: [icon, title, buildInfo])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16
        view.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let preferredInfoWidth = buildInfo.widthAnchor.constraint(equalToConstant: 410)
        preferredInfoWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),
            preferredInfoWidth,
            buildInfo.widthAnchor.constraint(lessThanOrEqualToConstant: 410),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 48)
        ])
        return view
    }

    func showAccount() {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: "account")
        sidebarTable?.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    }

    func makeAccountView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let document = FlippedSettingsView()
        let content = accountController.view
        document.addSubview(content); scroll.documentView = document
        for view in [document, content] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
        ])
        return scroll
    }

    func makeGeneralView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let document = FlippedSettingsView()
        let content = NSStackView()
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 16
        document.addSubview(content); scroll.documentView = document
        for view in [document, content] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
        ])
        content.addArrangedSubview(sectionTitle("Servers & Connections"))
        content.addArrangedSubview(wrappingInfo("Account services and Atem connections. Account server changes require sign-in again."))
        let settings = hubManager.portalSettings
        portalUrlField.stringValue = settings?.portalURL ?? ""
        let origin = Self.currentAstationRelayUrl
        #if DEBUG
        let environmentChoice = NSSegmentedControl(labels: ["Dev Servers", "Production Servers"],
            trackingMode: .selectOne, target: self, action: #selector(serverEnvironmentChanged))
        environmentChoice.setAccessibilityLabel("Server environment")
        environmentChoice.selectedSegment = AccountServerEnvironment.matching(portalURL: portalUrlField.stringValue, stationURL: origin)?.rawValue ?? -1
        environmentChoice.isEnabled = !["ASTATION_PORTAL_URL", "ASTATION_ACCOUNT_ISSUER", "ASTATION_PORTAL_RESOURCE", "ASTATION_ACCOUNT_CLIENT_ID", "ASTATION_RELAY_URL"]
            .contains { ProcessInfo.processInfo.environment[$0] != nil }
        if !environmentChoice.isEnabled { environmentChoice.toolTip = "Servers are set by environment overrides." }
        serverEnvironmentChoice = environmentChoice
        content.addArrangedSubview(environmentChoice)
        #else
        portalUrlField.isEditable = false
        portalUrlField.isSelectable = true
        portalUrlField.isBezeled = false
        portalUrlField.drawsBackground = false
        #endif
        let fields: [(String, String, NSTextField, String)] = [
            ("Portal URL", "Account and linked projects", portalUrlField, "ASTATION_PORTAL_URL")
        ]
        var rows = fields.map { title, hint, field, env -> [NSView] in
            field.setAccessibilityLabel(title)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if ProcessInfo.processInfo.environment[env] != nil {
                field.isEditable = false; field.toolTip = "Set by " + env
            }
            let description = NSTextField(wrappingLabelWithString: hint)
            description.font = .systemFont(ofSize: 11); description.textColor = .secondaryLabelColor
            let input = NSStackView(views: [field, description])
            input.orientation = .vertical; input.alignment = .leading; input.spacing = 4
            field.widthAnchor.constraint(equalTo: input.widthAnchor).isActive = true
            description.widthAnchor.constraint(equalTo: input.widthAnchor).isActive = true
            return [NSTextField(labelWithString: title), input]
        }
        #if DEBUG
        previewBuiltInStation = AccountServerEnvironment.allCases.first { $0.stationURL == origin }?.stationURL
            ?? AccountServerEnvironment.buildDefault.stationURL
        #endif
        stationChoice.removeAllItems()
        stationChoice.addItems(withTitles: ["Built-in (\(URL(string: previewBuiltInStation)!.host!))", "Custom Station"])
        stationChoice.selectItem(at: origin == previewBuiltInStation ? 0 : 1)
        stationChoice.setAccessibilityLabel("Station")
        stationChoice.target = self; stationChoice.action = #selector(stationSelectionChanged)
        stationUrlField = NSTextField(string: origin == previewBuiltInStation ? "" : origin)
        stationUrlField.placeholderString = "https://station.example"
        stationUrlField.setAccessibilityLabel("Custom Station URL")
        if !(ProcessInfo.processInfo.environment["ASTATION_RELAY_URL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stationChoice.isEnabled = false; stationChoice.toolTip = "Set by ASTATION_RELAY_URL"
            stationUrlField.isEditable = false; stationUrlField.toolTip = "Set by ASTATION_RELAY_URL"
        }
        stationSelectionHint.font = .systemFont(ofSize: 11); stationSelectionHint.textColor = .secondaryLabelColor
        let stationInput = NSStackView(views: [stationChoice, stationUrlField, stationSelectionHint])
        stationInput.orientation = .vertical; stationInput.alignment = .leading; stationInput.spacing = 4
        for field in [stationUrlField!, stationSelectionHint] {
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.widthAnchor.constraint(equalTo: stationInput.widthAnchor).isActive = true
        }
        rows.append([NSTextField(labelWithString: "Station"), stationInput])
        renderStationSelection()
        serverInfoLabel = NSTextField(wrappingLabelWithString: "")
        serverInfoLabel.font = .systemFont(ofSize: 11); serverInfoLabel.textColor = .secondaryLabelColor
        serverInfoLabel.isSelectable = true
        serverInfoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rows.append([NSTextField(labelWithString: "WebSocket"), serverInfoLabel])
        let grid = NSGridView(views: rows)
        grid.columnSpacing = 12; grid.rowSpacing = 10
        grid.yPlacement = .top
        grid.column(at: 0).width = 90; grid.column(at: 1).xPlacement = .fill
        content.addArrangedSubview(grid)
        grid.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        let save = NSButton(title: "Save Servers", target: self, action: #selector(saveAccountServers))
        save.bezelStyle = .rounded; content.addArrangedSubview(save)
        accountServerStatus.font = .systemFont(ofSize: 11); accountServerStatus.textColor = .secondaryLabelColor
        accountServerStatus.stringValue = "Environment overrides are read-only."
        content.addArrangedSubview(accountServerStatus)
        updateServerStatus()
        return scroll
    }

    @objc private func stationSelectionChanged(_ sender: NSPopUpButton) {
        #if DEBUG
        if sender.indexOfSelectedItem != 0 { serverEnvironmentChoice?.selectedSegment = -1 }
        #endif
        renderStationSelection()
    }

    #if DEBUG
    @objc private func serverEnvironmentChanged(_ sender: NSSegmentedControl) {
        guard sender.isEnabled, let environment = AccountServerEnvironment(rawValue: sender.selectedSegment) else { return }
        portalUrlField.stringValue = environment.portalURL
        previewBuiltInStation = environment.stationURL
        stationChoice.item(at: 0)?.title = "Built-in (\(URL(string: previewBuiltInStation)!.host!))"
        stationChoice.selectItem(at: 0)
        stationUrlField.stringValue = ""
        renderStationSelection()
        accountServerStatus.stringValue = "Server selection changed. Save Servers to apply."
        accountServerStatus.textColor = .secondaryLabelColor
    }
    #endif

    private func renderStationSelection() {
        let builtIn = stationChoice.indexOfSelectedItem == 0
        stationUrlField.isHidden = builtIn
        stationSelectionHint.stringValue = builtIn
            ? "Built-in relay. No server registration required."
            : "Register your server in Agora.Build. Connections stay on this Station."
    }

    @objc private func saveAccountServers(_ sender: NSButton) {
        do {
            let settings = try AccountServiceSettings(portalURL: portalUrlField.stringValue,
                issuer: AccountServiceSettings.issuerURL(forPortalURL: portalUrlField.stringValue),
                clientID: hubManager.portalSettings?.clientID ?? AccountServiceSettings.defaultClient,
                resource: AccountServiceSettings.resourceURL(forPortalURL: portalUrlField.stringValue))
            guard let relayURL = stationChoice.indexOfSelectedItem == 0 ? previewBuiltInStation
                    : StationRelayURL.validatedBase(stationUrlField.stringValue) else {
                accountServerStatus.stringValue = "Enter a valid custom Station URL."
                accountServerStatus.textColor = .systemRed
                return
            }
            sender.isEnabled = false
            let portalEditable = portalUrlField.isEditable, stationEnabled = stationChoice.isEnabled
            let customEditable = stationUrlField.isEditable
            portalUrlField.isEditable = false; stationChoice.isEnabled = false; stationUrlField.isEditable = false
            #if DEBUG
            let environmentEnabled = serverEnvironmentChoice?.isEnabled ?? false
            serverEnvironmentChoice?.isEnabled = false
            #endif
            Task { @MainActor in
                defer {
                    sender.isEnabled = true
                    portalUrlField.isEditable = portalEditable; stationChoice.isEnabled = stationEnabled
                    stationUrlField.isEditable = customEditable
                    #if DEBUG
                    serverEnvironmentChoice?.isEnabled = environmentEnabled
                    #endif
                }
                do {
                    try await hubManager.updateAccountServices(settings)
                    if let effective = hubManager.portalSettings {
                        portalUrlField.stringValue = effective.portalURL
                    }
                    if relayURL != SettingsWindowController.currentAstationRelayUrl {
                        if relayURL == Self.defaultStationURL {
                            UserDefaults.standard.removeObject(forKey: Self.astationRelayUrlKey)
                        } else {
                            UserDefaults.standard.set(relayURL, forKey: Self.astationRelayUrlKey)
                        }
                        NotificationCenter.default.post(name: .serverInfoChanged, object: nil)
                    }
                    let selected = Self.currentAstationRelayUrl
                    stationChoice.selectItem(at: selected == previewBuiltInStation ? 0 : 1)
                    if selected != previewBuiltInStation { stationUrlField.stringValue = selected }
                    renderStationSelection()
                    accountServerStatus.stringValue = hubManager.signedInAccount == nil
                        ? "Servers saved. Sign in to Agora.Build to continue." : "Servers saved."
                    accountServerStatus.textColor = .secondaryLabelColor
                } catch { accountServerStatus.stringValue = error.localizedDescription; accountServerStatus.textColor = .systemRed }
            }
        } catch {
            accountServerStatus.stringValue = "Enter valid HTTPS base URLs (HTTP is allowed only for local development)."
            accountServerStatus.textColor = .systemRed
        }
    }

    private func updateServerStatus() {
        guard serverInfoLabel != nil else { return }
        if AstationApp.relayOnlyTest {
            serverInfoLabel.stringValue = "Relay-only test instance"
            return
        }
        let localIP = getLocalNetworkIP() ?? "127.0.0.1"
        serverInfoLabel.stringValue = "Direct Atem connections\nLocal: ws://127.0.0.1:8080/ws\nLAN: ws://\(localIP):8080/ws\nVPN: ws://<vpn-ip>:8080/ws"
    }

    @objc private func networkChanged() {
        updateServerStatus()
        Log.info("Network changed - IP updated in settings UI")
    }

    // MARK: - Security

    private func makeSecurityView() -> NSView {
        let container = NSView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let document = FlippedSettingsView()
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        document.addSubview(content)
        scroll.documentView = document
        container.addSubview(scroll)
        for view in [scroll, document, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: document.leadingAnchor),
            content.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor),
            content.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 450)
        ])

        content.addArrangedSubview(sectionTitle("Relay Device Key"))
        content.addArrangedSubview(wrappingInfo(
            "This Mac uses its device key to verify with the relay. Repair is available only when the stored key cannot be used; it keeps your Astation ID, pairings, and account data."
        ))
        let keyStatus = NSTextField(wrappingLabelWithString: "")
        keyStatus.font = .systemFont(ofSize: 12, weight: .medium)
        keyStatus.translatesAutoresizingMaskIntoConstraints = false
        keyStatus.widthAnchor.constraint(equalToConstant: 410).isActive = true
        relayIdentityKeyStatusLabel = keyStatus
        content.addArrangedSubview(keyStatus)
        let keyActions = NSStackView()
        keyActions.orientation = .horizontal
        keyActions.spacing = 8
        let retryKey = NSButton(title: "Retry Key Access", target: self, action: #selector(retryRelayIdentityKey))
        let repairKey = NSButton(title: "Repair Device Key...", target: self, action: #selector(repairRelayIdentityKey))
        for button in [retryKey, repairKey] {
            button.bezelStyle = .rounded
            keyActions.addArrangedSubview(button)
        }
        relayIdentityKeyRetryButton = retryKey
        relayIdentityKeyRepairButton = repairKey
        content.addArrangedSubview(keyActions)
        let resetTrust = NSButton(title: "Recover Relay Trust...", target: self,
                                  action: #selector(resetRelayIdentityTrust))
        resetTrust.bezelStyle = .rounded
        relayIdentityTrustResetButton = resetTrust
        content.addArrangedSubview(resetTrust)
        let reconnectKey = NSButton(title: "Complete Relay Reset...", target: self,
                                    action: #selector(reconnectAfterRelayIdentityKeyRepair))
        reconnectKey.bezelStyle = .rounded
        relayIdentityKeyReconnectButton = reconnectKey
        content.addArrangedSubview(reconnectKey)
        content.addArrangedSubview(separator())

        content.addArrangedSubview(sectionTitle("End-to-End Encryption"))
        content.addArrangedSubview(wrappingInfo(
            "Encrypt memory, skill files, and vault content before it reaches the relay. Only this Mac, paired Atems, and your separate encryption recovery key can unlock it."
        ))
        let encryptionStatus = NSTextField(wrappingLabelWithString: "Loading encryption state…")
        encryptionStatus.font = .systemFont(ofSize: 12, weight: .medium)
        encryptionStatus.translatesAutoresizingMaskIntoConstraints = false
        encryptionStatus.widthAnchor.constraint(equalToConstant: 410).isActive = true
        content.addArrangedSubview(encryptionStatus)
        encryptionStatusLabel = encryptionStatus

        let encryptionActions = NSStackView()
        encryptionActions.orientation = .horizontal
        encryptionActions.spacing = 8
        let turnOn = NSButton(title: "Turn On…", target: self, action: #selector(turnOnEncryption))
        let rotate = NSButton(title: "Rotate Key…", target: self, action: #selector(rotateEncryptionKey))
        let show = NSButton(title: "Show Recovery Key…", target: self, action: #selector(showEncryptionRecoveryKey))
        // An account never leaves On (Atem #130), so there is no Turn Off.
        for button in [turnOn, rotate, show] {
            button.bezelStyle = .rounded
            encryptionActions.addArrangedSubview(button)
        }
        encryptionOnButton = turnOn
        encryptionRotateButton = rotate
        encryptionShowButton = show
        content.addArrangedSubview(encryptionActions)

        let restoreEncryption = NSButton(
            title: "Restore Encryption Key…",
            target: self,
            action: #selector(restoreEncryptionKey)
        )
        restoreEncryption.bezelStyle = .rounded
        content.addArrangedSubview(restoreEncryption)
        content.addArrangedSubview(separator())

        let accountTitle = sectionTitle("Astations on Your Agora.Build Account")
        content.addArrangedSubview(accountTitle)
        content.addArrangedSubview(wrappingInfo(
            "Each Mac keeps separate data until you choose Merge. An online Mac must approve; a lost or offline Mac requires a fresh Agora.Build sign-in and a notified 24-hour wait."
        ))
        let accountStack = NSStackView()
        accountStack.orientation = .vertical
        accountStack.alignment = .leading
        accountStack.spacing = 8
        accountStack.translatesAutoresizingMaskIntoConstraints = false
        accountStack.widthAnchor.constraint(equalToConstant: 410).isActive = true
        content.addArrangedSubview(accountStack)
        relayAccountStack = accountStack

        let accountActions = NSStackView()
        accountActions.orientation = .horizontal
        accountActions.spacing = 8
        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refreshRelayAccount))
        refresh.bezelStyle = .rounded
        let leave = NSButton(title: "Leave Shared Group…", target: self, action: #selector(leaveRelayGroup))
        leave.bezelStyle = .rounded
        leaveGroupButton = leave
        accountActions.addArrangedSubview(refresh)
        accountActions.addArrangedSubview(leave)
        content.addArrangedSubview(accountActions)

        let accountStatus = NSTextField(wrappingLabelWithString: "")
        accountStatus.font = .systemFont(ofSize: 11)
        accountStatus.textColor = .secondaryLabelColor
        accountStatus.translatesAutoresizingMaskIntoConstraints = false
        accountStatus.widthAnchor.constraint(equalToConstant: 410).isActive = true
        relayAccountStatusLabel = accountStatus
        content.addArrangedSubview(accountStatus)
        content.addArrangedSubview(separator())

        content.addArrangedSubview(sectionTitle("Trusted Phones and Tablets"))
        content.addArrangedSubview(wrappingInfo(
            "Scan a private setup code from this Mac, compare it on your phone, then approve the device's permissions."
        ))
        let addDevice = NSButton(title: "Add Phone or Tablet...", target: self, action: #selector(showDeviceEnrollment))
        addDevice.bezelStyle = .rounded
        content.addArrangedSubview(addDevice)
        let managerRequests = NSButton(title: "Review Manager Requests...", target: self, action: #selector(showManagerRequests))
        managerRequests.bezelStyle = .rounded
        content.addArrangedSubview(managerRequests)
        let managerOffer = NSButton(title: "Offer Manager Access...", target: self, action: #selector(showManagerOffer))
        managerOffer.bezelStyle = .rounded
        content.addArrangedSubview(managerOffer)
        let removeDevice = NSButton(title: "Remove a Device...", target: self, action: #selector(removeTrustedDevice))
        removeDevice.bezelStyle = .rounded
        removeDeviceButton = removeDevice
        content.addArrangedSubview(removeDevice)
        let deviceStatus = NSTextField(wrappingLabelWithString: "")
        deviceStatus.font = .systemFont(ofSize: 11)
        deviceStatus.textColor = .secondaryLabelColor
        deviceStatus.translatesAutoresizingMaskIntoConstraints = false
        deviceStatus.widthAnchor.constraint(equalToConstant: 410).isActive = true
        trustedDeviceStatusLabel = deviceStatus
        content.addArrangedSubview(deviceStatus)
        content.addArrangedSubview(separator())

        content.addArrangedSubview(sectionTitle("Host Sending Access"))
        content.addArrangedSubview(wrappingInfo("Review which Atem hosts can send agent work to each other, and revoke or readmit a sender."))
        let hostAccess = NSButton(title: "Manage Host Senders...", target: self, action: #selector(showHostSenderAccess))
        hostAccess.bezelStyle = .rounded
        content.addArrangedSubview(hostAccess)
        let controlActivity = NSButton(title: "Review Control Activity...", target: self, action: #selector(showControlActivity))
        controlActivity.bezelStyle = .rounded
        content.addArrangedSubview(controlActivity)
        let finishHostRemoval = NSButton(title: "", target: self, action: #selector(finishHostRemoval))
        finishHostRemoval.bezelStyle = .rounded
        finishHostRemoval.isHidden = true
        finishHostRemovalButton = finishHostRemoval
        content.addArrangedSubview(finishHostRemoval)
        content.addArrangedSubview(separator())

        content.addArrangedSubview(sectionTitle("Account Recovery"))
        content.addArrangedSubview(wrappingInfo(
            "Set up this Mac's signed device list before approving integrations. Save the Recovery Kit somewhere off this Mac so you can restore encrypted data if trusted devices are lost."
        ))
        let idLabel = NSTextField(labelWithString: "Astation ID: \(RecoveryKit.masked(AstationIdentity.shared.id))")
        idLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        content.addArrangedSubview(idLabel)
        let showButton = NSButton(title: "Set Up Account Security…", target: self, action: #selector(showRecoveryKit))
        recoverySetupButton = showButton
        showButton.bezelStyle = .rounded
        content.addArrangedSubview(showButton)
        content.addArrangedSubview(separator())

        content.addArrangedSubview(sectionTitle("Restore on a New Mac"))
        content.addArrangedSubview(wrappingInfo(
            "Sign in to the same account and import your Recovery Kit v2. A reachable trusted Atem confirms the current device list. Your replacement device then needs manager approval or the recovery waiting period."
        ))
        let restoreButton = NSButton(title: "Restore Account…", target: self, action: #selector(restoreAccount))
        restoreButton.bezelStyle = .rounded
        content.addArrangedSubview(restoreButton)
        let status = NSTextField(wrappingLabelWithString: "")
        status.font = NSFont.systemFont(ofSize: 11)
        status.translatesAutoresizingMaskIntoConstraints = false
        status.widthAnchor.constraint(equalToConstant: 410).isActive = true
        content.addArrangedSubview(status)
        recoveryStatusLabel = status

        renderRelayIdentityKeyState()
        renderRelayAccountState()
        MainActor.assumeIsolated { renderRecoverySetup(); renderTrustedDeviceRemoval(); renderHostRemoval() }
        hubManager.requestRelayAccountState()
        renderEncryptionState()
        hubManager.requestRelayEncryptionState()
        return container
    }

    @objc private func relayIdentityKeyChanged() {
        relayIdentityKeyActionMessage = nil
        renderRelayIdentityKeyState()
    }

    private func renderRelayIdentityKeyState() {
        relayIdentityKeyStatusLabel?.stringValue = relayIdentityKeyActionMessage ?? hubManager.relayIdentityStatusMessage
            ?? (hubManager.identityRelayVerified ? "This Mac's relay device key is verified." : "Waiting for relay verification.")
        let busy = relayIdentityKeyAuthorizationPending || hubManager.relayIdentityKeyIsBusy
        relayIdentityKeyRetryButton?.isEnabled = !busy
        relayIdentityKeyRepairButton?.isEnabled = !busy && hubManager.relayIdentityKeyCanRepair
        relayIdentityTrustResetButton?.isHidden = !hubManager.relayIdentityKeyCanResetRelayTrust
        relayIdentityTrustResetButton?.isEnabled = !busy && hubManager.relayIdentityKeyCanResetRelayTrust
        relayIdentityKeyReconnectButton?.isHidden = !hubManager.relayIdentityKeyRepairPending
        relayIdentityKeyReconnectButton?.isEnabled = !busy && hubManager.relayIdentityKeyCanReconnectAfterRepair
    }

    @objc private func retryRelayIdentityKey() { hubManager.retryRelayIdentityKey() }

    @objc private func repairRelayIdentityKey() {
        requestRelayDeviceKeyRecovery(replaceKey: true)
    }

    @objc private func resetRelayIdentityTrust() {
        requestRelayDeviceKeyRecovery(replaceKey: false)
    }

    private func requestRelayDeviceKeyRecovery(replaceKey: Bool) {
        let record = RelayIdentityKeyRepairRecord(astationId: AstationIdentity.shared.id, relayURL: hubManager.stationRelayUrl)
        relayIdentityKeyAuthorizationPending = true
        renderRelayIdentityKeyState()
        RelayIdentityKeyRepairAction.request(
            authenticate: {
                DeviceOwnerAuth.authenticate(reason: replaceKey ? "repair this Mac's relay device key" : "prepare relay device key recovery", completion: $0)
            },
            canRepair: { [weak self] in
                guard let self else { return false }
                return (replaceKey ? self.hubManager.relayIdentityKeyCanRepair : self.hubManager.relayIdentityKeyCanResetRelayTrust)
                    && AstationIdentity.shared.id == record.astationId
                    && self.hubManager.stationRelayUrl == record.relayURL
            },
            confirm: { [weak self] in
                guard self != nil else { return false }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = replaceKey ? "Repair this Mac's relay device key?" : "Recover relay trust for this Mac?"
                alert.informativeText = replaceKey
                    ? "This replaces the unusable device key and pauses relay connections. Your Astation ID, paired Atems, and account data stay the same. You will need administrator access to the relay to reset its trust before reconnecting."
                    : "The relay trusts a different key for this Astation ID. Your current key will be kept and relay connections will pause. Confirm that this ID belongs to you, then ask the relay administrator to reset its trust before reconnecting."
                let (box, _) = Self.textBox("Relay: \(record.relayURL)\n\n\(record.resetCommand)", editable: false)
                alert.accessoryView = box
                alert.addButton(withTitle: replaceKey ? "Repair Key" : "Prepare Recovery")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            },
            repair: { [weak self] in
                guard let self else { return }
                self.relayIdentityKeyAuthorizationPending = false
                let finished: (RelayIdentityKeyError?) -> Void = { [weak self] failure in
                    guard let self else { return }
                    self.renderRelayIdentityKeyState()
                    if failure == nil { self.showRelayResetInstructions(record: record, reconnect: false) }
                }
                if replaceKey { self.hubManager.repairRelayIdentityKey(completion: finished) }
                else { finished(self.hubManager.prepareRelayIdentityTrustReset()) }
            },
            cancelled: { [weak self] reason in
                guard let self else { return }
                self.relayIdentityKeyAuthorizationPending = false
                if case .notAuthenticated = reason {
                    self.relayIdentityKeyActionMessage = "Not authenticated, so the device key was not changed."
                } else if case .unavailable = reason {
                    self.relayIdentityKeyActionMessage = "The device key or relay changed. Nothing was replaced; retry key access."
                }
                self.renderRelayIdentityKeyState()
            }
        )
    }

    @objc private func reconnectAfterRelayIdentityKeyRepair() {
        let record = RelayIdentityKeyRepairRecord(astationId: AstationIdentity.shared.id, relayURL: hubManager.stationRelayUrl)
        showRelayResetInstructions(record: record, reconnect: true)
    }

    private func showRelayResetInstructions(record: RelayIdentityKeyRepairRecord, reconnect: Bool) {
        let alert = NSAlert()
        alert.messageText = "Complete the Relay Trust Reset"
        alert.informativeText = "On \(record.relayURL), ask the relay administrator to run this command. Then use Complete Relay Reset to reconnect this Mac promptly. Astation keeps relay connections paused until you choose to reconnect."
        let (box, _) = Self.textBox(record.resetCommand, editable: false)
        alert.accessoryView = box
        alert.addButton(withTitle: reconnect ? "Reset Is Done - Reconnect" : "Copy Reset Command")
        alert.addButton(withTitle: reconnect ? "Cancel" : "Done")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if reconnect {
            guard AstationIdentity.shared.id == record.astationId,
                  hubManager.stationRelayUrl == record.relayURL else { return }
            hubManager.reconnectAfterRelayIdentityKeyRepair()
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(record.resetCommand, forType: .string)
        }
    }

    private func sectionTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.boldSystemFont(ofSize: 14)
        return label
    }

    private func wrappingInfo(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: 410).isActive = true
        return label
    }

    private func separator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.widthAnchor.constraint(equalToConstant: 410).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return separator
    }

    @objc private func relayEncryptionChanged() {
        DispatchQueue.main.async { [weak self] in self?.renderEncryptionState() }
    }

    private func renderEncryptionState() {
        guard let label = encryptionStatusLabel else { return }
        guard let state = hubManager.relayEncryptionState else {
            label.stringValue = hubManager.relayEncryptionStatusMessage ?? "Encryption state unavailable."
            encryptionOnButton?.isEnabled = false
            encryptionRotateButton?.isEnabled = false
            encryptionShowButton?.isEnabled = false
            return
        }
        let remaining = "\(state.plaintextFields) plaintext, \(state.ciphertextFields) encrypted, \(state.obsoleteFields) obsolete fields"
        switch state.mode {
        case "off": label.stringValue = "Off — stored data is readable by the relay."
        case "enabling": label.stringValue = "Turning on — \(remaining). Run an updated, unlocked Atem command to migrate data."
        case "on":
            let date = state.enabledAt.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted() } ?? "unknown date"
            label.stringValue = "On since \(date) — key \(state.kid ?? "unknown")."
        case "disabling": label.stringValue = "Turning off — \(remaining). Run an updated, unlocked Atem command to migrate data."
        case "unavailable": label.stringValue = "Encryption state unavailable. This Mac has no approved state for this account. Verify an Atem device before changing encryption."
        default: label.stringValue = "Unknown encryption state."
        }
        if let message = hubManager.relayEncryptionStatusMessage { label.stringValue += "\n\(message)" }
        encryptionOnButton?.isEnabled = state.mode == "off"
        encryptionRotateButton?.isEnabled = state.mode == "on"
        encryptionShowButton?.isEnabled = ["enabling", "on", "disabling"].contains(state.mode)
    }

    @objc private func turnOnEncryption() {
        beginEncryptionKeyChange(
            reason: "turn on end-to-end encryption",
            actionTitle: "Turn On",
            reuseExisting: true
        )
    }

    @objc private func rotateEncryptionKey() {
        beginEncryptionKeyChange(
            reason: "rotate your encryption key",
            actionTitle: "Rotate Key",
            reuseExisting: false
        )
    }

    private func beginEncryptionKeyChange(
        reason: String,
        actionTitle: String,
        reuseExisting: Bool
    ) {
        DeviceOwnerAuth.authenticate(reason: reason) { [weak self] ok in
            guard let self, ok else { return }
            do {
                let (key, recovery) = try self.hubManager.prepareEncryptionKeyForCurrentAccount(
                    reuseExisting: reuseExisting
                )
                self.pendingEncryptionKey = key
                self.pendingEncryptionKid = key.kid
                self.pendingEncryptionRecoveryKey = recovery
                self.showEncryptionRecoveryConfirmation(actionTitle: actionTitle)
            } catch {
                self.hubManager.relayEncryptionStatusMessage = error.localizedDescription
                self.renderEncryptionState()
            }
        }
    }

    private func showEncryptionRecoveryConfirmation(actionTitle: String) {
        guard let recovery = pendingEncryptionRecoveryKey,
              let key = pendingEncryptionKey else { return }
        let alert = Self.encryptionRecoveryConfirmationAlert(recovery: recovery, actionTitle: actionTitle, target: self)
        pendingEncryptionAlert = alert

        let response = alert.runModal()
        pendingEncryptionAlert = nil
        if response == .alertFirstButtonReturn {
            hubManager.relayEncryptionStatusMessage = "Saving the encrypted recovery backup..."
            Task { @MainActor in
                do {
                    try await hubManager.installEncryptionKey(key)
                    hubManager.setRelayEncryption(mode: "enabling", kid: key.kid)
                } catch {
                    hubManager.relayEncryptionStatusMessage = error.localizedDescription
                }
                renderEncryptionState()
            }
        }
        pendingEncryptionRecoveryKey = nil
        pendingEncryptionKid = nil
        pendingEncryptionKey = nil
        renderEncryptionState()
    }

    static func encryptionRecoveryConfirmationAlert(recovery: String, actionTitle: String, target: AnyObject?) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Save Your Encryption Recovery Key"
        alert.informativeText = "If you lose this Mac and every paired Atem, nobody — including the server operator — can recover your encrypted data without this separate key."
        alert.alertStyle = .warning
        alert.addButton(withTitle: actionTitle)
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].isEnabled = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let keyLabel = NSTextField(wrappingLabelWithString: recovery)
        keyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        keyLabel.isSelectable = true
        keyLabel.preferredMaxLayoutWidth = 430
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.widthAnchor.constraint(equalToConstant: 430).isActive = true
        stack.addArrangedSubview(keyLabel)
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.addArrangedSubview(NSButton(title: "Copy", target: target, action: #selector(copyPendingEncryptionRecoveryKey)))
        actions.addArrangedSubview(NSButton(title: "Save to File…", target: target, action: #selector(savePendingEncryptionRecoveryKey)))
        stack.addArrangedSubview(actions)
        let saved = NSButton(
            checkboxWithTitle: "I've saved my encryption recovery key somewhere safe",
            target: target,
            action: #selector(encryptionRecoveryConfirmationChanged(_:))
        )
        stack.addArrangedSubview(saved)
        // NSAlert sizes its accessory from the frame, not its Auto Layout constraints.
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        return alert
    }

    @objc private func encryptionRecoveryConfirmationChanged(_ sender: NSButton) {
        pendingEncryptionAlert?.buttons.first?.isEnabled = sender.state == .on
    }

    @objc private func copyPendingEncryptionRecoveryKey() {
        guard let value = pendingEncryptionRecoveryKey else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func savePendingEncryptionRecoveryKey() {
        guard let value = pendingEncryptionRecoveryKey else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Astation Encryption Recovery Key.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try RecoveryKit.save(value, to: url)
        } catch {
            hubManager.relayEncryptionStatusMessage = "Couldn't save the encryption key: \(error.localizedDescription)"
        }
    }

    @objc private func showEncryptionRecoveryKey() {
        DeviceOwnerAuth.authenticate(reason: "show your encryption recovery key") { [weak self] ok in
            guard let self, ok else { return }
            do {
                let recovery = try self.hubManager.encryptionRecoveryKey()
                self.pendingEncryptionRecoveryKey = recovery
                let alert = NSAlert()
                alert.messageText = "Encryption Recovery Key"
                alert.informativeText = recovery
                alert.addButton(withTitle: "Copy")
                alert.addButton(withTitle: "Done")
                if alert.runModal() == .alertFirstButtonReturn {
                    self.copyPendingEncryptionRecoveryKey()
                }
                self.pendingEncryptionRecoveryKey = nil
            } catch {
                self.hubManager.relayEncryptionStatusMessage = error.localizedDescription
                self.renderEncryptionState()
            }
        }
    }

    @objc private func restoreEncryptionKey() {
        DeviceOwnerAuth.authenticate(reason: "restore your encryption key") { [weak self] ok in
            guard let self, ok else { return }
            let alert = NSAlert()
            alert.messageText = "Restore Encryption Key"
            alert.informativeText = "Paste the separate AEK1 encryption recovery key. This is not the Astation Account Recovery Kit."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 430, height: 48))
            field.placeholderString = "AEK1-…"
            alert.accessoryView = field
            alert.addButton(withTitle: "Restore")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let text = field.stringValue
            self.hubManager.relayEncryptionStatusMessage = "Saving the encrypted recovery backup..."
            Task { @MainActor in
                do {
                    try await self.hubManager.restoreEncryptionKey(text)
                    self.hubManager.relayEncryptionStatusMessage =
                        self.hubManager.relayEncryptionState?.mode == "off"
                        ? "Encryption key restored; turning encryption on."
                        : "Encryption key restored."
                } catch {
                    self.hubManager.relayEncryptionStatusMessage = error.localizedDescription
                }
                self.renderEncryptionState()
            }
            self.renderEncryptionState()
        }
    }

    @objc private func relayAccountChanged() {
        DispatchQueue.main.async { [weak self] in self?.renderRelayAccountState() }
    }

    @objc private func refreshRelayAccount() {
        Task { @MainActor in
            do {
                try await hubManager.prepareAccountSecurityAccess()
                hubManager.requestRelayAccountState()
            } catch { setRecoveryStatus(error.localizedDescription, isError: true) }
        }
    }

    private func renderRelayAccountState() {
        guard let stack = relayAccountStack else { return }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let currentId = AstationIdentity.shared.id
        let devices = hubManager.relayAccountDevices
        guard !devices.isEmpty else {
            stack.addArrangedSubview(wrappingInfo(
                hubManager.accountAuth.configuration == nil
                    ? "Relay account access is not configured in this build. Device management and online recovery are unavailable."
                    : hubManager.signedInAccount == nil
                    ? "Sign in to Agora.Build in Account to register this Mac."
                    : "Waiting for the relay to register this Mac…"
            ))
            leaveGroupButton?.isEnabled = false
            relayAccountStatusLabel?.stringValue = hubManager.relayAccountStatusMessage ?? ""
            return
        }

        let current = devices.first { $0.astationId == currentId }
        leaveGroupButton?.isEnabled = current.map { $0.dataAccount != currentId } ?? false
        for device in devices {
            stack.addArrangedSubview(accountDeviceRow(device, current: device.astationId == currentId))
        }
        for request in hubManager.relayMergeRequests {
            stack.addArrangedSubview(mergeRequestRow(request))
        }
        relayAccountStatusLabel?.stringValue = hubManager.relayAccountStatusMessage ?? ""
    }

    private func accountDeviceRow(_ device: RelayAccountDevice, current: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 410).isActive = true

        let state = current ? "This Mac" : (device.online ? "Online" : "Last seen \(relativeTime(device.lastSeenAt))")
        let text = NSTextField(wrappingLabelWithString:
            "\(device.label)  ·  \(state)\n\(RecoveryKit.masked(device.astationId))  ·  \(device.dataAccount.hasPrefix("group-") ? "shared data" : "own data")")
        text.font = .systemFont(ofSize: 11)
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(text)

        if !current {
            let mine = hubManager.relayAccountDevices.first { $0.astationId == AstationIdentity.shared.id }
            if mine?.dataAccount != device.dataAccount {
                let merge = SettingsActionButton(title: "Merge…", target: self, action: #selector(mergeRelayAstation(_:)))
                merge.bezelStyle = .rounded
                merge.payload = device.astationId
                row.addArrangedSubview(merge)
            }
            if !device.online {
                let remove = SettingsActionButton(title: "Remove…", target: self, action: #selector(removeRelayAstation(_:)))
                remove.bezelStyle = .rounded
                remove.payload = device.astationId
                row.addArrangedSubview(remove)
            }
        }
        return row
    }

    private func mergeRequestRow(_ request: RelayMergeRequest) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 410).isActive = true
        let detail: String
        if let readyAt = request.readyAt {
            detail = "Delayed merge pending until \(Date(timeIntervalSince1970: TimeInterval(readyAt)).formatted(date: .abbreviated, time: .shortened))"
        } else {
            detail = "Waiting for approval on the other Mac"
        }
        let label = NSTextField(wrappingLabelWithString: detail)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        let cancel = SettingsActionButton(title: "Cancel", target: self, action: #selector(cancelRelayMerge(_:)))
        cancel.bezelStyle = .rounded
        cancel.payload = request.requestId
        row.addArrangedSubview(cancel)
        return row
    }

    private func relativeTime(_ seconds: Int64) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(seconds)), relativeTo: Date())
    }

    @objc private func mergeRelayAstation(_ sender: SettingsActionButton) {
        guard let id = sender.payload,
              let device = hubManager.relayAccountDevices.first(where: { $0.astationId == id }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Merge memories, skills and vaults?"
        alert.informativeText = device.online
            ? "\(device.label) will be asked to approve. After approval, both Macs use one shared data account."
            : "\(device.label) is offline. Continue with a fresh agora.build sign-in; all registered Macs are notified, and the merge waits 24 hours so any of them can cancel."
        alert.addButton(withTitle: device.online ? "Request Approval" : "Sign In and Start Wait")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if device.online {
            hubManager.requestRelayMerge(targetAstationId: id)
            return
        }
        Task { @MainActor in
            do {
                try await hubManager.accountAuth.signIn(fresh: true)
                guard let record = try await hubManager.accountAuth.current(),
                      record.session.authenticatedAt != nil else { throw AccountLoginError.freshProofUnavailable }
                hubManager.accountSessionChanged()
                hubManager.requestRelayMerge(
                    targetAstationId: id,
                    freshAccessToken: record.session.accessToken
                )
            } catch {
                relayAccountStatusLabel?.stringValue = error as? AccountLoginError == .freshProofUnavailable
                    ? "The account service didn't provide the sign-in proof an offline merge needs. Approve the merge on the other Mac instead."
                    : error.localizedDescription
                relayAccountStatusLabel?.textColor = .systemRed
            }
        }
    }

    @objc private func cancelRelayMerge(_ sender: SettingsActionButton) {
        guard let id = sender.payload else { return }
        hubManager.cancelRelayMerge(requestId: id)
    }

    @objc private func leaveRelayGroup() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Leave the shared data group?"
        alert.informativeText = "This Mac starts with an empty personal data account. The group's existing data stays with the other Macs."
        alert.addButton(withTitle: "Leave Group")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        hubManager.leaveRelayAccountGroup()
    }

    @objc private func removeRelayAstation(_ sender: SettingsActionButton) {
        guard let id = sender.payload,
              let device = hubManager.relayAccountDevices.first(where: { $0.astationId == id }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Remove \(device.label)?"
        alert.informativeText = "The relay revokes this Astation's device key and disconnects it. Its copy of already-downloaded data is not erased."
        alert.addButton(withTitle: "Remove Device")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        hubManager.removeRelayAstation(astationId: id)
    }

    private func setRecoveryStatus(_ message: String, isError: Bool) {
        recoveryStatusLabel?.stringValue = message
        recoveryStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    /// A monospaced text box for an alert's accessory view.
    private static func textBox(_ text: String, editable: Bool) -> (NSScrollView, NSTextView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 130))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = text
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        return (scroll, textView)
    }

    @MainActor private func renderRecoverySetup() {
        let complete = (try? hubManager.recoveryCoordinator().securitySetupComplete) == true
        recoverySetupButton?.title = complete ? "Show Recovery Kit…" : "Set Up Account Security…"
    }

    @MainActor @objc private func showDeviceEnrollment() {
        if deviceEnrollmentWindow == nil { deviceEnrollmentWindow = DeviceEnrollmentWindowController(hub: hubManager) }
        deviceEnrollmentWindow?.showWindow(nil)
    }

    @MainActor @objc private func showManagerRequests() {
        if managerAccessWindow == nil { managerAccessWindow = ManagerAccessWindowController(hub: hubManager) }
        managerAccessWindow?.showWindow(nil)
    }

    @MainActor @objc private func showManagerOffer() {
        if managerOfferWindow == nil { managerOfferWindow = ManagerOfferWindowController(hub: hubManager) }
        managerOfferWindow?.showWindow(nil)
    }

    private func setTrustedDeviceStatus(_ message: String, isError: Bool) {
        trustedDeviceStatusLabel?.stringValue = message
        trustedDeviceStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    /// A removal whose answer was lost waits to be finished before anything else changes the list.
    @MainActor private func renderTrustedDeviceRemoval() {
        let pending = try? hubManager.recoveryCoordinator().pendingDeviceRemoval()
        removeDeviceButton?.title = pending.map { "Finish Removing \($0)..." } ?? "Remove a Device..."
        if let pending, trustedDeviceStatusLabel?.stringValue.isEmpty == true {
            setTrustedDeviceStatus("Removing \(pending) was approved, but the Station's answer didn't arrive. Finish it "
                + "before pairing hosts or changing integrations.", isError: false)
        }
    }

    /// Removes a lost or stolen phone, tablet or other desktop from the signed device list.
    @MainActor @objc private func removeTrustedDevice() {
        removeDeviceButton?.isEnabled = false
        setTrustedDeviceStatus("Loading this account's trusted devices...", isError: false)
        let pending = try? hubManager.recoveryCoordinator().pendingDeviceRemoval()
        Task { @MainActor in
            defer { removeDeviceButton?.isEnabled = true; renderTrustedDeviceRemoval() }
            do {
                try await hubManager.prepareAccountSecurityAccess()
                let epoch = hubManager.integrationAccountGeneration, origin = hubManager.stationRelayUrl
                let current = { [weak self] in
                    self?.hubManager.integrationAccountGeneration == epoch && self?.hubManager.stationRelayUrl == origin
                }
                let coordinator = try hubManager.recoveryCoordinator()
                let listed = try await coordinator.removableDevices(current: current)
                guard current() else { throw AccountLoginError.changed }
                var note = ""
                if let finished = listed.finished {
                    note = finished.removed
                        ? "Removed \(finished.device). It can no longer reach this account's agents or approve changes."
                        : "The earlier removal of \(finished.device) didn't take effect, so it's still trusted."
                    if let unavailable = listed.unavailable {
                        setTrustedDeviceStatus(note + " " + unavailable.localizedDescription, isError: true)
                        return
                    }
                    guard !finished.removed else { setTrustedDeviceStatus(note, isError: false); return }
                }
                guard !listed.devices.isEmpty else {
                    setTrustedDeviceStatus("There are no other trusted devices. This Mac can't remove itself.", isError: false)
                    return
                }
                guard let device = Self.chooseDeviceToRemove(listed.devices) else {
                    setTrustedDeviceStatus(note, isError: !note.isEmpty)
                    return
                }
                setTrustedDeviceStatus("Removing \(device)...", isError: false)
                try await coordinator.removeTrustedDevice(device, current: current) {
                    guard current() else { throw AccountLoginError.changed }
                    let authenticated = await withCheckedContinuation { continuation in
                        DeviceOwnerAuth.authenticate(reason: "remove \(device) from your trusted devices") {
                            continuation.resume(returning: $0)
                        }
                    }
                    guard authenticated, current() else { throw RemoteRecoveryError.confirmationRequired }
                }
                guard current() else { return }
                setTrustedDeviceStatus("Removed \(device). It can no longer reach this account's agents or approve changes.",
                    isError: false)
            } catch {
                // A pending removal answered without taking effect is set aside, so the next try starts over.
                if let pending, error as? RemoteRecoveryError == .requiresReview,
                   (try? hubManager.recoveryCoordinator().pendingDeviceRemoval()) == nil {
                    setTrustedDeviceStatus("The earlier removal of \(pending) didn't take effect, so it's still trusted. "
                        + "Click Remove a Device... to remove it again.", isError: true)
                } else { setTrustedDeviceStatus(error.localizedDescription, isError: true) }
            }
        }
    }

    /// The owner's explicit choice; nil when cancelled.
    private static func chooseDeviceToRemove(_ devices: [RemotePhoneTrustedDevice]) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Remove a trusted device?"
        alert.informativeText = "Choose a lost or stolen device. It loses access to this account's agents, approvals and "
            + "device list at once; hosts refuse it as soon as they see the updated list. To use it again, it must be set up "
            + "as a new device."
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 380, height: 26), pullsDown: false)
        for device in devices {
            menu.addItem(withTitle: device.device + " (" + device.roles.joined(separator: ", ") + ")")
        }
        alert.accessoryView = menu
        alert.addButton(withTitle: "Remove Device")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, devices.indices.contains(menu.indexOfSelectedItem) else { return nil }
        return devices[menu.indexOfSelectedItem].device
    }

    /// Shown only while a Deny and Revoke removal waits; it blocks other list changes until retried or cancelled.
    @MainActor private func renderHostRemoval() {
        let pending = try? hubManager.recoveryCoordinator().pendingHostRemoval()
        finishHostRemovalButton?.title = pending.map { "Finish Removing \($0.hostID)..." } ?? ""
        finishHostRemovalButton?.isHidden = pending == nil
    }

    @MainActor @objc private func finishHostRemoval() {
        hubManager.offerPendingHostRemoval()
        renderHostRemoval()
    }

    @MainActor @objc private func showHostSenderAccess() {
        if hostSenderAccessWindow == nil {
            let window = HostSenderAccessWindowController(hub: hubManager)
            window.openIntegration = { [weak self] id in self?.showIntegration(id) }
            hostSenderAccessWindow = window
        }
        hostSenderAccessWindow?.showWindow(nil)
    }

    @MainActor @objc private func showControlActivity() {
        if controlActivityWindow == nil { controlActivityWindow = ControlActivityWindowController(hub: hubManager) }
        controlActivityWindow?.showWindow(nil)
    }

    @objc private func showRecoveryKit() {
        recoverySetupButton?.isEnabled = false
        setRecoveryStatus("Checking this Mac's access to the selected Station...", isError: false)
        Task { @MainActor in
            defer { recoverySetupButton?.isEnabled = true; renderRecoverySetup() }
            do {
                try await hubManager.prepareAccountSecurityAccess()
                let epoch = hubManager.integrationAccountGeneration, origin = hubManager.stationRelayUrl
                let coordinator = try hubManager.recoveryCoordinator()
                let complete = try coordinator.securitySetupComplete
                let authenticated = await withCheckedContinuation { continuation in
                    DeviceOwnerAuth.authenticate(reason: complete ? "show your Astation recovery kit" : "set up account security") {
                        continuation.resume(returning: $0)
                    }
                }
                guard epoch == hubManager.integrationAccountGeneration, origin == hubManager.stationRelayUrl else {
                    throw AccountLoginError.changed
                }
                guard authenticated else { throw RemoteRecoveryError.confirmationRequired }
                setRecoveryStatus("Preparing your Recovery Kit and encrypted key backup...", isError: false)
                let kit = try await coordinator.exportedKit()
                guard epoch == hubManager.integrationAccountGeneration, origin == hubManager.stationRelayUrl else {
                    throw AccountLoginError.changed
                }
                if complete { presentRecoveryKit(kit.text()) }
                else { setRecoveryStatus("Account security is set up and your Recovery Kit is saved. Return to Integrations and load requests.", isError: false) }
            } catch { setRecoveryStatus(error.localizedDescription, isError: true) }
        }
    }

    private func presentRecoveryKit(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Astation Recovery Kit"
        alert.informativeText = "Save this somewhere off this Mac, such as a password manager. You need it to get your memories, skills and vaults back if this Mac is lost."
        alert.accessoryView = Self.textBox(text, editable: false).0
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Save to File…")
        alert.addButton(withTitle: "Done")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self.setRecoveryStatus("Recovery kit copied to the clipboard.", isError: false)
        case .alertSecondButtonReturn:
            self.saveRecoveryKit(text)
        default:
            break
        }
    }

    private func saveRecoveryKit(_ text: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Astation Recovery Kit.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try RecoveryKit.save(text, to: url)
            setRecoveryStatus("Saved to \(url.path).", isError: false)
        } catch {
            setRecoveryStatus("Couldn't save the recovery kit: \(error.localizedDescription)", isError: true)
        }
    }

    @objc private func restoreAccount() {
        DeviceOwnerAuth.authenticate(reason: "restore an Astation account") { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.setRecoveryStatus("Not authenticated, so nothing was restored.", isError: true)
                return
            }
            let input = NSAlert()
            input.messageText = "Restore Account"
            input.informativeText = "Paste your complete Recovery Kit v2."
            let (box, textView) = Self.textBox("", editable: true)
            input.accessoryView = box
            input.addButton(withTitle: "Continue")
            input.addButton(withTitle: "Cancel")
            input.window.initialFirstResponder = textView
            guard input.runModal() == .alertFirstButtonReturn else { return }

            let recovery: RemoteRecoveryKit
            do { recovery = try RemoteRecoveryKit(text: textView.string) }
            catch {
                self.setRecoveryStatus(error.localizedDescription, isError: true)
                return
            }
            self.setRecoveryStatus("Checking the signed device list and contacting a trusted Atem host...", isError: false)
            Task { @MainActor in
                do {
                    // An imported URL is a hint, never authority to receive our account token.
                    let coordinator = try self.hubManager.recoveryCoordinator(account: recovery.accountID)
                    self.setRecoveryStatus(try await coordinator.restoreAccount(kit: recovery), isError: false)
                } catch { self.setRecoveryStatus(error.localizedDescription, isError: true) }
            }
        }
    }

    // MARK: - Helper Methods

    /// Get the local network IP address (e.g., 192.168.1.5) for LAN connections.
    private func getLocalNetworkIP() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return nil
        }

        defer { freeifaddrs(ifaddr) }

        for ifptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ifptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family

            // Check for IPv4
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)

                // Look for en0 (WiFi) or en1 (Ethernet) - skip loopback
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        socklen_t(0),
                        NI_NUMERICHOST
                    )
                    address = String(cString: hostname)
                    break
                }
            }
        }

        return address
    }

    // MARK: - NSWindowDelegate

    static func audioTabItems(recording: AudioRecordingViewController, transcription: TranscriptionViewController) -> [NSTabViewItem] {
        let audio = NSTabViewItem(identifier: "recording")
        audio.label = "Audio & Recording"
        audio.viewController = recording
        let captions = NSTabViewItem(identifier: "transcription")
        captions.label = "Live Transcription"
        captions.viewController = transcription
        return [audio, captions]
    }

    func showRecording() {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: "recording")
    }
    func showDictation() { showWindow(); tabView?.selectTabViewItem(withIdentifier: "dictation") }
    func showSecurity() { showWindow(); tabView?.selectTabViewItem(withIdentifier: "security") }

    @MainActor func showIntegration(_ integrationID: String) {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: "integrations")
        integrationController.showIntegration(integrationID)
    }

    /// Settings > Security with Review Manager Requests in front, as a manager request notice opens it.
    @MainActor func openManagerRequests() {
        showSecurity()
        showManagerRequests()
    }

    func windowWillClose(_ notification: Notification) {
        integrationController.cancelPending()
        credentialsController.cancelPending()
        recordingController.setPageVisible(false)
        shortcutsController.cancelRecording()
        tabView = nil
        sidebarTable = nil
        window = nil
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if tabViewItem?.identifier as? String != "integrations" { integrationController.cancelPending() }
        if tabViewItem?.identifier as? String != "credentials" { credentialsController.cancelPending() }
        shortcutsController.cancelRecording()
        shortcutsController.refresh()
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let tabViewItem else { return }
        if tabViewItem.identifier as? String == "credentials" { credentialsController.refreshForDisplay() }
        if tabViewItem.identifier as? String == "integrations" {
            MainActor.assumeIsolated { integrationController.refreshForDisplay() }
        }
        if tabViewItem.identifier as? String == "security" {
            MainActor.assumeIsolated { renderRecoverySetup(); renderTrustedDeviceRemoval(); renderHostRemoval() }
        }
        recordingController.setPageVisible((tabViewItem.identifier as? String) == "recording")
        let index = tabView.indexOfTabViewItem(tabViewItem)
        if sidebarTable?.selectedRow != index {
            sidebarTable?.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tabView?.numberOfTabViewItems ?? 0
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView, table === sidebarTable,
              let tabs = tabView, table.selectedRow >= 0, table.selectedRow < tabs.numberOfTabViewItems else { return }
        let selected = tabs.tabViewItem(at: table.selectedRow)
        if tabs.selectedTabViewItem !== selected { tabs.selectTabViewItem(selected) }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tabs = tabView, row >= 0, row < tabs.numberOfTabViewItems else { return nil }
        let item = tabs.tabViewItem(at: row)
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: item.label)
        label.font = .systemFont(ofSize: 13)
        let symbol: String
        switch item.identifier as? String {
        case "general": symbol = "gearshape"
        case "account": symbol = "person.crop.circle"
        case "integrations": symbol = "point.3.connected.trianglepath.dotted"
        case "about": symbol = "info.circle"
        case "security": symbol = "lock.shield"
        case "credentials": symbol = "key"
        case "recording": symbol = "waveform"
        case "transcription": symbol = "captions.bubble"
        case "dictation": symbol = "mic.badge.plus"
        default: symbol = "keyboard"
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        for child in [icon, label] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(child)
        }
        cell.textField = label
        cell.imageView = icon
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6)
        ])
        return cell
    }
}

private final class FlippedSettingsView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsActionButton: NSButton {
    var payload: String?
}

extension Notification.Name {
    static let serverInfoChanged = Notification.Name("AstationServerInfoChanged")
    static let credentialsChanged = Notification.Name("AstationCredentialsChanged")
    static let relayAccountChanged = Notification.Name("AstationRelayAccountChanged")
    static let relayEncryptionChanged = Notification.Name("AstationRelayEncryptionChanged")
    static let accountKeyChanged = Notification.Name("AstationAccountKeyChanged")
    static let relayIdentityKeyChanged = Notification.Name("AstationRelayIdentityKeyChanged")
}

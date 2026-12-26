import Cocoa
import Combine
import Foundation
import AstationRemote
import SwiftUI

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
            // Set Up Account Security lives with the Recovery Kit.
            self?.showSecurity(.recovery)
        })
    }
    private let shortcutsController: KeyboardShortcutsViewController
    private let recordingController: AudioRecordingViewController
    private let transcriptionController: TranscriptionViewController
    private let dictationController: VoiceDictationViewController?
    private lazy var credentialPages = MainActor.assumeIsolated { CredentialPages(hub: hubManager) }
    /// Opens the Agents window for the Projects page, on one host's page when it is named.
    var showAgents: ((String?) -> Void)?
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
    private var securityTabControl: NSSegmentedControl?
    private var securityPanes: [NSView] = []
    private var managerRequestStack: NSStackView?
    private var managerRequestsSubscription: AnyCancellable?
    private var deviceStack: NSStackView?
    private var devicesStatusLabel: NSTextField?
    private var devicesTimer: Timer?
    /// The last device action's progress or result, in place of Station's own message.
    private var deviceMessage: (text: String, isError: Bool)?
    private var finishingDeviceRemoval = false
    private var finishHostRemovalButton: NSButton?
    private var thisMacNameLabel: NSTextField?
    private var relayIdentityKeyStatusLabel: NSTextField?
    private var relayIdentityVerifiedState: NSView?
    private var deviceChecksRow: NSView?
    private var deviceChecksState: NSStackView?
    private var relayIdentityKeyRetryButton: NSButton?
    private var relayIdentityKeyRepairButton: NSButton?
    private var relayIdentityTrustResetButton: NSButton?
    private var relayIdentityKeyReconnectButton: NSButton?
    private var relayIdentityKeyAuthorizationPending = false
    private var relayIdentityKeyActionMessage: String?
    private var encryptionDetailLabel: NSTextField?
    private var encryptionMessageLabel: NSTextField?
    private var encryptionOnState: NSView?
    private var encryptionChangingState: NSView?
    private var encryptionChangeButton: NSButton?
    private var encryptionShowButton: NSButton?
    private var recoveryKeyDetailLabel: NSTextField?
    private var recoveryKitSavedState: NSView?
    private var recoveryKeySavedState: NSView?
    private var encryptionDeleteButton: NSButton?
    private var pendingEncryptionRecoveryKey: String?
    /// The last key action's progress or error, under the key status.
    private var encryptionMessage: String?
    private var rotatingKey = false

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
            self, selector: #selector(relayEncryptionChanged),
            name: .accountKeyChanged, object: nil)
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
            if tabView?.selectedTabViewItem?.identifier as? String == "integrations" {
                MainActor.assumeIsolated { integrationController.refreshForDisplay() }
            }
            renderDevices()
            hubManager.requestRelayAccountState()
            renderEncryptionState()
            renderRelayIdentityKeyState()
            hubManager.requestRelayEncryptionState()
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            securityShown()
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
        let (projects, connections, credentials) = Self.credentialTabItems(hubManager: hubManager, pages: credentialPages,
            projects: MainActor.assumeIsolated { hubManager.accountProjects }, showAgents: { [weak self] in self?.showAgents?($0) })
        tabs.addTabViewItem(projects)
        tabs.addTabViewItem(connections)
        let integrations = NSTabViewItem(identifier: "integrations")
        integrations.label = "Integrations"
        integrations.viewController = integrationController
        tabs.addTabViewItem(integrations)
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
        security.label = "Devices and Security"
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

    // MARK: - Devices and Security

    func makeSecurityView() -> NSView {
        let container = NSView()
        let title = NSTextField(labelWithString: "Devices and Security")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let control = NSSegmentedControl(labels: SecurityTab.allCases.map(\.label), trackingMode: .selectOne,
            target: self, action: #selector(securityTabChosen(_:)))
        control.setAccessibilityLabel("Devices and Security section")
        securityTabControl = control
        let header = NSStackView(views: [title, control])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 12
        securityPanes = [makeDevicesPane(), makeEncryptionPane(), makeRecoveryPane(), makeThisMacPane()]
        for view in [header] + securityPanes {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24)
        ] + securityPanes.flatMap { pane in [
            pane.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pane.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            pane.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ] })
        managerRequestsSubscription = hubManager.$managerRequests.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.renderManagerRequests($0) }
        selectSecurityTab(.devices)

        renderRelayIdentityKeyState()
        renderDevices()
        MainActor.assumeIsolated { renderRecoverySetup(); renderHostRemoval() }
        hubManager.requestRelayAccountState()
        renderEncryptionState()
        hubManager.requestRelayEncryptionState()
        return container
    }

    /// One tab's scrolling column, with the other pages' margins.
    private func securityColumn() -> (pane: NSView, content: NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let document = FlippedSettingsView()
        let content = column(spacing: 12)
        document.addSubview(content)
        scroll.documentView = document
        for view in [document, content] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
        ])
        return (scroll, content)
    }

    private func column(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    /// Adds each view across the whole width.
    private func add(_ views: NSView..., to stack: NSStackView) {
        for view in views {
            stack.addArrangedSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    /// Puts `rows` in a group in place of the ones it has, with a line between them.
    func setRows(_ rows: [NSView], in stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .separator
                add(line, to: stack)
            }
            add(row, to: stack)
        }
    }

    /// Rows in one box, as the other pages group theirs.
    private func group(_ rows: [NSView] = []) -> (box: NSBox, rows: NSStackView) {
        let stack = column(spacing: 0)
        setRows(rows, in: stack)
        return (boxed(stack, in: NSBox()), stack)
    }

    private func tinted(_ view: NSView, _ color: NSColor, radius: CGFloat, across: CGFloat = 0, down: CGFloat = 0) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0
        box.fillColor = color
        box.cornerRadius = radius
        return boxed(view, in: box, across: across, down: down)
    }

    private func boxed(_ view: NSView, in box: NSBox, across: CGFloat = 0, down: CGFloat = 0) -> NSBox {
        box.titlePosition = .noTitle
        box.contentView?.addSubview(view)
        pin(view, to: box, across: across, down: down)
        return box
    }

    private func pin(_ view: NSView, to outer: NSView, across: CGFloat, down: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: across),
            view.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -across),
            view.topAnchor.constraint(equalTo: outer.topAnchor, constant: down),
            view.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -down)
        ])
    }

    @objc private func securityTabChosen(_ sender: NSSegmentedControl) {
        guard let tab = SecurityTab(rawValue: sender.selectedSegment) else { return }
        selectSecurityTab(tab)
    }

    private func selectSecurityTab(_ tab: SecurityTab) {
        securityTabControl?.selectedSegment = tab.rawValue
        for (index, pane) in securityPanes.enumerated() { pane.isHidden = index != tab.rawValue }
        securityShown()
    }

    private var shownSecurityTab: SecurityTab? {
        guard window?.isVisible == true, tabView?.selectedTabViewItem?.identifier as? String == "security" else { return nil }
        return securityPanes.firstIndex { !$0.isHidden }.flatMap(SecurityTab.init(rawValue:))
    }

    /// Devices keeps itself current while it shows: Station is asked again every few seconds, and a removal or
    /// access change Station never answered is finished without asking.
    private func securityShown() {
        MainActor.assumeIsolated { renderRecoverySetup(); renderHostRemoval(); renderDeviceChecks() }
        guard shownSecurityTab == .devices else { return }
        hubManager.requestRelayAccountState()
        renderDevices()
        MainActor.assumeIsolated { finishDeviceRemoval() }
        guard devicesTimer == nil else { return }
        // The default run loop mode: rows aren't rebuilt under an open menu or alert.
        devicesTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] timer in
            guard let self, self.shownSecurityTab == .devices else {
                timer.invalidate()
                self?.devicesTimer = nil
                return
            }
            self.hubManager.requestRelayAccountState()
            self.renderDevices()
        }
    }

    private func labelled(_ text: String, size: CGFloat = 11, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size)
        label.textColor = color
        return label
    }

    private func rowTitle(_ text: String) -> NSTextField {
        let title = NSTextField(labelWithString: text)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return title
    }

    private func groupTitle(_ text: String) -> NSTextField {
        let title = NSTextField(labelWithString: text)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        return title
    }

    /// A title over a detail line, with its state and action at the trailing edge.
    private func actionRow(title: NSTextField, detail: NSTextField? = nil, trailing: [NSView] = []) -> NSView {
        let text = column(spacing: 2)
        for label in [title, detail].compactMap({ $0 }) { text.addArrangedSubview(label) }
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in trailing {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = NSStackView(views: [text] + trailing)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10
        let padded = NSView()
        padded.addSubview(row)
        pin(row, to: padded, across: 12, down: 8)
        return padded
    }

    /// A dot and a word, as the host lists show a status.
    private func state(_ text: String, dot: NSColor = .systemGreen) -> NSStackView {
        let circle = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))!)
        circle.contentTintColor = dot
        return stated(circle, text)
    }

    private func stated(_ mark: NSView, _ text: String) -> NSStackView {
        let state = NSStackView(views: [mark, labelled(text, size: 12, color: .labelColor)])
        state.spacing = 5
        state.setHuggingPriority(.required, for: .horizontal)
        return state
    }

    private func pill(_ text: String, _ color: NSColor) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = color
        return tinted(label, color.withAlphaComponent(0.16), radius: 9, across: 6, down: 2)
    }

    /// Lines `view` up with the same column of the other rows.
    private func cell(_ view: NSView?, width: CGFloat) -> NSView {
        let cell = NSStackView(views: [view].compactMap { $0 })
        cell.orientation = .horizontal
        cell.widthAnchor.constraint(equalToConstant: width).isActive = true
        return cell
    }

    private func lead(_ text: String) -> NSTextField { labelled(text, size: 13) }

    private func roundedButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    // MARK: Devices

    private func makeDevicesPane() -> NSView {
        let (pane, content) = securityColumn()
        let requests = column(spacing: 8)
        requests.isHidden = true
        managerRequestStack = requests
        let addDevice = roundedButton("Add Phone or Tablet…", #selector(showDeviceEnrollment))
        addDevice.bezelColor = .controlAccentColor
        let actions = NSStackView()
        actions.setViews([addDevice], in: .trailing)
        let devices = group()
        deviceStack = devices.rows
        let status = labelled("")
        devicesStatusLabel = status
        add(requests, lead("Macs, phones and tablets on your account. A manager can pair hosts, add or remove devices, "
            + "change projects and unlock credentials."), actions, devices.box, status, to: content)
        return pane
    }

    // MARK: Encryption

    private func makeEncryptionPane() -> NSView {
        let (pane, content) = securityColumn()
        let detail = labelled("")
        encryptionDetailLabel = detail
        let on = state("On")
        encryptionOnState = on
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.startAnimation(nil)
        let changing = stated(spinner, "Changing…")
        encryptionChangingState = changing
        let change = roundedButton("Change Key…", #selector(rotateEncryptionKey))
        encryptionChangeButton = change
        let delete = roundedButton("Delete Unreadable Items…", #selector(deleteUnreadableItems))
        delete.isHidden = true
        encryptionDeleteButton = delete
        let message = labelled("")
        encryptionMessageLabel = message
        add(lead("Memory, vaults and skills are encrypted before they leave your devices. Station can’t read them."),
            group([
                actionRow(title: rowTitle("Account key"), detail: detail, trailing: [on, changing]),
                actionRow(title: rowTitle("Change the key"),
                    detail: labelled("This happens by itself when you remove a device or host."), trailing: [change, delete])
            ]).box, message, to: content)
        return pane
    }

    // MARK: Recovery

    private func makeRecoveryPane() -> NSView {
        let (pane, content) = securityColumn()
        let kitSaved = state("Saved"), keySaved = state("Saved")
        recoveryKitSavedState = kitSaved
        recoveryKeySavedState = keySaved
        let kit = roundedButton("Set Up Account Security…", #selector(showRecoveryKit))
        recoverySetupButton = kit
        let keyDetail = labelled("")
        recoveryKeyDetailLabel = keyDetail
        let showKey = roundedButton("Show…", #selector(showEncryptionRecoveryKey))
        showKey.setAccessibilityLabel("Show Encryption Recovery Key")
        encryptionShowButton = showKey
        let restoreAccount = roundedButton("Restore…", #selector(restoreAccount))
        restoreAccount.setAccessibilityLabel("Restore an Account")
        let restoreKey = roundedButton("Restore…", #selector(restoreEncryptionKey))
        restoreKey.setAccessibilityLabel("Restore the Encryption Key")
        let saved = group([
            actionRow(title: rowTitle("Recovery Kit"), detail: labelled("Gets your account back if every manager is lost"),
                trailing: [kitSaved, kit]),
            actionRow(title: rowTitle("Encryption recovery key"), detail: keyDetail, trailing: [keySaved, showKey])
        ]).box
        let status = labelled("")
        recoveryStatusLabel = status
        add(lead("For when you lose your devices. Keep both of these somewhere other than this Mac."),
            groupTitle("Save now"), saved, groupTitle("Restore"), group([
                actionRow(title: rowTitle("Restore an account"), detail: labelled("On a new Mac, with your Recovery Kit"),
                    trailing: [restoreAccount]),
                actionRow(title: rowTitle("Restore the encryption key"), detail: labelled("With your encryption recovery key"),
                    trailing: [restoreKey])
            ]).box, status, to: content)
        for title in content.arrangedSubviews.filter({ $0 is NSTextField }).dropFirst() { content.setCustomSpacing(6, after: title) }
        content.setCustomSpacing(20, after: saved)
        return pane
    }

    // MARK: This Mac

    private func makeThisMacPane() -> NSView {
        let (pane, content) = securityColumn()
        let name = rowTitle("")
        thisMacNameLabel = name
        let rename = roundedButton("Rename…", #selector(renameThisMac))
        rename.setAccessibilityLabel("Rename This Mac")
        let keyStatus = labelled("")
        relayIdentityKeyStatusLabel = keyStatus
        let verified = state("Verified")
        relayIdentityVerifiedState = verified
        let checks = NSStackView(), checksRow = column(spacing: 0), line = NSBox()
        line.boxType = .separator
        checks.setHuggingPriority(.required, for: .horizontal)
        add(line, actionRow(title: rowTitle("Device checks"),
            detail: labelled("Before a change is saved, Astation checks that your devices can read it"), trailing: [checks]), to: checksRow)
        deviceChecksState = checks
        deviceChecksRow = checksRow
        let (box, rows) = group([
            actionRow(title: name, detail: labelled("This Mac’s name, as your phones and other Macs show it"), trailing: [rename]),
            actionRow(title: rowTitle("Station"), detail: keyStatus, trailing: [verified]),
            actionRow(title: rowTitle("Touch ID for account changes"),
                detail: labelled("Pairing, projects, messaging, credentials and removing devices"),
                trailing: [pill("Always", .systemGreen)])
        ])
        add(checksRow, to: rows)
        add(lead("This Mac’s name, and the checks it does by itself. A repair button appears here only when something is wrong."),
            box, to: content)
        let retryKey = roundedButton("Retry Key Access", #selector(retryRelayIdentityKey))
        let repairKey = roundedButton("Repair Device Key…", #selector(repairRelayIdentityKey))
        let resetTrust = roundedButton("Recover Relay Trust…", #selector(resetRelayIdentityTrust))
        let reconnectKey = roundedButton("Complete Relay Reset…", #selector(reconnectAfterRelayIdentityKeyRepair))
        relayIdentityKeyRetryButton = retryKey
        relayIdentityKeyRepairButton = repairKey
        relayIdentityTrustResetButton = resetTrust
        relayIdentityKeyReconnectButton = reconnectKey
        for repair in [retryKey, repairKey, resetTrust, reconnectKey] { content.addArrangedSubview(repair) }
        let finishHostRemoval = roundedButton("", #selector(finishHostRemoval))
        finishHostRemoval.isHidden = true
        finishHostRemovalButton = finishHostRemoval
        content.addArrangedSubview(finishHostRemoval)
        let idLabel = NSTextField(labelWithString: "Astation ID: \(RecoveryKit.masked(AstationIdentity.shared.id))")
        idLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        idLabel.textColor = .secondaryLabelColor
        content.addArrangedSubview(idLabel)
        return pane
    }

    @objc private func relayIdentityKeyChanged() {
        relayIdentityKeyActionMessage = nil
        renderRelayIdentityKeyState()
    }

    /// "3 devices ready", or "2 of 3 devices ready" while one hasn't said what it reads.
    static func devicesReady(_ ready: Int, of all: Int) -> String {
        (ready < all ? "\(ready) of " : "") + AccountProject.counted(all, "device") + " ready"
    }

    /// Off the device list there are no devices to check, and no row.
    @MainActor private func renderDeviceChecks() {
        guard let deviceChecksRow else { return }
        let count = (try? hubManager.recoveryCoordinator())?.devicesReady
        deviceChecksRow.isHidden = count == nil
        guard let (ready, all) = count else { return }
        deviceChecksState?.setViews([state(Self.devicesReady(ready, of: all), dot: ready < all ? .systemGray : .systemGreen)], in: .leading)
    }

    private func renderRelayIdentityKeyState() {
        MainActor.assumeIsolated { renderDeviceChecks() }
        thisMacNameLabel?.stringValue = hubManager.thisMacName ?? "This Mac"
        let problem = relayIdentityKeyActionMessage ?? hubManager.relayIdentityStatusMessage
        relayIdentityKeyStatusLabel?.stringValue = problem
            ?? (hubManager.identityRelayVerified ? "This Mac’s device key is verified" : "Waiting for Station to verify this Mac")
        relayIdentityVerifiedState?.isHidden = problem != nil || !hubManager.identityRelayVerified
        relayIdentityKeyStatusLabel?.textColor = problem == nil ? .secondaryLabelColor : .systemOrange
        let busy = relayIdentityKeyAuthorizationPending || hubManager.relayIdentityKeyIsBusy
        // A repair shows only while it is needed.
        relayIdentityKeyRetryButton?.isHidden = problem == nil
        relayIdentityKeyRetryButton?.isEnabled = !busy
        relayIdentityKeyRepairButton?.isHidden = !hubManager.relayIdentityKeyCanRepair
        relayIdentityKeyRepairButton?.isEnabled = !busy
        relayIdentityTrustResetButton?.isHidden = !hubManager.relayIdentityKeyCanResetRelayTrust
        relayIdentityTrustResetButton?.isEnabled = !busy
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

    @objc private func relayEncryptionChanged() {
        DispatchQueue.main.async { [weak self] in self?.renderEncryptionState() }
    }

    private func renderEncryptionState() {
        guard let detail = encryptionDetailLabel else { return }
        let (status, hosts) = MainActor.assumeIsolated { hubManager.accountKeyReading() }
        detail.stringValue = status.detail(hosts: hosts)
        encryptionMessageLabel?.stringValue = encryptionMessage ?? hubManager.relayEncryptionStatusMessage ?? ""
        let hasKey: Bool
        switch status {
        case .unavailable, .noKey: hasKey = false
        default: hasKey = true
        }
        encryptionOnState?.isHidden = status.changing || status.kid == nil
        encryptionChangingState?.isHidden = !status.changing
        encryptionChangeButton?.isHidden = status.changing
        encryptionChangeButton?.isEnabled = hasKey && !rotatingKey
        encryptionShowButton?.isEnabled = hasKey
        if case .rotating(_, _, _, let unreadable) = status, unreadable > 0 {
            encryptionDeleteButton?.isHidden = false
        } else {
            encryptionDeleteButton?.isHidden = true
        }
        let stale = MainActor.assumeIsolated { hubManager.encryptionRecoveryKeyStale }
        recoveryKeyDetailLabel?.stringValue = stale ? AtemKeyStatus.staleRecoveryKeyText
            : "Opens your encrypted memory, vaults and skills"
        recoveryKeyDetailLabel?.textColor = stale ? .systemOrange : .secondaryLabelColor
        recoveryKeySavedState?.isHidden = !MainActor.assumeIsolated { recoveryKeySaved(kid: status.kid) }
    }

    /// The recovery key counts as saved once it was shown, as `encryptionRecoveryKeyStale` takes it.
    @MainActor private func recoveryKeySaved(kid: String?) -> Bool {
        guard let kid, let account = try? hubManager.recoveryCoordinator().accountID else { return false }
        return UserDefaults.standard.string(forKey: AstationHubManager.shownRecoveryKidKey + account) == kid
    }

    @objc private func deleteUnreadableItems() {
        guard case let .rotating(kid, _, _, count) = MainActor.assumeIsolated({ hubManager.accountKeyStatus() }), count > 0 else {
            renderEncryptionState()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \(AtemKeyStatus.items(count))?"
        alert.informativeText = "These are memories, skill versions and vaults that don’t open, or whose repo nobody can name. "
            + "If a host is off, turn it on first: it may still know the name. This Mac can’t show which ones. "
            + "A vault is deleted whole, even when only one of its entries doesn’t open. You can’t undo this."
        // Cancel is the default: a delete can't be undone.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        encryptionDeleteButton?.isEnabled = false
        encryptionMessage = "Deleting \(AtemKeyStatus.items(count))…"
        renderEncryptionState()
        Task { @MainActor in
            do {
                try await hubManager.deleteUnreadable(kid: kid, count: count)
                encryptionMessage = nil
            } catch {
                encryptionMessage = error.localizedDescription
            }
            encryptionDeleteButton?.isEnabled = true
            renderEncryptionState()
        }
    }

    /// The same change a removal starts.
    @objc private func rotateEncryptionKey() {
        rotatingKey = true
        encryptionMessage = "Saving the encrypted recovery backup..."
        renderEncryptionState()
        Task { @MainActor in
            do {
                // The separately saved recovery key doesn't open data under the new key.
                encryptionMessage = try await hubManager.rotateAccountKey() == nil
                    ? AstationKeyRotationError.superseded.localizedDescription
                    : "Key changed. Save the new encryption recovery key from Recovery."
            } catch {
                encryptionMessage = error.localizedDescription
            }
            rotatingKey = false
            renderEncryptionState()
        }
    }

    @objc private func copyPendingEncryptionRecoveryKey() {
        guard let value = pendingEncryptionRecoveryKey else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func showEncryptionRecoveryKey() {
        DeviceOwnerAuth.authenticate(reason: "show your encryption recovery key") { [weak self] ok in
            guard let self, ok else { return }
            do {
                let recovery = try MainActor.assumeIsolated { try self.hubManager.encryptionRecoveryKey() }
                self.pendingEncryptionRecoveryKey = recovery
                self.encryptionMessage = nil
                self.renderEncryptionState()
                let alert = NSAlert()
                alert.messageText = "Encryption recovery key"
                alert.informativeText = recovery
                alert.addButton(withTitle: "Copy")
                alert.addButton(withTitle: "Done")
                if alert.runModal() == .alertFirstButtonReturn {
                    self.copyPendingEncryptionRecoveryKey()
                }
                self.pendingEncryptionRecoveryKey = nil
            } catch { self.setRecoveryStatus(error.localizedDescription, isError: true) }
        }
    }

    @objc private func restoreEncryptionKey() {
        DeviceOwnerAuth.authenticate(reason: "restore your encryption key") { [weak self] ok in
            guard let self, ok else { return }
            let alert = NSAlert()
            alert.messageText = "Restore the encryption key"
            alert.informativeText = "Paste your encryption recovery key. It starts with AEK1 and isn’t the Recovery Kit."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 430, height: 48))
            field.placeholderString = "AEK1-…"
            alert.accessoryView = field
            alert.addButton(withTitle: "Restore")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let text = field.stringValue
            self.setRecoveryStatus("Saving the encrypted recovery backup...", isError: false)
            Task { @MainActor in
                do {
                    try await self.hubManager.restoreEncryptionKey(text)
                    self.setRecoveryStatus("Encryption key restored.", isError: false)
                } catch { self.setRecoveryStatus(error.localizedDescription, isError: true) }
                self.renderEncryptionState()
            }
        }
    }

    @objc private func relayAccountChanged() {
        DispatchQueue.main.async { [weak self] in self?.renderDevices() }
    }

    private func renderDevices() {
        guard let stack = deviceStack else { return }
        let devices = MainActor.assumeIsolated { hubManager.accountDeviceRows(lastSeen: relativeTime) }
        var rows = devices.map(deviceRowView) + hubManager.relayMergeRequests.map(mergeRequestRow)
        if devices.isEmpty {
            rows.insert(actionRow(title: lead(
                hubManager.accountAuth.configuration == nil
                    ? "Relay account access is not configured in this build. Device management and online recovery are unavailable."
                    : hubManager.signedInAccount == nil
                    ? "Sign in to Agora.Build in Account to register this Mac."
                    : "Waiting for Station to register this Mac…"
            )), at: 0)
        }
        setRows(rows, in: stack)
        devicesStatusLabel?.stringValue = deviceMessage?.text ?? hubManager.relayAccountStatusMessage ?? ""
        devicesStatusLabel?.textColor = deviceMessage?.isError == true ? .systemRed : .secondaryLabelColor
        renderRelayIdentityKeyState()
    }

    private func setDevicesStatus(_ message: String, isError: Bool) {
        deviceMessage = message.isEmpty ? nil : (message, isError)
        devicesStatusLabel?.stringValue = message.isEmpty ? hubManager.relayAccountStatusMessage ?? "" : message
        devicesStatusLabel?.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    /// A line at the top of Devices for each device asking to be a manager; nothing while none asks.
    private func renderManagerRequests(_ requests: [ManagerRequestNotice]) {
        guard let stack = managerRequestStack else { return }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for request in requests {
            let line = NSMutableAttributedString(string: "\(request.name) asks to be a manager.",
                attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
            line.append(NSAttributedString(string: " Enter the code it shows to approve it.",
                attributes: [.font: NSFont.systemFont(ofSize: 13)]))
            let title = lead("")
            title.attributedStringValue = line
            title.textColor = .labelColor
            title.toolTip = request.device
            let review = roundedButton("Review…", #selector(showManagerRequests))
            review.setAccessibilityLabel("Review \(request.name)’s manager request")
            add(tinted(actionRow(title: title, trailing: [review]), .systemOrange.withAlphaComponent(0.14), radius: 9), to: stack)
        }
        stack.isHidden = requests.isEmpty
    }

    func deviceRowView(_ row: AccountDeviceRow) -> NSView {
        let name = rowTitle(row.name)
        name.toolTip = row.name + "\n" + RecoveryKit.masked(row.id)
        let detail = [row.thisMac ? "This Mac" : nil, row.note].compactMap { $0 }.joined(separator: " · ")
        let role = row.role.map { pill($0.label, $0 == .manager ? .controlAccentColor : .secondaryLabelColor) }
        let presence = row.presence.isEmpty ? nil : state(row.presence, dot: row.online ? .systemGreen : .tertiaryLabelColor)
        var menu: NSView?
        if !row.actions.isEmpty {
            let more = SettingsActionButton(title: "", target: self, action: #selector(showDeviceMenu(_:)))
            more.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
            more.imagePosition = .imageOnly
            more.imageScaling = .scaleNone
            more.isBordered = false
            more.payload = row.id
            more.setAccessibilityLabel("More for \(row.name)")
            menu = more
        }
        return actionRow(title: name, detail: detail.isEmpty ? nil
            : labelled(detail, color: row.note == nil ? .secondaryLabelColor : .systemOrange),
            trailing: [cell(role, width: 128), cell(presence, width: 150), cell(menu, width: 20)])
    }

    private struct DeviceChoice {
        let device: String
        let action: AccountDeviceRow.Action
    }

    func deviceMenu(_ row: AccountDeviceRow) -> NSMenu {
        let menu = NSMenu()
        for action in row.actions {
            if action == .remove, menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let item = NSMenuItem(title: action.title, action: #selector(deviceActionChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = DeviceChoice(device: row.id, action: action)
            menu.addItem(item)
        }
        return menu
    }

    @objc private func showDeviceMenu(_ sender: SettingsActionButton) {
        let rows = MainActor.assumeIsolated { hubManager.accountDeviceRows(lastSeen: relativeTime) }
        guard let row = rows.first(where: { $0.id == sender.payload }) else { renderDevices(); return }
        deviceMenu(row).popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func deviceActionChosen(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? DeviceChoice else { return }
        MainActor.assumeIsolated {
            switch choice.action {
            case .rename: renameThisMac()
            case .leaveGroup: leaveRelayGroup()
            case .makeManager: showManagerOffer(for: choice.device)
            case .changeAccess: changeAccess(choice.device)
            case .merge: mergeRelayAstation(choice.device)
            case .remove: removeDevice(choice.device)
            }
        }
    }

    /// No Touch ID: a name grants nothing.
    @objc private func renameThisMac() {
        var input = hubManager.thisMacName ?? ""
        var refused = false
        while true {
            let alert = Self.renameAlert(name: input, computerName: MacDeviceName.system, refused: refused)
            guard alert.runModal() == .alertFirstButtonReturn,
                  let field = alert.accessoryView as? NSTextField else { return }
            input = field.stringValue
            if hubManager.renameThisMac(input) { renderDevices(); return }
            refused = true
        }
    }

    static func renameAlert(name: String, computerName: String?, refused: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Rename this Mac"
        alert.informativeText = (refused ? MacDeviceName.refusal + "\n\n" : "")
            + "Your phones and other Macs show this name, and so do the hosts you pair here. "
            + "Leave it empty to use the computer’s own name."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = name
        field.placeholderString = computerName
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return alert
    }

    private func mergeRequestRow(_ request: RelayMergeRequest) -> NSView {
        let detail: String
        if let readyAt = request.readyAt {
            detail = "Delayed merge pending until \(Date(timeIntervalSince1970: TimeInterval(readyAt)).formatted(date: .abbreviated, time: .shortened))"
        } else {
            detail = "Waiting for approval on the other Mac"
        }
        let cancel = SettingsActionButton(title: "Cancel", target: self, action: #selector(cancelRelayMerge(_:)))
        cancel.bezelStyle = .rounded
        cancel.payload = request.requestId
        return actionRow(title: labelled(detail), trailing: [cancel])
    }

    private func relativeTime(_ seconds: Int64) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(seconds)), relativeTo: Date())
    }

    private func mergeRelayAstation(_ id: String) {
        guard let device = hubManager.relayAccountDevices.first(where: { $0.astationId == id }) else { return }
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
                setDevicesStatus(error as? AccountLoginError == .freshProofUnavailable
                    ? "The account service didn't provide the sign-in proof an offline merge needs. Approve the merge on the other Mac instead."
                    : error.localizedDescription, isError: true)
            }
        }
    }

    @objc private func cancelRelayMerge(_ sender: SettingsActionButton) {
        guard let id = sender.payload else { return }
        hubManager.cancelRelayMerge(requestId: id)
    }

    private func leaveRelayGroup() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Leave the shared data group?"
        alert.informativeText = "This Mac starts with an empty personal data account. The group's existing data stays with the other Macs."
        alert.addButton(withTitle: "Leave Group")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        hubManager.leaveRelayAccountGroup()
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
        recoverySetupButton?.title = complete ? "Show…" : "Set Up Account Security…"
        recoverySetupButton?.setAccessibilityLabel(complete ? "Show Recovery Kit" : "Set Up Account Security")
        recoveryKitSavedState?.isHidden = !complete
    }

    @MainActor @objc private func showDeviceEnrollment() {
        if deviceEnrollmentWindow == nil { deviceEnrollmentWindow = DeviceEnrollmentWindowController(hub: hubManager) }
        deviceEnrollmentWindow?.showWindow(nil)
    }

    @MainActor @objc private func showManagerRequests() {
        if managerAccessWindow == nil { managerAccessWindow = ManagerAccessWindowController(hub: hubManager) }
        managerAccessWindow?.showWindow(nil)
    }

    /// Make Manager… on a device's row.
    @MainActor private func showManagerOffer(for device: String) {
        if managerOfferWindow == nil { managerOfferWindow = ManagerOfferWindowController(hub: hubManager) }
        managerOfferWindow?.device = device
        managerOfferWindow?.showWindow(nil)
    }

    /// A removal or access change Station never answered is sent again each time Devices shows, without asking
    /// twice. Until it's finished nothing else can change the list.
    @MainActor private func finishDeviceRemoval() {
        guard !finishingDeviceRemoval, let coordinator = try? hubManager.recoveryCoordinator() else { return }
        let removal = try? coordinator.pendingDeviceRemoval()
        guard let pending = removal ?? (try? coordinator.pendingDeviceAccess()) else { return }
        let name = hubManager.accountDeviceName(pending)
        finishingDeviceRemoval = true
        Task { @MainActor in
            defer { finishingDeviceRemoval = false; renderDevices() }
            do {
                try await hubManager.prepareAccountSecurityAccess(allowSignIn: false)
                let epoch = hubManager.integrationAccountGeneration, origin = hubManager.stationRelayUrl
                let current = { [weak self] in
                    self?.hubManager.integrationAccountGeneration == epoch && self?.hubManager.stationRelayUrl == origin
                }
                let listed = try await coordinator.removableDevices(current: current)
                guard current() else { return }
                if let finished = listed.finished {
                    setDevicesStatus(Self.removalResult(name: name, removed: finished.removed), isError: !finished.removed)
                } else if let access = listed.access {
                    setDevicesStatus(Self.accessResult(name: name, roles: access.roles, changed: access.changed),
                        isError: !access.changed)
                }
            } catch {
                // An answered change that didn't take effect is set aside, so it can be made again.
                let settled = error as? RemoteRecoveryError == .requiresReview
                    && (try? coordinator.pendingDeviceRemoval()) == nil && (try? coordinator.pendingDeviceAccess()) == nil
                if removal != nil {
                    setDevicesStatus(settled ? Self.removalResult(name: name, removed: false)
                        : "Removing \(name) didn’t finish. \(error.localizedDescription)", isError: true)
                } else {
                    setDevicesStatus(settled ? Self.accessResult(name: name, roles: [], changed: false)
                        : "Changing \(name)’s access didn’t finish. \(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    static func accessResult(name: String, roles: [String], changed: Bool) -> String {
        changed ? "\(name): \(AccountDeviceRow.Role(roles: roles).label)"
            : "The earlier change to \(name)’s access didn't take effect. Change it again from its menu."
    }

    /// Change Access…: the two choices, with the one the device has now chosen. A manager has neither, and Save
    /// stays off until one is picked.
    final class AccessChoice: NSView {
        private let viewOnly = NSButton(radioButtonWithTitle: AccountDeviceRow.Role.view.label, target: nil, action: nil)
        private let control = NSButton(radioButtonWithTitle: AccountDeviceRow.Role.control.label, target: nil, action: nil)
        weak var save: NSButton?

        /// The access chosen; nil while neither is picked.
        var role: AccountDeviceRow.Role? { control.state == .on ? .control : viewOnly.state == .on ? .view : nil }

        init(current: AccountDeviceRow.Role) {
            super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 86))
            let rows = NSStackView()
            rows.orientation = .vertical
            rows.alignment = .leading
            rows.spacing = 3
            for (button, detail) in [(viewOnly, "Reads chats only"), (control, "Chats with agents and answers approvals")] {
                button.target = self
                button.action = #selector(picked)
                let note = NSTextField(labelWithString: detail)
                note.font = .systemFont(ofSize: 11)
                note.textColor = .secondaryLabelColor
                // Under the title, past the radio button.
                let indented = NSStackView(views: [note])
                indented.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
                rows.addArrangedSubview(button)
                rows.addArrangedSubview(indented)
                rows.setCustomSpacing(9, after: indented)
            }
            viewOnly.state = current == .view ? .on : .off
            control.state = current == .control ? .on : .off
            rows.translatesAutoresizingMaskIntoConstraints = false
            addSubview(rows)
            NSLayoutConstraint.activate([
                rows.leadingAnchor.constraint(equalTo: leadingAnchor), rows.topAnchor.constraint(equalTo: topAnchor),
                rows.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            ])
        }

        required init?(coder: NSCoder) { nil }

        func pick(_ role: AccountDeviceRow.Role) {
            viewOnly.state = role == .view ? .on : .off
            control.state = role == .control ? .on : .off
            save?.isEnabled = self.role != nil
        }

        @objc private func picked(_ sender: NSButton) { pick(sender === control ? .control : .view) }
    }

    static func accessAlert(name: String, role: AccountDeviceRow.Role) -> (alert: NSAlert, choice: AccessChoice) {
        let alert = NSAlert()
        alert.messageText = "Access for \(name)"
        alert.informativeText = role == .manager
            ? "It’s a manager now. Choosing either of these takes that away, and your account key changes by itself."
            : "To let it change devices, hosts and projects, use Make Manager… instead."
        let choice = AccessChoice(current: role)
        alert.accessoryView = choice
        let save = alert.addButton(withTitle: "Save with Touch ID")
        alert.addButton(withTitle: "Cancel")
        choice.save = save
        save.isEnabled = choice.role != nil
        return (alert, choice)
    }

    /// The owner's choice for one listed device, signed by this manager after Touch ID.
    @MainActor private func changeAccess(_ device: String) {
        let name = hubManager.accountDeviceName(device)
        guard let member = hubManager.accountDeviceMembers().first(where: { $0.id == device }) else { renderDevices(); return }
        let was = AccountDeviceRow.Role(roles: member.roles)
        let sheet = Self.accessAlert(name: name, role: was)
        guard sheet.alert.runModal() == .alertFirstButtonReturn, let chosen = sheet.choice.role, chosen != was else { return }
        setDevicesStatus("Changing \(name)’s access…", isError: false)
        Task { @MainActor in
            defer { renderDevices() }
            do {
                try await hubManager.prepareAccountSecurityAccess()
                let epoch = hubManager.integrationAccountGeneration, origin = hubManager.stationRelayUrl
                let current = { [weak self] in
                    self?.hubManager.integrationAccountGeneration == epoch && self?.hubManager.stationRelayUrl == origin
                }
                let coordinator = try hubManager.recoveryCoordinator()
                try await coordinator.changeDeviceAccess(device, control: chosen == .control, current: current) {
                    guard current() else { throw AccountLoginError.changed }
                    let authenticated = await withCheckedContinuation { continuation in
                        DeviceOwnerAuth.authenticate(reason: "change what \(name) can do") {
                            continuation.resume(returning: $0)
                        }
                    }
                    guard authenticated, current() else { throw RemoteRecoveryError.confirmationRequired }
                }
                guard current() else { return }
                setDevicesStatus("\(name): \(chosen.label)", isError: false)
            } catch { setDevicesStatus(error.localizedDescription, isError: true) }
        }
    }

    static func removalResult(name: String, removed: Bool) -> String {
        removed ? "Removed \(name). It can no longer reach this account's agents or approve changes."
            : "The earlier removal of \(name) didn't take effect, so it's still on your account. Remove it again from its menu."
    }

    /// The owner's explicit choice for one device. A device on the device list is removed with a manager's
    /// signature; one only Station knows is dropped from Station.
    static func removalAlert(name: String, listed: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Remove \(name)?"
        alert.informativeText = listed
            ? "Use this when it’s lost, sold or no longer yours. You don’t need the device.\n\n"
                + "• It can no longer reach your agents or approve changes\n• Your account key changes by itself\n"
                + "• To use it again, add it again"
            : "Station revokes this device’s key and disconnects it. Its copy of already-downloaded data is not erased."
        alert.addButton(withTitle: listed ? "Remove with Touch ID" : "Remove Device").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    @MainActor private func removeDevice(_ device: String) {
        let name = hubManager.accountDeviceName(device)
        let listed = hubManager.accountDeviceMembers().contains { $0.id == device }
        guard Self.removalAlert(name: name, listed: listed).runModal() == .alertFirstButtonReturn else { return }
        guard listed else {
            hubManager.removeRelayAstation(astationId: device)
            return
        }
        setDevicesStatus("Removing \(name)…", isError: false)
        let pending = try? hubManager.recoveryCoordinator().pendingDeviceRemoval()
        Task { @MainActor in
            defer { renderDevices() }
            do {
                try await hubManager.prepareAccountSecurityAccess()
                let epoch = hubManager.integrationAccountGeneration, origin = hubManager.stationRelayUrl
                let current = { [weak self] in
                    self?.hubManager.integrationAccountGeneration == epoch && self?.hubManager.stationRelayUrl == origin
                }
                let coordinator = try hubManager.recoveryCoordinator()
                // An earlier removal still waiting is finished first.
                let removable = try await coordinator.removableDevices(current: current)
                guard current() else { throw AccountLoginError.changed }
                if let finished = removable.finished {
                    let note = Self.removalResult(name: hubManager.accountDeviceName(finished.device), removed: finished.removed)
                    if let unavailable = removable.unavailable {
                        setDevicesStatus(note + " " + unavailable.localizedDescription, isError: true)
                        return
                    }
                    guard finished.device != device else { setDevicesStatus(note, isError: !finished.removed); return }
                } else if let unavailable = removable.unavailable {
                    // An access change was finished first, and this Mac can't manage the list any more.
                    setDevicesStatus(unavailable.localizedDescription, isError: true)
                    return
                }
                guard removable.devices.contains(where: { $0.device == device }) else {
                    setDevicesStatus("\(name) is no longer on your device list.", isError: false)
                    return
                }
                try await coordinator.removeTrustedDevice(device, current: current) {
                    guard current() else { throw AccountLoginError.changed }
                    let authenticated = await withCheckedContinuation { continuation in
                        DeviceOwnerAuth.authenticate(reason: "remove \(name) from your account") {
                            continuation.resume(returning: $0)
                        }
                    }
                    guard authenticated, current() else { throw RemoteRecoveryError.confirmationRequired }
                }
                guard current() else { return }
                setDevicesStatus(Self.removalResult(name: name, removed: true), isError: false)
            } catch {
                // A pending removal answered without taking effect is set aside, so the next try starts over.
                if let pending, error as? RemoteRecoveryError == .requiresReview,
                   (try? hubManager.recoveryCoordinator().pendingDeviceRemoval()) == nil {
                    setDevicesStatus(Self.removalResult(name: hubManager.accountDeviceName(pending), removed: false), isError: true)
                } else { setDevicesStatus(error.localizedDescription, isError: true) }
            }
        }
    }

    /// Shown only while a Deny and Revoke removal waits; it blocks other list changes until retried or cancelled.
    @MainActor private func renderHostRemoval() {
        let pending = try? hubManager.recoveryCoordinator().pendingHostRemoval()
        finishHostRemovalButton?.title = pending.map { "Finish Removing \(hubManager.lockHost($0.hostID).name)…" } ?? ""
        finishHostRemovalButton?.isHidden = pending == nil
    }

    @MainActor @objc private func finishHostRemoval() {
        hubManager.offerPendingHostRemoval()
        renderHostRemoval()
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
            input.messageText = "Restore an account"
            input.informativeText = "Paste your Recovery Kit. Sign in to the same account first. A paired host confirms the device "
                + "list; then another manager approves this Mac, or you wait 24 hours."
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

    /// Settings › Projects, Connections and Credentials, on the same projects. Each has a way to the ones it names.
    static func credentialTabItems(hubManager: AstationHubManager, pages: CredentialPages, projects: AccountProjects,
        showAgents: @escaping (String?) -> Void = { _ in }) -> (projects: NSTabViewItem, connections: NSTabViewItem, credentials: NSTabViewItem) {
        let projectsItem = NSTabViewItem(identifier: "projects")
        let connections = NSTabViewItem(identifier: "connections"), credentials = NSTabViewItem(identifier: "credentials")
        projectsItem.label = "Projects"
        connections.label = "Connections"
        credentials.label = "Credentials"
        func show(_ item: NSTabViewItem) -> () -> Void { { [weak item] in item.map { $0.tabView?.selectTabViewItem($0) } } }
        projectsItem.viewController = MainActor.assumeIsolated {
            NSHostingController(rootView: ProjectsPane(hubManager: hubManager, pages: pages, projects: projects,
                showAgents: showAgents, showConnections: show(connections)))
        }
        connections.viewController = MainActor.assumeIsolated {
            NSHostingController(rootView: ConnectionsPane(hubManager: hubManager, pages: pages, projects: projects,
                showCredentials: show(credentials)))
        }
        credentials.viewController = MainActor.assumeIsolated {
            NSHostingController(rootView: CredentialsPane(hubManager: hubManager, pages: pages, projects: projects,
                showConnections: show(connections)))
        }
        return (projectsItem, connections, credentials)
    }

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
    func showSecurity(_ tab: SecurityTab = .devices) {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: "security")
        selectSecurityTab(tab)
    }

    /// Connections or Credentials, with agents' requests on top.
    func showRequests(_ page: AgentRequests.Page) {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: page.rawValue)
    }

    @MainActor func showIntegration(_ integrationID: String) {
        showWindow()
        tabView?.selectTabViewItem(withIdentifier: "integrations")
        integrationController.showIntegration(integrationID)
    }

    /// Devices with the manager request review in front, as a manager request notice opens it.
    @MainActor func openManagerRequests() {
        showSecurity(.devices)
        showManagerRequests()
    }

    func windowWillClose(_ notification: Notification) {
        integrationController.cancelPending()
        recordingController.setPageVisible(false)
        MainActor.assumeIsolated { hubManager.hostListVisible(false, in: "settings") }
        shortcutsController.cancelRecording()
        devicesTimer?.invalidate()
        devicesTimer = nil
        managerRequestsSubscription = nil
        securityPanes = []
        tabView = nil
        sidebarTable = nil
        window = nil
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if tabViewItem?.identifier as? String != "integrations" { integrationController.cancelPending() }
        shortcutsController.cancelRecording()
        shortcutsController.refresh()
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let tabViewItem else { return }
        if tabViewItem.identifier as? String == "integrations" {
            MainActor.assumeIsolated { integrationController.refreshForDisplay() }
        }
        if tabViewItem.identifier as? String == "security" { securityShown() }
        MainActor.assumeIsolated { hubManager.hostListVisible(tabViewItem.identifier as? String == "projects", in: "settings") }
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

    static func sidebarSymbol(_ pane: String?) -> String {
        switch pane {
        case "general": return "gearshape"
        case "account": return "person.crop.circle"
        case "projects": return "folder"
        case "connections": return "powerplug"
        case "integrations": return "point.3.connected.trianglepath.dotted"
        case "about": return "info.circle"
        case "security": return "lock.shield"
        case "credentials": return "key"
        case "recording": return "waveform"
        case "transcription": return "captions.bubble"
        case "dictation": return "mic.badge.plus"
        default: return "keyboard"
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tabs = tabView, row >= 0, row < tabs.numberOfTabViewItems else { return nil }
        let item = tabs.tabViewItem(at: row)
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: item.label)
        label.font = .systemFont(ofSize: 13)
        let symbol = Self.sidebarSymbol(item.identifier as? String)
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
        if let page = Self.requestsPage(item.identifier as? String) {
            let count = NSHostingView(rootView: AgentRequestCount(requests: hubManager.agentRequests, page: page))
            count.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(count)
            NSLayoutConstraint.activate([
                count.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                count.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        return cell
    }

    /// The panes that show agents' requests, with their count in the sidebar.
    static func requestsPage(_ pane: String?) -> AgentRequests.Page? {
        switch pane {
        case "connections": return .connections
        case "credentials": return .credentials
        default: return nil
        }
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

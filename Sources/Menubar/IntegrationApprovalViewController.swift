import AppKit
import AtemClient
import AstationRemote
import Combine

/// Account-scoped consent UI; all signing and durable retry state lives in the
/// existing recovery coordinator, shared with pairing and recovery.
@MainActor
final class IntegrationApprovalViewController: NSViewController {
    private let hub: AstationHubManager
    private let status = NSTextField(wrappingLabelWithString: "Load integration requests for your selected Station.")
    private let pendingElsewhere = NSTextField(wrappingLabelWithString: "")
    private let picker = NSPopUpButton()
    private let hosts = NSStackView()
    private let hostStatus = NSTextField(wrappingLabelWithString: "")
    private let sessions = NSTextField()
    private let projects = NSTextField()
    private let markPermission = NSButton(checkboxWithTitle: "Allow annotated mark tasks", target: nil, action: nil)
    private let reviewText = NSTextField(wrappingLabelWithString: "")
    private let loadButton = NSButton(title: "Load Requests", target: nil, action: nil)
    private let reviewButton = NSButton(title: "Review Access", target: nil, action: nil)
    private let sdkKeyButton = NSButton(title: "Review SDK Verifier Key…", target: nil, action: nil)
    private let approveButton = NSButton(title: "Approve on This Mac…", target: nil, action: nil)
    private let reviewAgainButton = NSButton(title: "Review Changed Request", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove Revoked Access…", target: nil, action: nil)
    private let restrictButton = NSButton(title: "Restrict Sessions…", target: nil, action: nil)
    private let revokeButton = NSButton(title: "Revoke Access…", target: nil, action: nil)
    private let interruptButton = NSButton(title: "Interrupt Running Tasks…", target: nil, action: nil)
    private let setupButton = NSButton(title: "Set Up Account Security…", target: nil, action: nil)
    private let openSecurity: () -> Void
    private let relayOnlyButton = NSButton(title: "Use Selected Relay Only…", target: nil, action: nil)
    private let relayStatus = NSTextField(wrappingLabelWithString: "")
    private var policySubscription: AnyCancellable?
    private var accountSubscription: AnyCancellable?
    private var hostButtons: [(String, NSButton)] = []
    private var records: [PortalIntegrationRecord] = []
    private var auth: AstationAccountAuth?
    private var portal: PortalIntegrationHTTP?
    private var coordinator: AstationRecoveryCoordinator?
    private var log: MembershipLog?
    private var approval: RemoteServiceApproval?
    private var enrollmentParticipants: Result<AstationRecoveryCoordinator.EnrollmentParticipants, Error>?
    private var approvedScope: ApprovedScope?
    private var task: Task<Void, Never>?
    private var revocationRefresh: Task<Void, Never>?
    private var controlWorking = false
    private var generation = UUID()
    private var contextCurrent: (() -> Bool)?
    private var securityMissingOnStation = false
    private var hasLoadedRequests = false
    private var selectedIntegrationID: String?
    private var approvalProgress: AstationRecoveryCoordinator.ServiceApprovalProgress = .needsSignature

    init(hub: AstationHubManager, openSecurity: @escaping () -> Void = {}) {
        self.hub = hub; self.openSecurity = openSecurity; super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let title = NSTextField(labelWithString: "Integration Access")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let intro = NSTextField(wrappingLabelWithString: "Review which agents an integration can use and who processes their content. Approval requires this Mac’s owner authentication.")
        intro.textColor = .secondaryLabelColor
        hosts.orientation = .vertical; hosts.alignment = .leading; hosts.spacing = 6
        hostStatus.textColor = .secondaryLabelColor
        sessions.placeholderString = "All sessions, or comma-separated session IDs"
        projects.placeholderString = "All projects, or comma-separated h1 project hashes"
        sessions.setAccessibilityLabel("Session restrictions")
        projects.setAccessibilityLabel("Project restrictions")
        markPermission.toolTip = "Allow this integration to send annotated screenshots to agents on the selected hosts. Atem must have an approved route for these tasks."
        reviewText.isSelectable = true
        reviewText.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        picker.setAccessibilityLabel("Integration request")
        if picker.numberOfItems == 0 { picker.addItem(withTitle: "Load requests to choose an integration") }
        pendingElsewhere.isHidden = true
        pendingElsewhere.isSelectable = true
        status.textColor = .secondaryLabelColor
        status.isSelectable = true
        let actions = NSStackView(views: [loadButton, reviewButton, approveButton])
        actions.spacing = 10
        relayStatus.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, intro, relayOnlyButton, relayStatus, actions, status,
            NSTextField(labelWithString: "Integration request"), picker,
            setupButton, NSTextField(labelWithString: "Allowed Atem hosts"), hosts, hostStatus, sessions, projects, markPermission, sdkKeyButton, reviewText, reviewAgainButton,
            restrictButton, revokeButton, interruptButton, removeButton, pendingElsewhere])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let document = NSView(); scroll.documentView = document
        view.addSubview(scroll); document.addSubview(stack)
        scroll.translatesAutoresizingMaskIntoConstraints = false; stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
        ])
        for field in [intro, sessions, projects, reviewText, status, relayStatus, hostStatus, pendingElsewhere] {
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        picker.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        picker.target = self; picker.action = #selector(selectionChanged)
        loadButton.target = self; loadButton.action = #selector(loadRequests)
        reviewButton.target = self; reviewButton.action = #selector(reviewAccess(_:))
        sdkKeyButton.target = self; sdkKeyButton.action = #selector(reviewAccess(_:))
        approveButton.target = self; approveButton.action = #selector(approveAccess)
        reviewAgainButton.target = self; reviewAgainButton.action = #selector(reviewAgain)
        removeButton.target = self; removeButton.action = #selector(removeRevokedAccess)
        restrictButton.target = self; restrictButton.action = #selector(restrictSessions)
        revokeButton.target = self; revokeButton.action = #selector(revokeAccess)
        interruptButton.target = self; interruptButton.action = #selector(interruptRunningTasks)
        relayOnlyButton.target = self; relayOnlyButton.action = #selector(changeRelayPolicy)
        setupButton.target = self; setupButton.action = #selector(setupSecurity)
        policySubscription = hub.$relayOnlyPolicyStatus.sink { [weak self] value in self?.relayStatus.stringValue = value }
        accountSubscription = hub.integrationAccountChanges.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self, self.contextCurrent?() == false else { return }
            self.cancelPending()
        }
        render()
    }

    func cancelPending() {
        if records.indices.contains(picker.indexOfSelectedItem) { selectedIntegrationID = records[picker.indexOfSelectedItem].id }
        revocationRefresh?.cancel(); revocationRefresh = nil
        controlWorking = false
        generation = UUID(); task?.cancel(); task = nil
        approval = nil; contextCurrent = nil; log = nil; reviewText.stringValue = ""
        markPermission.state = .off
        coordinator = nil
        securityMissingOnStation = false
        approvedScope = nil
        pendingElsewhere.stringValue = ""
        pendingElsewhere.isHidden = true
        records = []; picker.removeAllItems(); picker.addItem(withTitle: "Load requests to choose an integration")
        status.stringValue = "Load integration requests for your selected Station."
        showScope(hosts: [], sessions: nil, projects: nil, approved: false)
        render()
    }

    func refreshForDisplay() {
        _ = view
        guard hasLoadedRequests else { render(); return }
        reloadRequests(allowSignIn: false)
    }

    private func render(busy: Bool = false) {
        loadButton.isEnabled = !busy
        relayOnlyButton.isEnabled = !busy && log != nil && contextCurrent?() == true
        relayOnlyButton.title = hub.relayOnlyPolicyRequired && hub.relayOnlyPolicyAppliesToSelectedStation
            ? "Allow Direct Connections…" : "Use Selected Relay Only…"
        picker.isEnabled = !busy && !records.isEmpty && approval == nil
        let pendingSelection = records.indices.contains(picker.indexOfSelectedItem)
            && records[picker.indexOfSelectedItem].state == "awaiting_approval"
        let revoking = records.indices.contains(picker.indexOfSelectedItem)
            && ["revoking", "revoked"].contains(records[picker.indexOfSelectedItem].state)
        let pendingRemoval = revoking && (try? coordinator?.pendingServiceRemovalID()) == records[picker.indexOfSelectedItem].id
        let removed = revoking && log.map {
            (try? AstationRecoveryCoordinator.serviceRemovalComplete(record: records[picker.indexOfSelectedItem], log: $0)) == true
        } == true
        let removable = revoking && log.map { log in
            (try? AstationRecoveryCoordinator.removableService(record: records[picker.indexOfSelectedItem], log: log)) != nil
                || pendingRemoval
        } == true
        removeButton.isHidden = !revoking || (removed && !pendingRemoval)
        removeButton.isEnabled = !busy && removable && approval == nil && contextCurrent?() == true
        restrictButton.isHidden = approvedScope?.canRestrictSessions != true || approval != nil
        restrictButton.isEnabled = !busy && !controlWorking && contextCurrent?() == true
        let controlsAvailable = coordinator?.delegatedControlsAvailable == true
            && records.indices.contains(picker.indexOfSelectedItem) && records[picker.indexOfSelectedItem].r9Svc != nil
        revokeButton.isHidden = !controlsAvailable || revoking
        interruptButton.isHidden = !controlsAvailable || !revoking
        revokeButton.isEnabled = !busy && !controlWorking && approval == nil && contextCurrent?() == true
        interruptButton.isEnabled = revokeButton.isEnabled
        let canSelectHosts = !busy && pendingSelection && log != nil && approval == nil && contextCurrent?() == true
        let supportsMarks = records.indices.contains(picker.indexOfSelectedItem)
            && Set(records[picker.indexOfSelectedItem].scopes).isSuperset(of: ["agent.view", "agent.prompt"])
        markPermission.isHidden = !pendingSelection || !supportsMarks || approval != nil
        markPermission.isEnabled = canSelectHosts && supportsMarks
        let hasSelectedHost = hostButtons.contains { $0.1.state == .on }
        sdkKeyButton.isHidden = coordinator?.sdkVerifierEnrollmentAvailable != true || !pendingSelection
            || !records[picker.indexOfSelectedItem].acceptsSDKViewKey || approval != nil
        sdkKeyButton.isEnabled = canSelectHosts && hasSelectedHost
        let renewing = selectedRenewalAvailable()
        reviewButton.title = renewing ? "Review Renewal" : "Review Access"
        reviewButton.isEnabled = (canSelectHosts && hasSelectedHost)
            || (renewing && !busy && approval == nil && contextCurrent?() == true)
        let missingApprovedScope = log != nil && !pendingSelection && !records.isEmpty
            && approval == nil && approvedScope == nil
        hosts.isHidden = missingApprovedScope
        sessions.isHidden = missingApprovedScope; projects.isHidden = missingApprovedScope
        hostStatus.isHidden = revoking || renewing || log == nil || approval != nil || (!pendingSelection && !missingApprovedScope)
        hostStatus.stringValue = missingApprovedScope
            ? "The approved scope is not available in this Mac's verified account log. Load requests again to refresh it."
            : hostButtons.isEmpty
            ? "No verified Atem hosts are enrolled in this account. Pair and verify an Atem host, then load requests again."
            : "Select at least one host to review access."
        if hasSelectedHost && !missingApprovedScope { hostStatus.isHidden = true }
        let stationRemoved = records.indices.contains(picker.indexOfSelectedItem)
            && records[picker.indexOfSelectedItem].stationRemoved == true
        setupButton.isHidden = contextCurrent?() != true || log != nil || stationRemoved
        setupButton.title = securityMissingOnStation ? "Connect Account Security to This Station…" : "Set Up Account Security…"
        setupButton.isEnabled = !busy && contextCurrent?() == true
        let continuing = approval != nil && (approvalProgress == .signed || approvalProgress == .recorded)
        if continuing {
            approveButton.title = "Continue Approval"
        } else if approval == nil, approvedScope != nil, !renewing, !stationRemoved {
            approveButton.title = "Approved"
        } else {
            approveButton.title = "Approve on This Mac…"
        }
        approveButton.isEnabled = !busy && approval != nil && approvalProgress != .needsReview && contextCurrent?() == true
        if !busy, approval != nil, approvalProgress == .needsSignature,
           case .failure(let error) = enrollmentParticipants {
            approveButton.isEnabled = false
            if error as? RemoteRecoveryError == .requiresReview || error as? RemoteVerifierGateError == .invalidRoster {
                status.stringValue = "Open Security > Manage Host Senders to review Station servers and member processes for the current device list. Then return to Integrations and choose Load Requests."
            } else {
                status.stringValue = error.localizedDescription
            }
        }
        reviewAgainButton.isHidden = approval == nil
        reviewAgainButton.isEnabled = !busy && approval != nil && contextCurrent?() == true
        sessions.isEnabled = canSelectHosts && hasSelectedHost; projects.isEnabled = sessions.isEnabled
        for (_, button) in hostButtons { button.isEnabled = canSelectHosts }
    }

    @objc private func selectionChanged() {
        revocationRefresh?.cancel(); revocationRefresh = nil
        approval = nil; reviewText.stringValue = ""
        markPermission.state = .off
        if records.indices.contains(picker.indexOfSelectedItem) { selectedIntegrationID = records[picker.indexOfSelectedItem].id }
        showSelectedScope()
        status.stringValue = selectedRequestGuidance()
        render()
        refreshRemovedServiceStatus()
        observeControlDelivery()
    }
    @objc private func hostSelectionChanged() { render() }
    @objc private func setupSecurity() {
        guard securityMissingOnStation else { openSecurity(); return }
        guard let coordinator, let current = contextCurrent, current() else { return }
        let origin = coordinator.relayURL
        let alert = NSAlert()
        alert.messageText = "Connect your existing account security?"
        alert.informativeText = "Publish your saved, signed device list and an encrypted key backup to \(origin). Your identity, Recovery Kit, keys and verified devices are retained. Integration access still requires a separate approval."
        alert.addButton(withTitle: "Connect…"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, current() else { return }
        let epoch = generation; render(busy: true)
        status.stringValue = "Connecting your saved account security to the selected Station…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await coordinator.connectAccountSecurity(current: current, confirm: {
                    await withCheckedContinuation { continuation in
                        DeviceOwnerAuth.authenticate(reason: "connect your existing account security to \(origin)") {
                            continuation.resume(returning: $0)
                        }
                    }
                })
                guard epoch == generation, current() else { return }
                loadRequests()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func changeRelayPolicy() {
        guard contextCurrent?() == true else { return }
        let required = !hub.relayOnlyPolicyAppliesToSelectedStation || !hub.relayOnlyPolicyRequired
        let alert = NSAlert()
        alert.messageText = required ? "Use only the selected Station?" : "Allow direct Atem connections?"
        alert.informativeText = required
            ? "Atem hosts will save this policy and reconnect through your selected relay. Offline hosts remain pending. Agent integrations remain disabled until live verification is complete."
            : "Atem hosts may connect directly again after they save this change. This does not enable hosted integrations."
        alert.addButton(withTitle: "Apply"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        revocationRefresh?.cancel(); revocationRefresh = nil
        let epoch = generation; render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await hub.setRelayOnlyPolicy(required)
                guard epoch == generation else { return }
                render()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func loadRequests() { reloadRequests(allowSignIn: true) }

    private func reloadRequests(allowSignIn: Bool) {
        cancelPending(); render(busy: true)
        status.stringValue = "Loading integration access for the selected Station…"
        do { try hub.configureIntegrationRelayAuth() }
        catch { status.stringValue = "Select the built-in Station or a registered custom HTTPS Station in General."; render(); return }
        let epoch = generation, accountEpoch = hub.integrationAccountGeneration, origin = hub.stationRelayUrl
        task = Task { [weak self] in
            guard let self else { return }
            do {
                func signIn(_ provider: AstationAccountAuth) async throws {
                    guard allowSignIn else { throw AccountLoginError.signInRequired }
                    try await provider.signIn()
                }
                guard let settings = hub.portalSettings, let owner = hub.signedInAccount, !hub.accountSignInRequired,
                      hub.accountAuth.configuration?.resource == origin else { throw AccountLoginError.signInRequired }
                let config = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
                    resource: settings.portalURL, requiredScope: "integrations:read", additionalScopes: ["integrations:approve"])
                let auth = try hub.integrationAuthorization(settings: settings)
                self.auth = auth
                do { _ = try await auth.accessToken() }
                catch AccountLoginError.signInRequired { try await signIn(auth) }
                if try await auth.current()?.session.subject != owner {
                    try await signIn(auth)
                }
                guard try await auth.current()?.session.subject == owner else {
                    throw AccountLoginError.changed
                }
                let portal = try PortalIntegrationHTTP(configuration: config, portalOrigin: settings.portalURL,
                    ownerAccount: owner, accessToken: { try await auth.accessToken() })
                let overview = try await portal.accessOverview(stationOrigin: origin)
                let records = overview.selected
                guard epoch == generation, accountEpoch == hub.integrationAccountGeneration,
                      hub.signedInAccount == owner, hub.stationRelayUrl == origin, !Task.isCancelled else { throw AccountLoginError.changed }
                contextCurrent = { [weak self, weak hub = self.hub] in
                    self?.generation == epoch && hub?.integrationAccountGeneration == accountEpoch && hub?.signedInAccount == owner
                        && hub?.accountSignInRequired == false && hub?.stationRelayUrl == origin
                }
                self.portal = portal
                try presentPortalList(overview, current: contextCurrent ?? { false })
                for child in hosts.arrangedSubviews { hosts.removeArrangedSubview(child); child.removeFromSuperview() }
                hostButtons = []
                if !records.isEmpty, records.allSatisfy({ $0.stationRemoved == true }) {
                    status.stringValue = selectedRequestGuidance()
                    render()
                    return
                }
                do { _ = try await hub.accountAuth.accessToken() }
                catch AccountLoginError.signInRequired { try await signIn(hub.accountAuth) }
                if try await hub.accountAuth.current()?.session.subject != owner {
                    try await signIn(hub.accountAuth)
                }
                guard contextCurrent?() == true, try await hub.accountAuth.current()?.session.subject == owner else {
                    throw AccountLoginError.changed
                }
                try await hub.prepareAccountSecurityAccess(allowSignIn: allowSignIn)
                guard contextCurrent?() == true else { throw AccountLoginError.changed }
                let coordinator = try hub.recoveryCoordinator()
                self.coordinator = coordinator
                guard try coordinator.securitySetupComplete else {
                    status.stringValue = "Requests loaded. Set up account security before reviewing integration access."
                    render(); return
                }
                let log = try await coordinator.serviceMembership()
                guard contextCurrent?() == true else { throw AccountLoginError.changed }
                try presentRequests(records, membership: log, coordinator: coordinator, portal: portal,
                    current: contextCurrent ?? { false }, selectedID: selectedIntegrationID)
            } catch { fail(error, epoch: epoch) }
        }
    }

    func presentPortalList(_ overview: (selected: [PortalIntegrationRecord], pendingElsewhere: [PortalIntegrationRecord]),
                           current: () -> Bool) throws {
        guard current() else { throw AccountLoginError.changed }
        hasLoadedRequests = true
        let lines = overview.pendingElsewhere.map { "\($0.name) · \($0.stationOrigin)" }
        pendingElsewhere.stringValue = lines.isEmpty ? "" :
            (["Waiting for hosts to confirm revocation at removed Stations"] + lines).joined(separator: "\n")
        pendingElsewhere.isHidden = lines.isEmpty
        setRequests(overview.selected, selectedID: selectedIntegrationID)
    }

    private func setRequests(_ records: [PortalIntegrationRecord], selectedID: String?) {
        self.records = records
        picker.removeAllItems()
        if records.isEmpty { picker.addItem(withTitle: "No integrations on this Station") }
        else {
            picker.addItems(withTitles: records.map(Self.requestTitle))
            if let index = records.firstIndex(where: { $0.id == selectedID }) { picker.selectItem(at: index) }
            self.selectedIntegrationID = records[picker.indexOfSelectedItem].id
        }
    }

    /// Display one validated account/Station snapshot; controls still require its live context.
    func presentRequests(_ records: [PortalIntegrationRecord], membership: MembershipLog,
        coordinator: AstationRecoveryCoordinator, portal: PortalIntegrationHTTP,
        current: @escaping () -> Bool, selectedID: String? = nil) throws {
        guard current() else { throw AccountLoginError.changed }
        self.coordinator = coordinator; self.portal = portal; log = membership.snapshot(); contextCurrent = current
        hasLoadedRequests = true
        approval = nil; reviewText.stringValue = ""
        setRequests(records, selectedID: selectedID)
        showSelectedScope()
        if let saved = try coordinator.pendingServiceApproval() {
            guard saved.issuer == portal.configuration.issuer, saved.ownerAccount == portal.ownerAccount,
                  saved.stationOrigin == coordinator.relayURL,
                  let index = records.firstIndex(where: { $0.id == saved.integrationID }) else { throw AccountLoginError.changed }
            picker.selectItem(at: index); selectedIntegrationID = saved.integrationID
            approvalProgress = try coordinator.serviceApprovalProgress(saved, membership: membership)
            approval = saved; try showReview(saved)
            let name = records[index].name
            switch approvalProgress {
            case .needsSignature:
                status.stringValue = "Review saved for “\(name)”. Choose Approve on This Mac to sign it."
            case .signed:
                status.stringValue = "This Mac signed the request for “\(name)”. Choose Continue Approval to retry the saved signature."
            case .recorded:
                status.stringValue = "The signed request for “\(name)” is on the account device list. Choose Continue Approval to check its integration status."
            case .needsReview:
                status.stringValue = "The device list changed. Choose Review Changed Request to review access for “\(name)” again."
            }
        } else {
            if let id = try coordinator.pendingServiceRemovalID(), let index = records.firstIndex(where: { $0.id == id }) {
                picker.selectItem(at: index); selectedIntegrationID = id; showSelectedScope()
            }
            status.stringValue = selectedRequestGuidance()
        }
        render()
        refreshRemovedServiceStatus()
        observeControlDelivery()
    }

    @objc private func reviewAccess(_ sender: NSButton) {
        guard records.indices.contains(picker.indexOfSelectedItem), let coordinator, let log, let settings = hub.portalSettings,
              let owner = hub.signedInAccount, contextCurrent?() == true else { return }
        let record = records[picker.indexOfSelectedItem], selectedHosts = hostButtons.filter { $0.1.state == .on }.map(\.0)
        let renewing = selectedRenewalAvailable()
        guard renewing || !selectedHosts.isEmpty else {
            status.stringValue = StationIntegrationError.hostSelectionRequired.localizedDescription
            render(); return
        }
        let selectedSessions = Self.items(sessions.stringValue), selectedProjects = Self.items(projects.stringValue)
        let marks = markPermission.state == .on
        let epoch = generation
        var sdkKey: String?
        if sender === sdkKeyButton {
            guard coordinator.sdkVerifierEnrollmentAvailable, record.acceptsSDKViewKey else { return }
            let dialog = NSAlert()
            dialog.messageText = "Review the SDK key for “\(record.name)”"
            dialog.informativeText = "The SDK will use this key to answer verifier challenges. Paste its public R9 signing key, then compare its fingerprint before approving view access."
            let field = NSTextField()
            field.placeholderString = #"{"alg":"ed25519","pub":"…"}"#
            field.frame.size = NSSize(width: 390, height: 24)
            field.setAccessibilityLabel("Public R9 signing key")
            dialog.accessoryView = field; dialog.window.initialFirstResponder = field
            dialog.addButton(withTitle: "Review Key"); dialog.addButton(withTitle: "Cancel")
            guard dialog.runModal() == .alertFirstButtonReturn, epoch == generation,
                  records.indices.contains(picker.indexOfSelectedItem), records[picker.indexOfSelectedItem] == record,
                  contextCurrent?() == true else { return }
            sdkKey = field.stringValue
        }
        render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let now = AstationRecoveryCoordinator.clock()
                let candidate: RemoteServiceApproval
                if let sdkKey {
                    candidate = try RemoteServiceApproval(sdkPublicKeyJSON: sdkKey, record: record, issuer: settings.issuer,
                        ownerAccount: owner, hosts: selectedHosts, sessions: selectedSessions, projects: selectedProjects,
                        log: log, managerID: coordinator.managerID, now: now)
                } else {
                    let transport = try StationIntegrationHTTP(origin: record.stationOrigin,
                        accessToken: { [auth = hub.accountAuth] in try await auth.accessToken(relayURL: record.stationOrigin) })
                    let draft = renewing
                        ? try await transport.prepareRenewal(record: record, ownerAccount: owner, issuer: settings.issuer,
                            log: log, managerID: coordinator.managerID, signedAt: now.wallMs)
                        : try await transport.prepare(record: record, ownerAccount: owner, issuer: settings.issuer,
                            log: log, managerID: coordinator.managerID, hosts: selectedHosts, sessions: selectedSessions,
                            projects: selectedProjects, signedAt: now.wallMs, markTasks: marks)
                    candidate = try RemoteServiceApproval(operationID: UUID().uuidString, integrationID: record.id,
                        issuer: settings.issuer, ownerAccount: owner, stationOrigin: record.stationOrigin,
                        bodyJSON: draft.bodyJSON, log: log, managerID: coordinator.managerID, now: AstationRecoveryCoordinator.clock(),
                        renewing: renewing ? record : nil)
                    guard candidate.fingerprint == draft.fingerprint else { throw AccountLoginError.invalidResponse }
                }
                guard contextCurrent?() == true, !Task.isCancelled else { throw AccountLoginError.changed }
                let review = try RemoteServiceReview(approval: candidate)
                if !renewing {
                    try review.check(record: record, hosts: selectedHosts, sessions: selectedSessions,
                        projects: selectedProjects, markTasks: marks)
                }
                try hub.validateServiceHosts(review, log: log)
                try await coordinator.prepareService(candidate)
                guard contextCurrent?() == true else { throw AccountLoginError.changed }
                approvalProgress = .needsSignature
                approval = candidate; try showReview(candidate)
                status.stringValue = renewing ? "Review the new expiration and approve the renewal on this Mac."
                    : "Review this access carefully. Approval does not enable hosted execution yet."
                render()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func restrictSessions() {
        guard records.indices.contains(picker.indexOfSelectedItem), let scope = approvedScope, scope.canRestrictSessions, approval == nil,
              let coordinator, let portal, let log, let current = contextCurrent, current() else { return }
        let record = records[picker.indexOfSelectedItem]
        let dialog = NSAlert()
        dialog.messageText = "Restrict sessions for “\(record.name)”?"
        dialog.informativeText = "Enter the session IDs this integration may keep, separated by commas."
        let field = NSTextField(string: scope.sessions?.joined(separator: ", ") ?? "")
        field.frame.size = NSSize(width: 360, height: 24)
        field.placeholderString = "Session IDs"
        field.setAccessibilityLabel("Session IDs to keep")
        dialog.accessoryView = field
        dialog.window.initialFirstResponder = field
        dialog.addButton(withTitle: "Review Restriction"); dialog.addButton(withTitle: "Cancel")
        guard dialog.runModal() == .alertFirstButtonReturn, current() else { return }
        let epoch = generation
        render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let candidate = try RemoteServiceApproval(restrictingSessions: Self.items(field.stringValue) ?? [],
                    record: record, issuer: portal.configuration.issuer, ownerAccount: portal.ownerAccount,
                    log: log, managerID: coordinator.managerID, now: AstationRecoveryCoordinator.clock())
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                try await coordinator.prepareService(candidate)
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                approvalProgress = .needsSignature
                approval = candidate
                try showReview(candidate)
                status.stringValue = "Review the sessions to keep, then approve the restriction on this Mac."
                render()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func approveAccess() {
        guard let approval, let coordinator, let portal, contextCurrent?() == true else { return }
        status.stringValue = approvalProgress == .needsSignature
            ? "Checking this integration before Mac confirmation…" : "Checking the saved approval with the Station…"
        let epoch = generation; render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let review = try RemoteServiceReview(approval: approval)
                let context = try? hub.verifierContext(for: coordinator)
                let result = try await coordinator.approveReviewedService(approval, portal: portal,
                    participants: try? enrollmentParticipants?.get(), validateScope: { [hub] log in try hub.validateServiceHosts(review, log: log) },
                    channels: hub.verifierHostChannels(_:requirement:), transport: { [hub] in try hub.verifierTransport(for: $0, current: $1) },
                    verifierCurrent: { context?() == true },
                    current: { [weak self] in self?.contextCurrent?() == true && !Task.isCancelled })
                guard epoch == generation, let current = contextCurrent, current() else { return }
                self.approval = nil; reviewText.stringValue = ""
                let updated = records.map { $0.id == result.record.id ? result.record : $0 }
                try presentRequests(updated, membership: result.membership, coordinator: coordinator, portal: portal,
                    current: current, selectedID: result.record.id)
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func reviewAgain() {
        guard let approval, let coordinator, contextCurrent?() == true else { return }
        let epoch = generation; render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                do { try coordinator.cancelUnsignedService(approval) }
                catch { try await coordinator.reviewServiceAgain(approval) }
                guard epoch == generation else { return }
                self.approval = nil; loadRequests()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func removeRevokedAccess() {
        guard records.indices.contains(picker.indexOfSelectedItem), let coordinator, let portal, let log,
              let owner = hub.signedInAccount, contextCurrent?() == true else { return }
        let record = records[picker.indexOfSelectedItem]
        guard ["revoking", "revoked"].contains(record.state) else { return }
        let alert = NSAlert()
        alert.messageText = "Remove revoked integration access?"
        alert.informativeText = "\(record.name)\nStation: \(record.stationOrigin)\nService: \((try? AstationRecoveryCoordinator.removableService(record: record, log: log)) ?? "Resume saved removal")\nKey: \(record.r9Svc ?? "Unavailable")\n\nThis signs a removal from your verified account device list. It does not change other integrations."
        alert.addButton(withTitle: "Remove Access"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let epoch = generation; render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await coordinator.removeRevokedService(record, ownerAccount: owner, portal: portal,
                    current: { [weak self] in self?.contextCurrent?() == true && !Task.isCancelled })
                guard epoch == generation else { return }
                self.log = try await coordinator.serviceMembership()
                guard epoch == generation else { return }
                showSelectedScope()
                status.stringValue = selectedRequestGuidance()
                render()
                refreshRemovedServiceStatus()
            } catch { fail(error, epoch: epoch) }
        }
    }

    @objc private func revokeAccess() { reviewControl(interruptOnly: false) }
    @objc private func interruptRunningTasks() { reviewControl(interruptOnly: true) }

    private func reviewControl(interruptOnly: Bool) {
        guard records.indices.contains(picker.indexOfSelectedItem), let coordinator, let portal,
              coordinator.delegatedControlsAvailable, contextCurrent?() == true else { return }
        let record = records[picker.indexOfSelectedItem]
        do { try coordinator.requireServiceStopChange(origin: record.stationOrigin) }
        catch { fail(error, epoch: generation); return }
        let choice = NSAlert()
        choice.messageText = interruptOnly ? "Interrupt this integration's running tasks?" : "Revoke this integration?"
        choice.informativeText = "\(record.name)\nStation: \(record.stationOrigin)\n\n"
            + (interruptOnly ? "This requests interruption of work already running. It does not readmit the integration."
                : "Queued work that has not started will be cancelled. Running work continues unless you also choose to interrupt it.")
        let interrupt = NSButton(checkboxWithTitle: "Also interrupt the tasks running now", target: nil, action: nil)
        interrupt.state = .off
        if !interruptOnly { choice.accessoryView = interrupt }
        choice.addButton(withTitle: "Review Signed Stop…"); choice.addButton(withTitle: "Cancel")
        guard choice.runModal() == .alertFirstButtonReturn else { return }
        let epoch = generation
        controlWorking = true; render(busy: true)
        task = Task { [weak self] in
            guard let self else { return }
            var review: AstationRecoveryCoordinator.ServiceControlReview?
            defer { if epoch == generation { controlWorking = false; render() } }
            do {
                let current = { [weak self] in self?.contextCurrent?() == true && !Task.isCancelled }
                let value = try await coordinator.prepareServiceControl(record, portal: portal, interruptOnly: interruptOnly,
                    interruptRunning: interrupt.state == .on, current: current)
                review = value
                guard current() else { throw RemoteChannelError.staleLink }
                try coordinator.requireControlChange(value.request)
                let confirm = NSAlert()
                confirm.messageText = interruptOnly ? "Confirm interruption" : "Confirm revocation"
                confirm.informativeText = "\(value.integrationName)\nPrincipal: \(value.body.principal)\nStation: \(value.stationOrigin)\n"
                    + "Action: \(value.body.action)\nInterrupt running tasks: \(value.body.interruptRunning == true || interruptOnly ? "Yes" : "No")\n"
                    + "Record: \(value.recordID)\n\nApprove this exact stop with Touch ID or your password."
                confirm.addButton(withTitle: "Confirm on This Mac…"); confirm.addButton(withTitle: "Cancel")
                guard confirm.runModal() == .alertFirstButtonReturn else {
                    try coordinator.cancelUnsignedControl(value)
                    return
                }
                let result = try await coordinator.commitServiceControl(value, portal: portal, current: current)
                guard epoch == generation else { return }
                status.stringValue = Self.controlStatus(result)
                observeControlDelivery()
            } catch {
                // Signed records cannot be cancelled; the protected outbox retains them.
                if let review { try? coordinator.cancelUnsignedControl(review) }
                fail(error, epoch: epoch)
            }
        }
    }

    private func observeControlDelivery() {
        guard coordinator?.delegatedControlsAvailable == true else { return }
        let epoch = generation
        coordinator?.onControlDelivery = { [weak self] result in
            guard let self, epoch == self.generation, self.contextCurrent?() == true, !self.controlWorking,
                  self.records.indices.contains(self.picker.indexOfSelectedItem),
                  result.stationOrigin == self.records[self.picker.indexOfSelectedItem].stationOrigin,
                  let body = try? parseControlRecord(recordJson: result.recordJSON),
                  body.integrationId == self.records[self.picker.indexOfSelectedItem].id else { return }
            self.status.stringValue = Self.controlStatus(result)
        }
    }

    static func controlStatus(_ delivery: RemoteControlDelivery) -> String {
        let station = delivery.stationStored ? "Station stored the signed stop." : "Station delivery pending; the signed stop is saved for retry."
        let portal: String
        if delivery.portalMirror == nil { portal = "" }
        else if let refusal = delivery.portalRefusal {
            switch refusal {
            case .tooLate: portal = " Agora.Build mirror settled: the interruption window has ended."
            case .stationRemoved: portal = " Agora.Build mirror settled: this Station was removed."
            }
        } else {
            portal = delivery.portalMirrored ? " Agora.Build revocation is confirmed."
                : " Agora.Build revocation is pending and will retry."
        }
        return station + portal + " Host application is not confirmed by these receipts."
    }

    private static func requestTitle(_ record: PortalIntegrationRecord) -> String {
        let state = record.state == "waiting_for_host" ? "approved; waiting for host"
            : record.state.replacingOccurrences(of: "_", with: " ")
        return "\(record.name) · \(state)"
    }

    private func refreshRemovedServiceStatus() {
        revocationRefresh?.cancel(); revocationRefresh = nil
        guard records.indices.contains(picker.indexOfSelectedItem), let portal, let log else { return }
        let record = records[picker.indexOfSelectedItem]
        guard record.state == "revoking",
              (try? AstationRecoveryCoordinator.serviceRemovalComplete(record: record, log: log)) == true else { return }
        let epoch = generation
        let current = { [weak self] in
            guard let self, self.generation == epoch, self.contextCurrent?() == true,
                  self.records.indices.contains(self.picker.indexOfSelectedItem) else { return false }
            return self.records[self.picker.indexOfSelectedItem].id == record.id
        }
        revocationRefresh = Task { [weak self] in
            do {
                let complete = try await IntegrationRevocationRefresh.run(record: record, current: current,
                    fetch: { try await portal.owned(stationOrigin: record.stationOrigin) },
                    update: { [weak self] next in
                        guard let self, current() else { return }
                        let index = self.picker.indexOfSelectedItem
                        self.records[index] = next
                        self.picker.item(at: index)?.title = Self.requestTitle(next)
                        self.status.stringValue = self.selectedRequestGuidance()
                        self.render()
                    })
                if !complete, let self, current(), !Task.isCancelled {
                    self.status.stringValue = "Service removed from the verified account log. Station cleanup is still pending. Load requests to check again."
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, current(), !Task.isCancelled else { return }
                self.status.stringValue = "Service removed from the verified account log. Could not refresh Station cleanup status. Load requests to try again."
            }
        }
    }

    private func showReview(_ approval: RemoteServiceApproval) throws {
        let value = try RemoteServiceReview(approval: approval)
        showScope(hosts: value.hosts, sessions: value.sessions, projects: value.projects, approved: false)
        reviewText.stringValue = "\(IntegrationAccessNotice.disclosure(stationOrigin: approval.stationOrigin))\n\nAccount: \(approval.ownerAccount)\nStation: \(approval.stationOrigin)\nActions: \(value.operations.joined(separator: ", "))\nHosts: \(value.hosts.joined(separator: ", "))\nSessions: \(value.sessions?.joined(separator: ", ") ?? "All on allowed hosts")\nProjects: \(value.projects?.joined(separator: ", ") ?? "All on allowed hosts")\nExpires: \(value.expiresAt.formatted())\nService: \(value.serviceID)\nKey SHA-256: \(approval.fingerprint)\nAccount root: \(approval.genesisHash)\nPrevious entry: \(value.predecessor)"
        if approval.sdkPublicKeyJSON != nil {
            reviewText.stringValue = "SDK-held signing key. Compare the key fingerprint with the SDK holder’s copy.\n\n" + reviewText.stringValue
        } else if approval.restrictedSessions != nil {
            reviewText.stringValue = "Restrict session access.\n\n" + reviewText.stringValue
        } else if let previous = approval.previousExpiry {
            let prior = Date(timeIntervalSince1970: Double(previous) / 1_000)
            reviewText.stringValue = "Renew service access. Previous expiration " + prior.formatted() + ".\n\n" + reviewText.stringValue
        }
        enrollmentParticipants = nil
        if !value.requiredHostFeatures.isEmpty {
            do {
                guard let coordinator, let log else { throw RemoteVerifierGateError.staleMembership }
                let participants = try coordinator.enrollmentParticipants(for: approval, log: log)
                enrollmentParticipants = .success(participants)
                reviewText.stringValue += "\n\nConfirm these are all the Stations and verifier processes for this account. Include offline devices.\n"
                    + participants.rows.joined(separator: "\n")
            } catch {
                enrollmentParticipants = .failure(error)
            }
        }
    }

    struct ApprovedScope: Equatable {
        let hosts: [String]
        let sessions: [String]?
        let projects: [String]?
        var canRestrictSessions: Bool { sessions.map { $0.count > 1 } ?? true }
    }

    /// Resolve the Portal fingerprint against active membership verified by the
    /// shared core. Portal status alone cannot supply an approved host scope.
    static func approvedScope(record: PortalIntegrationRecord, log: MembershipLog,
                              now: HostClock = AstationRecoveryCoordinator.clock()) throws -> ApprovedScope? {
        guard ["provisioning", "waiting_for_host", "ready"].contains(record.state),
              let fingerprint = record.r9Svc else { return nil }
        let log = log.snapshot()
        _ = try log.advance(now: now)
        guard log.frozen() == nil else { return nil }
        let matches = try log.members().filter { member in
            guard member.kind == "service", member.status == .active, (member.expiresAt ?? 0) > now.wallMs else { return false }
            return try RemoteServiceKeyFingerprint.compute(member.authKey) == fingerprint
        }
        guard matches.count == 1, let scopeJSON = matches[0].scopeJson,
              let scope = try JSONSerialization.jsonObject(with: Data(scopeJSON.utf8)) as? [String: Any],
              let hosts = scope["hosts"] as? [String] else { return nil }
        return ApprovedScope(hosts: hosts, sessions: scope["sessions"] as? [String], projects: scope["projects"] as? [String])
    }

    private func showSelectedScope() {
        approvedScope = nil
        guard records.indices.contains(picker.indexOfSelectedItem), let log else { return }
        let record = records[picker.indexOfSelectedItem]
        approvedScope = try? Self.approvedScope(record: record, log: log)
        showScope(hosts: approvedScope?.hosts ?? [], sessions: approvedScope?.sessions,
                  projects: approvedScope?.projects, approved: record.state != "awaiting_approval")
    }

    private func showScope(hosts selected: [String], sessions allowedSessions: [String]?,
                           projects allowedProjects: [String]?, approved: Bool) {
        for child in hosts.arrangedSubviews { hosts.removeArrangedSubview(child); child.removeFromSuperview() }
        let enrolled = log.flatMap { try? Self.hostIDs($0) } ?? []
        hostButtons = Set(enrolled + selected).sorted().map { id in
            let button = NSButton(checkboxWithTitle: id, target: self, action: #selector(hostSelectionChanged))
            button.state = selected.contains(id) ? .on : .off
            hosts.addArrangedSubview(button)
            return (id, button)
        }
        sessions.stringValue = allowedSessions?.joined(separator: ", ") ?? (approved && approvedScope != nil ? "All sessions on approved hosts" : "")
        projects.stringValue = allowedProjects?.joined(separator: ", ") ?? (approved && approvedScope != nil ? "All projects on approved hosts" : "")
    }
    private func fail(_ error: Error, epoch: UUID) {
        guard epoch == generation else { return }
        if error as? RemoteRecoveryTransportError == .recordNotFound, log == nil, coordinator != nil {
            securityMissingOnStation = true
        }
        if error as? AccountLoginError == .signInRequired {
            status.stringValue = "Authorization needs to be renewed. Click Load Requests to sign in and refresh integration access."
            render(); return
        }
        status.stringValue = Self.approvalFailureMessage(error, records: records, log: log,
            renewing: approval?.previousExpiry != nil && approval?.restrictedSessions == nil ? approval?.integrationID : nil)
        render()
    }

    static func approvalFailureMessage(_ error: Error, records: [PortalIntegrationRecord], log: MembershipLog?,
                                      renewing integrationID: String? = nil) -> String {
        guard let gateError = error as? RemoteVerifierGateError, case .expiredEnrolledService(let id) = gateError,
              let member = log?.member(deviceId: id), let fingerprint = try? RemoteServiceKeyFingerprint.compute(member.authKey),
              let record = records.first(where: { "svc-" + $0.id == id && $0.r9Svc == fingerprint }) else {
            return error.localizedDescription
        }
        if integrationID == record.id {
            return "Renewal is waiting for fresh verifier evidence for “\(record.name)”. Its earlier signed grant has expired."
        }
        var message = "“\(record.name)” has expired and is still on the account device list. "
        if !["revoking", "revoked"].contains(record.state) {
            message += "To retire it, revoke that integration in Agora.Build. "
        }
        return message + "Choose Review Changed Request to leave this draft, then select “\(record.name)” and choose Remove Revoked Access."
    }
    private func selectedRenewalAvailable() -> Bool {
        guard records.indices.contains(picker.indexOfSelectedItem), let log else { return false }
        return (try? records[picker.indexOfSelectedItem].extendsSignedService(in: log,
            at: AstationRecoveryCoordinator.clock().wallMs)) == true
    }

    private func selectedRequestGuidance() -> String {
        guard records.indices.contains(picker.indexOfSelectedItem) else { return "No integrations are available on this Station." }
        let selected = records[picker.indexOfSelectedItem]
        if selected.pendingHostRevocation == true {
            return "Agora.Build revoked access. Some Atem hosts have yet to confirm revocation."
        }
        if selected.stationRemoved == true {
            return "This integration's Station was removed."
        }
        if selectedRenewalAvailable() {
            return "Agora.Build extended this integration. Review the new expiration to renew its signed access."
        }
        switch selected.state {
        case "waiting_for_host":
            return "Access is approved and saved. Waiting for an approved Atem host to connect to this Station."
        case "provisioning":
            return "Access is already approved. The Station is preparing this integration."
        case "ready":
            return "Access is approved and saved. The Station reports this integration as ready."
        case "revoking", "revoked":
            if let log, (try? AstationRecoveryCoordinator.serviceRemovalComplete(record: records[picker.indexOfSelectedItem], log: log)) == true {
                return records[picker.indexOfSelectedItem].state == "revoked"
                    ? "Access revoked. The service is removed from the verified account log and Station cleanup is complete."
                    : "The service is removed from the verified account log. Waiting for the Station to confirm cleanup."
            }
            return "Access has been revoked. Remove its service from the verified account log to complete cleanup."
        case "awaiting_approval":
            return "Choose the allowed hosts, then review access."
        default:
            return "Integration status: \(records[picker.indexOfSelectedItem].state.replacingOccurrences(of: "_", with: " ")). Load requests to refresh."
        }
    }
    private static func items(_ text: String) -> [String]? {
        let values = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return values.isEmpty ? nil : values
    }
    private static func hostIDs(_ log: MembershipLog) throws -> [String] {
        let ids = try log.entries().compactMap { entry -> String? in
            let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
            return (body?["host"] as? [String: Any])?["host_id"] as? String
        }
        return Set(ids).filter { log.host(hostId: $0) != nil }.sorted()
    }
}

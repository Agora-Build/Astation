import AppKit
import AtemClient
import AstationRemote
import Combine

@MainActor
final class HostSenderAccessWindowController: NSWindowController, NSWindowDelegate {
    enum SessionSupport {
        case disconnected
        case lastObserved(HostMessagingObservation)
        case canOpen
        case session(AtemSessionClient.ConnectionStatus)
        case observed(HostMessagingObservation)
        case checking, checkFailed

        var message: String {
            switch self {
            case .disconnected: return "This Mac has no verified connection to this host."
            case .lastObserved(let observation):
                let date = observation.observedAt.formatted(date: .abbreviated, time: .shortened)
                return "This Mac has no verified connection to this host.\nLast checked " + date + " · " + observation.state.label
            case .canOpen: return "Open a session to check host messaging support."
            case .session(let status) where status.phase == .ready:
                return "Messaging support is unconfirmed for the reviewed device list."
            case .session(let status): return status.message
            case .observed(let observation): return observation.state.description
            case .checking: return "Checking this host's messaging setting..."
            case .checkFailed: return "Could not read this host's messaging setting. Click Refresh to try again."
            }
        }

        var actionTitle: String? {
            switch self {
            case .canOpen: return "Open Session"
            case .session(let status) where status.canReconnect && !status.unsupportedVersion: return "Retry Session"
            default: return nil
            }
        }
    }

    struct Row: Equatable {
        let hostID: String
        let projects: [String]
        let hasMessagingKey: Bool
        let hasMessagingPeer: Bool
        let revoked: Bool
        let removed: Bool
        let latestRevokeSeq: UInt64?

        var enrollment: String {
            if removed { return revoked ? "Removed and revoked" : "Removed" }
            if revoked { return "Revoked" }
            if !hasMessagingKey { return "Needs messaging key" }
            if projects.isEmpty { return "Needs project" }
            return hasMessagingPeer ? "Enrolled" : "Needs messaging peer"
        }

        /// `stationNotice` follows the session line, so "Host messaging is turned on." never stands without it.
        func details(session: SessionSupport, stationNotice: String? = nil) -> String {
            if removed { return "This host was removed from the device list." }
            let key = hasMessagingKey ? "Messaging key confirmed" : "Messaging key awaiting confirmation"
            let projectList = "Projects: " + (projects.isEmpty ? "None" : projects.joined(separator: ", "))
            var lines = [key, projectList]
            if !revoked && hasMessagingKey && !projects.isEmpty && !hasMessagingPeer {
                lines.append("Two-way messaging requires another authorized host with a confirmed key and shared message, notify and prompt permissions.")
            }
            return (lines + [session.message] + [stationNotice].compactMap { $0 }).joined(separator: "\n")
        }
    }

    /// What the Station's binding of the list means for host messaging; nil when there's nothing to add.
    static func bindingNotice(_ binding: RemoteStationListBinding?) -> String? {
        switch binding {
        case .neverBound?, .unbound?:
            return "This Station won't deliver host messages until this device list is bound to your Agora.Build account. " +
                "Open Settings > Account > Review Station Ownership… and choose Review Binding…"
        case .otherAccount?:
            return "This device list is bound to another Agora.Build account at this Station. " +
                "To review it, open Settings > Account > Review Station Ownership…"
        case .unavailable?:
            return "This Station can't confirm this device list's binding right now, so host messages may not be delivered. " +
                "Click Refresh to check again."
        case .bound?, .notRequired?, .unknown?, nil:
            return nil
        }
    }

    private let hub: AstationHubManager
    private let hosts = NSPopUpButton()
    private let details = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let openSession = NSButton(title: "Open Session", target: nil, action: nil)
    private let servers = NSButton(title: "Review Station Servers...", target: nil, action: nil)
    private let processes = NSButton(title: "Review Member Processes...", target: nil, action: nil)
    private let checkProcesses = NSButton(title: "Check Live Processes", target: nil, action: nil)
    private let revoke = NSButton(title: "Revoke...", target: nil, action: nil)
    private let readmit = NSButton(title: "Readmit...", target: nil, action: nil)
    private let interrupt = NSButton(title: "Interrupt...", target: nil, action: nil)
    private let enrollKey = NSButton(title: "Confirm Messaging Key...", target: nil, action: nil)
    private let createProject = NSButton(title: "Create Messaging Project...", target: nil, action: nil)
    private let restrictProject = NSButton(title: "Edit or Remove Project...", target: nil, action: nil)
    private let resume = NSButton(title: "Continue Saved Change...", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel Unsigned Change", target: nil, action: nil)
    private var rows: [Row] = []
    private var projects: [ProjectInfo] = []
    private var reviewedHead: LogHead?
    private var verifierMembers: [String] = []
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var coordinator: AstationRecoveryCoordinator?
    private var current: (() -> Bool)?
    private var connectionUpdates: AnyCancellable?
    private let history = HostMessagingHistory(defaults: .standard)
    private var historyScopes: [String: HostMessagingHistory.Scope] = [:]
    private var pending: RemoteHostSenderReview?
    private var pendingInterrupt: AstationRecoveryCoordinator.HostInterruptReview?
    /// Set when the committed list moved while a task or dialog still used the shown one; says why on follow.
    private var staleNotice: String?
    /// Opens Settings > Integrations with this integration selected.
    var openIntegration: ((String) -> Void)?
    private var dialogs = 0
    private var listBinding: RemoteStationListBinding?
    private var bindingRead: Task<Void, Never>?

    init(hub: AstationHubManager) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Host Sending Access"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let intro = NSTextField(wrappingLabelWithString:
            "Manage which Atem hosts can send work to other hosts on your account. Previously accepted work can keep running until you revoke the sender or interrupt it.")
        let actions = NSStackView(views: [openSession, revoke, readmit, interrupt, refresh])
        actions.spacing = 8
        let savedActions = NSStackView(views: [resume, cancel])
        savedActions.spacing = 8
        let stack = NSStackView(views: [intro, hosts, details, NSStackView(views: [enrollKey, createProject, restrictProject]), actions, savedActions,
            NSStackView(views: [servers, processes, checkProcesses]), status])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        guard let content = window.contentView else { return }
        content.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor),
            details.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hosts.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        status.textColor = .secondaryLabelColor
        status.isSelectable = true
        hosts.target = self; hosts.action = #selector(selectedHost)
        hosts.setAccessibilityLabel("Host sender")
        for (button, action) in [(refresh, #selector(reload)), (openSession, #selector(checkHostSession)), (servers, #selector(reviewServers)),
            (processes, #selector(reviewProcesses)), (checkProcesses, #selector(inspectLiveProcesses)), (revoke, #selector(revokeHost)),
            (readmit, #selector(readmitHost)), (interrupt, #selector(interruptHost)),
            (resume, #selector(resumeChange)), (cancel, #selector(cancelChange)), (enrollKey, #selector(confirmMessagingKey)),
            (createProject, #selector(createMessagingProject)), (restrictProject, #selector(restrictMessagingProject))] {
            button.bezelStyle = .rounded; button.target = self; button.action = action
        }
        NotificationCenter.default.addObserver(self, selector: #selector(connectionChanged),
            name: AstationR9Connection.messagingConnectionChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(membershipCommitted(_:)),
            name: .membershipCommitted, object: nil)
        let routes = hub.$connectedClients.map { $0.filter { $0.clientType == "Atem" } }
            .removeDuplicates { previous, current in
                previous.elementsEqual(current) { lhs, rhs in
                    lhs.id == rhs.id && lhs.atemId == rhs.atemId && lhs.authenticationSessionId == rhs.authenticationSessionId
                        && lhs.isFocused == rhs.isFocused && lhs.connectedAt == rhs.connectedAt
                }
            }
        connectionUpdates = routes.combineLatest(hub.$sessionStatusByClientId.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.connectionChanged() }
        for name in [Notification.Name.accountLoginChanged, .serverInfoChanged, .relayIdentityKeyChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(contextChanged), name: name, object: nil)
        }
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { task?.cancel(); bindingRead?.cancel(); NotificationCenter.default.removeObserver(self) }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.center(); window?.makeKeyAndOrderFront(sender)
        if let previous = task {
            Task { [weak self] in
                await previous.value
                guard let self, window?.isVisible == true else { return }
                reload()
            }
        } else { reload() }
    }

    func windowWillClose(_ notification: Notification) {
        generation = UUID(); task?.cancel()
        clearReview()
        status.stringValue = ""
        render()
    }

    private func clearReview() {
        historyScopes.removeAll()
        current = nil; coordinator = nil; reviewedHead = nil; staleNotice = nil
        bindingRead?.cancel(); bindingRead = nil; listBinding = nil
        rows = []; projects = []; verifierMembers = []; pending = nil; pendingInterrupt = nil; hosts.removeAllItems()
    }

    @objc private func contextChanged() {
        guard window?.isVisible == true, current?() == false else { return }
        generation = UUID(); task?.cancel()
        clearReview()
        status.stringValue = Refusal.notLoaded.message
        render()
    }

    @objc private func connectionChanged() {
        if window?.isVisible == true, current?() == true { render() }
    }

    /// Another window, a phone manager or a host's link moved the list this window shows.
    @objc private func membershipCommitted(_ notification: Notification) {
        guard let coordinator, notification.object as? AstationRecoveryCoordinator === coordinator,
              window?.isVisible == true, current?() == true, coordinator.committedHead != reviewedHead else { return }
        // Work already under way started from the earlier list, so it needs redoing.
        staleNotice = task == nil && dialogs == 0 ? Self.listChangedNotice : Refusal.listChanged.message
        settle()
    }

    /// Shows the committed list once no task or dialog still works from the earlier one.
    private func settle() {
        guard let notice = staleNotice, task == nil, dialogs == 0 else { return }
        staleNotice = nil
        guard window?.isVisible == true, let coordinator, current?() == true, coordinator.committedHead != reviewedHead else { return }
        do {
            try populate(log: coordinator.committedHostSenderMembership(), coordinator: coordinator)
            status.stringValue = notice
        } catch {
            clearReview()
            status.stringValue = error.localizedDescription
        }
        render()
    }

    private func finishTask() {
        task = nil
        render()
        settle()
    }

    /// A dialog outside a task. A list that moves meanwhile is followed once the action is done with it.
    private func runDialog(_ alert: NSAlert) -> NSApplication.ModalResponse {
        dialogs += 1
        defer {
            dialogs -= 1
            Task { [weak self] in self?.settle() }
        }
        return alert.runModal()
    }

    /// Why an action can't run now. The status line says so rather than the click doing nothing.
    enum Refusal: Equatable {
        case busy, notLoaded, inactive, savedChange, listChanged
        case waiting([String])

        var message: String {
            switch self {
            case .busy: return "Another change or check is still running. Wait for it to finish, then try again."
            case .notLoaded: return "Account or Station access changed. Refresh to review host sending access."
            case .inactive: return "Bring Astation to the front, then try again."
            case .savedChange: return "Continue or cancel the saved change first."
            case .listChanged: return "The device list changed. Choose Refresh, then try again. Review member processes only if Astation asks."
            case .waiting(let hosts):
                return "Waiting for " + hosts.joined(separator: " and ") + " to connect at the current device list. " +
                    (hosts.count == 1 ? "Keep it" : "Keep them") + " online and choose Refresh."
            }
        }

        /// The first reason a change reviewed at `reviewed` can't start, or nil when it can.
        static func change(busy: Bool, reviewed: LogHead?, committed: LogHead?, savedChange: Bool) -> Refusal? {
            if busy { return .busy }
            guard let reviewed else { return .notLoaded }
            // A change is drafted from the shown list, so one from an earlier list can't be signed.
            if reviewed != committed { return .listChanged }
            return savedChange ? .savedChange : nil
        }
    }

    static let listChangedNotice = "The device list changed. Only devices or integrations it added or changed need a new process review."
    static let inactiveReviewText = "Nothing was signed because Astation wasn't the front app when the change was ready to review. Keep Astation in front until the review appears, then try again."

    private func refuse(_ refusal: Refusal) {
        status.stringValue = refusal.message
        if refusal == .listChanged {
            staleNotice = refusal.message
            settle()
        }
        render()
    }

    /// Whether the window can start work now; otherwise the status line says why.
    private func canAct(foreground: Bool = false) -> Bool {
        if task != nil { refuse(.busy) }
        else if coordinator == nil || current?() != true { refuse(.notLoaded) }
        else if foreground && !NSApp.isActive { refuse(.inactive) }
        else { return true }
        return false
    }

    /// The shown list when a change can start from it; otherwise says why, following a list that moved.
    private func changeHead(savedChangeAllowed: Bool = false) -> LogHead? {
        let loaded = coordinator != nil && current?() == true ? reviewedHead : nil
        if let refusal = Refusal.change(busy: task != nil, reviewed: loaded, committed: coordinator?.committedHead,
                                        savedChange: !savedChangeAllowed && (pending != nil || pendingInterrupt != nil)) {
            refuse(refusal)
            return nil
        }
        return reviewedHead
    }

    /// Whether a change reviewed at `head` can still start once its dialogs close.
    private func canStart(at head: LogHead, savedChangeAllowed: Bool = false) -> Bool {
        guard let shown = changeHead(savedChangeAllowed: savedChangeAllowed) else { return false }
        if shown != head { refuse(.listChanged) }
        return shown == head
    }

    static func senderRows(log: MembershipLog) throws -> [Row] {
        try RemoteHostSenderAccess.rows(in: log).map { row in
            Row(hostID: row.host, projects: row.projects, hasMessagingKey: row.keyID != nil,
                hasMessagingPeer: row.hasMessagingPeer, revoked: row.revoked, removed: row.removed,
                latestRevokeSeq: try AstationRecoveryCoordinator.latestHostSenderRevocation(log: log, hostID: row.host))
        }
    }

    static func explanation(_ review: RemoteHostSenderReview) -> String {
        switch review.operation {
        case .revoke(let interrupt):
            return "Revoke \(review.hostID) as a sender. Queued work from this host is cancelled. " +
                (interrupt ? "Also request interruption of its running tasks. An interruption is not a guarantee that the tasks stopped."
                    : "Tasks already running are not interrupted.")
        case .readmit:
            return "Readmit \(review.hostID) as a sender. Only newly sent work can be accepted. Cancelled tasks do not return."
        }
    }

    /// An expired service still on the device list, with its Agora.Build integration when one matches its key.
    struct ExpiredService: Equatable {
        let id: String
        let name: String?
        let revoked: Bool
        var integrationID: String? = nil
    }

    static func expiredServices(log: MembershipLog?, records: [PortalIntegrationRecord], nowMs: UInt64) -> [ExpiredService] {
        guard let log else { return [] }
        return log.members().filter { $0.status == .active && $0.kind == "service" && ($0.expiresAt.map { $0 <= nowMs } ?? false) }
            .map { member in
                let record = IntegrationApprovalViewController.listedServiceRecord(member.deviceId, records: records, log: log)
                return ExpiredService(id: member.deviceId, name: record?.name,
                    revoked: record.map { ["revoking", "revoked"].contains($0.state) } ?? false, integrationID: record?.id)
            }
    }

    /// Agora.Build offers Revoke only before an integration is revoked, so don't ask for it again.
    private static func removalSteps(_ service: ExpiredService) -> String {
        guard let name = service.name else {
            return "Revoke its integration in Agora.Build if it isn't revoked yet, then remove its revoked access in Integrations."
        }
        let remove = "open Integrations, select “\(name)” and choose Remove Revoked Access."
        return service.revoked ? "It's already revoked in Agora.Build, so " + remove : "Revoke it in Agora.Build, then " + remove
    }

    /// Refusals whose alert can name expired services and their integrations.
    static func mentionsServices(_ error: Error) -> Bool {
        if error is AstationRecoveryCoordinator.ProcessReviewsRequired { return true }
        if case .expiredEnrolledService? = error as? RemoteVerifierGateError { return true }
        return false
    }

    private static func label(_ service: ExpiredService) -> String {
        service.name.map { "“\($0)” (\(service.id))" } ?? service.id
    }

    /// A device-list change stops before its review when a verifier hasn't confirmed support. The status line
    /// alone reads as a dead button, so these refusals also get an alert saying what to do. `integration` is the
    /// first expired service it lists that Integrations can select.
    static func blockedChangeAlert(_ error: Error, expired: [ExpiredService] = []) -> (title: String, text: String, integration: String?)? {
        let resetNote = "Removing an expired service doesn't reset the process reviews of other devices."
        if let required = error as? AstationRecoveryCoordinator.ProcessReviewsRequired {
            // An expired service can't report, so reviewing it won't help.
            let lapsed = expired.filter { required.members.contains($0.id) }
            let review = required.members.filter { id in !lapsed.contains { $0.id == id } }
            let removals = lapsed.map { "• " + label($0) + ": " + removalSteps($0) }.joined(separator: "\n")
            let integration = lapsed.lazy.compactMap(\.integrationID).first
            guard !review.isEmpty else {
                return ("Remove expired services first",
                    "These services have expired and are still on the account device list (revision \(required.revision)):\n\n" +
                    removals + "\n\n" + resetNote, integration)
            }
            return ("Review member processes first",
                "Astation signs this change only after the processes of every Astation on the account are reviewed for the current device list (revision \(required.revision)) and report. These need a current review:\n\n" +
                review.map { "• " + $0 }.joined(separator: "\n") +
                "\n\nChoose Review Member Processes… for each one, and keep each device's Astation open while you confirm so its processes can report. A review stays valid across later device-list changes that leave that device's entry unchanged." +
                (removals.isEmpty ? "" : "\n\nThese services have expired. Remove them instead of reviewing them:\n\n" + removals),
                integration)
        }
        guard let gate = error as? RemoteVerifierGateError else { return nil }
        if case .expiredEnrolledService(let id) = gate, let service = expired.first(where: { $0.id == id }), service.name != nil {
            return ("This change can't be signed yet",
                label(service) + " has expired and is still on the account device list. " + removalSteps(service) + " " + resetNote,
                service.integrationID)
        }
        switch gate {
        case .unconfirmedHosts(let ids):
            return ("Waiting for Atem hosts",
                "Astation signs a device-list change only after every Atem host on the account confirms, over a live session with this Mac, that it supports the change. These hosts haven't:\n\n" +
                ids.map { "• " + $0 }.joined(separator: "\n") +
                "\n\nStart each one with a current Atem and keep it online, or remove the hosts you no longer use: on a phone manager, open Account, then Paired hosts, and choose Remove host from the host's menu.", nil)
        case .unconfirmedVerifiers, .invalidInventory, .downgradedInventory, .invalidRoster, .expiredEnrolledService,
             .processConflict, .processMismatch:
            return ("This change can't be signed yet", gate.localizedDescription, nil)
        case .staleMembership, .staleConnection, .expiredProposedService, .unsupportedEntry:
            return nil
        }
    }

    /// Why a messaging button is disabled, given the window could review a change; nil when it isn't.
    /// These inputs are the buttons' whole enablement beyond that.
    static func messagingHints(hasKey: Bool, hostReady: Bool, peerReady: Bool, revoked: Bool) -> (enroll: String?, project: String?) {
        let connect = "Connect this host with an Atem that supports host messaging first."
        let enroll = hasKey ? "This host's messaging key is already confirmed." : hostReady ? nil : connect
        let project = revoked ? "This host is revoked as a sender."
            : !hasKey ? "Confirm this host's messaging key first."
            : !hostReady ? connect
            : peerReady ? nil : "Confirm a messaging key on a second connected host first."
        return (enroll, project)
    }

    static func interruptExplanation(_ review: AstationRecoveryCoordinator.HostInterruptReview) -> String {
        let stations = [review.stationOrigin] + review.additionalStationOrigins
        return "Request interruption of tasks sent by \(review.hostID) before revoke #\(review.body.revokeSeq ?? 0). " +
        "New work accepted after a readmit is unaffected. Delivery through this Station does not confirm that tasks stopped " +
        "or that other Stations received the request.\n\nStations to receive this request:\n" + stations.joined(separator: "\n") + "\nRecord: \(review.recordID)"
    }

    @objc private func reload() {
        guard task == nil else { refuse(.busy); return }
        let previous = current?() == true ? selectedRow?.hostID : nil
        clearReview()
        generation = UUID()
        status.stringValue = "Loading device list..."
        let epoch = generation, origin = hub.stationRelayUrl
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            do {
                try await hub.prepareAccountSecurityAccess()
                guard let owner = hub.signedInAccount, let issuer = hub.portalSettings?.issuer,
                      generation == epoch, hub.stationRelayUrl == origin else { throw AccountLoginError.changed }
                let accountEpoch = hub.integrationAccountGeneration
                let active: () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return generation == epoch && window?.isVisible == true && hub.integrationAccountGeneration == accountEpoch &&
                        hub.stationRelayUrl == origin && hub.signedInAccount == owner && hub.portalSettings?.issuer == issuer && !hub.accountSignInRequired
                }
                let coordinator = try hub.recoveryCoordinator()
                let log: MembershipLog
                do { log = try await coordinator.hostSenderMembership(checkMessagingStation: true) }
                catch RemoteRecoveryError.requiresReview {
                    guard let line = coordinator.platformVerifierLine else { throw RemoteRecoveryError.requiresReview }
                    if generation == epoch { status.stringValue = Self.platformReviewText(member: coordinator.managerID, line: line) }
                    return
                }
                guard active(), !Task.isCancelled else { throw AccountLoginError.changed }
                self.coordinator = coordinator; current = active
                try populate(log: log, coordinator: coordinator, previous: previous)
                status.stringValue = coordinator.hostSenderControlsAvailable || coordinator.hostMessagingEnrollmentAvailable
                    ? "Changes require Touch ID or your Mac password."
                    : "Host sending controls are not enabled for this account."
                readBinding(coordinator, active: active)
            } catch { if generation == epoch { status.stringValue = error.localizedDescription } }
        }
        render()
    }

    /// Read apart from the reload task, so a slow or failed reply never holds the window's controls.
    private func readBinding(_ coordinator: AstationRecoveryCoordinator, active: @escaping () -> Bool) {
        bindingRead?.cancel()
        bindingRead = Task { [weak self] in
            let binding = await coordinator.stationListBinding()
            guard let self, !Task.isCancelled, active() else { return }
            listBinding = binding
            render()
        }
    }

    /// A Mac without the manager role has no controls here; it shows what a manager reviews instead.
    static func platformReviewText(member: String, line: String) -> String {
        "This Mac doesn't manage this account, so a manager reviews its processes. On a manager, choose " +
            "Review Member Processes…, select " + member + ", and enter:\n\n" + line +
            "\n\nThe ID changes whenever Astation restarts. Keep Astation open here while the manager signs."
    }

    private var selectedRow: Row? {
        rows.indices.contains(hosts.indexOfSelectedItem) ? rows[hosts.indexOfSelectedItem] : nil
    }

    private func populate(log: MembershipLog, coordinator: AstationRecoveryCoordinator, previous: String? = nil) throws {
        verifierMembers = log.members().filter { $0.status == .active && ["native", "service"].contains($0.kind) }
            .map(\.deviceId).sorted()
        let selection = previous ?? selectedRow?.hostID
        pending = try coordinator.pendingHostSenderReview()
        pendingInterrupt = try coordinator.pendingHostInterrupts().first
        rows = try Self.senderRows(log: log)
        historyScopes.removeAll()
        if let issuer = hub.portalSettings?.issuer {
            for row in rows {
                guard let host = log.host(hostId: row.hostID) else { continue }
                historyScopes[row.hostID] = HostMessagingHistory.Scope(station: coordinator.relayURL, issuer: issuer,
                    account: coordinator.accountID, genesis: log.genesisHash(), host: host)
            }
        }
        projects = log.projects()
        reviewedHead = log.head()
        hosts.removeAllItems()
        hosts.addItems(withTitles: rows.map { $0.hostID + " - " + $0.enrollment })
        if let index = rows.firstIndex(where: { $0.hostID == (pending?.hostID ?? pendingInterrupt?.hostID ?? selection) }) { hosts.selectItem(at: index) }
    }

    @objc private func selectedHost() { render() }
    private func reviewedMessagingLinks() -> [String: AstationR9Connection] {
        guard current?() == true, let head = reviewedHead else { return [:] }
        var links: [String: AstationR9Connection] = [:]
        for row in rows where !row.removed && (row.hostID == selectedRow?.hostID || row.hasMessagingKey && !row.revoked) {
            guard let link = hub.messagingLink(for: row.hostID, head: head) else { continue }
            link.checkMessagingStatus(review: generation)
            if let observation = link.messagingObservation, let scope = historyScopes[row.hostID] {
                history.record(observation, in: scope)
            }
            links[row.hostID] = link
        }
        return links
    }

    private func sessionSupport(for row: Row, link: AstationR9Connection?) -> SessionSupport {
        guard !row.removed, current?() == true, let coordinator else { return .disconnected }
        let scope = historyScopes[row.hostID]
        if let observation = link?.messagingObservation { return .observed(observation) }
        if let link, link.reportsMessagingStatus { return link.messagingStatusFailed ? .checkFailed : .checking }
        guard let context = hub.messagingSessionContext(for: row.hostID, account: coordinator.accountID) else {
            return scope.flatMap { history.last(in: $0) }.map(SessionSupport.lastObserved) ?? .disconnected
        }
        guard let status = hub.sessionStatusByClientId[context.route.clientId], status.phase != .offline else { return .canOpen }
        return .session(status)
    }

    @objc private func checkHostSession() {
        guard canAct(), let coordinator else { return }
        guard pending == nil, pendingInterrupt == nil else { refuse(.savedChange); return }
        // The button is hidden for a removed or already linked host.
        guard let row = selectedRow, !row.removed, let head = reviewedHead,
              hub.messagingLink(for: row.hostID, head: head) == nil else { render(); return }
        guard let context = hub.messagingSessionContext(for: row.hostID, account: coordinator.accountID),
              let client = hub.sessionClient(for: context.route.clientId, atemId: row.hostID) else {
            status.stringValue = SessionSupport.disconnected.message
            render(); return
        }
        client.retryFailedChannel()
        render()
    }

    private func render() {
        let row = selectedRow
        let links = reviewedMessagingLinks()
        let link = row.flatMap { links[$0.hostID] }
        let session = row.map { sessionSupport(for: $0, link: link) } ?? .disconnected
        details.stringValue = row?.details(session: session, stationNotice: Self.bindingNotice(listBinding))
            ?? (reviewedHead == nil ? "" : "No host senders.")
        let active = task == nil && current?() == true
        let ready = active && coordinator?.hostSenderControlsAvailable == true
        let interruptReady = active && coordinator?.delegatedControlsAvailable == true
        let hasSavedChange = pending != nil || pendingInterrupt != nil
        openSession.isHidden = session.actionTitle == nil
        openSession.title = session.actionTitle ?? "Open Session"
        openSession.isEnabled = active && !hasSavedChange
        let messaging = coordinator?.hostMessagingEnrollmentAvailable == true
        enrollKey.isHidden = !messaging
        createProject.isHidden = !messaging
        restrictProject.isHidden = !messaging
        let canReviewProject = messaging && task == nil && current?() == true && !hasSavedChange
        restrictProject.isEnabled = canReviewProject && !projects.isEmpty
        let canReview = canReviewProject && row?.removed == false
        let hostReady = link?.canEnrollMessaging == true
        enrollKey.isEnabled = canReview && row?.hasMessagingKey == false && hostReady
        let peerReady = rows.contains { peer in
            peer.hostID != row?.hostID && peer.hasMessagingKey && !peer.revoked &&
                links[peer.hostID]?.canEnrollMessaging == true
        }
        createProject.isEnabled = canReview && hostReady && row?.revoked == false && row?.hasMessagingKey == true && peerReady
        // A busy window or a saved change is no messaging reason, so it gets no hint.
        let hints = canReview ? row.map {
            Self.messagingHints(hasKey: $0.hasMessagingKey, hostReady: hostReady, peerReady: peerReady, revoked: $0.revoked)
        } : nil
        enrollKey.toolTip = enrollKey.isEnabled ? nil : hints?.enroll
        createProject.toolTip = createProject.isEnabled ? nil : hints?.project
        revoke.isEnabled = ready && row?.revoked == false && !hasSavedChange
        readmit.isEnabled = ready && row?.revoked == true && !hasSavedChange
        interrupt.isEnabled = interruptReady && row?.latestRevokeSeq != nil && !hasSavedChange
        resume.isHidden = !hasSavedChange; cancel.isHidden = !hasSavedChange
        resume.isEnabled = pending != nil ? ready : pendingInterrupt != nil && interruptReady
        cancel.isEnabled = resume.isEnabled
        hosts.isEnabled = task == nil && !hasSavedChange
        refresh.isEnabled = task == nil
        servers.isEnabled = task == nil && current?() == true && coordinator?.verifierRosterReviewAvailable == true
        processes.isEnabled = task == nil && current?() == true && coordinator?.processReviewAvailable == true && !verifierMembers.isEmpty
        checkProcesses.isEnabled = task == nil && current?() == true && coordinator != nil
    }

    /// The host's link at the shown list when it can take a messaging change; otherwise says why.
    private func enrollableLink(_ row: Row, head: LogHead) -> AstationR9Connection? {
        guard let link = hub.messagingLink(for: row.hostID, head: head) else {
            refuse(.waiting([row.hostID])); return nil
        }
        guard link.canEnrollMessaging else {
            status.stringValue = sessionSupport(for: row, link: link).message
            render(); return nil
        }
        return link
    }

    @objc private func confirmMessagingKey() {
        guard let head = changeHead(), let row = selectedRow, let link = enrollableLink(row, head: head) else { return }
        let id = row.hostID
        runMessagingChange(head: head, linkCurrent: { link.canEnrollMessaging && link.membershipHead == head }) {
            .enrollKey(host: id, key: try await link.requestMessagingKey())
        }
    }

    @objc private func createMessagingProject() {
        guard let head = changeHead(), let row = selectedRow else { return }
        let first = row.hostID
        let links = reviewedMessagingLinks().filter { $0.value.canEnrollMessaging }
        let peers = rows.filter { !$0.revoked && $0.hasMessagingKey && $0.hostID != first && links[$0.hostID] != nil }.map(\.hostID)
        let hint = Self.messagingHints(hasKey: row.hasMessagingKey, hostReady: true, peerReady: !peers.isEmpty, revoked: row.revoked).project
        guard !row.revoked, row.hasMessagingKey else { status.stringValue = hint ?? ""; render(); return }
        guard let firstLink = enrollableLink(row, head: head) else { return }
        guard !peers.isEmpty else { status.stringValue = hint ?? ""; render(); return }
        let other = NSPopUpButton()
        other.addItems(withTitles: peers)
        let name = NSTextField(string: "")
        name.placeholderString = "Project name"
        name.setAccessibilityLabel("Project name")
        other.setAccessibilityLabel("Second host")
        let form = NSStackView(views: [name, other])
        form.orientation = .vertical
        form.frame = NSRect(x: 0, y: 0, width: 360, height: 64)
        let alert = NSAlert()
        alert.messageText = "Create a messaging project"
        alert.informativeText = "Choose a second host to exchange messages with " + first + "."
        alert.accessoryView = form
        alert.addButton(withTitle: "Review"); alert.addButton(withTitle: "Cancel")
        guard runDialog(alert) == .alertFirstButtonReturn, let second = other.titleOfSelectedItem, canStart(at: head) else { return }
        let linked = { (link: AstationR9Connection) in link.membershipHead == head && link.canEnrollMessaging }
        let secondLink = links[second]
        let waiting = [linked(firstLink) ? nil : first, secondLink.map(linked) == true ? nil : second].compactMap { $0 }
        guard waiting.isEmpty, let secondLink else { refuse(.waiting(waiting)); return }
        let project = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        runMessagingChange(head: head, linkCurrent: { [firstLink, secondLink].allSatisfy(linked) }) {
            .createProject(name: project, hosts: [first, second])
        }
    }

    private func runMessagingChange(head: LogHead, linkCurrent: @escaping () -> Bool = { true },
        change: @escaping () async throws -> AstationRecoveryCoordinator.HostMessagingChange) {
        guard canStart(at: head), let coordinator, let current else { return }
        let epoch = generation
        let active = { current() && linkCurrent() && !Task.isCancelled }
        status.stringValue = "Checking host messaging access..."
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            var saved = false, inactive = false
            do {
                let action = try await change()
                try await hub.withHostMembershipCollector(for: coordinator, current: active) { collect in
                    try await coordinator.approveHostMessaging(action, expected: head, collect: collect, review: { request in
                        guard active(), let body = request.bodyJson else { return false }
                        guard NSApp.isActive else { inactive = true; return false }
                        return self.reviewMessagingChange(action, body: body, station: coordinator.relayURL)
                    }, current: active)
                }
                saved = true
                guard current() else { return }
                let updated = try await coordinator.hostSenderMembership()
                guard current() else { return }
                try populate(log: updated, coordinator: coordinator)
                status.stringValue = "Messaging access saved."
            } catch {
                guard generation == epoch else { return }
                // A list that moved underneath voids the change drafted from it, whatever the signing step then refused.
                if !saved && coordinator.committedHead != head { refuse(.listChanged); return }
                // The checks before the review can take a while; switching away meanwhile skips the review.
                if inactive { status.stringValue = Self.inactiveReviewText; return }
                status.stringValue = error.localizedDescription
                var expired: [ExpiredService] = []
                if Self.mentionsServices(error) {
                    let log = try? await coordinator.hostSenderMembership()
                    let records = (try? await hub.controlPortal().owned(stationOrigin: coordinator.relayURL)) ?? []
                    guard generation == epoch else { return }
                    expired = Self.expiredServices(log: log, records: records, nowMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
                }
                if let blocked = Self.blockedChangeAlert(error, expired: expired), let window {
                    let alert = NSAlert()
                    alert.messageText = blocked.title
                    alert.informativeText = blocked.text
                    // Opens and selects only: removing the service is its own confirmed signed change.
                    if let integration = blocked.integration, let open = openIntegration {
                        alert.addButton(withTitle: "Open Integrations")
                        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
                        alert.beginSheetModal(for: window) { response in
                            if response == .alertFirstButtonReturn { open(integration) }
                        }
                    } else {
                        alert.beginSheetModal(for: window, completionHandler: nil)
                    }
                }
            }
        }
        render()
    }

    private func reviewMessagingChange(_ action: AstationRecoveryCoordinator.HostMessagingChange, body: String, station: String) -> Bool {
        let alert = NSAlert()
        var reviewText = body
        switch action {
        case let .enrollKey(host, key):
            alert.messageText = "Confirm messaging key for " + host
            alert.informativeText = "Key ID " + ((try? encKid(encKey: key.publicKey)) ?? "") + " on " + station
        case let .createProject(name, hosts):
            alert.messageText = "Allow messaging in " + name
            alert.informativeText = hosts.joined(separator: " and ") + " can send messages, notifications and prompts to each other."
            if let notice = IntegrationAccessNotice.mailboxDisclosure(stationOrigin: station) {
                alert.informativeText += "\n\n" + notice
            }
        case let .restrictProject(project, hosts, operations):
            alert.messageText = "Restrict " + project.name + "?"
            alert.informativeText = "Queued tasks that lose permission cannot start. Other projects may still grant access."
            let removedHosts = project.members.filter { !hosts.contains($0) }
            let removedOps = project.ops.filter { !operations.contains($0) }
            let removed = removedHosts.isEmpty ? "None" : removedHosts.joined(separator: ", ")
            let permissions = removedOps.isEmpty ? "None" : removedOps.joined(separator: ", ")
            reviewText = ["Station: " + station, "Hosts removed: " + removed, "Permissions removed: " + permissions, "", body].joined(separator: "\n")
        case let .removeProject(project):
            alert.messageText = "Remove " + project.name + "?"
            alert.informativeText = "This ends the project's grant. Queued tasks that lose permission cannot start. Other projects may still grant access."
            let members = project.members.isEmpty ? "None" : project.members.joined(separator: ", ")
            let permissions = project.ops.joined(separator: ", ")
            reviewText = ["Station: " + station, "Current hosts: " + members, "Permissions removed: " + permissions, "", body].joined(separator: "\n")
        }
        alert.accessoryView = processEditor(reviewText, editable: false).0
        alert.addButton(withTitle: "Confirm with Mac..."); alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func restrictMessagingProject() {
        guard let head = changeHead() else { return }
        guard !projects.isEmpty else { status.stringValue = "There are no messaging projects to edit."; render(); return }
        let picker = NSPopUpButton()
        picker.addItems(withTitles: projects.map(\.name))
        picker.sizeToFit()
        picker.setAccessibilityLabel("Messaging project")
        let choose = NSAlert()
        choose.messageText = "Choose a project"
        choose.accessoryView = picker
        choose.addButton(withTitle: "Continue"); choose.addButton(withTitle: "Cancel")
        guard runDialog(choose) == .alertFirstButtonReturn, canStart(at: head),
              let project = projects.first(where: { $0.name == picker.titleOfSelectedItem }) else { return }

        let hostButtons = project.members.map { NSButton(checkboxWithTitle: $0, target: nil, action: nil) }
        let opButtons = project.ops.map { NSButton(checkboxWithTitle: $0, target: nil, action: nil) }
        for button in hostButtons + opButtons { button.state = .on }
        let form = NSStackView(views: [NSTextField(labelWithString: "Hosts")] + hostButtons +
            [NSTextField(labelWithString: "Permissions")] + opButtons)
        form.orientation = .vertical; form.alignment = .leading
        form.setFrameSize(form.fittingSize)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 430, height: min(240, form.frame.height)))
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.documentView = form
        if let first = form.arrangedSubviews.first { first.scrollToVisible(first.bounds) }
        let edit = NSAlert()
        edit.messageText = "Restrict " + project.name
        edit.informativeText = "Uncheck the hosts or permissions to remove, or remove the entire project."
        edit.accessoryView = scroll
        edit.addButton(withTitle: "Review Changes"); edit.addButton(withTitle: "Cancel")
        edit.addButton(withTitle: "Remove Project...")
        while true {
            let choice = runDialog(edit)
            guard [.alertFirstButtonReturn, .alertThirdButtonReturn].contains(choice), canStart(at: head) else { return }
            if choice == .alertThirdButtonReturn {
                runMessagingChange(head: head) { .removeProject(project) }
                return
            }
            let hosts = Set(hostButtons.filter { $0.state == .on }.map(\.title))
            let ops = Set(opButtons.filter { $0.state == .on }.map(\.title))
            if let problem = AstationRecoveryCoordinator.HostMessagingChange.restrictionProblem(project, hosts: hosts, operations: ops) {
                edit.informativeText = problem
                continue
            }
            runMessagingChange(head: head) { .restrictProject(project, hosts: hosts, operations: ops) }
            return
        }
    }

    @objc private func inspectLiveProcesses() {
        guard canAct(), let coordinator, let current else { return }
        let epoch = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            var checkingStation: String?
            do {
                let context = try hub.verifierContext(for: coordinator)
                let hub = self.hub
                let result = try await hub.withListedHostChannels(for: coordinator) { reach in
                    if let log = try? coordinator.committedHostSenderMembership() {
                        self.status.stringValue = "Checking hosts..."
                        try await reach(log, { current() && context() && !Task.isCancelled })
                    }
                    return try await coordinator.checkMemberProcesses(current: { current() && context() },
                        transport: hub.verifierTransport(for:current:), reportingHosts: hub.hostsWithLiveVerifierReports(in:)) { origin, checked, total in
                        checkingStation = origin
                        self.status.stringValue = "Checking \(origin) (\(checked)/\(total) process slots)..."
                    }
                }
                guard current(), context(), !Task.isCancelled else { throw AccountLoginError.changed }
                let missingRosters = result.stations.filter { $0.serverCount == nil }.count
                let servers = result.stations.compactMap(\.serverCount).reduce(0, +)
                let missingServers = result.stations.reduce(0) { $0 + $1.unconfirmedServers.count }
                let slots = result.stations.reduce(0) { $0 + $1.slots }
                let missingSlots = result.stations.reduce(0) { $0 + $1.unanswered.count }
                let hosts = result.hostCount.map { "\($0 - result.unconfirmedHosts.count)/\($0) hosts" } ?? "hosts unchecked"
                var summary = "Reports received from \(servers - missingServers)/\(servers) reviewed servers and \(slots - missingSlots)/\(slots) reviewed process slots. \(hosts)."
                if missingRosters > 0 { summary += " Stations needing server review: \(missingRosters)." }
                status.stringValue = summary
                var details = result.unconfirmedHosts.map { $0 + " - no host report" }
                for station in result.stations {
                    var lines = station.pendingMembers.map { $0 + " - no current eligible process review" }
                    if station.serverCount == nil {
                        lines.insert("Select this Station and review its servers to check its processes.", at: 0)
                    } else {
                        lines += station.unconfirmedServers.map { $0 + " - no server report" }
                        lines += station.unanswered.map { $0.memberID + " / " + $0.slot + " - no process report" }.sorted()
                    }
                    if !lines.isEmpty { details.append(([station.origin] + lines).joined(separator: "\n")) }
                }
                guard !details.isEmpty else { return }
                let alert = NSAlert()
                alert.messageText = "Process check"
                alert.informativeText = summary
                alert.accessoryView = processEditor(details.joined(separator: "\n\n"), editable: false).0
                alert.addButton(withTitle: "Done")
                alert.runModal()
            } catch {
                if generation == epoch {
                    status.stringValue = (checkingStation.map { $0 + "\n" } ?? "") + error.localizedDescription
                }
            }
        }
        render()
    }

    static func serverReviewText(_ review: AstationRecoveryCoordinator.VerifierRosterReview) -> String {
        var text = "Station: \(review.candidate.origin)\nServer list revision: \(review.candidate.generation)\n\nServers to check:\n"
        text += review.candidate.replicas.joined(separator: "\n")
        if !review.removed.isEmpty { text += "\n\nServers removed from the current list:\n" + review.removed.joined(separator: "\n") }
        return text
    }

    @objc private func reviewServers() {
        guard canAct(foreground: true), let coordinator, let current else { return }
        let epoch = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            do {
                let review = try await coordinator.prepareStationVerifierRoster(current: current)
                guard current(), NSApp.isActive, !Task.isCancelled else { throw AccountLoginError.changed }
                let alert = NSAlert()
                alert.messageText = "Review this Station's servers"
                alert.informativeText = "All listed servers must confirm support before new permissions can be signed. Saving this list does not enable permissions or verify the servers."
                if !review.removed.isEmpty {
                    alert.alertStyle = .warning
                    alert.informativeText += " Removed servers will no longer be checked. Confirm they no longer serve this Station."
                }
                let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 470, height: 200))
                text.isEditable = false; text.isSelectable = true
                text.font = .systemFont(ofSize: 12); text.string = Self.serverReviewText(review)
                let scroll = NSScrollView(frame: text.frame)
                scroll.hasVerticalScroller = true; scroll.documentView = text
                alert.accessoryView = scroll
                alert.addButton(withTitle: "Confirm Server List..."); alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn, current(), NSApp.isActive, !Task.isCancelled else { return }
                try await coordinator.acceptStationVerifierRoster(review, current: current)
                guard current(), generation == epoch else { return }
                status.stringValue = "Station server list saved. Live support checks are still required."
            } catch { if generation == epoch { status.stringValue = error.localizedDescription } }
        }
        render()
    }

    private func processEditor(_ text: String, editable: Bool) -> (NSScrollView, NSTextView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 160))
        let view = NSTextView(frame: scroll.bounds)
        view.isRichText = false; view.isEditable = editable
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.string = text
        scroll.hasVerticalScroller = true; scroll.documentView = view
        return (scroll, view)
    }

    @objc private func reviewProcesses() {
        // A saved change may be the one waiting for these reviews.
        guard let head = changeHead(savedChangeAllowed: true), let coordinator, let current else { return }
        guard NSApp.isActive else { refuse(.inactive); return }
        let pick = NSAlert()
        pick.messageText = "Choose a verifier member"
        pick.informativeText = "Review the processes using this device or integration's signing key."
        let members = NSPopUpButton()
        do {
            let reviews = try coordinator.memberProcessReviews()
            var firstPending: Int?
            for (index, review) in reviews.enumerated() {
                let detail: String
                switch review.status {
                case .needsReview: detail = "Needs review"
                case .previousRevision: detail = "Device list changed"
                case .localProcessChanged: detail = "This Mac's process ID changed"
                case .expiredService: detail = "Service expired"
                case .reviewed(let slots): detail = slots == 1 ? "1 reviewed slot" : "\(slots) reviewed slots"
                }
                members.addItem(withTitle: review.member + " (" + detail + ")")
                members.lastItem?.representedObject = review.member
                if firstPending == nil && [.needsReview, .previousRevision, .localProcessChanged].contains(review.status) {
                    firstPending = index
                }
            }
            guard !reviews.isEmpty else {
                status.stringValue = "There are no verifier members to review for this account."
                return
            }
            members.selectItem(at: firstPending ?? reviews.firstIndex(where: { $0.member == coordinator.managerID }) ?? 0)
        } catch { status.stringValue = error.localizedDescription; return }
        members.sizeToFit()
        pick.accessoryView = members
        pick.addButton(withTitle: "Continue"); pick.addButton(withTitle: "Cancel")
        guard runDialog(pick) == .alertFirstButtonReturn, let member = members.selectedItem?.representedObject as? String,
              canStart(at: head, savedChangeAllowed: true) else { return }
        let epoch = generation
        let active = { current() && NSApp.isActive && !Task.isCancelled }
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            do {
                let context = try hub.verifierContext(for: coordinator)
                let valid = { current() && context() && !Task.isCancelled }
                let review = try await coordinator.prepareProcessReview(member: member, current: valid)
                guard active() else { throw AccountLoginError.changed }
                // The review pins to the list it just fetched. When that moved past the shown one, show it before confirming.
                guard review.head == head else { refuse(.listChanged); return }
                let edit = NSAlert()
                edit.messageText = "Processes for " + member
                edit.informativeText = "Include every SDK process using this key, even offline ones. Enter its configured slot name and SDK process ID on each line, separated by a space. A phone answers as " +
                    RemotePhoneVerifierCheck.slot + ", and a Mac without the manager role as " + AstationRecoveryCoordinator.platformVerifierSlot + "."
                var draft = review.previous?.lines ?? []
                if member == coordinator.managerID {
                    edit.informativeText += "\n\nThis Mac's current SDK process ID is " + verifierReportProcess() +
                        "."
                    if let slot = review.previous?.localReporterSlot,
                       let index = draft.firstIndex(where: { $0.hasPrefix(slot + " ") }) {
                        let proposed = slot + " " + verifierReportProcess()
                        if draft[index] != proposed {
                            draft[index] = proposed
                            edit.informativeText += " The draft uses this ID for its previously assigned slot, " + slot + "."
                        }
                    }
                }
                let (scroll, text) = processEditor(draft.joined(separator: "\n"), editable: true)
                edit.accessoryView = scroll
                edit.window.initialFirstResponder = text
                edit.addButton(withTitle: "Review List"); edit.addButton(withTitle: "Cancel")
                var lines: [String]
                while true {
                    guard edit.runModal() == .alertFirstButtonReturn, active() else { return }
                    do {
                        lines = try AstationProcessRoster.rows(member: member, text: text.string).map { $0.slot + " " + $0.process }
                        break
                    } catch {
                        edit.messageText = "Check the process list"
                        edit.informativeText = "Enter one unique slot and its 22-character SDK process ID on each line. Include at least one process."
                    }
                }
                let selected = Set(lines)
                let removed = (review.previous?.lines ?? []).filter { !selected.contains($0) }
                let confirm = NSAlert()
                confirm.messageText = "Confirm processes for " + member
                confirm.informativeText = "Station: " + review.origin + "\nDevice list revision: " + String(review.head.seq) +
                    "\nConfirm that this list includes every SDK process using this key. Each still needs a fresh signed report."
                var summary = lines.joined(separator: "\n")
                if !removed.isEmpty {
                    confirm.alertStyle = .warning
                    summary += "\n\nRemoved from the previous review:\n" + removed.joined(separator: "\n")
                }
                if !review.incidents.isEmpty {
                    confirm.alertStyle = .warning
                    let evidence = review.incidents.keys.sorted().compactMap { slot -> String? in
                        guard let incident = review.incidents[slot] else { return nil }
                        var details = [slot]
                        if incident.legacy { details.append("An earlier version retained a conflict without process IDs.") }
                        for challenge in incident.challenges {
                            let reason = challenge.observedProcesses.count > 1 ? "Multiple processes answered" : "A different process answered"
                            details.append(reason + " (challenge " + challenge.nonce + ")\nExpected: " +
                                challenge.expectedProcess + "\nObserved: " + challenge.observedProcesses.joined(separator: ", "))
                        }
                        return details.joined(separator: "\n\n")
                    }
                    summary += "\n\nRecorded verifier evidence\n" + evidence.joined(separator: "\n\n")
                }
                confirm.accessoryView = processEditor(summary, editable: false).0
                confirm.addButton(withTitle: "Confirm with Mac..."); confirm.addButton(withTitle: "Cancel")
                guard confirm.runModal() == .alertFirstButtonReturn, active() else { return }
                // The system authentication panel may temporarily own keyboard focus.
                try await coordinator.acceptProcessReview(review, lines: lines, current: valid)
                if current() {
                    status.stringValue = "Process list saved for " + member + ". Choose Check Live Processes to see which hosts and processes have reported."
                }
            } catch { if generation == epoch { status.stringValue = error.localizedDescription } }
        }
        render()
    }

    @objc private func revokeHost() { change(readmitting: false) }
    @objc private func readmitHost() { change(readmitting: true) }

    @objc private func interruptHost() {
        guard canAct(foreground: true), let coordinator, let current, let hostID = selectedRow?.hostID else { return }
        guard pending == nil, pendingInterrupt == nil else { refuse(.savedChange); return }
        let active = { current() && NSApp.isActive && !Task.isCancelled }
        runInterrupt { [hub] in
            try await coordinator.prepareHostInterrupt(hostID: hostID, directory: {
                try await hub.controlPortal().stationDirectory()
            }, chooseStations: { review in
                guard active() else { throw AccountLoginError.changed }
                return try InterruptStationPicker.choose(review)
            }, current: active)
        }
    }

    private func change(readmitting: Bool) {
        guard let head = changeHead(), let coordinator, let current, let row = selectedRow else { return }
        var operation: RemoteHostSenderReview.Operation = .readmit
        if !readmitting {
            let alert = NSAlert()
            alert.messageText = "Revoke \(row.hostID)?"
            alert.informativeText = "Cancel work this host has queued on other hosts. Choose whether to interrupt tasks that already started."
            let interrupt = NSButton(checkboxWithTitle: "Also interrupt the tasks running now", target: nil, action: nil)
            interrupt.state = .off; alert.accessoryView = interrupt
            alert.addButton(withTitle: "Review Revoke"); alert.addButton(withTitle: "Cancel")
            guard runDialog(alert) == .alertFirstButtonReturn, canStart(at: head) else { return }
            operation = .revoke(interruptRunning: interrupt.state == .on)
        }
        let selected = operation
        runChange { try await coordinator.prepareHostSender(hostID: row.hostID, operation: selected, expected: head, current: current) }
    }

    @objc private func resumeChange() {
        if let pending { runChange { pending } }
        else if let pendingInterrupt { runInterrupt { pendingInterrupt } }
    }

    private func runInterrupt(_ prepare: @escaping () async throws -> AstationRecoveryCoordinator.HostInterruptReview) {
        guard canAct(foreground: true), let coordinator, let current else { return }
        let epoch = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            do {
                let review = try await prepare()
                guard current(), NSApp.isActive, !Task.isCancelled else { throw AccountLoginError.changed }
                try coordinator.requireControlChange(review.request)
                pendingInterrupt = review
                let alert = NSAlert()
                alert.messageText = "Interrupt earlier host work?"
                let explanation = Self.interruptExplanation(review)
                if review.additionalStationOrigins.count > 3 {
                    alert.accessoryView = processEditor(explanation, editable: false).0
                } else {
                    alert.informativeText = explanation
                }
                alert.addButton(withTitle: "Confirm..."); alert.addButton(withTitle: "Later")
                guard alert.runModal() == .alertFirstButtonReturn, current(), NSApp.isActive else { return }
                status.stringValue = "Confirm with Touch ID or your Mac password..."
                let delivery = try await coordinator.commitHostInterrupt(review, current: { current() && NSApp.isActive })
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                let log = try await coordinator.hostSenderMembership()
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                try populate(log: log, coordinator: coordinator)
                status.stringValue = delivery.allStationsStored
                    ? "Interruption stored at every reviewed Station. Host application is not confirmed."
                    : "Interruption saved. Delivery to some reviewed Stations is pending and will retry; host application is not confirmed."
            } catch {
                if generation == epoch {
                    pendingInterrupt = try? coordinator.pendingHostInterrupts().first
                    status.stringValue = error.localizedDescription
                }
            }
        }
        render()
    }

    private func runChange(_ prepare: @escaping () async throws -> RemoteHostSenderReview) {
        guard canAct(foreground: true), let coordinator, let current else { return }
        let epoch = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishTask() }
            do {
                let review = try await prepare()
                guard current(), NSApp.isActive, !Task.isCancelled else { throw AccountLoginError.changed }
                pending = review
                let active = { current() && NSApp.isActive && !Task.isCancelled }
                status.stringValue = "Checking host messaging access..."
                try await hub.withHostMembershipCollector(for: coordinator, current: active) { collect in
                    try await coordinator.commitHostSender(review, collect: collect, reviewChange: {
                        let alert = NSAlert()
                        alert.messageText = "Confirm host sending change"
                        alert.informativeText = Self.explanation(review) + "\n\nStation: " + review.stationOrigin
                        alert.addButton(withTitle: "Confirm..."); alert.addButton(withTitle: "Later")
                        guard alert.runModal() == .alertFirstButtonReturn else { return false }
                        self.status.stringValue = "Confirm with Touch ID or your Mac password..."
                        return true
                    }, current: active)
                }
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                let log = try await coordinator.hostSenderMembership()
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                try populate(log: log, coordinator: coordinator)
                status.stringValue = "Device list updated. Application on the receiving hosts is not yet confirmed."
            } catch {
                if generation == epoch {
                    pending = try? coordinator.pendingHostSenderReview()
                    status.stringValue = error.localizedDescription
                }
            }
        }
        render()
    }

    @objc private func cancelChange() {
        guard canAct(), let coordinator else { return }
        do {
            if let pending {
                try coordinator.cancelUnsignedHostSender(pending)
                self.pending = nil
            } else if let pendingInterrupt {
                try coordinator.cancelUnsignedHostInterrupt(pendingInterrupt)
                self.pendingInterrupt = nil
            }
            status.stringValue = "Unsigned change cancelled."
        } catch { status.stringValue = "A signed or uncertain change must be reconciled before it can be removed." }
        render()
    }
}

@MainActor
private final class InterruptStationPicker: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let review: AstationRecoveryCoordinator.InterruptStations
    let origins: [String]
    init(_ review: AstationRecoveryCoordinator.InterruptStations) {
        self.review = review
        origins = review.candidates.union(review.unavailable).sorted()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { origins.count }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        title(row)
    }

    private func title(_ row: Int) -> String {
        let origin = origins[row]
        if review.unavailable.contains(origin) { return origin + " (unavailable in Portal)" }
        if review.previous.contains(origin) { return origin + " (previously confirmed)" }
        return origin
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        review.candidates.contains(origins[row])
    }

    static func choose(_ review: AstationRecoveryCoordinator.InterruptStations) throws -> Set<String> {
        if review.candidates.isEmpty && review.unavailable.isEmpty && review.directoryComplete { return [] }
        let alert = NSAlert()
        alert.messageText = "Choose Stations for this interruption"
        alert.informativeText = "The request will go to " + review.primary + "."
        if !review.directoryComplete {
            alert.informativeText += "\n\nThe Portal directory is unavailable or incomplete. Only known destinations are available."
        }
        let picker = InterruptStationPicker(review)
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 490, height: 165))
        if !picker.origins.isEmpty {
            alert.informativeText += "\n\nSelect any additional Stations for this request. Command-click to select more than one."
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 165))
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("origin"))
            column.isEditable = false
            column.width = max(scroll.bounds.width - 20, picker.origins.indices.map {
                (picker.title($0) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width + 16
            }.max() ?? 0)
            table.addTableColumn(column)
            table.headerView = nil
            table.allowsMultipleSelection = true
            table.allowsEmptySelection = true
            table.setAccessibilityLabel("Additional Stations")
            table.delegate = picker
            table.dataSource = picker
            scroll.documentView = table
            table.reloadData()
            table.deselectAll(nil)
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "Review Request")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        return Set(table.selectedRowIndexes.map { picker.origins[$0] })
    }
}

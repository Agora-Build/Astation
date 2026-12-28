import AppKit
import AstationRemote
import LocalAuthentication

@MainActor
final class ManagerAccessWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private let hub: AstationHubManager
    private let heading = NSTextField(labelWithString: "")
    private let requests = NSPopUpButton()
    private let device = NSTextField(wrappingLabelWithString: "")
    private let codeLabel = NSTextField(labelWithString: "Code")
    private let code = NSSecureTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let approve = NSButton(title: "Approve with Touch ID", target: nil, action: nil)
    private let deny = NSButton(title: "Deny", target: nil, action: nil)
    private var reviews: [RemoteManagerAccessReview] = []
    private var accountIsCurrent: (() -> Bool)?
    private var task: Task<Void, Never>?
    private var authentication: LAContext?
    private var generation = UUID()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var expiry: Timer?
    private var reloadOnFocus = true
    /// Requests reported seen during this display of the inbox.
    private var seen: Set<String> = []

    init(hub: AstationHubManager) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 370),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Manager requests"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        requests.autoenablesItems = false
        requests.target = self; requests.action = #selector(selectRequest)
        requests.setAccessibilityLabel("Requesting device")
        device.textColor = .secondaryLabelColor
        code.placeholderString = "000000"
        code.setAccessibilityLabel("Six-digit code")
        code.delegate = self
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        status.textColor = .secondaryLabelColor
        codeLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        approve.bezelColor = .controlAccentColor
        let buttons = NSStackView()
        buttons.setViews([refresh, deny, approve], in: .trailing)
        for (button, selector) in [(approve, #selector(approveRequest)), (deny, #selector(denyRequest)),
                                   (refresh, #selector(loadRequests))] {
            button.target = self; button.action = selector; button.bezelStyle = .rounded
        }
        let stack = NSStackView(views: [heading, requests, device, codeLabel, code, status, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.setCustomSpacing(4, after: codeLabel)
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            requests.widthAnchor.constraint(equalTo: stack.widthAnchor), device.widthAnchor.constraint(equalTo: stack.widthAnchor),
            code.widthAnchor.constraint(equalToConstant: 160), status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didResignActiveNotification), (.default, NSApplication.didBecomeActiveNotification),
            (.default, .accountLoginChanged),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidResignActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))
        ]
        for (center, name) in events {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSApplication.didBecomeActiveNotification {
                        self.loadWhenFocused()
                        return
                    }
                    if name == .accountLoginChanged, self.accountIsCurrent?() != false { return }
                    if name == NSApplication.didResignActiveNotification, self.authentication != nil {
                        self.code.stringValue = ""
                        return
                    }
                    if self.task != nil { Log.info("[Manager] Paused loading manager requests: \(name.rawValue)") }
                    self.suspend(keepContext: name == NSApplication.didResignActiveNotification)
                }
            }
            observers.append((center, observer))
        }
        showMessage("Manager requests", detail: "Open this window to check for requests.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { for (center, observer) in observers { center.removeObserver(observer) } }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.center(); window?.makeKeyAndOrderFront(sender)
        loadWhenFocused()
    }

    func windowDidBecomeKey(_ notification: Notification) { loadWhenFocused() }
    func windowDidResignKey(_ notification: Notification) { updateButtons() }
    func windowWillClose(_ notification: Notification) { suspend(keepContext: false) }
    func controlTextDidChange(_ notification: Notification) { updateButtons() }

    private func loadWhenFocused() {
        guard window?.isKeyWindow == true, NSApp.isActive else { return }
        if reloadOnFocus && task == nil { loadRequests() }
        else { updateButtons(); reportSeen() }
    }

    private var selected: RemoteManagerAccessReview? {
        let index = requests.indexOfSelectedItem
        return reviews.indices.contains(index) ? reviews[index] : nil
    }

    private var active: Bool {
        !Task.isCancelled && window?.isKeyWindow == true && NSApp.isActive && accountIsCurrent?() == true
    }

    private func clearReview() {
        generation = UUID()
        task?.cancel(); task = nil
        authentication?.invalidate(); authentication = nil
        expiry?.invalidate(); expiry = nil
        reviews = []; requests.removeAllItems()
        seen = []
        device.stringValue = ""; code.stringValue = ""
    }

    private func suspend(keepContext: Bool) {
        let hadReview = !code.isHidden || task != nil
        clearReview()
        reloadOnFocus = true
        if !keepContext {
            accountIsCurrent = nil
        }
        if !keepContext || hadReview {
            showMessage("Manager requests", detail: "Return to this window to check for requests.")
        }
        updateButtons()
    }

    private func resizeContent(to height: CGFloat) {
        guard let window else { return }
        var frame = window.frame
        let newHeight = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: frame.width, height: height)).height
        guard newHeight != frame.height else { return }
        frame.origin.y += frame.height - newHeight
        frame.size.height = newHeight
        window.setFrame(frame, display: true)
    }

    private func showMessage(_ title: String, detail: String, allowSelection: Bool = false) {
        heading.stringValue = title; heading.isHidden = false
        status.stringValue = detail
        requests.isHidden = !allowSelection
        for view: NSView in [device, codeLabel, code, approve, deny] { view.isHidden = true }
        refresh.isHidden = false
        code.stringValue = ""
        resizeContent(to: allowSelection ? 216 : 166)
    }

    private func showExpired() {
        let now = AstationRecoveryCoordinator.clock().wallMs
        for (index, request) in reviews.enumerated() where index == requests.indexOfSelectedItem || request.expires <= now {
            requests.item(at: index)?.isEnabled = false
        }
        let otherRequests = requests.itemArray.contains { $0.isEnabled }
        let next = otherRequests
            ? "Choose another pending device, or request a new code on the expired device and click Refresh."
            : "On the requesting device, ask to be a manager again for a new code. Then click Refresh here."
        showMessage("Request expired", detail: next, allowSelection: otherRequests)
        updateButtons()
    }

    private func updateButtons() {
        let pending = selected.map { AstationRecoveryCoordinator.clock().wallMs < $0.expires } == true
        requests.isEnabled = !reviews.isEmpty && task == nil
        let canDecide = pending && !code.isHidden && task == nil && active
        code.isEnabled = canDecide; deny.isEnabled = canDecide
        approve.isEnabled = canDecide && code.stringValue.utf8.count == 6 && code.stringValue.utf8.allSatisfy { (48...57).contains($0) }
        refresh.isEnabled = task == nil
    }

    @objc private func selectRequest() {
        expiry?.invalidate(); expiry = nil
        code.stringValue = ""
        guard let review = selected else { device.stringValue = ""; updateButtons(); return }
        guard AstationRecoveryCoordinator.clock().wallMs < review.expires else { showExpired(); return }
        let end = Date(timeIntervalSince1970: Double(review.expires) / 1_000)
        showReview(name: review.name, expires: end, choice: reviews.count > 1)
        let requestID = review.id
        let timer = Timer(timeInterval: max(0.01, end.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.selected?.id == requestID else { return }
                self.showExpired()
            }
        }
        expiry = timer
        RunLoop.main.add(timer, forMode: .common)
        updateButtons()
        reportSeen()
    }

    /// `choice`: several devices ask, so the list to pick from shows too.
    func showReview(name: String, expires: Date, choice: Bool) {
        heading.stringValue = "Make \(name) a manager?"
        requests.isHidden = !choice; refresh.isHidden = true
        for view: NSView in [heading, device, codeLabel, code, approve, deny] { view.isHidden = false }
        device.stringValue = "\(name) asked for this. Type the six-digit code it shows, so you know it’s the device in front of you."
        status.stringValue = "The code expires at \(expires.formatted(date: .omitted, time: .standard))."
        resizeContent(to: choice ? 300 : 260)
    }

    /// Seen only while this window is key in the active app; it stops phone notices and never decides anything.
    private func reportSeen() {
        guard active, !code.isHidden, let review = selected, !seen.contains(review.id),
              AstationRecoveryCoordinator.clock().wallMs < review.expires,
              let coordinator = try? hub.recoveryCoordinator() else { return }
        seen.insert(review.id)
        let epoch = generation
        Task { [weak self] in
            do { try await coordinator.reportManagerSeen(review) { self?.generation == epoch && self?.active == true } }
            catch {
                // Tried again the next time this window is focused.
                if self?.generation == epoch { self?.seen.remove(review.id) }
                Log.debug("[Manager] Seen not reported for a manager request: \(error.localizedDescription)")
            }
        }
    }

    @objc private func loadRequests() {
        clearReview()
        reloadOnFocus = false
        accountIsCurrent = nil
        let epoch = generation
        guard let owner = hub.signedInAccount, let issuer = hub.portalSettings?.issuer else {
            showMessage("Sign in to view requests", detail: "Open Settings > Account and sign in to Agora.Build.")
            updateButtons(); return
        }
        let origin = hub.stationRelayUrl
        showMessage("Checking for manager requests...", detail: "Looking for devices on this account.")
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == epoch { task = nil; updateButtons() } }
            do {
                // Refreshing an expired session flags sign-in until it finishes, so bind the account afterwards.
                try await hub.prepareAccountSecurityAccess(allowSignIn: false)
                guard generation == epoch, hub.signedInAccount == owner, hub.portalSettings?.issuer == issuer,
                      hub.stationRelayUrl == origin else { throw AccountLoginError.changed }
                let accountEpoch = hub.integrationAccountGeneration
                accountIsCurrent = { [weak hub] in
                    guard let hub else { return false }
                    return hub.integrationAccountGeneration == accountEpoch && hub.signedInAccount == owner &&
                        hub.portalSettings?.issuer == issuer && hub.stationRelayUrl == origin && !hub.accountSignInRequired
                }
                guard active, generation == epoch else { throw AccountLoginError.changed }
                let coordinator = try hub.recoveryCoordinator()
                if coordinator.pendingManagerPromotion != nil {
                    showMessage("Finishing manager setup...", detail: "Publishing manager access for the device you approved.")
                    // Tried again at the next load; the requests still show.
                    do { _ = try await coordinator.resumeManagerPromotion { self.active && self.generation == epoch } }
                    catch { Log.warn("[Manager] Couldn't finish manager setup: \(error.localizedDescription)") }
                    guard active, generation == epoch else { return }
                }
                do { try await coordinator.refreshManagerHandoffs { self.active && self.generation == epoch } }
                catch { Log.warn("[Manager] Couldn't refresh manager handoffs: \(error.localizedDescription)") }
                guard active, generation == epoch else { return }
                let inbox = try await coordinator.managerAccessInbox { self.active && self.generation == epoch }
                guard active, generation == epoch else { return }
                showInbox(inbox)
            } catch {
                Log.warn("[Manager] Couldn't load manager requests: \(error.localizedDescription)")
                if generation == epoch { showMessage("Couldn't load requests", detail: error.localizedDescription) }
            }
        }
        updateButtons()
    }

    private func showInbox(_ inbox: RemoteManagerInbox) {
        let now = AstationRecoveryCoordinator.clock().wallMs
        reviews = inbox.requests.filter { now < $0.expires }
        // Duplicate device names are common; indexes refer to authenticated requests.
        for item in reviews { requests.menu?.addItem(withTitle: item.name, action: nil, keyEquivalent: "") }
        if !reviews.isEmpty {
            requests.selectItem(at: 0)
            selectRequest()
        } else if inbox.recentlyExpired || !inbox.requests.isEmpty {
            showExpired()
        } else {
            showMessage("No pending requests", detail: "On the other device, open Account > Devices and Security and ask to be a manager. When it shows a code, click Refresh here.")
        }
    }

    @objc private func approveRequest() { decide(code: code.stringValue) }
    @objc private func denyRequest() { decide(code: nil) }

    private func decide(code entered: String?) {
        guard active, task == nil, !code.isHidden, let review = selected else { return }
        guard AstationRecoveryCoordinator.clock().wallMs < review.expires else { showExpired(); return }
        let epoch = generation
        code.stringValue = ""
        let current = { [weak self] in self?.generation == epoch && self?.active == true && self?.selected == review }
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == epoch { task = nil; updateButtons() } }
            do {
                let result = try await hub.recoveryCoordinator().decideManagerAccess(review, code: entered, current: current) {
                    guard current() else { throw AccountLoginError.changed }
                    let auth = LAContext()
                    self.authentication = auth
                    defer { self.authentication = nil; auth.invalidate() }
                    let action = entered == nil ? "Deny" : "Approve"
                    let reason = "\(action) manager access for \(review.name) (\(review.target))."
                    guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                        throw RemoteRecoveryError.confirmationRequired
                    }
                    guard self.generation == epoch else { throw AccountLoginError.changed }
                    // macOS may put another app in front once the prompt closes.
                    self.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    try await AstationChannelSigner.waitForForeground(active: current, timeout: .seconds(15))
                }
                guard current() else { return }
                clearReview()
                switch result {
                case .approved where entered == nil:
                    showMessage("Already a manager", detail: "\(review.name) is already a manager of this account, so it wasn't denied.")
                case .approved: showMessage("Manager added", detail: "\(review.name) can now manage this account. On that device, open Account to finish setup.")
                case .cancelled: showMessage("Request cancelled", detail: "The requesting device cancelled its request.")
                case .denied: showMessage("Request denied", detail: "The device can request access again from Account.")
                default: showMessage("Check request status", detail: "Click Refresh to check for current requests.")
                }
                updateButtons()
            } catch {
                Log.warn("[Manager] Couldn't \(entered == nil ? "deny" : "approve") a manager request: \(error.localizedDescription)")
                guard generation == epoch else { return }
                if error as? RemoteDeviceEnrollmentTransportError == .closed {
                    showExpired()
                } else if AstationRecoveryCoordinator.clock().wallMs >= review.expires {
                    showMessage("Check request status", detail: "The code has expired. Click Refresh to check for current requests. The requesting device can check whether its request was approved.")
                } else if error as? RemoteOwnerAuthenticationError == .notForeground {
                    status.stringValue = "Nothing was sent, because this window wasn’t in front. Try again."
                } else {
                    status.stringValue = error.localizedDescription
                }
            }
        }
        updateButtons()
    }
}

import AppKit
import AstationRemote
import LocalAuthentication

@MainActor
final class ManagerAccessWindowController: NSWindowController, NSWindowDelegate {
    private static let width: CGFloat = 392
    private let hub: AstationHubManager
    private let symbol = NSImageView()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let requests = NSPopUpButton()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let code = SixDigitField()
    /// How long the code lasts, or why the last answer wasn't sent.
    private let status = NSTextField(wrappingLabelWithString: "")
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let approve = NSButton(title: "Approve with Touch ID", target: nil, action: nil)
    private let deny = NSButton(title: "Deny", target: nil, action: nil)
    private let buttons = NSStackView()
    private var reviews: [RemoteManagerAccessReview] = []
    private var accountIsCurrent: (() -> Bool)?
    private var task: Task<Void, Never>?
    private var authentication: LAContext?
    private var generation = UUID()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var countdown: Timer?
    /// `status` says what went wrong, until the next digit.
    private var problem = false
    private var reloadOnFocus = true
    /// Requests reported seen during this display of the inbox.
    private var seen: Set<String> = []

    init(hub: AstationHubManager) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width + 48, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Manager requests"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = WindowLook.page
        window.isReleasedWhenClosed = false
        for button in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
        super.init(window: window)
        window.delegate = self
        requests.autoenablesItems = false
        requests.target = self; requests.action = #selector(selectRequest)
        requests.setAccessibilityLabel("Requesting device")
        code.changed = { [weak self] in
            self?.problem = false
            self?.updateCountdown()
            self?.updateButtons()
        }
        symbol.symbolConfiguration = .init(pointSize: 34, weight: .medium)
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        detail.textColor = .secondaryLabelColor
        for label in [heading, detail, status] {
            label.alignment = .center
            label.preferredMaxLayoutWidth = Self.width
        }
        for (button, selector) in [(approve, #selector(approveRequest)), (deny, #selector(denyRequest)),
                                   (refresh, #selector(loadRequests))] {
            button.target = self; button.action = selector; button.controlSize = .large
        }
        approve.keyEquivalent = "\r"
        approve.image = NSImage(systemSymbolName: "touchid", accessibilityDescription: nil)
        approve.imagePosition = .imageLeading
        buttons.addArrangedSubview(deny); buttons.addArrangedSubview(approve)
        buttons.distribution = .fillEqually; buttons.spacing = 12
        let stack = NSStackView(views: [symbol, heading, detail, requests, code, status, refresh, buttons])
        stack.orientation = .vertical; stack.spacing = 20
        stack.setCustomSpacing(12, after: symbol); stack.setCustomSpacing(6, after: heading)
        stack.setCustomSpacing(12, after: code)
        // The window is as high as what it shows.
        stack.distribution = .fill
        for view in stack.arrangedSubviews { view.setContentHuggingPriority(.required, for: .vertical) }
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            requests.widthAnchor.constraint(equalTo: code.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            refresh.widthAnchor.constraint(equalToConstant: 120)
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
                        self.code.code = ""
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
        countdown?.invalidate(); countdown = nil
        reviews = []; requests.removeAllItems()
        seen = []
        code.code = ""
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

    private func showMessage(_ title: String, detail text: String, allowSelection: Bool = false,
        symbol name: String = "person.badge.key.fill", tint: NSColor = .controlAccentColor) {
        show(name, tint, title, text)
        requests.isHidden = !allowSelection
        for view: NSView in [code, status, buttons] { view.isHidden = true }
        refresh.isHidden = false
        code.code = ""
    }

    private func show(_ name: String, _ tint: NSColor, _ title: String, _ text: String) {
        symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        symbol.contentTintColor = tint
        heading.stringValue = title; detail.stringValue = text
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
        showMessage("Request expired", detail: next, allowSelection: otherRequests,
            symbol: "clock.badge.exclamationmark.fill", tint: .systemOrange)
        updateButtons()
    }

    private func updateButtons() {
        let pending = selected.map { AstationRecoveryCoordinator.clock().wallMs < $0.expires } == true
        requests.isEnabled = !reviews.isEmpty && task == nil
        let canDecide = pending && !code.isHidden && task == nil && active
        code.isEnabled = canDecide; deny.isEnabled = canDecide
        approve.isEnabled = canDecide && code.code.utf8.count == 6
        refresh.isEnabled = task == nil
    }

    @objc private func selectRequest() {
        countdown?.invalidate(); countdown = nil
        code.code = ""
        guard let review = selected else { updateButtons(); return }
        guard AstationRecoveryCoordinator.clock().wallMs < review.expires else { showExpired(); return }
        showReview(name: review.name, expires: review.expires, choice: reviews.count > 1)
        let requestID = review.id
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.selected?.id == requestID, !self.code.isHidden else { return }
                self.updateCountdown()
            }
        }
        countdown = timer
        RunLoop.main.add(timer, forMode: .common)
        updateButtons()
        reportSeen()
    }

    /// `choice`: several devices ask, so the list to pick from shows too.
    func showReview(name: String, expires: UInt64, choice: Bool) {
        show("person.badge.key.fill", .controlAccentColor, "Make \(name) a manager?", "Enter the code shown on \(name).")
        requests.isHidden = !choice; refresh.isHidden = true
        for view: NSView in [code, status, buttons] { view.isHidden = false }
        problem = false
        showCountdown(to: expires)
    }

    private func updateCountdown() {
        guard !code.isHidden, let review = selected else { return }
        if AstationRecoveryCoordinator.clock().wallMs >= review.expires { showExpired() }
        else if !problem { showCountdown(to: review.expires) }
    }

    private func showCountdown(to expires: UInt64) {
        let now = AstationRecoveryCoordinator.clock().wallMs, seconds = expires > now ? (expires - now + 999) / 1_000 : 0
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        status.textColor = seconds <= 60 ? .systemOrange : .secondaryLabelColor
        status.stringValue = "Expires in \(seconds / 60):" + String(format: "%02d", Int(seconds % 60))
    }

    func showProblem(_ text: String) {
        problem = true
        status.textColor = .systemRed
        status.stringValue = text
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
                if generation == epoch { showMessage("Couldn't load requests", detail: error.localizedDescription,
                    symbol: "exclamationmark.triangle.fill", tint: .systemOrange) }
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

    @objc private func approveRequest() { decide(code: code.code) }
    @objc private func denyRequest() { decide(code: nil) }

    private func decide(code entered: String?) {
        guard active, task == nil, !code.isHidden, let review = selected else { return }
        guard AstationRecoveryCoordinator.clock().wallMs < review.expires else { showExpired(); return }
        let epoch = generation
        code.code = ""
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
                    showMessage("Already a manager", detail: "\(review.name) is already a manager of this account, so it wasn't denied.",
                        symbol: "checkmark.circle.fill", tint: .systemGreen)
                case .approved: showMessage("Manager added", detail: "\(review.name) can now manage this account. On that device, open Account to finish setup.",
                    symbol: "checkmark.circle.fill", tint: .systemGreen)
                case .cancelled: showMessage("Request cancelled", detail: "The requesting device cancelled its request.",
                    symbol: "xmark.circle.fill", tint: .secondaryLabelColor)
                case .denied: showMessage("Request denied", detail: "The device can request access again from Account.",
                    symbol: "xmark.circle.fill", tint: .secondaryLabelColor)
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
                } else if error as? RemoteDeviceEnrollmentError == .invalidProof {
                    showProblem("That isn’t the code \(review.name) shows. Try again.")
                    code.shake()
                } else if error as? RemoteOwnerAuthenticationError == .notForeground {
                    showProblem("Nothing was sent, because this window wasn’t in front. Try again.")
                } else {
                    showProblem(error.localizedDescription)
                }
            }
        }
        updateButtons()
    }
}

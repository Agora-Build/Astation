import AppKit
import AstationRemote
import LocalAuthentication

@MainActor
final class ManagerAccessWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private let hub: AstationHubManager
    private let requests = NSPopUpButton()
    private let device = NSTextField(wrappingLabelWithString: "")
    private let code = NSSecureTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let approve = NSButton(title: "Approve...", target: nil, action: nil)
    private let deny = NSButton(title: "Deny...", target: nil, action: nil)
    private var reviews: [RemoteManagerAccessReview] = []
    private var accountIsCurrent: (() -> Bool)?
    private var task: Task<Void, Never>?
    private var authentication: LAContext?
    private var generation = UUID()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var expiry: Timer?

    init(hub: AstationHubManager) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 370),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Manager requests"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        requests.target = self; requests.action = #selector(selectRequest)
        requests.setAccessibilityLabel("Requesting device")
        device.isSelectable = true
        device.lineBreakMode = .byCharWrapping
        code.placeholderString = "Six-digit code from the requesting device"
        code.setAccessibilityLabel("Six-digit code")
        code.delegate = self
        status.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [approve, deny, refresh])
        for (button, selector) in [(approve, #selector(approveRequest)), (deny, #selector(denyRequest)),
                                   (refresh, #selector(loadRequests))] {
            button.target = self; button.action = selector; button.bezelStyle = .rounded
        }
        let stack = NSStackView(views: [requests, device, code, buttons, status])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            requests.widthAnchor.constraint(equalTo: stack.widthAnchor), device.widthAnchor.constraint(equalTo: stack.widthAnchor),
            code.widthAnchor.constraint(equalTo: stack.widthAnchor), status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didResignActiveNotification), (.default, .accountLoginChanged),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidResignActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))
        ]
        for (center, name) in events {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == .accountLoginChanged, self.accountIsCurrent?() != false { return }
                    if name == NSApplication.didResignActiveNotification, self.authentication != nil {
                        self.code.stringValue = ""
                        return
                    }
                    self.invalidate()
                }
            }
            observers.append((center, observer))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { for (center, observer) in observers { center.removeObserver(observer) } }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.center(); window?.makeKeyAndOrderFront(sender)
        loadRequests()
    }

    func windowWillClose(_ notification: Notification) { invalidate() }
    func controlTextDidChange(_ notification: Notification) { updateButtons() }

    private var selected: RemoteManagerAccessReview? {
        let index = requests.indexOfSelectedItem
        return reviews.indices.contains(index) ? reviews[index] : nil
    }

    private var active: Bool {
        !Task.isCancelled && window?.isKeyWindow == true && NSApp.isActive && accountIsCurrent?() == true
    }

    private func invalidate() {
        generation = UUID()
        task?.cancel(); task = nil
        authentication?.invalidate(); authentication = nil
        expiry?.invalidate(); expiry = nil
        accountIsCurrent = nil
        reviews = []; requests.removeAllItems()
        device.stringValue = ""; code.stringValue = ""
        status.stringValue = "Refresh to check manager requests."
        updateButtons()
    }

    private func updateButtons() {
        let pending = selected.map { AstationRecoveryCoordinator.clock().wallMs < $0.expires } == true
        requests.isEnabled = !reviews.isEmpty && task == nil
        let canDecide = pending && task == nil && active
        code.isEnabled = canDecide; deny.isEnabled = canDecide
        approve.isEnabled = canDecide && code.stringValue.utf8.count == 6 && code.stringValue.utf8.allSatisfy { (48...57).contains($0) }
        refresh.isEnabled = task == nil
    }

    @objc private func selectRequest() {
        expiry?.invalidate(); expiry = nil
        code.stringValue = ""
        guard let review = selected else { device.stringValue = ""; updateButtons(); return }
        device.stringValue = "\(review.name)\n\(review.target)\n\nSigning key\n\(review.signingKey)\nEncryption key\n\(review.encryptionKey)"
        let end = Date(timeIntervalSince1970: Double(review.expires) / 1_000)
        status.stringValue = "Enter the code from this device. It expires at \(end.formatted(date: .omitted, time: .standard))."
        let requestID = review.id
        expiry = Timer.scheduledTimer(withTimeInterval: max(0.01, end.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.selected?.id == requestID else { return }
                self.code.stringValue = ""
                self.status.stringValue = "This request expired. Ask the device for a new code."
                self.updateButtons()
            }
        }
        updateButtons()
    }

    @objc private func loadRequests() {
        invalidate()
        let epoch = generation
        guard let owner = hub.signedInAccount, let issuer = hub.portalSettings?.issuer else {
            status.stringValue = "Sign in to Agora.Build in Settings > Account."; return
        }
        let accountEpoch = hub.integrationAccountGeneration, origin = hub.stationRelayUrl
        accountIsCurrent = { [weak hub] in
            guard let hub else { return false }
            return hub.integrationAccountGeneration == accountEpoch && hub.signedInAccount == owner &&
                hub.portalSettings?.issuer == issuer && hub.stationRelayUrl == origin && !hub.accountSignInRequired
        }
        status.stringValue = "Checking manager requests..."
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == epoch { task = nil; updateButtons() } }
            do {
                try await hub.prepareAccountSecurityAccess(allowSignIn: false)
                guard active, generation == epoch else { throw AccountLoginError.changed }
                let items = try await hub.recoveryCoordinator().managerAccessInbox { self.active && self.generation == epoch }
                guard active, generation == epoch else { return }
                reviews = items
                // Duplicate device names are common; indexes refer to the authenticated requests.
                for item in items { requests.menu?.addItem(withTitle: item.name, action: nil, keyEquivalent: "") }
                if items.isEmpty { status.stringValue = "No pending manager requests." }
                else { requests.selectItem(at: 0); selectRequest() }
            } catch { if generation == epoch { status.stringValue = error.localizedDescription } }
        }
        updateButtons()
    }

    @objc private func approveRequest() { decide(code: code.stringValue) }
    @objc private func denyRequest() { decide(code: nil) }

    private func decide(code entered: String?) {
        guard active, task == nil, let review = selected else { return }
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
                    try await AstationChannelSigner.waitForForeground(active: current, timeout: .seconds(15))
                }
                guard current() else { return }
                invalidate()
                switch result {
                case .approved: status.stringValue = "Approved. Manager setup is pending on the requesting device."
                case .cancelled: status.stringValue = "The requesting device cancelled."
                case .denied: status.stringValue = "Manager access was denied."
                default: status.stringValue = "Refresh to check this request."
                }
            } catch { if generation == epoch { status.stringValue = error.localizedDescription } }
        }
        updateButtons()
    }
}

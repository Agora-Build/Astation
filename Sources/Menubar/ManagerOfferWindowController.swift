import AppKit
import AstationRemote
import LocalAuthentication

/// Offers manager access to one trusted device of this account (designs/manager-offers.md). The device becomes a
/// manager only after it accepts on the device; this window then publishes the role it signed with the offer.
@MainActor
final class ManagerOfferWindowController: NSWindowController, NSWindowDelegate {
    private let hub: AstationHubManager
    private let heading = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let offer = NSButton(title: "Continue with Touch ID", target: nil, action: nil)
    private let dismiss = NSButton(title: "Cancel", target: nil, action: nil)
    private let withdraw = NSButton(title: "Withdraw Offer", target: nil, action: nil)
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    /// The device whose row opened this window.
    var device = ""
    /// `device` is on the list and isn't a manager.
    private var offerable = false
    private var waiting: (target: String, expires: UInt64)?
    private var accountIsCurrent: (() -> Bool)?
    private var task: Task<Void, Never>?
    private var poll: Timer?
    private var authentication: LAContext?
    private var generation = UUID()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(hub: AstationHubManager) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 170),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Make Manager"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        status.textColor = .secondaryLabelColor
        for (button, selector) in [(offer, #selector(makeOffer)), (withdraw, #selector(withdrawOffer)), (refresh, #selector(load)),
                                   (dismiss, #selector(NSWindow.performClose(_:)))] {
            button.target = button === dismiss ? window : self; button.action = selector; button.bezelStyle = .rounded
        }
        offer.bezelColor = .controlAccentColor
        let buttons = NSStackView()
        buttons.setViews([refresh, withdraw, dismiss, offer], in: .trailing)
        let stack = NSStackView(views: [heading, status, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor), buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, .accountLoginChanged),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidResignActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))
        ]
        for (center, name) in events {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == .accountLoginChanged, self.accountIsCurrent?() != false { return }
                    self.stop()
                    self.show("Make Manager", "Click Refresh to continue.")
                }
            }
            observers.append((center, observer))
        }
        show("Make Manager", "")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { for (center, observer) in observers { center.removeObserver(observer) } }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.center(); window?.makeKeyAndOrderFront(sender)
        if task == nil { load() }
    }

    func windowWillClose(_ notification: Notification) { stop() }

    /// Closing keeps the offer and its signed role; reopening this window or Review Manager Requests finishes it.
    private func stop() {
        generation = UUID()
        task?.cancel(); task = nil
        poll?.invalidate(); poll = nil
        authentication?.invalidate(); authentication = nil
        accountIsCurrent = nil
        offerable = false
        updateButtons()
    }

    private var current: Bool {
        !Task.isCancelled && window?.isVisible == true && accountIsCurrent?() == true
    }

    private func show(_ title: String, _ detail: String) {
        heading.stringValue = title
        status.stringValue = detail
        updateButtons()
    }

    private func updateButtons() {
        let idle = task == nil
        offer.isHidden = waiting != nil || !offerable
        offer.isEnabled = idle && accountIsCurrent != nil
        withdraw.isHidden = waiting == nil
        withdraw.isEnabled = idle && accountIsCurrent != nil
        refresh.isHidden = !offer.isHidden
        refresh.isEnabled = idle
        dismiss.title = offer.isHidden ? "Close" : "Cancel"
    }

    /// Binds this window to the signed-in account, then runs `body` with the coordinator.
    private func perform(_ body: @escaping (AstationRecoveryCoordinator, @escaping () -> Bool) async throws -> Void) {
        guard task == nil else { return }
        poll?.invalidate(); poll = nil
        let epoch = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == epoch { task = nil; updateButtons() } }
            do {
                if accountIsCurrent?() != true {
                    guard let owner = hub.signedInAccount, let issuer = hub.portalSettings?.issuer else {
                        show("Sign in to offer manager access", "Open Settings > Account and sign in to Agora.Build.")
                        return
                    }
                    let origin = hub.stationRelayUrl
                    try await hub.prepareAccountSecurityAccess(allowSignIn: false)
                    guard generation == epoch, hub.signedInAccount == owner, hub.portalSettings?.issuer == issuer,
                          hub.stationRelayUrl == origin else { throw AccountLoginError.changed }
                    let accountEpoch = hub.integrationAccountGeneration
                    accountIsCurrent = { [weak hub] in
                        guard let hub else { return false }
                        return hub.integrationAccountGeneration == accountEpoch && hub.signedInAccount == owner &&
                            hub.portalSettings?.issuer == issuer && hub.stationRelayUrl == origin && !hub.accountSignInRequired
                    }
                }
                let live = { [weak self] in self?.generation == epoch && self?.current == true }
                try await body(hub.recoveryCoordinator(), live)
            } catch {
                guard generation == epoch else { return }
                Log.warn("[Manager] Manager offer: \(error.localizedDescription)")
                show(waiting == nil ? "Couldn't offer manager access" : "Couldn't check the offer", error.localizedDescription)
            }
        }
        updateButtons()
    }

    @objc private func load() {
        offerable = false
        show("Checking trusted devices...", "")
        perform { [weak self] coordinator, live in
            let status = try await coordinator.managerOfferStatus(current: live)
            guard let self, live() else { return }
            var offerable = false
            if case .none = status {
                offerable = try await coordinator.managerOfferCandidates(current: live).contains(device)
                guard live() else { return }
            }
            render(status, offerable: offerable)
        }
    }

    func render(_ result: ManagerOfferStatus, offerable: Bool = false) {
        waiting = nil
        self.offerable = offerable
        func name(_ device: String) -> String { hub.accountDeviceName(device) }
        switch result {
        case .none:
            if offerable {
                show("Make \(name(device)) a manager?", "It will be able to pair hosts, add or remove devices, change projects "
                    + "and unlock credentials. You confirm here, then accept on \(name(device)).")
            } else {
                show("Can’t make \(name(device)) a manager", "It’s a manager already, or it’s no longer on your device list.")
            }
        case .waiting(let target, let expires):
            waiting = (target, expires)
            let end = Date(timeIntervalSince1970: Double(expires) / 1_000).formatted(date: .omitted, time: .standard)
            show("Waiting for \(name(target))", "On that device, open Account > Devices and Security and accept. The offer expires at \(end). "
                + "Keep this window open until it's done.")
            schedulePoll()
        case .added(let target):
            show("Manager added", "\(name(target)) can now manage this account. On that device, open Account to finish setup.")
        case .declined(let target):
            show("Offer declined", "\(name(target)) declined the offer.")
        case .withdrawn:
            show("Offer withdrawn", "The device can't accept it anymore.")
        case .expired(let target):
            show("Offer expired", "Make a new offer if you still want \(name(target)) to manage this account.")
        case .changed(let target):
            show("Device list changed", "The device list changed before \(name(target)) became a manager. Make a new offer.")
        }
    }

    private func schedulePoll() {
        poll?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkOffer() }
        }
        poll = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkOffer() {
        guard waiting != nil, window?.isVisible == true else { return }
        perform { [weak self] coordinator, live in
            let status = try await coordinator.managerOfferStatus(current: live)
            guard let self, live() else { return }
            render(status)
        }
    }

    @objc private func makeOffer() {
        guard waiting == nil, offerable else { return }
        let target = device, title = hub.accountDeviceName(target)
        let name = Self.offerName()
        perform { [weak self] coordinator, live in
            let status = try await coordinator.offerManagerAccess(to: target, name: name, current: live) {
                guard let self, live() else { throw AccountLoginError.changed }
                let auth = LAContext()
                self.authentication = auth
                defer { self.authentication = nil; auth.invalidate() }
                guard try await auth.evaluatePolicy(.deviceOwnerAuthentication,
                    localizedReason: "make \(title) a manager") else {
                    throw RemoteRecoveryError.confirmationRequired
                }
                guard live() else { throw AccountLoginError.changed }
            }
            guard let self, live() else { return }
            render(status)
        }
    }

    @objc private func withdrawOffer() {
        guard waiting != nil else { return }
        perform { [weak self] coordinator, live in
            let status = try await coordinator.withdrawManagerOffer(current: live)
            guard let self, live() else { return }
            render(status)
        }
    }

    /// The name the offered device shows. Station refuses control and format characters.
    static func offerName(_ current: String? = MacDeviceName.current()) -> String {
        let name = (current ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = !name.isEmpty && name.utf8.count <= 80 && !name.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
        return valid ? name : "Mac"
    }
}

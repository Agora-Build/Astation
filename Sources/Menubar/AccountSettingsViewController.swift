import AppKit
import AtemClient
import AstationRemote

final class AccountSettingsViewController: NSViewController {
    private let hub: AstationHubManager
    private var auth: AstationAccountAuth? { hub.portalAuth }
    private let identity = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private lazy var signIn = NSButton(title: "Sign in to Agora.Build", target: self, action: #selector(login))
    private lazy var switchAccount = NSButton(title: "Switch account", target: self, action: #selector(chooseAccount))
    private lazy var signOut = NSButton(title: "Sign out", target: self, action: #selector(logout))
    private lazy var stationOwnership = NSButton(title: "Review Station Ownership…", target: self, action: #selector(reviewStationOwnership))
    private lazy var incomingConsent = NSButton(title: "Review Incoming Ownership Request…", target: self, action: #selector(reviewIncomingConsent))
    private var busy = false
    private var loginTask: Task<Void, Never>?
    private var loginAuth: AstationAccountAuth?

    init(hub: AstationHubManager) {
        self.hub = hub; super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionChanged), name: .accountLoginChanged, object: nil)
    }
    deinit { loginTask?.cancel(); NotificationCenter.default.removeObserver(self) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = NSView()
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        let title = NSTextField(labelWithString: "Agora.Build Account")
        title.font = .boldSystemFont(ofSize: 17)
        let description = NSTextField(wrappingLabelWithString:
            "Sign in with Agora.Build. Manage your linked Agora account in Agora Projects. Device verification is still required for encrypted data and remote control.")
        description.textColor = .secondaryLabelColor
        identity.font = .systemFont(ofSize: 13, weight: .medium); identity.isSelectable = true
        status.font = .systemFont(ofSize: 12); status.textColor = .secondaryLabelColor
        let actions = NSStackView(views: [signIn, switchAccount, signOut]); actions.spacing = 10
        [signIn, switchAccount, signOut, stationOwnership, incomingConsent].forEach { $0.bezelStyle = .rounded }
        [title, description, identity, actions, stationOwnership, incomingConsent, status].forEach { stack.addArrangedSubview($0) }
        stack.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        for label in [description, identity, status] {
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refresh()
    }
    override func viewWillAppear() { super.viewWillAppear(); refresh() }
    @objc private func sessionChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let task = self.loginTask, self.loginAuth !== self.auth {
                task.cancel(); self.loginTask = nil; self.loginAuth = nil; self.busy = false
            }
            self.refresh()
        }
    }
    private func refresh(message: String? = nil) {
        stationOwnership.isHidden = !["https://station-dev.agora.build", "https://station.agora.build"].contains(hub.stationRelayUrl)
        incomingConsent.isHidden = stationOwnership.isHidden
        stationOwnership.isEnabled = !busy && !hub.needsAccountSignIn
        incomingConsent.isEnabled = stationOwnership.isEnabled
        guard isViewLoaded, !busy else { return }
        Task { @MainActor in
            do {
                let currentAuth = auth
                let record = try await currentAuth?.current()
                guard currentAuth === auth, !busy else { return }
                identity.stringValue = record.map { StatusBarController.accountLabel(name: $0.session.profile?.name, id: $0.session.subject, full: true) }
                    ?? "Not signed in"
                status.stringValue = record?.refreshPending == true
                    ? "The last token refresh was interrupted. Sign in again to continue safely."
                    : record == nil ? "Sign in using your browser."
                    : hub.stationAccountSignInRequired ? "Sign in again to authorize the selected Station. Your Agora.Build account is still signed in."
                    : "Account credentials are saved in this device's Keychain."
                status.textColor = .secondaryLabelColor
                if let message { status.stringValue = message; status.textColor = .systemRed }
                switchAccount.isEnabled = auth?.configuration != nil
                signIn.title = record == nil ? "Sign in to Agora.Build" : "Sign in again"
                signIn.isEnabled = auth?.configuration != nil; signOut.isEnabled = record != nil
            } catch {
                identity.stringValue = "Sign in to Agora.Build"
                status.stringValue = error.localizedDescription; status.textColor = .secondaryLabelColor
                switchAccount.isEnabled = auth?.configuration != nil
                signIn.isEnabled = auth?.configuration != nil; signOut.isEnabled = true
            }
        }
    }
    @MainActor @objc private func reviewStationOwnership() { signInIfStale { self.reviewOwnership(incoming: false) } }
    @MainActor @objc private func reviewIncomingConsent() { signInIfStale { self.reviewOwnership(incoming: true) } }

    /// Ownership changes carry the time you last signed in, which the Mac drops from its saved session on restart.
    @MainActor private func signInIfStale(then review: @escaping @MainActor () -> Void) {
        guard !busy, let owner = hub.signedInAccount, !hub.needsAccountSignIn else { return }
        let authorization = hub.accountAuth
        setOwnershipBusy(true)
        Task { @MainActor in
            let record = (try? await authorization.current()) ?? nil
            guard hub.accountAuth === authorization, hub.signedInAccount == owner else { setOwnershipBusy(false); refresh(); return }
            guard let record, record.session.authenticatedAt == nil else { setOwnershipBusy(false); review(); return }
            let alert = NSAlert()
            alert.messageText = "Sign in again to continue"
            alert.informativeText = "Station ownership changes record when you last signed in to Agora.Build, and Astation forgets that when it restarts. Sign in again in your browser, and the review continues."
            alert.addButton(withTitle: "Sign In…")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { setOwnershipBusy(false); refresh(); return }
            status.stringValue = "Continue sign-in in your browser..."; status.textColor = .secondaryLabelColor
            do {
                try await hub.signInAccount()
                guard hub.signedInAccount == owner else { throw AccountLoginError.changed }
                guard try await hub.accountAuth.current()?.session.authenticatedAt != nil else {
                    throw AccountLoginError.freshProofUnavailable
                }
                setOwnershipBusy(false)
                review()
            } catch {
                setOwnershipBusy(false)
                refresh(message: error as? AccountLoginError == .cancelled ? nil : error.localizedDescription)
            }
        }
    }

    @MainActor private func setOwnershipBusy(_ value: Bool) {
        busy = value
        stationOwnership.isEnabled = !value && !hub.needsAccountSignIn
        incomingConsent.isEnabled = stationOwnership.isEnabled
        signIn.isEnabled = !value && auth?.configuration != nil
        switchAccount.isEnabled = signIn.isEnabled
        signOut.isEnabled = !value && hub.signedInAccount != nil
    }

    @MainActor private func reviewOwnership(incoming: Bool) {
        guard !busy, let owner = hub.signedInAccount, !hub.needsAccountSignIn else { return }
        let origin = hub.stationRelayUrl, epoch = hub.integrationAccountGeneration
        let authorization = hub.accountAuth
        func current() -> Bool {
            hub.stationRelayUrl == origin && hub.integrationAccountGeneration == epoch &&
                hub.signedInAccount == owner && !hub.needsAccountSignIn && hub.accountAuth === authorization
        }
        busy = true
        stationOwnership.isEnabled = false
        incomingConsent.isEnabled = false
        signIn.isEnabled = false
        signOut.isEnabled = false
        Task { @MainActor in
            defer {
                busy = false
                signIn.isEnabled = auth?.configuration != nil
                signOut.isEnabled = hub.signedInAccount != nil
                stationOwnership.isEnabled = !hub.needsAccountSignIn
                incomingConsent.isEnabled = stationOwnership.isEnabled
                if !current() { refresh() }
            }
            do {
                _ = try await authorization.accessToken(relayURL: origin)
                guard current(), let session = try await authorization.current()?.session,
                      current(), session.subject == owner else { throw AccountLoginError.changed }
                if incoming {
                    let client = try RemoteStationBindingApproval(origin: origin)
                    let outcome = try await client.reviewConsent(session: session,
                        now: { UInt64(Date().timeIntervalSince1970 * 1000) }, current: current) { challenge in
                        guard current(), self.view.window?.isVisible == true else { return false }
                        let alert = NSAlert()
                        alert.messageText = challenge.action == .transfer ? "Allow this ownership transfer?" : "Allow this device list to be bound?"
                        let expiry = Date(timeIntervalSince1970: Double(challenge.expiresAt) / 1000)
                        alert.informativeText = """
                            The proposed owner's account status will control whether Station serves hosts for this device list.

                            Device list: \(challenge.accountId)
                            Proposed Agora.Build owner: \(challenge.subject)
                            Station: \(origin)
                            Signed in as: \(owner)
                            Expires: \(expiry.formatted(date: .omitted, time: .standard))
                            """
                        alert.addButton(withTitle: "Cancel")
                        alert.addButton(withTitle: "Allow Ownership Change")
                        return alert.runModal() == .alertSecondButtonReturn
                    }
                    guard current() else { return }
                    switch outcome {
                    case .noRequest: status.stringValue = "No ownership requests are waiting for this account."
                    case .recorded: status.stringValue = "Station recorded your consent."
                    case .cancelled: return
                    }
                    status.textColor = .secondaryLabelColor
                    return
                }
                let coordinator = try hub.recoveryCoordinator()
                let receipt = coordinator.lastStationBindingReceipt
                let previous = receipt?.ownership ?? .neverBound
                let pending = coordinator.hasPendingStationBinding
                let submission: AstationRecoveryCoordinator.StationBindingSubmission
                let label: String
                let details: String
                if pending {
                    submission = .retry
                    label = "Check Previous Request"
                    details = "Check the Station's receipt for the ownership request already approved on this Mac."
                } else if let receipt, receipt.bindingState == "bound" {
                    let action: BindingAction = receipt.account == owner ? .unbind : .transfer
                    submission = .change(action, previous)
                    label = action == .unbind ? "Review Unbind…" : "Review Transfer…"
                    details = "This Mac last confirmed owner " + receipt.account + " at version " + String(receipt.version) + ". " +
                        (action == .unbind ? "Unbinding stops this Station from serving these hosts." :
                            "A transfer needs the current owner's separate consent.")
                } else {
                    submission = .change(.bind, previous)
                    label = "Review Binding…"
                    details = "Bind this device list to your Agora.Build account so its account status controls service at this Station."
                }
                let alert = NSAlert()
                alert.messageText = "Station ownership"
                alert.informativeText = details + "\n\nStation: " + origin + "\nSigned in as: " + owner
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: label)
                guard alert.runModal() == .alertSecondButtonReturn, current() else { return }
                let confirmed = try await coordinator.submitStationBinding(submission,
                    session: session, current: current, awaitingConsent: {
                        self.status.stringValue = "Waiting for the other owners. They can review the request in Settings > Account."
                        self.status.textColor = .secondaryLabelColor
                    })
                guard current() else { return }
                status.stringValue = "Station confirmed " + confirmed.bindingState + " at version " + String(confirmed.version) + "."
                status.textColor = .secondaryLabelColor
            } catch {
                guard current() else { return }
                status.stringValue = error.localizedDescription
                status.textColor = .systemRed
            }
        }
    }

    @objc private func login() { startLogin(switching: false) }
    @objc private func chooseAccount() { startLogin(switching: true) }

    private func startLogin(switching: Bool) {
        guard !busy else { return }; busy = true; signIn.isEnabled = false; switchAccount.isEnabled = false; signOut.isEnabled = false
        let context = auth
        loginAuth = context
        status.stringValue = "Continue sign-in in your browser..."; status.textColor = .secondaryLabelColor
        loginTask = Task { @MainActor in
            do {
                if switching {
                    try await hub.switchAccount()
                } else if hub.signedInAccount != nil, !hub.accountSignInRequired, hub.stationAccountSignInRequired {
                    try await hub.prepareAccountSecurityAccess()
                } else { try await hub.signInAccount() }
                guard !Task.isCancelled, loginAuth === context else { return }
                loginTask = nil; loginAuth = nil
                busy = false; refresh()
            }
            catch {
                guard !Task.isCancelled, loginAuth === context else { return }
                loginTask = nil; loginAuth = nil
                busy = false
                refresh(message: switching && error as? AccountLoginError == .cancelled ? nil : error.localizedDescription)
            }
        }
    }
    @objc private func logout() {
        let alert = NSAlert(); alert.messageText = "Sign out of Agora.Build?"
        alert.informativeText = "Account features and Agora projects will require sign-in again. Device keys, Recovery Kit, pairings and encrypted data are retained."
        alert.addButton(withTitle: "Sign Out"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            do {
                try await hub.signOutAccount()
                refresh()
            }
            catch { status.stringValue = error.localizedDescription; status.textColor = .systemRed }
        }
    }
}

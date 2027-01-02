import AppKit
import AstationRemote

final class AccountSettingsViewController: NSViewController {
    private let hub: AstationHubManager
    private var auth: AstationAccountAuth? { hub.portalAuth }
    private let identity = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private lazy var signIn = NSButton(title: "Sign in to Agora.Build", target: self, action: #selector(login))
    private lazy var switchAccount = NSButton(title: "Switch account", target: self, action: #selector(chooseAccount))
    private lazy var signOut = NSButton(title: "Sign out", target: self, action: #selector(logout))
    /// Shown only while Station has no record of which account owns the hosts.
    private lazy var finishSetup = NSButton(title: "Finish Setup…", target: self, action: #selector(finishAccountSetup))
    private let finishText = NSTextField(wrappingLabelWithString:
        "Station hasn’t recorded this account as your hosts’ owner. Until it does, your hosts can’t message each other.")
    private lazy var checksTasks = {
        let check = NSSwitch()
        check.state = hub.checksTasks ? .on : .off
        check.target = self
        check.action = #selector(checkTasks)
        check.setAccessibilityLabel(Self.checksTasksName)
        return check
    }()
    static let checksTasksName = "Check tasks before sending"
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
        [signIn, switchAccount, signOut, finishSetup].forEach { $0.bezelStyle = .rounded }
        [title, description, identity, actions, finishText, finishSetup, status].forEach { stack.addArrangedSubview($0) }
        let tasks = RowCard([SettingsPage.row(Self.checksTasksName,
            detail: SettingsPage.note("The Station’s AI reads the task’s text and asks if something is missing."), checksTasks)])
        stack.setCustomSpacing(22, after: status)
        stack.addArrangedSubview(tasks)
        stack.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        for label in [description, identity, finishText, status, tasks] as [NSView] {
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refresh()
    }
    @objc private func checkTasks() { hub.checksTasks = checksTasks.state == .on }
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
        guard isViewLoaded, !busy else { return }
        finishSetup.isHidden = hub.needsAccountSignIn || (try? hub.recoveryCoordinator().ownerRecord) != .missing
        finishText.isHidden = finishSetup.isHidden
        finishSetup.isEnabled = true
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
    @MainActor @objc private func finishAccountSetup() {
        guard !busy else { return }
        busy = true
        for button in [finishSetup, signIn, switchAccount, signOut] { button.isEnabled = false }
        Task { @MainActor in
            var problem: String?
            do { try await hub.finishAccountSetup() } catch {
                if error as? AccountLoginError != .cancelled { problem = error.localizedDescription }
            }
            busy = false
            refresh(message: problem)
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

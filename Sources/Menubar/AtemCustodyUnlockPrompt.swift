import AppKit
import AstationRemote
import AtemClient
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// One unlock's prompt: Approve, then Touch ID (or the Mac password), is the fresh confirmation; a copy
/// older than 7 days then asks the stale-key one, stating its facts, before anything is released.
final class AtemCustodyUnlockPrompt: NSObject, NSWindowDelegate {
    let alert: NSAlert
    let authenticationView: LAAuthenticationView
    let passwordButton = NSButton(title: "Use Mac Password...", target: nil, action: nil)
    let staleButton = NSButton(title: "Release Old Key", target: nil, action: nil)
    /// Outside the alert's buttons: a third one there breaks the alert's layout.
    let revokeButton = NSButton(title: "Deny and Revoke", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString:
        "Click Approve, then use Touch ID or your Mac password to release this host's storage key.")
    private let request: RemoteUnlockCustodian.Prompt
    private let authentication: AtemOwnerAuthentication
    private var completion: ((RemoteUnlockCustodian.Decision) -> Void)?
    private var shown = false
    private var approved = false
    private var usingPassword = false
    var isActive: Bool { completion != nil }

    init(request: RemoteUnlockCustodian.Prompt, hostName: String, context: LAContext,
         makePasswordContext: @escaping () -> LAContext = { LAContext() },
         completion: @escaping (RemoteUnlockCustodian.Decision) -> Void) {
        self.request = request
        alert = AtemVerificationUI.custodyUnlockAlert()
        authentication = AtemOwnerAuthentication(context: context, makePasswordContext: makePasswordContext)
        self.completion = completion
        authenticationView = LAAuthenticationView(context: context, controlSize: .regular)
        super.init()
        passwordButton.target = self
        passwordButton.action = #selector(usePassword)
        passwordButton.isEnabled = false
        staleButton.target = self
        staleButton.action = #selector(releaseOldKey)
        staleButton.bezelColor = .systemRed
        staleButton.isHidden = true
        revokeButton.target = self
        revokeButton.action = #selector(revoke)
        revokeButton.bezelStyle = .rounded
        revokeButton.hasDestructiveAction = true
        revokeButton.contentTintColor = .systemRed

        func date(_ ms: UInt64, time: Bool = true) -> String {
            DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000),
                dateStyle: .medium, timeStyle: time ? .medium : .none)
        }
        let requested = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(request.requestTime)),
            dateStyle: .medium, timeStyle: .medium)
        var sections: [NSView] = [
            AtemAuthenticationLayout.details([
                ("Host", AtemVerificationUI.displayText(hostName)),
                ("Requested", requested),
                ("Key made", date(request.copyCreatedAt, time: false)),
                ("Last release", request.lastRelease.map { date($0) } ?? "Never by this Mac"),
                ("Boot ID", AtemVerificationUI.displayText(request.bootID))
            ]),
            AtemAuthenticationLayout.touchID(authenticationView, status: status, passwordButton: passwordButton)
        ]
        if request.staleKey != nil { sections.append(staleButton) }
        let revoke = NSStackView(views: [revokeButton,
            AtemAuthenticationLayout.note("Deny and Revoke denies this unlock and removes the host from your account.")])
        revoke.orientation = .vertical
        revoke.alignment = .centerX
        revoke.spacing = 6
        sections.append(revoke)
        alert.accessoryView = AtemAuthenticationLayout.content(sections)
    }

    func show() {
        guard isActive, !shown else { return }
        shown = true
        alert.layout()
        alert.buttons[0].target = self
        alert.buttons[0].action = #selector(approve)
        alert.buttons[1].target = self
        alert.buttons[1].action = #selector(deny)
        alert.window.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func approve() {
        guard isActive, shown, !approved else { return }
        approved = true
        alert.buttons[0].isEnabled = false
        passwordButton.isEnabled = true
        status.stringValue = "Use Touch ID to release this host's storage key, or choose Use Mac Password."
        // Touch ID starts only after Approve: armed on presentation, a reflex touch released the key.
        DispatchQueue.main.async { [weak self] in self?.authenticate() }
    }

    private func authenticate() {
        guard isActive, approved, !usingPassword else { return }
        if !authentication.biometrics(reason: "release this host's storage key", completion: { [weak self] accepted in
            guard let self, self.isActive else { return }
            if accepted { self.confirmed() }
            else { self.status.stringValue = "Touch ID did not complete. Choose Use Mac Password to continue, or Deny." }
        }) {
            status.stringValue = "Touch ID is unavailable. Choose Use Mac Password to approve with your Mac login password."
        }
    }

    @objc private func usePassword() {
        guard isActive, shown, approved, passwordButton.isEnabled else { return }
        usingPassword = true
        passwordButton.isEnabled = false
        status.stringValue = "Authenticate in the macOS dialog. Choose Use Password if Touch ID is offered."
        if !authentication.password(reason: "release this host's storage key", completion: { [weak self] accepted in
            guard let self, self.isActive else { return }
            if accepted { self.confirmed() } else { self.passwordFailed() }
        }) {
            passwordFailed()
        }
    }

    /// The fresh confirmation is done; a stale key still needs its own.
    private func confirmed() {
        guard approved else { return }
        guard let stale = request.staleKey else { return finish(.approve(request.confirmations)) }
        passwordButton.isEnabled = false
        status.stringValue = AtemVerificationUI.displayText(stale.text)
        status.textColor = .systemRed
        staleButton.isHidden = false
        alert.window.makeFirstResponder(staleButton)
    }

    @objc private func releaseOldKey() {
        guard isActive, !staleButton.isHidden else { return }
        finish(.approve(request.confirmations))
    }

    private func passwordFailed() {
        passwordButton.isEnabled = true
        status.stringValue = "Authentication did not complete. Choose Use Mac Password to retry, or Deny."
    }

    @objc private func deny() { finish(.deny) }
    @objc private func revoke() { finish(.denyAndRevoke) }

    func finish(_ decision: RemoteUnlockCustodian.Decision) {
        guard let callback = completion else { return }
        completion = nil
        authentication.cancel()
        alert.window.close()
        callback(decision)
    }

    /// The unlock ended elsewhere, or expired: close without a decision.
    func dismiss() {
        guard completion != nil else { return }
        completion = nil
        authentication.cancel()
        alert.window.close()
    }

    func windowWillClose(_ notification: Notification) { finish(.deny) }
}

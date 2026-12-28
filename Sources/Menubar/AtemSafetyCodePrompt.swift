import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

final class AtemSafetyCodePrompt: NSObject, NSWindowDelegate {
    let step: PairingStepWindow
    let safetyCode: NSTextField
    let authenticationView: LAAuthenticationView
    let projectPicker = NSPopUpButton()
    let passwordButton = NSButton(title: "Use Mac Password...", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "")
    /// Hidden until the owner has compared the codes.
    let touchID: NSView
    private let request: AtemVerificationApproval
    private let authentication: AtemOwnerAuthentication
    private var completion: ((Bool) -> Void)?
    private var shown = false
    private var codesMatched = false
    private var usingPassword = false
    var isActive: Bool { completion != nil }

    init(request: AtemVerificationApproval, context: LAContext,
         makePasswordContext: @escaping () -> LAContext = { LAContext() }, completion: @escaping (Bool) -> Void) {
        self.request = request
        safetyCode = NSTextField(labelWithString: request.safetyCode)
        authentication = AtemOwnerAuthentication(context: context, makePasswordContext: makePasswordContext)
        self.completion = completion
        authenticationView = LAAuthenticationView(context: context, controlSize: .regular)
        touchID = AtemAuthenticationLayout.touchID(authenticationView, status: status, passwordButton: passwordButton)
        touchID.isHidden = true
        passwordButton.isEnabled = false
        safetyCode.font = .monospacedSystemFont(ofSize: 22, weight: .semibold)
        safetyCode.alignment = .center
        safetyCode.isSelectable = true
        safetyCode.setAccessibilityLabel("Atem safety code")
        var sections = [AtemAuthenticationLayout.code(safetyCode),
            AtemAuthenticationLayout.host(AtemVerificationUI.displayText(request.deviceName))]
        let hint = "Any of your Astation devices can start agents on a paired host."
        // Items added to the menu keep a project whose name another item has.
        for title in ["Not now"] + request.projects.map(\.name) {
            projectPicker.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "")
        }
        sections.append(request.projects.isEmpty ? AtemAuthenticationLayout.note(hint)
            : AtemAuthenticationLayout.picker("Add to a project", projectPicker, hint: hint))
        step = PairingStepWindow(heading: "Do these codes match?",
            detail: "Compare this with the safety code shown by `atem pair` on the host.",
            content: sections + [touchID], action: "Pair with Touch ID", leave: "They Don’t Match")
        super.init()
        passwordButton.target = self
        passwordButton.action = #selector(usePassword)
        step.buttons[0].target = self
        step.buttons[0].action = #selector(confirmCodes)
        step.buttons[1].target = self
        step.buttons[1].action = #selector(deny)
        step.window.delegate = self
    }

    func show() {
        guard isActive, !shown else { return }
        shown = true
        step.show()
    }

    @objc private func confirmCodes() {
        guard isActive, shown, !codesMatched else { return }
        codesMatched = true
        step.buttons[0].isEnabled = false
        touchID.isHidden = false
        projectPicker.isEnabled = false
        passwordButton.isEnabled = true
        status.stringValue = "Use Touch ID to verify this device, or choose Use Mac Password."
        // Keep comparison explicit; evaluating on presentation could accept an incidental match.
        DispatchQueue.main.async { [weak self] in self?.authenticate() }
    }

    private func authenticate() {
        guard isActive, codesMatched, !usingPassword else { return }
        if !authentication.biometrics(reason: "verify this Atem's safety code", completion: { [weak self] accepted in
            guard let self, self.isActive else { return }
            if accepted { self.finish(true) }
            else { self.status.stringValue = "Touch ID did not complete. Choose Use Mac Password to continue, or They Don’t Match." }
        }) {
            status.stringValue = "Touch ID is unavailable. Choose Use Mac Password to verify with your Mac login password."
        }
    }

    @objc private func usePassword() {
        guard isActive, shown, codesMatched, passwordButton.isEnabled else { return }
        usingPassword = true
        passwordButton.isEnabled = false
        status.stringValue = "Authenticate in the macOS dialog. Choose Use Password if Touch ID is offered."
        if !authentication.password(reason: "verify this Atem's safety code", completion: { [weak self] accepted in
            guard let self, self.isActive else { return }
            if accepted { self.finish(true) }
            else { self.passwordFailed() }
        }) {
            passwordFailed()
        }
    }

    private func passwordFailed() {
        passwordButton.isEnabled = true
        status.stringValue = "Authentication did not complete. Choose Use Mac Password to retry, or They Don’t Match."
    }

    @objc private func deny() { finish(false) }

    func finish(_ accepted: Bool) {
        guard let callback = completion else { return }
        completion = nil
        authentication.cancel()
        step.close()
        let approved = accepted && codesMatched
        // The first item is "Not now".
        if approved, projectPicker.indexOfSelectedItem > 0 { request.chose(request.projects[projectPicker.indexOfSelectedItem - 1]) }
        callback(approved)
    }

    func windowWillClose(_ notification: Notification) { finish(false) }
}

import AppKit
import AstationRemote
import LocalAuthentication

enum AtemVerificationUI {
    // AppKit does not retain targets; own modeless prompts until they complete.
    private static var activePrompt: (id: UUID, controller: NSObject)?

    static func approve(_ request: AtemVerificationApproval, completion: @escaping (Bool) -> Void) -> (() -> Void) {
        approve(request, context: LAContext(), completion: completion)
    }

    static func approve(_ request: AtemVerificationApproval, context: LAContext,
                        completion: @escaping (Bool) -> Void) -> (() -> Void) {
        guard activePrompt == nil else { completion(false); return {} }
        let id = UUID()
        let prompt = AtemSafetyCodePrompt(request: request, context: context) { accepted in
            release(id)
            completion(accepted)
        }
        activePrompt = (id, prompt)
        prompt.show()
        return { prompt.finish(false) }
    }

    private struct QueuedUnlock {
        let id: UUID
        let show: () -> Void
    }

    /// Unlocks wait their turn: one Touch ID prompt at a time, in arrival order.
    private static var unlockQueue: [QueuedUnlock] = []

    private static func release(_ id: UUID) {
        if activePrompt?.id == id { activePrompt = nil }
        showNextUnlock()
    }

    private static func showNextUnlock() {
        guard activePrompt == nil, !unlockQueue.isEmpty else { return }
        unlockQueue.removeFirst().show()
    }

    /// One prompt per unlock; the returned closure closes it (or drops it from the queue) undecided.
    static func custodyUnlock(_ request: RemoteUnlockCustodian.Prompt, hostName: String, context: LAContext = LAContext(),
                              completion: @escaping @MainActor (RemoteUnlockCustodian.Decision) -> Void) -> (() -> Void) {
        let id = UUID()
        var prompt: AtemCustodyUnlockPrompt?
        unlockQueue.append(QueuedUnlock(id: id) {
            let shown = AtemCustodyUnlockPrompt(request: request, hostName: hostName, context: context) { decision in
                release(id)
                MainActor.assumeIsolated { completion(decision) }
            }
            prompt = shown
            activePrompt = (id, shown)
            shown.show()
        })
        showNextUnlock()
        return {
            unlockQueue.removeAll { $0.id == id }
            guard let shown = prompt else { return }
            prompt = nil
            shown.dismiss()
            release(id)
        }
    }

    static func custodyUnlockAlert() -> NSAlert {
        let alert = authenticationAlert(title: "Unlock Atem Storage Key",
            message: "This host asks for its storage key. Approve only if you just started this unlock.")
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Deny and Revoke")
        alert.buttons[1].hasDestructiveAction = true
        return alert
    }

    private final class Choice: NSObject {
        let alert: NSAlert
        private let choose: (Int) -> Void
        private let dismissed: Int
        private var chosen = false

        init(alert: NSAlert, dismissed: Int, choose: @escaping (Int) -> Void) {
            self.alert = alert; self.dismissed = dismissed; self.choose = choose
        }

        @objc func pick(_ sender: NSButton) { finish(sender.tag); alert.window.close() }

        func dismiss() { finish(dismissed) }

        private func finish(_ index: Int) {
            guard !chosen else { return }
            chosen = true
            choose(index)
        }
    }

    private static var notices: [Choice] = []

    /// A custody warning that needs the owner's attention; modeless so prompts keep working.
    static func custodyNotice(title: String, text: String) {
        custodyChoice(title: title, text: text, buttons: ["OK"]) { _ in }
    }

    /// A modeless custody alert; `choose` gets the button's index, and closing it counts as the last button.
    /// An alert already open with the same title isn't shown twice (nil).
    @discardableResult
    static func custodyChoice(title: String, text: String, buttons: [String],
        choose: @escaping (Int) -> Void) -> NSAlert? {
        let title = displayText(title)
        guard !notices.contains(where: { $0.alert.messageText == title }) else { return nil }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = displayText(text, limit: 1000)
        let choice = Choice(alert: alert, dismissed: buttons.count - 1, choose: choose)
        for (index, name) in buttons.enumerated() {
            let button = alert.addButton(withTitle: name)
            button.tag = index
            button.target = choice
            button.action = #selector(Choice.pick(_:))
        }
        notices.append(choice)
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: alert.window,
            queue: .main) { _ in
            choice.dismiss()
            notices.removeAll { $0 === choice }
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        alert.layout()
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
        return alert
    }

    static func verificationAlert() -> NSAlert {
        let alert = authenticationAlert(title: "Verify Atem Safety Code",
            message: "Compare the safety code with the one shown by atem pair.")
        alert.addButton(withTitle: "Codes Match")
        alert.addButton(withTitle: "Deny")
        return alert
    }

    static func saveRecovery(_ text: String, completion: @escaping (Bool) -> Void) -> (() -> Void) {
        guard activePrompt == nil else { completion(false); return {} }
        let id = UUID()
        let prompt = AtemRecoveryKitPrompt(text: text) { saved in
            release(id)
            completion(saved)
        }
        activePrompt = (id, prompt)
        prompt.show()
        return { prompt.cancel() }
    }

    static func unlock(_ request: AtemUnlockApproval, completion: @escaping (AtemUnlockDecision) -> Void) -> (() -> Void) {
        unlock(request, context: LAContext(), completion: completion)
    }

    static func unlock(_ request: AtemUnlockApproval, context: LAContext,
                       completion: @escaping (AtemUnlockDecision) -> Void) -> (() -> Void) {
        guard activePrompt == nil else { completion(.deny); return {} }
        let id = UUID()
        let prompt = AtemUnlockPrompt(request: request, context: context) { decision in
            release(id)
            completion(decision)
        }
        activePrompt = (id, prompt)
        prompt.show()
        return { prompt.finish(.deny) }
    }

    static func unlockAlert() -> NSAlert {
        let alert = authenticationAlert(title: "Unlock Atem Storage Key",
            message: "Approve access to encrypted data for this verified device.")
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Deny and Revoke")
        alert.buttons[1].hasDestructiveAction = true
        return alert
    }

    private static func authenticationAlert(title: String, message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.icon = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 42, weight: .light)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor])))
        return alert
    }

    static func displayText(_ value: String, limit: Int = 200) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }).prefix(limit))
    }
}

// Modeless alerts keep the main queue free to handle a peer's verifyAbort.
final class AtemVerificationDialog: NSObject, NSWindowDelegate {
    let alert: NSAlert
    private var completion: ((Bool) -> Void)?
    var isActive: Bool { completion != nil }

    init(alert: NSAlert, completion: @escaping (Bool) -> Void) {
        self.alert = alert
        self.completion = completion
    }

    func show() {
        guard isActive else { return }
        // Accessing the window directly skips NSAlert's usual presentation layout.
        alert.layout()
        alert.buttons[0].target = self
        alert.buttons[0].action = #selector(accept)
        alert.buttons[1].target = self
        alert.buttons[1].action = #selector(deny)
        alert.window.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func accept() { finish(true) }
    @objc private func deny() { finish(false) }

    func finish(_ accepted: Bool) {
        guard let callback = completion else { return }
        completion = nil
        alert.window.close()
        callback(accepted)
    }

    func windowWillClose(_ notification: Notification) { finish(false) }
}

final class AtemRecoveryKitPrompt: NSObject {
    private let text: String
    private let dialog: AtemVerificationDialog
    private let makeSavePanel: () -> NSSavePanel
    private var savePanel: NSSavePanel?
    private let status = NSTextField(wrappingLabelWithString: "")
    var alert: NSAlert { dialog.alert }

    init(text: String, makeSavePanel: @escaping () -> NSSavePanel = { NSSavePanel() },
         completion: @escaping (Bool) -> Void) {
        self.text = text
        self.makeSavePanel = makeSavePanel
        dialog = AtemVerificationDialog(alert: NSAlert(), completion: completion)
    }

    func show() {
        alert.messageText = "Save Your Astation Recovery Kit"
        alert.informativeText = "Save this kit somewhere off this Mac, such as a password manager. The recovery key is separate from your account encryption key. Save it before verifying your first device."
        alert.addButton(withTitle: "Continue Verification")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].isEnabled = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let content = NSTextField(wrappingLabelWithString: text)
        content.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        content.isSelectable = true
        content.preferredMaxLayoutWidth = 450
        content.widthAnchor.constraint(equalToConstant: 450).isActive = true
        stack.addArrangedSubview(content)
        let actions = NSStackView()
        actions.addArrangedSubview(NSButton(title: "Copy", target: self, action: #selector(copyKit)))
        actions.addArrangedSubview(NSButton(title: "Save to File...", target: self, action: #selector(saveKit)))
        stack.addArrangedSubview(actions)
        stack.addArrangedSubview(NSButton(
            checkboxWithTitle: "I've saved this recovery kit somewhere safe", target: self, action: #selector(confirmSaved(_:))
        ))
        status.widthAnchor.constraint(equalToConstant: 450).isActive = true
        status.stringValue = "Copy or save the kit, then confirm you've stored it safely."
        stack.addArrangedSubview(status)
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        dialog.show()
    }

    func cancel() {
        savePanel?.cancel(nil)
        savePanel = nil
        dialog.finish(false)
    }

    @objc private func confirmSaved(_ sender: NSButton) {
        alert.buttons[0].isEnabled = sender.state == .on
    }

    @objc private func copyKit() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        status.stringValue = "Copied. Save it in your password manager before continuing."
    }

    @objc private func saveKit() {
        guard dialog.isActive, savePanel == nil else { return }
        let panel = makeSavePanel()
        savePanel = panel
        panel.nameFieldStringValue = "Astation Recovery Kit.txt"
        panel.beginSheetModal(for: alert.window) { [weak self] result in
            guard let self, self.dialog.isActive, self.savePanel === panel else { return }
            self.savePanel = nil
            guard result == .OK, let url = panel.url else { return }
            do {
                try RecoveryKit.save(self.text, to: url)
                self.status.stringValue = "Recovery kit saved. Keep an off-Mac copy."
            } catch { self.status.stringValue = "Couldn't save the recovery kit: \(error.localizedDescription)" }
        }
    }
}

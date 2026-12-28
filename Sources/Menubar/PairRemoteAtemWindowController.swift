import AppKit
import AstationRemote
import Combine

@MainActor
final class PairRemoteAtemWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private let hub: AstationHubManager
    private let paired: () -> Void
    private(set) var step: PairingStepWindow?
    let code = NSTextField()
    let status = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private var subscription: AnyCancellable?

    /// `paired` runs once a host is paired and this window has closed.
    init(hub: AstationHubManager, paired: @escaping () -> Void = {}) {
        self.hub = hub; self.paired = paired
        super.init()
    }

    func showWindow() {
        let step = step ?? makeStep()
        if !hub.pairingState.active, !step.window.isVisible {
            code.stringValue = ""
            render(.idle)
        }
        step.show()
        if !hub.pairingState.active { step.window.makeFirstResponder(code) }
    }

    private func makeStep() -> PairingStepWindow {
        let label = NSTextField(labelWithString: "Pairing code")
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        code.placeholderString = "ABCD-2345"
        code.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        code.controlSize = .large
        code.bezelStyle = .roundedBezel
        code.setAccessibilityLabel("Pairing code")
        code.delegate = self
        code.widthAnchor.constraint(equalToConstant: PairingStepWindow.contentWidth).isActive = true
        let entry = NSStackView(views: [label, code])
        entry.orientation = .vertical; entry.alignment = .leading; entry.spacing = 6
        progress.style = .spinning; progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: 11.5)
        status.preferredMaxLayoutWidth = 240
        let step = PairingStepWindow(heading: "Pair a host",
            detail: "On the machine you want to add, run `atem pair`. Enter the code it shows.",
            content: [entry], notes: [progress, status], action: "Continue", leave: "Cancel")
        step.buttons[0].target = self; step.buttons[0].action = #selector(begin)
        step.buttons[1].target = self; step.buttons[1].action = #selector(leave)
        step.buttons[1].keyEquivalent = "\u{1b}"
        step.window.delegate = self
        self.step = step
        subscription = hub.$pairingState.receive(on: DispatchQueue.main).sink { [weak self] state in self?.changed(state) }
        return step
    }

    private func changed(_ state: NativePairingState) {
        render(state)
        guard state == .verified, let step, step.window.isVisible else { return }
        step.close()
        paired()
    }

    private func render(_ state: NativePairingState) {
        status.stringValue = state == .idle ? "" : state.message
        if case .failed = state { status.textColor = .systemRed }
        else { status.textColor = .secondaryLabelColor }
        code.isEnabled = !state.active
        step?.buttons[0].isEnabled = !state.active
        progress.isHidden = !state.active
        if state.active { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    @objc private func begin() { hub.connectToRelay(code: code.stringValue) }

    func controlTextDidChange(_ notification: Notification) {
        let text = code.stringValue
        let (formatted, at) = PairingCode.formatted(text, caret: code.currentEditor()?.selectedRange.location ?? text.utf16.count)
        guard text != formatted else { return }
        code.stringValue = formatted
        code.currentEditor()?.selectedRange = NSRange(location: at, length: 0)
    }
    @objc private func leave() { step?.window.close() }
    func windowWillClose(_ notification: Notification) { hub.cancelRemotePairing() }
}

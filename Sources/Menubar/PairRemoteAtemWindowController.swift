import AppKit
import AstationRemote
import Combine

@MainActor
final class PairRemoteAtemWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private let hub: AstationHubManager
    private var window: NSWindow?
    private let code = NSTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let connect = NSButton(title: "Continue", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private var subscription: AnyCancellable?

    init(hub: AstationHubManager) { self.hub = hub; super.init() }

    func showWindow(code initialCode: String? = nil) {
        if window == nil { buildWindow() }
        render(hub.pairingState)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !hub.pairingState.active { window?.makeFirstResponder(code) }
        if let initialCode { code.stringValue = initialCode; begin() }
    }

    private func buildWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 230),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Pair Host"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        let title = NSTextField(labelWithString: "Pair a host")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "On the machine you want to add, run atem pair. Enter the code it shows.")
        detail.textColor = .secondaryLabelColor
        let codeLabel = NSTextField(labelWithString: "Pairing code")
        codeLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        code.placeholderString = "ABCD-2345"
        code.font = .monospacedSystemFont(ofSize: 18, weight: .medium)
        code.setAccessibilityLabel("Atem pairing code")
        code.delegate = self
        connect.target = self; connect.action = #selector(begin)
        connect.keyEquivalent = "\r"
        cancel.target = self; cancel.action = #selector(cancelPairing)
        progress.style = .spinning; progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        let entry = NSStackView(views: [codeLabel, code])
        entry.orientation = .vertical; entry.alignment = .leading; entry.spacing = 6
        let actions = NSStackView(views: [NSView(), cancel, connect]); actions.spacing = 10
        let feedback = NSStackView(views: [progress, status]); feedback.spacing = 10
        feedback.alignment = .top
        let stack = NSStackView(views: [title, detail, entry, feedback, actions])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
            entry.widthAnchor.constraint(equalTo: stack.widthAnchor),
            feedback.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            code.widthAnchor.constraint(equalTo: entry.widthAnchor),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        self.window = window
        subscription = hub.$pairingState.receive(on: DispatchQueue.main).sink { [weak self] state in
            self?.render(state)
        }
    }

    private func render(_ state: NativePairingState) {
        status.stringValue = state == .idle ? "" : state.message
        if case .failed = state { status.textColor = .systemRed }
        else { status.textColor = .secondaryLabelColor }
        code.isEnabled = !state.active
        connect.isEnabled = !state.active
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
    @objc private func cancelPairing() {
        if hub.pairingState.active { hub.cancelRemotePairing() } else { window?.close() }
    }
    func windowWillClose(_ notification: Notification) { hub.cancelRemotePairing() }
}

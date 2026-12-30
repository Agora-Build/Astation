import AppKit

/// Clicked it does one thing, held or right-clicked another.
final class HoldButton: NSButton {
    var onHold: () -> Void = {}
    override var mouseDownCanMoveWindow: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        highlight(true)
        let up = window?.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.45), inMode: .eventTracking, dequeue: true)
        highlight(false)
        guard let up else { return onHold() }
        if bounds.contains(convert(up.locationInWindow, from: nil)) { sendAction(action, to: target) }
    }

    override func rightMouseDown(with event: NSEvent) { if isEnabled { onHold() } }
    override func accessibilityPerformShowMenu() -> Bool { if isEnabled { onHold() }; return isEnabled }
}

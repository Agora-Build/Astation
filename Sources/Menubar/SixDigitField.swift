import AppKit

/// Six cells that fill as a code is typed or pasted. One secure field takes the typing, so other apps can't read the
/// keys and VoiceOver has one field. The cells show its digits, because the other device shows them too.
final class SixDigitField: NSView, NSTextFieldDelegate {
    static let cell = NSSize(width: 44, height: 52)
    private static let gap: CGFloat = 8, middle: CGFloat = 20

    private final class Input: NSSecureTextField {
        var focused: () -> Void = {}
        override func becomeFirstResponder() -> Bool {
            defer { focused() }
            return super.becomeFirstResponder()
        }
    }

    private let input = Input()
    var changed: () -> Void = {}

    var code: String {
        get { input.stringValue }
        set { input.stringValue = newValue; needsDisplay = true }
    }

    /// Takes the keyboard when it's turned on.
    var isEnabled: Bool {
        get { input.isEnabled }
        set {
            guard newValue != input.isEnabled else { return }
            input.isEnabled = newValue
            if newValue { window?.makeFirstResponder(input) }
            needsDisplay = true
        }
    }

    init() {
        super.init(frame: .zero)
        input.isEnabled = false
        input.alphaValue = 0
        input.delegate = self
        input.focused = { [weak self] in self?.needsDisplay = true }
        input.setAccessibilityLabel("Six-digit code")
        input.autoresizingMask = [.width, .height]
        addSubview(input)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.cell.width * 6 + Self.gap * 4 + Self.middle, height: Self.cell.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { if isEnabled { window?.makeFirstResponder(input) } }

    func controlTextDidChange(_ notification: Notification) {
        // By scalar: a digit with a combining mark is one Character between "0" and "9".
        let digits = String(String.UnicodeScalarView(code.unicodeScalars.filter { ("0"..."9").contains($0) }.prefix(6)))
        if digits != code {
            code = digits
            input.currentEditor()?.selectedRange = NSRange(location: digits.count, length: 0)
        }
        needsDisplay = true
        changed()
    }

    func controlTextDidEndEditing(_ notification: Notification) { needsDisplay = true }

    func shake() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -8, 8, -5, 5, 0]
        shake.duration = 0.35
        layer?.add(shake, forKey: "shake")
    }

    override func draw(_ dirtyRect: NSRect) {
        let digits = Array(code), typing = input.currentEditor() != nil && isEnabled
        for index in 0..<6 {
            let x = CGFloat(index) * (Self.cell.width + Self.gap) + (index > 2 ? Self.middle - Self.gap : 0)
            let next = typing && index == digits.count
            let line: CGFloat = next ? 2 : 1
            let path = NSBezierPath(roundedRect: NSRect(origin: NSPoint(x: x, y: 0), size: Self.cell)
                .insetBy(dx: line / 2, dy: line / 2), xRadius: 10, yRadius: 10)
            WindowLook.card.setFill(); path.fill()
            (next ? NSColor.controlAccentColor : WindowLook.line).setStroke()
            path.lineWidth = line; path.stroke()
            guard index < digits.count else { continue }
            let digit = NSAttributedString(string: String(digits[index]), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .medium), .foregroundColor: NSColor.labelColor])
            let size = digit.size()
            digit.draw(at: NSPoint(x: x + (Self.cell.width - size.width) / 2, y: (Self.cell.height - size.height) / 2))
        }
    }
}

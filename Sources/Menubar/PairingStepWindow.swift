import AppKit

/// The window of one step of pairing a host: a heading, what to do, the step's own views, then its buttons under a
/// line. The next step's window takes the place of the one before.
final class PairingStepWindow {
    static let contentWidth: CGFloat = 440
    private static let identifier = NSUserInterfaceItemIdentifier("pair-host")

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: contentWidth + 40, height: 180),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    /// The step's own button first, then the one that leaves it.
    let buttons: [NSButton]
    let content: NSStackView
    private var previous: NSWindow?

    /// Text between backquotes in `detail` is a command. `notes` stand at the left of the buttons.
    init(heading: String, detail: String, content sections: [NSView], notes: [NSView] = [], action: String, leave: String) {
        buttons = [action, leave].map { NSButton(title: $0, target: nil, action: nil) }
        buttons[0].keyEquivalent = "\r"
        window.title = "Pair Host"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.identifier = Self.identifier
        for button in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }

        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let text = NSTextField(wrappingLabelWithString: "")
        text.attributedStringValue = Self.text(detail)
        text.preferredMaxLayoutWidth = Self.contentWidth
        content = NSStackView(views: [title, text] + sections)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.setCustomSpacing(4, after: title)

        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: notes + [space, buttons[1], buttons[0]])
        footer.spacing = 8
        let line = NSBox()
        line.boxType = .separator

        let view = NSView()
        for part in [content, line, footer] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            line.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 18),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14)
        ])
        window.contentView = view
    }

    func show() {
        window.layoutIfNeeded()
        if !window.isVisible {
            previous = NSApp.windows.first { $0.identifier == Self.identifier && $0 !== window && $0.isVisible }
            if let previous {
                Self.move(window, to: previous)
                previous.orderOut(nil)
            } else { window.center() }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The step before comes back in this one's place.
    func close() {
        if let previous {
            self.previous = nil
            Self.move(previous, to: window)
            previous.makeKeyAndOrderFront(nil)
        }
        window.close()
    }

    private static func move(_ window: NSWindow, to other: NSWindow) {
        window.setFrameTopLeftPoint(NSPoint(x: other.frame.minX, y: other.frame.maxY))
    }

    private static func text(_ detail: String) -> NSAttributedString {
        let size = NSFont.systemFontSize, text = NSMutableAttributedString()
        for (index, part) in detail.components(separatedBy: "`").enumerated() {
            text.append(NSAttributedString(string: part, attributes: [
                .font: index % 2 == 0 ? NSFont.systemFont(ofSize: size) : .monospacedSystemFont(ofSize: size - 1, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return text
    }
}

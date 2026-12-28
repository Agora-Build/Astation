import AppKit

/// The parts of a Settings page built with AppKit: a title, notes, and cards of rows.
enum SettingsPage {
    /// A page that scrolls, and the column its parts go in.
    static func make() -> (scroll: NSScrollView, column: NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = FlippedSettingsView(), column = stack(spacing: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24)
        ])
        return (scroll, column)
    }

    static func stack(_ views: [NSView] = [], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.setHuggingPriority(.required, for: .vertical)
        add(views, to: stack)
        return stack
    }

    /// Buttons keep their own width; everything else takes the column's.
    static func add(_ views: [NSView], to column: NSStackView, inset: CGFloat = 0) {
        for view in views {
            column.addArrangedSubview(view)
            if !(view is NSButton) { view.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -inset).isActive = true }
        }
    }

    static func title(_ text: String) -> NSTextField { label(text, .systemFont(ofSize: 20, weight: .semibold)) }
    static func heading(_ text: String) -> NSTextField { label(text, .systemFont(ofSize: 13, weight: .semibold)) }
    static func note(_ text: String = "") -> NSTextField { quiet(NSTextField(wrappingLabelWithString: text)) }

    @discardableResult static func quiet(_ label: NSTextField) -> NSTextField {
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private static func label(_ text: String, _ font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        return label
    }

    static func buttons(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.spacing = 8
        return row
    }

    /// A name, with a quiet line under it, and its controls at the trailing edge. A menu or field is `width` wide where it fits.
    static func row(_ name: String, detail: NSTextField? = nil, _ controls: NSView..., width: CGFloat = 280) -> NSStackView {
        let title = label(name, .systemFont(ofSize: 13, weight: .medium))
        title.lineBreakMode = .byTruncatingTail
        let words = stack([title] + [detail.map(quiet)].compactMap { $0 }, spacing: 2)
        words.setContentHuggingPriority(.defaultLow, for: .horizontal)
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for control in controls {
            if control is NSPopUpButton || control is NSTextField {
                control.setAccessibilityLabel(name)
                control.setContentHuggingPriority(.defaultLow, for: .horizontal)
                control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                control.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
                let wide = control.widthAnchor.constraint(equalToConstant: width)
                wide.priority = .init(480)
                wide.isActive = true
            } else {
                control.setContentHuggingPriority(.required, for: .horizontal)
                control.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
        }
        let row = NSStackView(views: [words] + controls)
        row.distribution = .fill
        row.spacing = 10
        return row
    }
}

/// A card of rows with a line between them. A hidden row takes its line with it.
final class RowCard: NSStackView {
    init(_ rows: [NSView] = []) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 17
        edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        setHuggingPriority(.required, for: .vertical)
        add(rows)
    }
    required init?(coder: NSCoder) { nil }

    func add(_ rows: [NSView]) { SettingsPage.add(rows, to: self, inset: 24) }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        WindowLook.card.setFill()
        card.fill()
        WindowLook.line.setStroke()
        card.stroke()
        WindowLook.line.setFill()
        for row in arrangedSubviews.filter({ !$0.isHidden }).dropLast() {
            NSRect(x: 0, y: (row.frame.minY - spacing / 2).rounded(), width: bounds.width, height: 1).fill()
        }
    }
}

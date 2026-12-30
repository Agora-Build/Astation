import SwiftUI

/// Return sends, Shift-Return starts a new line, and the box grows with the lines.
/// An AppKit text view, because in SwiftUI's field a word that macOS suggests takes Shift-Return, and the page
/// decides how many of the lines show.
struct MessageBox: View {
    let placeholder: String
    @Binding var text: String
    let send: () -> Void
    /// Takes the files or the picture one pastes, where a message can have some.
    var pasteFiles: ((NSPasteboard) -> Bool)?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var window
    @State private var focused = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        MessageEditor(text: $text, focused: $focused, send: send, pasteFiles: pasteFiles)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .lineLimit(1)
                        .padding(.horizontal, MessageEditor.inset.width).padding(.vertical, MessageEditor.inset.height)
                        .allowsHitTesting(false)
                }
            }
            .background(shape.fill(Color(WindowLook.card)))
            .overlay(shape.strokeBorder(Color(WindowLook.line)))
            .overlay {
                if focused, isEnabled, window == .key {
                    shape.inset(by: -1).stroke(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3).allowsHitTesting(false)
                }
            }
            .help("Return sends. Shift-Return starts a new line.")
    }
}

private struct MessageEditor: NSViewRepresentable {
    static let inset = NSSize(width: 7, height: 4)
    private static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)

    @Binding var text: String
    @Binding var focused: Bool
    let send: () -> Void
    let pasteFiles: ((NSPasteboard) -> Bool)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let editor = MessageTextView(usingTextLayoutManager: false)
        editor.delegate = context.coordinator
        editor.font = Self.font
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.textContainerInset = Self.inset
        editor.textContainer?.lineFragmentPadding = 0
        editor.isVerticallyResizable = true
        editor.autoresizingMask = .width
        // Messages hold commands and names, which must arrive as typed.
        editor.inlinePredictionType = .no
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.box = self
        guard let editor = scroll.documentView as? MessageTextView else { return }
        editor.focusChanged = { focused = $0 }
        editor.pasteFiles = pasteFiles
        if editor.string != text {
            editor.inputContext?.discardMarkedText()
            editor.string = text
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        let enabled = context.environment.isEnabled
        editor.textColor = enabled ? .labelColor : .disabledControlTextColor
        guard editor.isEditable != enabled else { return }
        editor.isEditable = enabled
        editor.updateInsertionPointStateAndRestartTimer(true)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        return CGSize(width: width, height: Self.height(of: text, width: width))
    }

    private static func height(of text: String, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: [.font: font]), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(width - inset.width * 2, 20), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = 8
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: font)
        return ceil(max(line, layout.usedRect(for: container).maxY)) + inset.height * 2
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var box: MessageEditor

        init(_ box: MessageEditor) { self.box = box }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            box.text = editor.string
        }

        func textView(_ editor: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.shift) != true: box.send()
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)): editor.insertNewlineIgnoringFieldEditor(nil)
            case #selector(NSResponder.insertTab(_:)): editor.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): editor.window?.selectPreviousKeyView(nil)
            default: return false
            }
            return true
        }
    }
}

final class MessageTextView: NSTextView {
    var focusChanged: ((Bool) -> Void)?
    var pasteFiles: ((NSPasteboard) -> Bool)?
    var board = NSPasteboard.general

    override func paste(_ sender: Any?) {
        if isEditable, pasteFiles?(board) == true { return }
        super.paste(sender)
    }

    /// Without this, Paste is off while there is only a picture to paste.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        super.validateUserInterfaceItem(item)
            || item.action == #selector(paste(_:)) && isEditable && pasteFiles != nil && ChatFileSource.isOn(board)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        focusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focusChanged?(false)
        return true
    }

    /// Escape would open a list of words.
    override func complete(_ sender: Any?) {}
}

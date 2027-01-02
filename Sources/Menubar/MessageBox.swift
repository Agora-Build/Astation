import SwiftUI

/// The keys a chat may take from its message box. The cursor stands on the first or the last line as one sees them.
enum MessageBoxKey: Equatable {
    case up(onFirstLine: Bool), down(onLastLine: Bool), enter, escape
}

/// Return sends, Shift-Return starts a new line, and the box grows with the lines. In a form, where nothing sends, Return
/// starts a new line too.
/// An AppKit text view, because in SwiftUI's field a word that macOS suggests takes Shift-Return, and the page
/// decides how many of the lines show.
struct MessageBox: View {
    let placeholder: String
    @Binding var text: String
    let send: (() -> Void)?
    /// Takes the files or the picture one pastes, where a message can have some.
    var pasteFiles: ((NSPasteboard) -> Bool)?
    /// Asked first. False leaves the key to the box.
    var press: ((MessageBoxKey) -> Bool)?
    /// Another number gives the box the keyboard.
    var focus = 0
    /// A shell command, which nothing may change.
    var isCommand = false
    /// In the fixed-width font, which may change while one types.
    var isFixedWidth = false
    var leastLines = 1
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var window
    @State private var focused = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        MessageEditor(text: $text, focused: $focused, send: send, pasteFiles: pasteFiles, press: press, focus: focus, isCommand: isCommand,
            isFixedWidth: isCommand || isFixedWidth, leastLines: leastLines)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(Font(MessageEditor.font(isCommand || isFixedWidth)))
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
            .help(send == nil ? "" : "Return \(isCommand ? "runs it" : "sends"). Shift-Return starts a new line.")
    }
}

private struct MessageEditor: NSViewRepresentable {
    static let inset = NSSize(width: 7, height: 4)
    static func font(_ isFixedWidth: Bool) -> NSFont {
        isFixedWidth ? .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) : .systemFont(ofSize: NSFont.systemFontSize)
    }

    @Binding var text: String
    @Binding var focused: Bool
    let send: (() -> Void)?
    let pasteFiles: ((NSPasteboard) -> Bool)?
    let press: ((MessageBoxKey) -> Bool)?
    let focus: Int
    let isCommand: Bool
    let isFixedWidth: Bool
    let leastLines: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let editor = MessageTextView(usingTextLayoutManager: false)
        editor.delegate = context.coordinator
        editor.font = Self.font(isFixedWidth)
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
        if isCommand {
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.isAutomaticLinkDetectionEnabled = false
            editor.isAutomaticDataDetectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
            editor.isGrammarCheckingEnabled = false
            editor.smartInsertDeleteEnabled = false
        }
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
        let font = Self.font(isFixedWidth)
        if editor.font != font { editor.font = font }
        if editor.string != text {
            editor.inputContext?.discardMarkedText()
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            DispatchQueue.main.async { editor.window?.makeFirstResponder(editor) }
        }
        let enabled = context.environment.isEnabled
        editor.textColor = enabled ? .labelColor : .disabledControlTextColor
        guard editor.isEditable != enabled else { return }
        editor.isEditable = enabled
        editor.updateInsertionPointStateAndRestartTimer(true)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        return CGSize(width: width, height: Self.height(of: text, font: Self.font(isFixedWidth), width: width, leastLines: leastLines))
    }

    private static func height(of text: String, font: NSFont, width: CGFloat, leastLines: Int) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: [.font: font]), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(width - inset.width * 2, 20), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = 8
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: font)
        return ceil(max(line * CGFloat(leastLines), layout.usedRect(for: container).maxY)) + inset.height * 2
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var box: MessageEditor
        var focus: Int

        init(_ box: MessageEditor) { (self.box, focus) = (box, box.focus) }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            box.text = editor.string
        }

        func textView(_ editor: NSTextView, doCommandBy selector: Selector) -> Bool {
            if let press = box.press, let key = key(selector, in: editor), press(key) { return true }
            let isShifted = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            switch selector {
            case #selector(NSResponder.insertNewline(_:)) where box.send != nil && !isShifted: box.send?()
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)): editor.insertNewlineIgnoringFieldEditor(nil)
            case #selector(NSResponder.insertTab(_:)): editor.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): editor.window?.selectPreviousKeyView(nil)
            default: return false
            }
            return true
        }

        /// An input method that still composes a word keeps its keys.
        private func key(_ selector: Selector, in editor: NSTextView) -> MessageBoxKey? {
            guard !editor.hasMarkedText() else { return nil }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): return .up(onFirstLine: isCursor(in: editor, onFirstLine: true))
            case #selector(NSResponder.moveDown(_:)): return .down(onLastLine: isCursor(in: editor, onFirstLine: false))
            case #selector(NSResponder.insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.shift) != true: return .enter
            case #selector(NSResponder.insertTab(_:)): return .enter
            case #selector(NSResponder.cancelOperation(_:)): return .escape
            default: return nil
            }
        }

        private func isCursor(in editor: NSTextView, onFirstLine first: Bool) -> Bool {
            let cursor = editor.selectedRange(), length = (editor.string as NSString).length
            guard cursor.length == 0, let layout = editor.layoutManager, let container = editor.textContainer else { return false }
            layout.ensureLayout(for: container)
            var line = layout.extraLineFragmentRect
            if cursor.location < length || layout.extraLineFragmentTextContainer == nil, length > 0 {
                // Where a long line wraps, the cursor can stand at the end of the upper part.
                let before = cursor.location == length || cursor.location > 0 && editor.selectionAffinity == .upstream
                line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: cursor.location - (before ? 1 : 0)), effectiveRange: nil)
            }
            return first ? line.minY <= 0 : line.maxY >= layout.usedRect(for: container).maxY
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

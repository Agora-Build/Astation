import SwiftUI

/// What one can do with a message, from its buttons or its menu.
enum ChatAction {
    case openLink, copyLink, copy, copyMessage, share, listen, reply, explain, lookUp

    var symbol: String {
        switch self {
        case .openLink: "arrow.up.forward.square"
        case .copyLink: "link"
        case .copy, .copyMessage: "square.on.square"
        case .share: "square.and.arrow.up"
        case .listen: "speaker.wave.2"
        case .reply: "sparkles"
        case .explain: "lightbulb"
        case .lookUp: "book"
        }
    }

    func title(words: String?) -> String {
        let quoted = words.map { words in
            let line = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "“" + (line.count > 22 ? line.prefix(22).trimmingCharacters(in: .whitespaces) + "…" : line) + "”"
        }
        switch self {
        case .openLink: return "Open Link"
        case .copyLink: return "Copy Link"
        case .copy: return "Copy"
        case .copyMessage: return "Copy Message"
        case .share: return "Share…"
        case .listen: return quoted.map { "Listen to " + $0 } ?? "Listen"
        case .reply: return "Reply with AI"
        case .explain: return quoted.map { "Explain \($0) with AI" } ?? "Explain with AI"
        case .lookUp: return "Look Up " + (quoted ?? "")
        }
    }

    /// The menu's items, in the blocks its lines separate.
    static func menu(words: Bool, link: Bool, reply: Bool, explain: Bool, listen: Bool = true) -> [[ChatAction]] {
        let ai: [ChatAction] = (reply ? [.reply] : []) + (explain ? [.explain] : []), player: [ChatAction] = listen ? [.listen] : []
        let blocks: [[ChatAction]] = link ? [[.openLink, .copyLink], [.copyMessage, .share], ai]
            : words ? [[.copy, .copyMessage, .share], player, ai, [.lookUp]]
            : [[.copyMessage, .share], player, ai]
        return blocks.filter { !$0.isEmpty }
    }
}

/// A message in the list, or one of the notes Claude Code put in it.
struct ChatSpot: Hashable {
    let message: String
    var note: Int?
}

/// Where the messages stand, for the one view that shows their menus: an AppKit view for each message would double
/// the time a long chat takes to open.
final class ChatSpots {
    fileprivate(set) var frames: [ChatSpot: CGRect] = [:]
    /// What must stay in place while the list is laid out for another width: that share of the message's height, so far
    /// below the top of what one sees.
    private var held: (spot: ChatSpot, share: CGFloat, below: CGFloat)?
    fileprivate(set) weak var view: ChatMenuView?
    var reader: MessageReader?
    /// Which AI actions a message has now, nil when the chat no longer has it.
    var offers: (ChatSpot) -> (reply: Bool, explain: Bool)? = { _ in nil }
    /// An action on a message, or on the words selected in it.
    var perform: (ChatAction, ChatSpot, String?) -> Void = { _, _, _ in }

    /// Holds `message` where one sees it, else the one in the middle. Its buttons count first: somebody just clicked them.
    fileprivate func hold(_ message: String?) {
        guard let seen = view?.visibleRect, !seen.isEmpty else { return }
        let explained = message.map { ChatSpot(message: $0) }.flatMap { spot in frames[spot].map { (spot, $0) } }
        guard let (spot, frame) = explained.flatMap({ $0.1.intersects(seen) ? $0 : nil })
            ?? frames.first(where: { $0.value.contains(CGPoint(x: $0.value.midX, y: seen.midY)) }).map({ ($0.key, $0.value) }) else { return }
        let y = seen.contains(CGPoint(x: seen.midX, y: frame.maxY)) ? frame.maxY : frame.intersection(seen).midY
        held = (spot, (y - frame.minY) / frame.height, y - seen.minY)
        DispatchQueue.main.async { [self] in held = nil }
    }

    fileprivate func moved(_ spot: ChatSpot, to frame: CGRect) {
        frames[spot] = frame
        guard let held, held.spot == spot, let view, let scroll = view.enclosingScrollView else { return }
        self.held = nil
        let y = view.convert(CGPoint(x: 0, y: frame.minY + held.share * frame.height - held.below), to: scroll.documentView).y
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

extension View {
    func spot(_ spot: ChatSpot, in spots: ChatSpots) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChatMenuArea.space)) } action: { spots.moved(spot, to: $0) }
    }
}

/// Lies over the whole list.
struct ChatMenuArea: NSViewRepresentable {
    static let space = "chat"
    let spots: ChatSpots
    /// The explanation beside the list, and the message it is about.
    let narrow: Bool
    let explained: String?

    func makeNSView(context: Context) -> ChatMenuView {
        let view = ChatMenuView(spots)
        view.narrow = narrow
        spots.view = view
        return view
    }

    func updateNSView(_ view: ChatMenuView, context: Context) {
        // The rows aren't laid out for the new width yet.
        if view.narrow != narrow { spots.hold(explained ?? view.explained) }
        (view.narrow, view.explained) = (narrow, explained)
    }
}

/// Takes the click that opens a menu. Every other one goes to the messages below it.
final class ChatMenuView: NSView {
    private let spots: ChatSpots
    fileprivate var narrow = false
    fileprivate var explained: String?

    init(_ spots: ChatSpots) {
        self.spots = spots
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent,
              event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
              spot(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let (spot, frame) = spot(at: point), let offers = spots.offers(spot) else { return nil }
        let link = link(at: point), words = link == nil ? selection(in: frame)?.words : nil
        let menu = NSMenu()
        // A note has no place for the reader's buttons.
        for block in ChatAction.menu(words: words != nil, link: link != nil, reply: offers.reply, explain: offers.explain, listen: spot.note == nil) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for action in block {
                menu.addItem(Item(action, words: words) { [weak self] in
                    switch action {
                    case .openLink: if let link { NSWorkspace.shared.open(link) }
                    case .copyLink: if let link { Self.copy(link.absoluteString) }
                    case .copy: if let words { Self.copy(words) }
                    case .lookUp: self?.lookUp(in: frame)
                    default: self?.spots.perform(action, spot, words)
                    }
                })
            }
        }
        return menu
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The system's share menu, at the pointer.
    func share(_ text: String) {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [text]).show(relativeTo: NSRect(origin: point, size: NSSize(width: 1, height: 1)), of: self, preferredEdge: .maxY)
    }

    private func spot(at point: NSPoint) -> (ChatSpot, CGRect)? {
        spots.frames.first { $0.value.contains(point) && spots.offers($0.key) != nil }.map { ($0.key, $0.value) }
    }

    /// The words selected within `frame`. SwiftUI's selectable text is a text field, whose words the window's one
    /// field editor selects.
    private func selection(in frame: CGRect) -> (words: String, editor: NSTextView)? {
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSTextField,
              field.isDescendant(of: enclosingScrollView ?? self), frame.intersects(convert(field.bounds, from: field)) else { return nil }
        let words = (editor.string as NSString).substring(with: editor.selectedRange()).trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : (words, editor)
    }

    private func lookUp(in frame: CGRect) {
        guard let editor = selection(in: frame)?.editor else { return }
        editor.showDefinition(for: nil, range: editor.selectedRange(), options: nil)
    }

    /// The web address under the pointer. The field lays its text out again: only one that has the keyboard's focus
    /// tells where its letters are.
    private func link(at point: NSPoint) -> URL? {
        func field(in view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.bounds.contains($0.convert(point, from: self)) ? $0 : nil }
                ?? view.subviews.lazy.compactMap(field).first
        }
        guard let field = enclosingScrollView?.documentView.flatMap(field) else { return nil }
        let storage = NSTextStorage(attributedString: field.attributedStringValue), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: field.bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let glyph = layout.glyphIndex(for: field.convert(point, from: self), in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(field.convert(point, from: self)),
              let url = storage.attribute(.link, at: layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? URL else { return nil }
        return ChatText.opens(url) ? url : nil
    }

    private final class Item: NSMenuItem {
        private let run: () -> Void

        init(_ action: ChatAction, words: String?, run: @escaping () -> Void) {
            self.run = run
            super.init(title: action.title(words: words), action: #selector(chosen), keyEquivalent: "")
            target = self
            image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
        }

        required init(coder: NSCoder) { fatalError() }

        @objc private func chosen() { run() }
    }
}

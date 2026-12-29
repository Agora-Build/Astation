import AppKit

/// Shows dictated words where the captions stand, to correct or polish before they go into the text box. It takes
/// the keyboard but leaves the other app in front, so closing it gives the box the keyboard back.
final class DictationReviewController: NSObject, NSTextViewDelegate {
    private let dictation: VoiceDictationManager
    private let shortcut: () -> String
    private let showWindow: Bool
    private(set) var panel: TranscriptionCaptionPanel?
    let textView = ReviewTextView()
    let polishKnob = PolishKnob(frame: .zero)
    let insertButton = NSButton(title: "Insert", target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    private let destination = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let scroll = NSScrollView()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private weak var behind: NSWindow?
    /// What polishing replaced.
    private var unpolished: String?
    private var problem: String?
    private var polishing: Task<Void, Never>?
    var isPolishing: Bool { polishing != nil }
    /// Words that arrive while others are being typed: the window would take the keyboard from the box.
    private var waiting: [DictationWords]?

    init(dictation: VoiceDictationManager, shortcut: @escaping () -> String = { "" }, showWindow: Bool = true) {
        self.dictation = dictation; self.shortcut = shortcut; self.showWindow = showWindow
        super.init()
        dictation.review = { [weak self] in self?.add($0) }
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name, object) in [(NotificationCenter.default, Notification.Name.voiceDictationChanged, dictation as Any?),
                                       (workspace, NSWorkspace.didActivateApplicationNotification, nil)] {
            observers.append((center, center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in self?.refresh() }))
        }
    }
    deinit {
        polishing?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
        panel?.orderOut(nil)
    }

    /// New words go in at the cursor, so a selected mistake can be said again.
    func add(_ words: DictationWords) {
        guard waiting == nil else { waiting?.append(words); return }
        if panel == nil { build() }
        let wasPolishing = isPolishing
        polishing?.cancel(); polishing = nil
        problem = words.problem
        let shown = textView.string as NSString, cursor = textView.selectedRange()
        var own: String?
        if let unpolished {
            let end = (unpolished as NSString).length
            if cursor.location == shown.length { own = unpolished + Self.spaced(words.raw, in: unpolished as NSString, at: NSRange(location: end, length: 0)) }
        } else {
            own = shown.replacingCharacters(in: cursor, with: Self.spaced(words.raw, in: shown, at: cursor))
        }
        textView.isEditable = true
        textView.insertText(Self.spaced(words.text, in: shown, at: cursor), replacementRange: cursor)
        unpolished = own == textView.string ? nil : own
        open()
        if wasPolishing { polish() }
    }

    private static func spaced(_ words: String, in text: NSString, at range: NSRange) -> String {
        (apart(text.substring(to: range.location).last, words.first) ? " " : "") + words
            + (apart(words.last, text.substring(from: NSMaxRange(range)).first) ? " " : "")
    }
    /// Chinese, Japanese and Thai put no spaces between words.
    private static func apart(_ left: Character?, _ right: Character?) -> Bool {
        guard let left, let right, !left.isWhitespace, !right.isWhitespace,
              !"([{“‘/@#".contains(left), !".,;:!?)]}%…”’'".contains(right) else { return false }
        return ![left, right].contains { [0x0E00...0x0EFF, 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3FFFF]
            .contains { [value = $0.unicodeScalars.first!.value] in $0.contains(value) } }
    }

    private func open() {
        if !dictation.isReviewing {
            behind = NSApp.keyWindow
            if let captions = NSApp.windows.first(where: { $0 is TranscriptionCaptionPanel && $0 !== panel && $0.isVisible }) {
                panel?.setFrameOrigin(captions.frame.origin)
            }
        }
        dictation.isReviewing = true
        refresh()
        if showWindow { panel?.makeKeyAndOrderFront(nil) }
        panel?.makeFirstResponder(textView)
    }

    private func close() {
        polishing?.cancel(); polishing = nil; unpolished = nil; problem = nil
        textView.string = ""; textView.breakUndoCoalescing(); textView.undoManager?.removeAllActions()
        panel?.orderOut(nil)
        dictation.isReviewing = false
        if NSApp.isActive { behind?.makeKey() }
    }

    @objc func cancel() { close() }

    @objc func insert() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isPolishing else { return }
        close()
        waiting = []
        // The box needs a moment to get the keyboard back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            let failed = dictation.insertReviewed(text)
            DictationKeys.whenDone { [self] in
                let late = waiting ?? []; waiting = nil
                if let failed { add(DictationWords(text: text, raw: text, problem: failed)) }
                late.forEach(add)
            }
        }
    }

    @objc private func copyWords() {
        let chosen = textView.selectedRange()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(chosen.length > 0 ? (textView.string as NSString).substring(with: chosen) : textView.string, forType: .string)
    }

    @objc func togglePolish() {
        polishing?.cancel(); polishing = nil; problem = nil
        dictation.setPolishing(polishKnob.state == .on)
        if polishKnob.state == .on { polish(); return }
        if let unpolished { replace(with: unpolished); self.unpolished = nil }
        refresh()
    }

    private func polish() {
        let words = textView.string
        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        polishing = Task { @MainActor [weak self, dictation] in
            let result: Result<String, Error>
            do { result = .success(try await dictation.polished(words)) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.polishing = nil
            switch result {
            case .success(let text): self.replace(with: text); self.unpolished = words
            case .failure(let error): self.problem = error.localizedDescription
            }
            self.refresh()
        }
        refresh()
    }

    /// Command-Z takes it back.
    private func replace(with text: String) {
        textView.isEditable = true
        textView.insertText(text, replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
    }

    func textDidChange(_ notification: Notification) { resize() }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { textView.insertNewlineIgnoringFieldEditor(nil) } else { insert() }
            return true
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: return false
        }
    }

    func refresh() {
        guard panel != nil else { return }
        let settings = dictation.settings
        polishKnob.state = settings.polishing ? .on : .off
        textView.isEditable = !isPolishing
        textView.textColor = .white.withAlphaComponent(isPolishing ? 0.5 : 1)
        insertButton.isEnabled = !isPolishing
        destination.stringValue = "Into " + (NSWorkspace.shared.frontmostApplication?.localizedName ?? "the active text box")
        let hint = "Return: insert.  Esc: discard." + (shortcut().isEmpty ? "" : "  Hold \(shortcut()) to say more.")
        let listening = dictation.mode != .off && !dictation.isWaitingForResponse
        status.stringValue = problem ?? (isPolishing || dictation.isPolishing ? "Polishing..." : listening ? "Listening..." : hint)
        status.textColor = problem == nil ? .white.withAlphaComponent(0.6) : .systemOrange
        status.toolTip = problem
        resize()
    }

    private func build() {
        let (panel, content) = TranscriptionCaptionPanel.floating("Astation Dictation")
        TranscriptionCaptionPanel.style(copyButton, symbol: "doc.on.doc")
        let discard = NSButton(title: "Discard", target: self, action: #selector(cancel))
        TranscriptionCaptionPanel.style(discard)
        copyButton.target = self; copyButton.action = #selector(copyWords)
        copyButton.toolTip = "Copy the words, or the ones you selected."
        insertButton.target = self; insertButton.action = #selector(insert)
        insertButton.bezelStyle = .rounded; insertButton.bezelColor = .systemTeal
        polishKnob.compact = true; polishKnob.target = self; polishKnob.action = #selector(togglePolish)
        polishKnob.toolTip = "Polish these words and the next ones with the model in Voice Dictation settings. Off brings your own words back."
        destination.font = .systemFont(ofSize: 11, weight: .medium)
        destination.textColor = .white.withAlphaComponent(0.8)
        status.font = .systemFont(ofSize: 11)
        for label in [destination, status] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let top = NSStackView(views: [TranscriptionCaptionPanel.heading("DICTATION"), destination, NSView(), polishKnob, copyButton, discard])
        let bottom = NSStackView(views: [status, NSView(), insertButton])
        for row in [top, bottom] { row.spacing = 10; row.alignment = .centerY }

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        textView.delegate = self
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 20, weight: .medium)
        textView.textColor = .white
        textView.insertionPointColor = .systemTeal
        textView.selectedTextAttributes = [.backgroundColor: NSColor.systemTeal.withAlphaComponent(0.4), .foregroundColor: NSColor.white]
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.setAccessibilityLabel("Dictated words. Edit them, then press Return.")
        scroll.documentView = textView
        for child in [top, scroll, bottom] {
            child.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(child)
            child.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20).isActive = true
            child.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20).isActive = true
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            top.heightAnchor.constraint(equalToConstant: 32),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -10),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            bottom.heightAnchor.constraint(equalToConstant: 26)
        ])
        self.panel = panel
    }

    private func resize() {
        guard let panel, let container = textView.textContainer, let layout = textView.layoutManager else { return }
        textView.frame.size.width = panel.frame.width - 40
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).height, layout.extraLineFragmentRect.maxY)
        var frame = panel.frame
        frame.size.height = min(floor((panel.screen?.visibleFrame.height ?? 800) * 0.6), max(150, ceil(height) + 104))
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }
}

/// Another app owns the menu bar while one edits here, so the usual keys are handled in place.
final class ReviewTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let keys = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (event.charactersIgnoringModifiers?.lowercased(), keys) {
        case ("x", .command): cut(nil)
        case ("c", .command): copy(nil)
        case ("v", .command): pasteAsPlainText(nil)
        case ("a", .command): selectAll(nil)
        case ("z", .command): undoManager?.undo()
        case ("z", [.command, .shift]): undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

import AppKit
import AstationRemote

/// Shows dictated words where the captions stand, to correct, polish or translate before they go into the text box. It takes
/// the keyboard but leaves the other app in front, so closing it gives the box the keyboard back.
final class DictationReviewController: NSObject, NSTextViewDelegate {
    private let dictation: VoiceDictationManager
    private let shortcut: () -> String
    private let showWindow: Bool
    private let defaults: UserDefaults
    private let askAI: @MainActor (RemoteAIAsk) async throws -> String
    private(set) var panel: TranscriptionCaptionPanel?
    let textView = ReviewTextView()
    let polishKnob = PolishKnob(frame: .zero)
    let translateButton = HoldButton(title: "Translate", target: nil, action: nil)
    let backButton = NSButton(title: "", target: nil, action: nil)
    let forwardButton = NSButton(title: "", target: nil, action: nil)
    let insertButton = NSButton(title: "Insert", target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    private let destination = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let scroll = NSScrollView()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private weak var behind: NSWindow?
    private var steps: TextSteps?
    /// The text as polishing left it.
    private var polished: String?
    private var problem: String?
    private enum Work { case polish, translate }
    private var working: (work: Work, task: Task<Void, Never>)?
    var isWorking: Bool { working != nil }
    /// Shows the languages at the button.
    var popUp: (NSMenu, NSView) -> Void = { $0.popUp(positioning: nil, at: NSPoint(x: 0, y: $1.bounds.height + 4), in: $1) }
    /// Words that arrive while others are being typed: the window would take the keyboard from the box.
    private var waiting: [DictationWords]?

    init(dictation: VoiceDictationManager, shortcut: @escaping () -> String = { "" }, showWindow: Bool = true, defaults: UserDefaults = .standard,
         askAI: @escaping @MainActor (RemoteAIAsk) async throws -> String) {
        self.dictation = dictation; self.shortcut = shortcut; self.showWindow = showWindow; self.defaults = defaults; self.askAI = askAI
        super.init()
        dictation.review = { [weak self] in self?.add($0) }
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name, object) in [(NotificationCenter.default, Notification.Name.voiceDictationChanged, dictation as Any?),
                                       (workspace, NSWorkspace.didActivateApplicationNotification, nil)] {
            observers.append((center, center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in self?.refresh() }))
        }
    }
    deinit {
        working?.task.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
        panel?.orderOut(nil)
    }

    /// New words go in at the cursor, so a selected mistake can be said again.
    func add(_ words: DictationWords) {
        guard waiting == nil else { waiting?.append(words); return }
        if panel == nil { build() }
        let work = working?.work
        stop()
        problem = words.problem
        // `as NSString` would follow the text view's later changes.
        let shown = NSString(string: textView.string), cursor = textView.selectedRange()
        let own = shown.replacingCharacters(in: cursor, with: Self.spaced(words.raw, in: shown, at: cursor))
        textView.isEditable = true
        textView.insertText(Self.spaced(words.text, in: shown, at: cursor), replacementRange: cursor)
        if words.text != words.raw || polished == shown as String { polished = textView.string }
        steps = steps ?? TextSteps(own: shown as String)
        steps?.said(textView.string, after: shown as String, own: own) { ownWords in
            // Said into the middle of a translation, they have no place of their own in these words: they go to the end.
            guard cursor.length == 0 else { return nil }
            return ownWords + Self.spaced(words.raw, in: ownWords as NSString, at: NSRange(location: (ownWords as NSString).length, length: 0))
        }
        open()
        if let work { rewrite(work) }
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
        stop(); steps = nil; polished = nil; problem = nil
        textView.string = ""; textView.breakUndoCoalescing(); textView.undoManager?.removeAllActions()
        panel?.orderOut(nil)
        dictation.isReviewing = false
        if NSApp.isActive { behind?.makeKey() }
    }

    @objc func cancel() { close() }

    @objc func insert() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isWorking else { return }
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
        stop(); problem = nil
        dictation.setPolishing(polishKnob.state == .on)
        if polishKnob.state == .on { return rewrite(.polish) }
        if polished == textView.string { goBack() }
        refresh()
    }

    var language: TranslationLanguage? {
        get { defaults.string(forKey: "AstationTranslateTo").flatMap(TranslationLanguage.init) }
        set { defaults.set(newValue?.rawValue, forKey: "AstationTranslateTo") }
    }

    @objc func translate() { language == nil ? chooseLanguage() : rewrite(.translate) }

    private func chooseLanguage() {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Translate to"))
        for language in TranslationLanguage.allCases {
            let item = NSMenuItem(title: language.name, action: #selector(choseLanguage), keyEquivalent: "")
            item.target = self; item.representedObject = language.rawValue; item.state = language == self.language ? .on : .off
            menu.addItem(item)
        }
        popUp(menu, translateButton)
    }

    @objc private func choseLanguage(_ item: NSMenuItem) {
        language = (item.representedObject as? String).flatMap(TranslationLanguage.init)
        rewrite(.translate)
    }

    private func rewrite(_ work: Work) {
        let words = textView.string, asked = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, !isWorking else { return refresh() }
        problem = nil
        working = (work, Task { @MainActor [weak self, dictation, askAI, language] in
            var text: String?, problem: String?
            switch (work, language) {
            case (.polish, _): do { text = try await dictation.polished(words) } catch { problem = error.localizedDescription }
            case (.translate, let language?):
                (text, problem) = await ChatHelp.answer(askAI, RemoteAIAsk(.translate, asked, language: language.rawValue))
                if text == asked { problem = "This is in \(language.name) already." }
            case (.translate, nil): break
            }
            guard let self, !Task.isCancelled else { return }
            working = nil
            self.problem = problem
            if let text, problem == nil {
                replace(with: text)
                steps?.keep(words); steps?.keep(text)
                if work == .polish { polished = text }
            }
            refresh()
        })
        refresh()
    }

    private func stop() { working?.task.cancel(); working = nil }

    @objc func goBack() {
        guard !isWorking, steps?.canGoBack(from: textView.string) == true, let text = steps?.back(from: textView.string) else { return }
        problem = nil; replace(with: text); refresh()
    }

    @objc func goForward() {
        guard !isWorking, steps?.canGoForward(from: textView.string) == true, let text = steps?.forward(from: textView.string) else { return }
        problem = nil; replace(with: text); refresh()
    }

    /// Command-Z takes it back.
    private func replace(with text: String) {
        textView.isEditable = true
        textView.insertText(text, replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
    }

    func textDidChange(_ notification: Notification) { offer(); resize() }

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
        textView.isEditable = !isWorking
        textView.textColor = .white.withAlphaComponent(isWorking ? 0.5 : 1)
        insertButton.isEnabled = !isWorking
        polishKnob.isEnabled = working?.work != .translate
        offer()
        destination.stringValue = "Into " + (NSWorkspace.shared.frontmostApplication?.localizedName ?? "the active text box")
        let hint = "Return: insert.  Esc: discard." + (shortcut().isEmpty ? "" : "  Hold \(shortcut()) to say more.")
        let listening = dictation.mode != .off && !dictation.isWaitingForResponse
        status.stringValue = problem ?? (working?.work == .translate ? "Translating..." : isWorking || dictation.isPolishing ? "Polishing..." : listening ? "Listening..." : hint)
        status.textColor = problem == nil ? .white.withAlphaComponent(0.6) : .systemOrange
        status.toolTip = problem
        resize()
    }

    private func offer() {
        let text = textView.string
        translateButton.title = language.map { "To \($0.name)" } ?? "Translate"
        translateButton.isEnabled = !isWorking && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        backButton.isEnabled = !isWorking && steps?.canGoBack(from: text) == true
        forwardButton.isEnabled = !isWorking && steps?.canGoForward(from: text) == true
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
        TranscriptionCaptionPanel.style(translateButton, symbol: "translate")
        translateButton.target = self; translateButton.action = #selector(translate)
        translateButton.onHold = { [weak self] in self?.chooseLanguage() }
        translateButton.toolTip = "Translate these words with your Station’s AI. Hold to choose another language."
        for (button, symbol, label, action) in [(backButton, "arrow.uturn.backward", "Go back one step", #selector(goBack)),
                                                (forwardButton, "arrow.uturn.forward", "Go forward one step", #selector(goForward))] {
            TranscriptionCaptionPanel.style(button, symbol: symbol)
            button.imagePosition = .imageOnly
            button.target = self; button.action = action
            button.toolTip = label; button.setAccessibilityLabel(label)
        }
        destination.font = .systemFont(ofSize: 11, weight: .medium)
        destination.textColor = .white.withAlphaComponent(0.8)
        status.font = .systemFont(ofSize: 11)
        for label in [destination, status] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let top = NSStackView(views: [TranscriptionCaptionPanel.heading("DICTATION"), destination, NSView(), polishKnob, translateButton, backButton, forwardButton, copyButton, discard])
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

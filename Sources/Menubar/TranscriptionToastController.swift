import AppKit

final class TranscriptionCaptionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// The dark window that captions and dictation share, low on the screen the pointer is on.
    static func floating(_ title: String) -> (panel: TranscriptionCaptionPanel, content: NSView) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(620, bounds.width - 48)
        let frame = NSRect(x: bounds.midX - width / 2, y: bounds.minY + 72, width: width, height: 140)
        let panel = TranscriptionCaptionPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = title
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        let backdrop = NSVisualEffectView()
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.appearance = NSAppearance(named: .darkAqua)
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 16
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 1
        backdrop.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        panel.contentView = backdrop
        return (panel, backdrop)
    }

    static func heading(_ title: String) -> NSTextField {
        let header = NSTextField(labelWithString: title)
        header.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        header.textColor = .systemTeal
        return header
    }

    static func style(_ button: NSButton, symbol: String? = nil) {
        button.bezelStyle = .inline
        button.font = .systemFont(ofSize: 10)
        button.contentTintColor = .white.withAlphaComponent(0.8)
        guard let symbol else { return }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.title)
        button.imagePosition = .imageLeading
    }
}
private final class CaptionTextView: NSTextView {
    var copyPasteboard: NSPasteboard = .general
    var onUserScrollStarted: ((Bool) -> Void)?
    var onUserScrollEnded: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }
    override var needsPanelToBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        let navigation = [115, 116, 119, 121, 125, 126].contains(Int(event.keyCode))
        if navigation { onUserScrollStarted?([119, 121, 125].contains(Int(event.keyCode))) }
        super.keyDown(with: event)
        if navigation { onUserScrollEnded?() }
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard isSelectable, range.length > 0, NSMaxRange(range) <= (string as NSString).length else { return }
        copyPasteboard.clearContents()
        copyPasteboard.setString((string as NSString).substring(with: range), forType: .string)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // A nonactivating panel must handle these even while another app owns the menu bar.
        if isSelectable, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": copy(nil); return true
            case "a": selectAll(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isSelectable else { return nil }
        let menu = NSMenu()
        let copyItem = menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        let selectAllItem = menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        return menu
    }
}

private final class CaptionScroller: NSScroller {
    var onUserScrollStarted: (() -> Void)?
    var onUserScrollEnded: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        onUserScrollStarted?()
        defer { onUserScrollEnded?() }
        super.mouseDown(with: event)
    }
}

private final class CaptionScrollView: NSScrollView {
    var onUserScrollStarted: (() -> Void)?
    var onUserScrollEnded: (() -> Void)?
    private(set) var isUserScrolling = false
    private(set) var scrollingTowardBottom = false

    func installTrackedScroller() {
        let scroller = CaptionScroller()
        scroller.onUserScrollStarted = { [weak self] in self?.beginUserScroll() }
        scroller.onUserScrollEnded = { [weak self] in self?.endUserScroll() }
        verticalScroller = scroller
    }
    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { super.scrollWheel(with: event); return }
        beginUserScroll(towardBottom: event.scrollingDeltaY < 0)
        defer { endUserScroll() }
        super.scrollWheel(with: event)
    }
    func beginUserScroll(towardBottom: Bool = false) {
        scrollingTowardBottom = towardBottom
        isUserScrolling = true; onUserScrollStarted?()
    }
    func endUserScroll() {
        isUserScrolling = false; onUserScrollEnded?()
        scrollingTowardBottom = false
    }
}

/// A nonactivating caption surface. Only the initial placement is automatic;
/// dragging, including between monitors, owns its position thereafter.
final class TranscriptionToastController: NSObject, NSTextViewDelegate, NSPopoverDelegate {
    private static let segmentKey = NSAttributedString.Key("AstationCaptionSegmentKey")
    private weak var manager: AudioTranscriptionManager?
    private var observer: NSObjectProtocol?
    private var sourceObserver: NSObjectProtocol?
    private weak var dictation: VoiceDictationManager?
    private var dictationObserver: NSObjectProtocol?
    private var scrollObserver: NSObjectProtocol?
    let polishKnob = PolishKnob(frame: .zero)
    let modeButton = TranscriptionModeButton(frame: .zero)
    let dictationIndicator: NSStackView = {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Microphone")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        icon.contentTintColor = .systemTeal
        let label = NSTextField(labelWithString: "Dictation")
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .white.withAlphaComponent(0.9)
        let indicator = NSStackView(views: [icon, label])
        indicator.spacing = 6
        indicator.alignment = .centerY
        indicator.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 14
        indicator.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.12).cgColor
        indicator.layer?.borderColor = NSColor.systemTeal.withAlphaComponent(0.35).cgColor
        indicator.layer?.borderWidth = 1
        indicator.toolTip = "Microphone dictation is active. Transcription sources are paused."
        indicator.isHidden = true
        NSLayoutConstraint.activate([
            indicator.widthAnchor.constraint(equalToConstant: 92),
            indicator.heightAnchor.constraint(equalToConstant: 28),
            icon.widthAnchor.constraint(equalToConstant: 13),
            icon.heightAnchor.constraint(equalToConstant: 13)
        ])
        return indicator
    }()
    private(set) var appPicker: TranscriptionAppPickerController?
    private var appPopover: NSPopover?
    private var timer: Timer?
    private(set) var panel: TranscriptionCaptionPanel?
    private let textView = CaptionTextView()
    private let scroll = CaptionScrollView()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private var rendered: [TranscriptSegment] = []
    private var renderedWaitingMessage: String?
    private var renderedSourceTitles: [String: String] = [:]
    private var reviewUntil: TimeInterval?
    private var reviewStartOrigin = NSPoint.zero
    private var previousScrollOrigin = NSPoint.zero
    private let clock: () -> TimeInterval
    private let showWindow: Bool
    var isMonitoringCaptions: Bool { timer != nil }

    init(manager: AudioTranscriptionManager, showWindow: Bool = true, pasteboard: NSPasteboard = .general,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.manager = manager
        self.showWindow = showWindow
        self.clock = clock
        super.init()
        scroll.onUserScrollStarted = { [weak self] in self?.beginCaptionReview() }
        scroll.onUserScrollEnded = { [weak self] in self?.endCaptionReview() }
        textView.onUserScrollStarted = { [weak self] towardBottom in self?.scroll.beginUserScroll(towardBottom: towardBottom) }
        textView.onUserScrollEnded = { [weak self] in self?.scroll.endUserScroll() }
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main) { [weak self] _ in self?.captionScrollBoundsChanged() }
        modeButton.onSelect = { [weak self] mode in self?.selectMode(mode) }
        modeButton.onReselectApps = { [weak self] in self?.showAppPicker() }
        modeButton.canApplyPreview = { [weak self, weak manager] mode in
            mode != .apps || (self?.appPicker == nil && manager?.selectedApplicationIDs.isEmpty == false)
        }
        modeButton.onPreview = { [weak self] mode in
            guard let self else { return }
            if mode == .apps { self.manager?.refreshApplicationChoices(); self.refresh() }
            if mode == .apps, self.manager?.selectedApplicationIDs.isEmpty == true { self.showAppPicker() }
            else if mode != .apps { self.dismissAppPicker() }
        }
        polishKnob.compact = true; polishKnob.target = self; polishKnob.action = #selector(togglePolish)
        textView.copyPasteboard = pasteboard
        observer = NotificationCenter.default.addObserver(forName: .transcriptionChanged, object: manager, queue: .main) { [weak self] _ in self?.refresh() }
        sourceObserver = NotificationCenter.default.addObserver(forName: .audioRecordingChanged, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }
    deinit {
        appPopover?.close()
        timer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let sourceObserver { NotificationCenter.default.removeObserver(sourceObserver) }
        if let dictationObserver { NotificationCenter.default.removeObserver(dictationObserver) }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        panel?.orderOut(nil)
        manager?.updateFloatingCaptionVisibility(false)
    }
    func attachDictation(_ dictation: VoiceDictationManager) {
        if let dictationObserver { NotificationCenter.default.removeObserver(dictationObserver) }
        self.dictation = dictation
        dictationObserver = NotificationCenter.default.addObserver(forName: .voiceDictationChanged, object: dictation, queue: .main) { [weak self] _ in self?.refresh() }
        refreshPolishKnob()
    }
    private func refreshPolishKnob() {
        polishKnob.state = dictation?.settings.polishing == true ? .on : .off
        polishKnob.isHidden = dictation == nil || manager?.isDictating != true
        polishKnob.isEnabled = !polishKnob.isHidden
        polishKnob.toolTip = dictation?.isPolishing == true ? "Polishing this utterance. Turning off affects the next finalized utterance."
            : "Polish microphone dictation with the selected LLM. Configure its model in Voice Dictation settings. Live system/app captions are unchanged."
    }
    @objc private func togglePolish() {
        guard manager?.isDictating == true else { return }
        dictation?.setPolishing(polishKnob.state == .on)
    }

    private var captionsAtBottom: Bool { scroll.contentView.bounds.maxY >= textView.bounds.maxY - 1 }
    private func beginCaptionReview() {
        reviewStartOrigin = scroll.contentView.bounds.origin
        reviewUntil = clock() + 15
    }
    private func endCaptionReview() {
        let moved = scroll.contentView.bounds.origin.y != reviewStartOrigin.y
        reviewUntil = captionsAtBottom && (moved || scroll.scrollingTowardBottom) ? nil : clock() + 15
        refresh()
    }
    private func captionScrollBoundsChanged() {
        let origin = scroll.contentView.bounds.origin
        let moved = origin.y != previousScrollOrigin.y
        previousScrollOrigin = origin
        // Native wheel scrolling can update the clip bounds after scrollWheel returns.
        if moved, reviewUntil != nil, !scroll.isUserScrolling, captionsAtBottom {
            reviewUntil = nil
            refresh()
        }
    }

    private func showAppPicker() {
        guard let manager, appPicker == nil else { return }
        manager.refreshApplicationChoices()
        let selected = manager.selectedApplications
        var choices = manager.applicationChoices
        for app in selected where !choices.contains(where: { $0.bundleID == app.bundleID }) { choices.append(app) }
        let picker = TranscriptionAppPickerController(applications: choices, selectedIDs: selected.map(\.bundleID))
        picker.onCancel = { [weak self] in self?.modeButton.cancelPreview(); self?.dismissAppPicker() }
        picker.onRefresh = { [weak manager] in
            manager?.refreshApplicationChoices()
            return manager?.applicationChoices ?? []
        }
        picker.onApply = { [weak self, weak manager] ids in
            guard let self, manager?.saveApplicationSelection(ids) == true else { return }
            self.dismissAppPicker()
            self.selectMode(.apps)
        }
        picker.loadViewIfNeeded()
        appPicker = picker
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = picker
        popover.delegate = self
        appPopover = popover
        if showWindow, modeButton.window != nil {
            popover.show(relativeTo: modeButton.bounds, of: modeButton, preferredEdge: .maxY)
        }
    }

    private func dismissAppPicker() {
        let popover = appPopover
        appPopover = nil; appPicker = nil
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) { appPopover = nil; appPicker = nil }

    private func selectMode(_ mode: TranscriptionMode) {
        guard let manager else { return }
        if mode == .apps && manager.selectedApplicationIDs.isEmpty { showAppPicker(); return }
        let value: TranscriptionSettings
        do { value = try manager.settings(for: mode) }
        catch {
            manager.selectMode(mode)
            return
        }
        if mode != .off, manager.requiresConsent(for: value) {
            let alert = NSAlert()
            alert.messageText = "Upload \(value.selectedSourceIDs.count) source(s) for transcription?"
            alert.informativeText = value.provider == .agora
                ? "Selected audio will be uploaded to Agora in separate sessions, which may incur charges. Original recordings stay on this Mac."
                : "Selected audio will be uploaded to \(value.customEndpoint). Service charges and retention depend on this provider."
            alert.addButton(withTitle: "Allow and Start"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else {
                modeButton.reflect(manager.desiredMode, title: manager.sourceButtonTitle, applications: manager.selectedApplications)
                return
            }
            manager.selectMode(mode, cloudConsent: true)
        } else { manager.selectMode(mode) }
        modeButton.reflect(manager.desiredMode, title: manager.sourceButtonTitle, applications: manager.selectedApplications)
    }

    func refresh() {
        guard let manager else { return }
        modeButton.reflect(manager.desiredMode, title: manager.sourceButtonTitle, applications: manager.selectedApplications)
        modeButton.isHidden = manager.isDictating
        dictationIndicator.isHidden = !manager.isDictating
        if modeButton.isHidden || modeButton.selection.displayed != .apps { dismissAppPicker() }
        refreshPolishKnob()
        modeButton.paused = manager.isDictating && manager.wantsTranscription
        modeButton.changing = manager.state == .preparing || manager.state == .stopping
        manager.expireFloatingCaptions()
        let segments = manager.floatingCaptionBuffer.lines.map(\.segment)
        let reviewing = scroll.isUserScrolling || reviewUntil.map { clock() < $0 } == true
        let reviewExpired = reviewUntil != nil && !reviewing
        if reviewExpired { reviewUntil = nil }
        let speechOngoing = manager.isActive || manager.isDictating
        // Text expires after 20 seconds; the source control remains available until Hide.
        updateRefreshTimer(shouldRun: manager.settings.floatingCaptions
            && (speechOngoing || !segments.isEmpty || reviewing))
        guard manager.settings.floatingCaptions, dictation?.isReviewing != true else {
            reviewUntil = nil
            panel?.orderOut(nil)
            textView.isSelectable = false
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            copyButton.isEnabled = false
            manager.updateFloatingCaptionVisibility(false)
            return
        }
        if panel == nil { createPanel() }
        let waitingMessage = segments.isEmpty ? (manager.isDictating ? "Listening for microphone dictation..." : manager.isActive
            ? "Waiting for speech from your selected sources..."
            : manager.message ?? "Pick a source; it starts after one second") : nil
        // Keep the displayed snapshot stable while reading; capture and saving continue.
        if !reviewing && (rendered != segments || renderedWaitingMessage != waitingMessage || renderedSourceTitles != manager.sourceTitles) {
            rendered = segments
            renderedWaitingMessage = waitingMessage
            renderedSourceTitles = manager.sourceTitles
            let content = waitingMessage.map { NSAttributedString(string: $0, attributes: [
                .font: NSFont.systemFont(ofSize: 18, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.75)
            ]) } ?? Self.captionText(segments, sourceTitles: manager.sourceTitles)
            let selection = textView.textStorage.flatMap {
                Self.preservedSelection(textView.selectedRange(), from: $0, to: content)
            }
            textView.textStorage?.setAttributedString(content)
            textView.isSelectable = !segments.isEmpty
            textView.setSelectedRange(selection ?? NSRange(location: 0, length: 0))
            resizeToContent()
            if selection == nil && (!reviewExpired || speechOngoing) { scrollCaptionsToEnd() }
        }
        if reviewExpired && speechOngoing { scrollCaptionsToEnd() }
        textView.isSelectable = !rendered.isEmpty
        copyButton.isEnabled = !rendered.isEmpty
        updateCopyTooltip()
        if showWindow { panel?.orderFrontRegardless() }
        manager.updateFloatingCaptionVisibility(true)
    }

    private func updateRefreshTimer(shouldRun: Bool) {
        if !shouldRun {
            timer?.invalidate(); timer = nil
        } else if timer == nil {
            // Expire captions even when no new speech arrives.
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    static func captionText(_ segments: [TranscriptSegment], sourceTitles: [String: String] = [:]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        paragraph.paragraphSpacing = 10
        for (index, segment) in segments.enumerated() {
            let showSource = sourceTitles.count > 1 && segment.sourceID != "microphone"
            let source = showSource ? "\(sourceTitles[segment.sourceID] ?? segment.sourceID)  " : ""
            let prefix = source + (segment.isTranslation ? "\(segment.language)  " : "")
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(NSAttributedString(string: prefix + segment.text, attributes: [
                segmentKey: segment.key,
                .font: NSFont.systemFont(ofSize: segment.isTranslation ? 17 : 20, weight: .medium),
                .foregroundColor: segment.isTranslation ? NSColor.systemTeal
                    : NSColor.white.withAlphaComponent(segment.isFinal ? 1 : 0.75),
                .paragraphStyle: paragraph
            ]))
        }
        return result
    }

    /// Anchor both ends to caption identities so updates or earlier expirations do
    /// not move a selection to unrelated words. Changed/expired selections clear.
    static func preservedSelection(_ selection: NSRange, from old: NSAttributedString, to new: NSAttributedString) -> NSRange? {
        guard selection.length > 0, selection.location != NSNotFound, NSMaxRange(selection) <= old.length else { return nil }
        func mappedIndex(_ index: Int) -> Int? {
            var oldRange = NSRange()
            guard let key = old.attribute(segmentKey, at: index, effectiveRange: &oldRange) as? String else { return nil }
            var match: NSRange?
            new.enumerateAttribute(segmentKey, in: NSRange(location: 0, length: new.length)) { value, range, stop in
                if value as? String == key { match = range; stop.pointee = true }
            }
            guard let match, index - oldRange.location < match.length else { return nil }
            return match.location + index - oldRange.location
        }
        guard let start = mappedIndex(selection.location), let end = mappedIndex(NSMaxRange(selection) - 1), end >= start else { return nil }
        let mapped = NSRange(location: start, length: end - start + 1)
        guard (old.string as NSString).substring(with: selection) == (new.string as NSString).substring(with: mapped) else { return nil }
        return mapped
    }

    func textViewDidChangeSelection(_ notification: Notification) { updateCopyTooltip() }

    private func updateCopyTooltip() {
        copyButton.toolTip = textView.selectedRange().length > 0
            ? "Copy selected caption text. You can also use Command-C or right-click > Copy."
            : "Copy all visible captions. Select words to copy only that text."
    }

    private func createPanel() {
        let (panel, backdrop) = TranscriptionCaptionPanel.floating("Astation Live Captions")
        panel.becomesKeyOnlyIfNeeded = true
        let header = TranscriptionCaptionPanel.heading("LIVE CAPTIONS")
        header.setAccessibilityLabel("Live captions. Drag this header to move the window to any display.")
        copyButton.target = self
        copyButton.action = #selector(copyCaptions)
        TranscriptionCaptionPanel.style(copyButton, symbol: "doc.on.doc")
        copyButton.setAccessibilityLabel("Copy captions")
        let hide = NSButton(title: "Hide", target: self, action: #selector(hideCaptions))
        TranscriptionCaptionPanel.style(hide)
        hide.toolTip = "Hide this window without stopping transcription. Use Show Floating Captions in the Astation menu or settings to restore it."
        polishKnob.compact = true
        polishKnob.target = self; polishKnob.action = #selector(togglePolish)
        refreshPolishKnob()
        let top = NSStackView(views: [header, modeButton, dictationIndicator, NSView(), polishKnob, copyButton, hide])
        top.spacing = 10
        top.alignment = .centerY
        modeButton.setContentHuggingPriority(.required, for: .horizontal)
        modeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.installTrackedScroller()
        scroll.autohidesScrollers = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.delegate = self
        textView.selectedTextAttributes = [.backgroundColor: NSColor.systemTeal.withAlphaComponent(0.4), .foregroundColor: NSColor.white]
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("Transcription captions. Select text to copy words or passages.")
        scroll.documentView = textView
        for child in [top, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(child)
        }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 20),
            top.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -20),
            top.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 12),
            top.heightAnchor.constraint(equalToConstant: 32),
            scroll.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -16)
        ])
        self.panel = panel
    }

    private func resizeToContent() {
        guard let panel else { return }
        // A legacy (always-shown) scroller narrows the clip view; text wider than it
        // scrolls sideways and clips the start of each line.
        let width = NSScrollView.contentSize(forFrameSize: NSSize(width: panel.frame.width - 40, height: 100),
            horizontalScrollerClass: nil, verticalScrollerClass: CaptionScroller.self, borderType: .noBorder,
            controlSize: .regular, scrollerStyle: scroll.scrollerStyle).width
        textView.frame.size.width = width
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
        let contentHeight = textView.layoutManager?.usedRect(for: textView.textContainer!).height ?? 40
        let limit = min(360, (panel.screen?.visibleFrame.height ?? 800) * 0.6)
        // Preserve the user's origin on any monitor as captions wrap or expire.
        var frame = panel.frame
        frame.size.height = min(limit, max(112, ceil(contentHeight) + 68))
        panel.setFrame(frame, display: true)
        textView.frame.size.height = contentHeight
    }
    private func scrollCaptionsToEnd() {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, textView.frame.height - clip.bounds.height)))
        scroll.reflectScrolledClipView(clip)
    }

    @objc private func copyCaptions() {
        refresh()
        guard copyButton.isEnabled else { return }
        if textView.selectedRange().length > 0 {
            textView.copy(nil)
        } else {
            textView.copyPasteboard.clearContents()
            textView.copyPasteboard.setString(textView.string, forType: .string)
        }
    }
    @objc private func hideCaptions() { manager?.setFloatingCaptions(false) }
}

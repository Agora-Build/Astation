import AppKit

final class VoiceDictationViewController: NSViewController, NSTextFieldDelegate {
    private let manager: VoiceDictationManager
    let polishKnob = PolishKnob(frame: .zero)
    private let typeInActiveTextField = NSButton(checkboxWithTitle: "Type in active text field", target: nil, action: nil)
    private let reviewFirst = NSButton(checkboxWithTitle: "Show the words first, to edit or polish", target: nil, action: nil)
    private let saveToFiles = NSButton(checkboxWithTitle: "Save dictation to files", target: nil, action: nil)
    private let fileControls = NSStackView()
    private let folder = NSTextField(wrappingLabelWithString: "")
    private let showFiles = NSButton(title: "Show Saved Dictation", target: nil, action: nil)
    private let fileStatus = NSTextField(wrappingLabelWithString: "")
    private let provider = NSPopUpButton()
    private let remoteControls = NSStackView()
    private let endpoint = NSTextField()
    private let model = NSTextField()
    private let consent = NSButton(checkboxWithTitle: "Allow dictation text uploads to this exact endpoint", target: nil, action: nil)
    private let key = NSSecureTextField()
    private let details = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let keyStatus = NSTextField(wrappingLabelWithString: "")
    private var observer: NSObjectProtocol?
    private var transcriptionObserver: NSObjectProtocol?
    private var renderedSettings: DictationSettings?
    var onConfigureTranscription: (() -> Void)?

    init(manager: VoiceDictationManager) { self.manager = manager; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let transcriptionObserver { NotificationCenter.default.removeObserver(transcriptionObserver) }
    }
    override func loadView() {
        let (scroll, page) = SettingsPage.make()
        view = scroll
        func button(_ title: String, _ action: Selector) -> NSButton {
            let button = NSButton(title: title, target: self, action: action); button.bezelStyle = .rounded
            return button
        }
        for control in [reviewFirst, typeInActiveTextField, saveToFiles] {
            control.target = self; control.action = #selector(changeOutputs)
            control.setAccessibilityLabel(control.title)
        }
        showFiles.target = self; showFiles.action = #selector(showSavedFiles); showFiles.bezelStyle = .rounded
        polishKnob.target = self; polishKnob.action = #selector(togglePolish)
        provider.addItems(withTitles: DictationLLMProvider.allCases.map(\.title))
        provider.target = self; provider.action = #selector(changeSettings)
        endpoint.placeholderString = "Full /v1/chat/completions endpoint"
        endpoint.delegate = self
        model.placeholderString = "Model name installed / available at this endpoint"
        key.placeholderString = "LLM API key (stored in Keychain, never in preferences)"
        consent.target = self; consent.action = #selector(confirmConsent)
        SettingsPage.quiet(status)
        fileControls.orientation = .vertical; fileControls.alignment = .leading; fileControls.spacing = 6
        SettingsPage.add([SettingsPage.row("Folder", detail: folder, showFiles, button("Choose Dictation Folder...", #selector(chooseFolder))),
            SettingsPage.quiet(fileStatus)], to: fileControls)
        remoteControls.orientation = .vertical; remoteControls.alignment = .leading; remoteControls.spacing = 10
        SettingsPage.add([SettingsPage.row("Endpoint", endpoint, width: 360), SettingsPage.row("Model", model, width: 360), consent,
            SettingsPage.row("API key", detail: keyStatus, key, width: 360),
            SettingsPage.buttons([button("Apply Model Settings", #selector(changeSettings)), button("Save LLM Key", #selector(saveKey)),
                button("Clear LLM Key", #selector(clearKey)), NSView()])], to: remoteControls)
        let speech = RowCard([
            SettingsPage.row("Speech model", detail: SettingsPage.note("Dictation uses the installed local model selected in Live Transcription. It pauses all other transcription sources while listening, then resumes your selection. Original audio recordings and RTC continue."),
                button("Choose / Download Speech Model...", #selector(configureASR))),
            SettingsPage.row("Typing", detail: SettingsPage.note("Needs macOS's Accessibility permission."),
                button("Allow Accessibility for Typing...", #selector(allowAccessibility)))
        ])
        let use = SettingsPage.note("Choose any combination, including files only. Showing the words first lets you correct them before they are typed. Typing never presses Return. Results also appear in floating captions. File saving is independent of live transcription saving.")
        SettingsPage.add([
            SettingsPage.title("Voice Dictation"),
            SettingsPage.note("Push-to-talk captures while you hold the shortcut; release to finish. Hands-Free listens continuously until you stop it. Both use only your local microphone."),
            status,
            speech,
            SettingsPage.heading("Use result"),
            RowCard([typeInActiveTextField, reviewFirst, saveToFiles, fileControls]),
            use,
            SettingsPage.heading("Polish"),
            RowCard([
                SettingsPage.row("Refine the words, keep the meaning", detail: SettingsPage.note("Punctuation, grammar, and filler cleanup after speech recognition."), polishKnob),
                SettingsPage.row("Polishing LLM", detail: details, provider),
                remoteControls
            ]),
            SettingsPage.note("Polishing is optional and defaults off. If the selected model fails, raw ASR stays in captions; nothing is typed as a fallback. The knob on floating captions controls this same setting.")
        ], to: page)
        for part in [speech, use] { page.setCustomSpacing(20, after: part) }
        observer = NotificationCenter.default.addObserver(forName: .voiceDictationChanged, object: manager, queue: .main) { [weak self] _ in self?.refresh() }
        transcriptionObserver = NotificationCenter.default.addObserver(forName: .transcriptionChanged, object: nil, queue: .main) { [weak self] _ in self?.refreshStatus() }
        refresh()
    }
    func refresh() {
        guard isViewLoaded else { return }
        let settings = manager.settings
        polishKnob.state = settings.polishing ? .on : .off
        reviewFirst.state = settings.reviewFirst ? .on : .off
        typeInActiveTextField.state = settings.typeInActiveTextField ? .on : .off
        saveToFiles.state = settings.saveToFiles ? .on : .off
        fileControls.isHidden = !settings.saveToFiles
        folder.stringValue = (settings.folderPath as NSString).abbreviatingWithTildeInPath
        fileStatus.stringValue = manager.fileMessage ?? "Final dictation is saved as TXT and JSONL, with private file permissions."
        showFiles.isEnabled = manager.lastDictationFolder != nil
        provider.selectItem(at: DictationLLMProvider.allCases.firstIndex(of: settings.provider)!)
        // Preserve edits while ASR/status events arrive.
        if renderedSettings?.provider != settings.provider || renderedSettings?.endpoint != settings.endpoint || renderedSettings?.model != settings.model {
            if renderedSettings?.endpoint != settings.endpoint { key.stringValue = "" }
            endpoint.stringValue = settings.endpoint; model.stringValue = settings.model
        }
        if renderedSettings?.consentEndpoint != settings.consentEndpoint || renderedSettings?.provider != settings.provider || renderedSettings?.endpoint != settings.endpoint {
            consent.state = settings.hasUploadConsent ? .on : .off
        }
        renderedSettings = settings
        remoteControls.isHidden = settings.provider == .local
        endpoint.isEnabled = settings.provider == .custom || settings.provider == .localServer
        consent.isHidden = !settings.requiresUploadConsent
        if settings.provider == .local {
            details.stringValue = DictationPolishing.localAvailability ?? "Apple's compact on-device model is ready. Runs locally; no transcript upload. macOS manages its model download."
        } else if settings.provider == .localServer {
            details.stringValue = "Run a small Qwen model locally with Ollama or llama.cpp. Default: qwen3:4b at localhost:11434. Install the runtime/model separately (for Ollama: ollama pull qwen3:4b). This option accepts localhost only and never falls back to cloud. Model size/speed depend on your chosen model and Mac."
        } else if settings.provider == .cloud {
            details.stringValue = "Cloud polishing sends recognized text (not audio) directly to OpenAI. Uses your API key and may incur provider charges. Model name is configurable."
        } else {
            details.stringValue = "Use any OpenAI-compatible Chat Completions server. For local small models, run Ollama / llama.cpp and enter its installed model name. HTTP is allowed only on localhost; no automatic model downloads or server startup."
        }
        keyStatus.stringValue = manager.keyMessage ?? "LLM keys are separate from transcription-service keys."
        refreshStatus()
    }
    private func refreshStatus() {
        guard isViewLoaded else { return }
        status.stringValue = manager.unavailableReason ?? manager.message ?? "Ready. Configure shortcuts in Keyboard Shortcuts."
    }
    @objc private func togglePolish() { manager.setPolishing(polishKnob.state == .on) }
    @objc private func changeOutputs() {
        var settings = manager.settings
        settings.reviewFirst = reviewFirst.state == .on
        settings.typeInActiveTextField = typeInActiveTextField.state == .on
        settings.saveToFiles = saveToFiles.state == .on
        manager.updateSettings(settings)
    }
    @objc private func changeSettings() {
        var settings = manager.settings
        let selectedProvider = DictationLLMProvider.allCases[max(0, provider.indexOfSelectedItem)]
        if selectedProvider == settings.provider {
            if settings.provider == .cloud { settings.cloudModel = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            if settings.provider == .localServer {
                settings.localEndpoint = endpoint.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.localModel = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if settings.provider == .custom {
                settings.customEndpoint = endpoint.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.customModel = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Editing the URL never carries an old endpoint's consent to a new host.
            if settings.consentEndpoint != settings.endpoint { settings.consentEndpoint = nil }
        }
        settings.provider = selectedProvider
        manager.updateSettings(settings)
    }
    @objc private func confirmConsent() {
        let allowed = consent.state == .on
        changeSettings()
        var settings = manager.settings; settings.consentEndpoint = allowed ? settings.endpoint : nil
        manager.updateSettings(settings)
    }
    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === endpoint else { return }
        if endpoint.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) != manager.settings.endpoint { consent.state = .off }
    }
    @objc private func saveKey() { changeSettings(); manager.saveKey(key.stringValue); key.stringValue = "" }
    @objc private func clearKey() { manager.saveKey(nil); key.stringValue = "" }
    @objc private func configureASR() { onConfigureTranscription?() }
    @objc private func allowAccessibility() { DictationTextBox.requestPermission() }
    @objc private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: manager.settings.folderPath, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var value = manager.settings; value.folderPath = url.path; manager.updateSettings(value)
    }
    @objc private func showSavedFiles() { if let url = manager.lastDictationFolder { NSWorkspace.shared.open(url) } }
}

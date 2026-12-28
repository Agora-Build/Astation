import AppKit
import UniformTypeIdentifiers


final class TranscriptionViewController: NSViewController {
    static let languages: [(code: String, title: String)] = [
        ("en-US", "English (US)"), ("en-GB", "English (UK)"), ("zh-CN", "Chinese (Mandarin)"),
        ("zh-TW", "Chinese (Taiwan)"), ("zh-HK", "Chinese (Cantonese)"), ("ja-JP", "Japanese"),
        ("ko-KR", "Korean"), ("es-ES", "Spanish"), ("fr-FR", "French"), ("de-DE", "German"),
        ("it-IT", "Italian"), ("pt-BR", "Portuguese (Brazil)"), ("hi-IN", "Hindi"),
        ("ar-SA", "Arabic"), ("ru-RU", "Russian"), ("vi-VN", "Vietnamese")
    ]
    private let recorder: AudioRecordingManager
    private let manager: AudioTranscriptionManager
    private let providerPicker = NSPopUpButton()
    private let modelPicker = NSPopUpButton()
    private let modelDetails = NSTextField(wrappingLabelWithString: "")
    private let languagePicker = NSPopUpButton()
    private let translationPicker = NSPopUpButton()
    private let manifestField = NSTextField()
    private let toastToggle = NSButton(checkboxWithTitle: "Floating captions - multiline, last 20 seconds", target: nil, action: nil)
    private let downloadButton = NSButton(title: "Download Selected Model", target: nil, action: nil)
    private let startButton = NSButton(title: "Start Transcription", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Transcript", target: nil, action: nil)
    private let exportButton = NSButton(title: "Save Transcript...", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let modelLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let privacyLabel = NSTextField(wrappingLabelWithString: "")
    private let localControls = RowCard()
    private let customControls = RowCard()
    private let endpointField = NSTextField()
    private let remoteModelField = NSTextField()
    private let keyField = NSSecureTextField()
    private let keyStatus = NSTextField(wrappingLabelWithString: "")
    private let saveKeyButton = NSButton(title: "Save Key", target: nil, action: nil)
    private let clearKeyButton = NSButton(title: "Clear Key", target: nil, action: nil)
    private let chunkPicker = NSPopUpButton()
    private let autoSaveToggle = NSButton(checkboxWithTitle: "Auto-save transcript - TXT + live JSONL history", target: nil, action: nil)
    private var autoSaveControls = NSStackView()
    private let transcriptFolder = NSTextField(wrappingLabelWithString: "")
    private let chooseTranscriptFolder = NSButton(title: "Choose Transcript Folder...", target: nil, action: nil)
    private let showSavedButton = NSButton(title: "Show Saved", target: nil, action: nil)
    private let autoSaveStatus = NSTextField(wrappingLabelWithString: "")
    private var observers: [NSObjectProtocol] = []

    init(recorder: AudioRecordingManager, manager: AudioTranscriptionManager? = nil) {
        self.recorder = recorder; self.manager = manager ?? recorder.transcription
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    override func loadView() {
        let (scroll, page) = SettingsPage.make()
        view = scroll
        toastToggle.target = self; toastToggle.action = #selector(toggleToast)
        autoSaveToggle.target = self; autoSaveToggle.action = #selector(changeSettings)
        providerPicker.addItems(withTitles: TranscriptionProvider.allCases.map(\.title))
        languagePicker.addItems(withTitles: Self.languages.map(\.title))
        translationPicker.addItems(withTitles: ["Off"] + Self.languages.map(\.title))
        modelPicker.addItems(withTitles: LocalTranscriptionModel.allCases.map(\.title))
        chunkPicker.addItems(withTitles: ["5 seconds", "10 seconds", "15 seconds"])
        for control in [providerPicker, languagePicker, translationPicker, modelPicker, manifestField, endpointField,
                        remoteModelField, chunkPicker] as [NSControl] {
            control.target = self; control.action = #selector(changeSettings)
        }
        for (button, action) in [(downloadButton, #selector(downloadModel)), (startButton, #selector(toggleTranscription)),
                                 (copyButton, #selector(copyTranscript)), (exportButton, #selector(exportTranscript)),
                                 (saveKeyButton, #selector(saveCustomKey)), (clearKeyButton, #selector(clearCustomKey)),
                                 (chooseTranscriptFolder, #selector(chooseFolder)), (showSavedButton, #selector(showSaved))] {
            button.bezelStyle = .rounded; button.target = self; button.action = action
        }
        manifestField.placeholderString = "Optional HTTPS manifest from GitHub or dl.agora.build"
        endpointField.placeholderString = "https://your-server/v1/audio/transcriptions"
        remoteModelField.placeholderString = "Server model name, e.g. whisper-1"
        keyField.placeholderString = "Optional API key - stored only in Keychain"
        progress.isIndeterminate = false
        progress.minValue = 0; progress.maxValue = 1
        progress.style = .bar
        for label in [statusLabel, privacyLabel, autoSaveStatus] { SettingsPage.quiet(label) }
        localControls.add([
            SettingsPage.row("Local model", detail: modelDetails, modelPicker),
            SettingsPage.stack([SettingsPage.row("Download", detail: modelLabel, downloadButton), progress], spacing: 8),
            SettingsPage.row("Model mirror", manifestField, width: 360)
        ])
        customControls.add([
            SettingsPage.row("Endpoint", endpointField, width: 360),
            SettingsPage.row("Server model", remoteModelField, width: 360),
            SettingsPage.row("Audio window", chunkPicker),
            SettingsPage.stack([SettingsPage.row("API key", detail: keyStatus, keyField, width: 360),
                SettingsPage.buttons([saveKeyButton, clearKeyButton])], spacing: 8),
            SettingsPage.note("OpenAI-compatible multipart uploads; the service must return JSON with a text field. This is short-window HTTP transcription, not a continuous WebSocket stream. HTTPS is required except on localhost. Keys are bound to the exact endpoint and never saved in transcript files.")
        ])
        autoSaveControls = SettingsPage.row("Folder", detail: transcriptFolder, showSavedButton, chooseTranscriptFolder)
        SettingsPage.add([
            SettingsPage.title("Live Transcription"),
            SettingsPage.note("Read your selected sources in real time, with or without recording them. Choose Off, Mic, System, All, or Apps in the floating controls, and drag the captions anywhere, including another monitor. The microphone is set in Audio & Recording."),
            SettingsPage.buttons([startButton, copyButton, exportButton, NSView()]),
            statusLabel,
            RowCard([toastToggle, SettingsPage.row("Engine", providerPicker), SettingsPage.row("Input language", languagePicker),
                SettingsPage.row("Translate to", translationPicker)]),
            localControls, customControls, privacyLabel,
            SettingsPage.heading("Files"),
            RowCard([autoSaveToggle, autoSaveControls]),
            autoSaveStatus
        ], to: page)
        page.setCustomSpacing(20, after: privacyLabel)
        for (name, object) in [(Notification.Name.transcriptionChanged, manager as AnyObject), (.audioRecordingChanged, recorder as AnyObject)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in self?.refresh() })
        }
        refresh()
    }
    private func refresh() {
        guard isViewLoaded else { return }
        let settings = manager.settings
        let locked = manager.isActive || manager.downloadProgress != nil
        let local = settings.provider == .local
        let custom = settings.provider == .custom
        let englishOnly = local && settings.localModel.isEnglishOnly
        providerPicker.selectItem(at: TranscriptionProvider.allCases.firstIndex(of: settings.provider) ?? 0)
        let identities = Set(manager.availableSources.map(\.id))
        languagePicker.selectItem(at: Self.languages.firstIndex { $0.code == settings.language } ?? 0)
        modelPicker.selectItem(at: LocalTranscriptionModel.allCases.firstIndex(of: settings.localModel) ?? 0)
        translationPicker.selectItem(at: settings.translationLanguage.flatMap { code in Self.languages.firstIndex { $0.code == code }.map { $0 + 1 } } ?? 0)
        if manifestField.currentEditor() == nil { manifestField.stringValue = settings.modelManifestURL }
        for control in [providerPicker, modelPicker, languagePicker, translationPicker, manifestField, endpointField,
                        remoteModelField, keyField, chunkPicker, saveKeyButton, clearKeyButton, autoSaveToggle, chooseTranscriptFolder] as [NSControl] {
            control.isEnabled = !locked
        }
        languagePicker.isEnabled = !locked && !englishOnly
        translationPicker.isEnabled = !locked && settings.provider == .agora
        localControls.isHidden = !local
        customControls.isHidden = !custom
        if endpointField.currentEditor() == nil { endpointField.stringValue = settings.customEndpoint }
        if remoteModelField.currentEditor() == nil { remoteModelField.stringValue = settings.customModel }
        chunkPicker.selectItem(at: [5, 10, 15].firstIndex(of: settings.customChunkSeconds) ?? 0)
        keyStatus.stringValue = manager.customKeyMessage ?? "Leave the key blank for servers without authentication; use Save Key to store a new key."
        toastToggle.state = settings.floatingCaptions ? .on : .off
        switch settings.provider {
        case .local: privacyLabel.stringValue = "On-device captions. No audio uploads. Each selected source loads its own model instance, using more memory and processing. Download the chosen model once for all sources. Labels describe tradeoffs, not guaranteed benchmark rankings."
        case .agora: privacyLabel.stringValue = "Agora Real-Time STT & Translation uploads only the selected sources. Each source uses a separate cloud session and may be billed."
        case .custom: privacyLabel.stringValue = "Only selected sources are uploaded to your endpoint in separate audio windows. Service charges and retention depend on your provider."
        }
        privacyLabel.textColor = local ? .secondaryLabelColor : .systemOrange
        let installed = manager.modelStore.hasInstalledModel(settings.localModel)
        let bytes = (try? TranscriptionModelManifest.bundled(for: settings.localModel).totalBytes) ?? 0
        let size = bytes >= 1_000_000_000 ? String(format: "%.2f GB", Double(bytes) / 1e9) : String(format: "%.0f MB", Double(bytes) / 1e6)
        modelDetails.stringValue = settings.localModel.detail
        modelLabel.stringValue = manager.downloadMessage ?? "\(settings.localModel.name) / \(installed ? "Installed for offline use" : "\(size) download") / \(settings.localModel == .parakeet ? "NVIDIA Open Model License" : "MIT license")"
        downloadButton.title = manager.downloadProgress != nil ? "Cancel Download" : (installed ? "Download Again" : "Download Selected Model")
        downloadButton.isEnabled = !manager.isActive
        progress.isHidden = manager.downloadProgress == nil
        progress.doubleValue = manager.downloadProgress ?? 0
        startButton.title = manager.isActive || manager.wantsTranscription ? "Stop Transcription" : "Start Transcription"
        let validSources = !settings.selectedSourceIDs.isEmpty && settings.selectedSourceIDs.allSatisfy { identities.contains($0) }
        startButton.isEnabled = manager.state != .stopping && manager.downloadProgress == nil
            && (manager.isActive || (validSources && (!local || installed) && (!custom || CustomTranscriptionHTTP.endpoint(settings.customEndpoint) != nil)))
        copyButton.isEnabled = !manager.transcript.segments.isEmpty
        exportButton.isEnabled = copyButton.isEnabled
        autoSaveToggle.state = settings.autoSaveTranscript ? .on : .off
        autoSaveControls.isHidden = !settings.autoSaveTranscript
        transcriptFolder.stringValue = (settings.transcriptFolderPath as NSString).abbreviatingWithTildeInPath
        autoSaveStatus.stringValue = manager.autoSaveMessage ?? ""
        autoSaveStatus.isHidden = autoSaveStatus.stringValue.isEmpty
        showSavedButton.isHidden = manager.lastTranscriptFolder == nil
        showSavedButton.isEnabled = manager.lastTranscriptFolder != nil
        let missingSources = settings.selectedSourceIDs.contains { !identities.contains($0) }
        statusLabel.stringValue = manager.message ?? (missingSources
            ? "A previously selected source is no longer available. Choose a source in the floating controls."
            : "Captions are off. Choose a source in the floating controls to start.")
        statusLabel.textColor = manager.state == .failed ? .systemRed : .secondaryLabelColor
    }
    @objc private func changeSettings() {
        guard !manager.isActive, manager.downloadProgress == nil else { return }
        var settings = manager.settings
        settings.provider = TranscriptionProvider.allCases[providerPicker.indexOfSelectedItem]
        settings.localModel = LocalTranscriptionModel.allCases[modelPicker.indexOfSelectedItem]
        settings.language = settings.provider == .local && settings.localModel.isEnglishOnly ? "en-US" : Self.languages[languagePicker.indexOfSelectedItem].code
        let target = translationPicker.indexOfSelectedItem
        settings.translationLanguage = settings.provider != .agora || target <= 0 ? nil : Self.languages[target - 1].code
        settings.modelManifestURL = manifestField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.customEndpoint = endpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.customModel = remoteModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.customChunkSeconds = [5, 10, 15][chunkPicker.indexOfSelectedItem]
        settings.autoSaveTranscript = autoSaveToggle.state == .on
        manager.updateSettings(settings)
    }
    @objc private func toggleToast() { manager.setFloatingCaptions(toastToggle.state == .on) }
    @objc private func downloadModel() {
        if manager.downloadProgress != nil { manager.cancelDownload() }
        else { changeSettings(); manager.downloadModel() }
    }
    @objc private func toggleTranscription() {
        if manager.isActive || manager.wantsTranscription { manager.stop(); return }
        changeSettings()
        if manager.settings.provider != .local {
            let alert = NSAlert()
            let agora = manager.settings.provider == .agora
            alert.messageText = "Upload \(manager.settings.selectedSourceIDs.count) source(s) to \(agora ? "Agora" : "your endpoint")?"
            alert.informativeText = agora
                ? "Audio from the selected sources will be uploaded for real-time transcription and optional translation. Each source starts a separate Agora session, so selecting more sources can increase charges. Original recordings stay on this Mac."
                : "Audio from the selected sources will be sent in short WAV windows to \(manager.settings.customEndpoint). Provider charges and retention depend on this service. Original recordings stay on this Mac."
            alert.addButton(withTitle: "Start Cloud Transcription")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            manager.start(cloudConsent: true)
        } else { manager.start() }
    }
    @objc private func saveCustomKey() { changeSettings(); manager.saveCustomKey(keyField.stringValue); keyField.stringValue = "" }
    @objc private func clearCustomKey() { changeSettings(); manager.saveCustomKey(nil); keyField.stringValue = "" }
    @objc private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: manager.settings.transcriptFolderPath, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var settings = manager.settings; settings.transcriptFolderPath = url.path; manager.updateSettings(settings)
    }
    @objc private func showSaved() { if let folder = manager.lastTranscriptFolder { NSWorkspace.shared.open(folder) } }
    @objc private func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(manager.transcript.text, forType: .string)
    }
    @objc private func exportTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText, .json]
        panel.nameFieldStringValue = "Astation Transcript.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try manager.export(to: url) }
        catch {
            let alert = NSAlert(); alert.messageText = "Transcript export failed"
            alert.informativeText = error.localizedDescription; alert.runModal()
        }
    }
}

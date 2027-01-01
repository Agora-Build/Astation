import PhotosUI
import SwiftUI

/// The files in the open chat's message box, until they are sent or the chat is closed.
final class ChatFileBox: NSObject, ObservableObject {
    @Published private(set) var drafts: [ChatFileDraft] = []
    /// Why files weren't added.
    @Published private(set) var notes: [String] = []
    /// Files that aren't read yet. Send waits for them.
    @Published private(set) var reading = 0
    let sender: ChatFileSender
    private let prompt: Binding<String>
    /// Another chat has another one, and gets no file that was on its way to the last.
    private var chat = UUID()
    private var last: Task<Void, Never>?
    /// Why the `!` command in the box can't go. It leaves with the next change of the text.
    private(set) var refusal: String?
    private var photosFor: UUID?

    static let tooMany = "A message can have up to \(ChatFileDraft.maximumFiles) files."

    init(prompt: Binding<String>, sender: ChatFileSender) { (self.prompt, self.sender) = (prompt, sender) }

    /// Adds the files in this order, after those that are still being read.
    func add(_ sources: [ChatFileSource]) {
        guard !sources.isEmpty else { return }
        notes = []
        reading += sources.count
        last = Task { @MainActor [weak self, chat, last] in
            await last?.value
            for source in sources {
                guard let box = self, box.chat == chat, box.drafts.count < ChatFileDraft.maximumFiles else {
                    if let self, self.chat == chat { reading -= 1; say(Self.tooMany) }
                    Task.detached { await source.discard() }
                    continue
                }
                let result = await Task.detached(priority: .userInitiated) { () -> Result<ChatFileDraft, Error> in
                    do { return .success(try await source.draft()) } catch { return .failure(error) }
                }.value
                guard let self, self.chat == chat else { if case .success(let draft) = result { draft.discard() }; continue }
                reading -= 1
                switch result {
                // A cancelled message may have come back meanwhile.
                case .success(let draft) where drafts.count == ChatFileDraft.maximumFiles: draft.discard(); say(Self.tooMany)
                case .success(let draft): drafts.append(draft)
                case .failure(let error): say(error.localizedDescription)
                }
            }
        }
    }

    func remove(_ id: String) {
        // The list of a canvas goes with its picture.
        let isCanvas = drafts.contains { $0.id == id && $0.name == ChatCanvas.picture }
        let gone = drafts.filter { $0.id == id || isCanvas && $0.name == ChatCanvas.list }
        gone.forEach { $0.discard() }
        drafts.removeAll { gone.contains($0) }
        notes = []
    }

    /// Another chat, or none.
    func reset() {
        sender.fetcher.stop()
        drafts.forEach { $0.discard() }
        (drafts, notes, reading, last, chat, refusal) = ([], [], 0, nil, UUID(), nil)
    }

    var openFile: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// The open chat, and the connection its files come on.
    var source: () -> (target: AtemSessionTarget, client: AtemSessionClient)? = { nil }

    /// Opens a file of the chat in its default app, once it is here. A click while it is on its way stops it.
    func open(_ file: ChatFileItem) {
        notes = []
        let fetcher = sender.fetcher
        if fetcher.isGetting(file.id) { fetcher.stop(); return }
        fetcher.stop()
        guard let sent = file.sent, let source = source() else { show(file.id); return }
        fetcher.get(sent, from: source.target, through: source.client) { [weak self] in if $0 == .here { self?.show(file.id) } }
    }

    private func show(_ id: String) {
        guard let file = ChatPictures.original(id) else { say(ChatFileItem.notFound); return }
        if !openFile(file) { say("No app on this Mac can open this file.") }
    }

    func textChanged() {
        guard let refusal else { return }
        notes.removeAll { $0 == refusal }
        self.refusal = nil
    }

    /// Asks the owner for the `!` command in the box. Until it is sent, everything stays there.
    @MainActor func run(_ command: String, _ commands: AtemSessionCommands, in chat: AtemSessionCommands.Chat, hasDrawing: Bool = false) {
        let typed = prompt.wrappedValue
        (notes, refusal) = ([], nil)
        commands.askInChat(command, hasFiles: hasDrawing || !drafts.isEmpty, in: chat) { [weak self, open = self.chat] outcome in
            guard let self, self.chat == open else { return }
            switch outcome {
            case .sent: if prompt.wrappedValue == typed { prompt.wrappedValue = "" }
            case .cancelled: break
            case .refused(let why): (notes, refusal) = ([why], why)
            }
        }
    }

    /// The text it sent, nil when it sent nothing. The canvas goes after the files.
    @discardableResult
    func send(_ canvas: [ChatFileDraft] = [], to target: AtemSessionTarget, through client: AtemSessionClient) -> String? {
        let text = ChatCommand.sent(prompt.wrappedValue), files = drafts + canvas
        guard !files.isEmpty || text.contains(where: { !$0.isWhitespace }) else { return nil }
        guard files.count <= ChatFileDraft.maximumFiles else { notes = [Self.tooMany]; return nil }
        guard text.utf8.count <= 32_768 else { notes = ["This message is too long."]; return nil }
        sender.send(text, files: files, to: target, through: client)
        (drafts, notes, prompt.wrappedValue) = ([], [], "")
        return text
    }

    /// Puts a message that isn't on the host yet back in the box, before what is in it by now.
    func cancel(_ id: String, through client: AtemSessionClient?) {
        guard let message = sender.cancel(id, through: client) else { return }
        if case .back(let why?) = message.state { put(message, why) } else { put(message, nil) }
    }

    /// Everything that waits for the open chat's agent goes in spite of the text typed in its terminal.
    func sendAnyway(to target: AtemSessionTarget, through client: AtemSessionClient?) {
        let provider = client?.registry[target.session_id]?.provider ?? ""
        client?.sendAnyway(target) { [weak self, chat] outcome in
            if let self, self.chat == chat, let note = outcome?.note(provider: provider) { notes = [note] }
        }
    }

    /// The same with those of the open chat that the host gave back.
    func takeBack(for target: AtemSessionTarget?, through client: AtemSessionClient?) {
        guard let target else { return }
        for message in sender.messages(for: target) { if case .back = message.state { cancel(message.id, through: client) } }
    }

    private func put(_ message: ChatFileSender.Message, _ why: String?) {
        let files = message.files + drafts
        files.dropFirst(ChatFileDraft.maximumFiles).forEach { $0.discard() }
        drafts = Array(files.prefix(ChatFileDraft.maximumFiles))
        notes = [why, files.count > drafts.count ? Self.tooMany : nil].compactMap { $0 }
        prompt.wrappedValue = [ChatCommand.typed(message.text), prompt.wrappedValue].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func say(_ note: String) { if !notes.contains(note) { notes.append(note) } }
}

extension ChatFileBox: PHPickerViewControllerDelegate {
    func chooseFiles(in window: NSWindow?) {
        guard let window else { return }
        let panel = NSOpenPanel(), chat = self.chat
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK, self.chat == chat else { return }
            add(panel.urls.map { ChatFileSource($0) })
        }
    }

    /// The system's own chooser: Astation sees only what the owner picks there, so it needs no permission.
    func choosePhotos(in window: NSWindow?) {
        var choice = PHPickerConfiguration()
        choice.filter = .images
        choice.selection = .ordered
        choice.selectionLimit = ChatFileDraft.maximumFiles
        choice.preferredAssetRepresentationMode = .compatible
        let picker = PHPickerViewController(configuration: choice)
        picker.delegate = self
        photosFor = chat
        window?.contentViewController?.presentAsSheet(picker)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(nil)
        if photosFor == chat { add(results.map { ChatFileSource(photo: $0.itemProvider) }) }
    }
}

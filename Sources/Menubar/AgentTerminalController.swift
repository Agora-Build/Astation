import AppKit
import AstationRemote
import AtemClient
import Combine
import SwiftUI

/// The terminal, prompts and control lease of the one agent the Agents window has open.
/// Closing it releases the view and the lease, not the agent.
final class AgentTerminalController: NSObject, ObservableObject {
    /// The Chat tab's message field, as the selected session allows it.
    struct Composer: Equatable {
        var canSend = false
        /// The host is away or its agents are read again. What is typed stays, and one can go on typing.
        var waits = false
        var placeholder = "Message"
        var receipt = ""
        var receiptID: String?
    }
    /// The agent whose page is open.
    struct Opened: Equatable {
        let clientID: String
        let agentID: String
        let kind: String
        let name: String
    }
    /// The session Chat and Tasks read, once the host lists it.
    struct OpenSession: Equatable {
        let clientID: String
        let target: AtemSessionTarget
    }

    /// The host list's selected row, by its client ID.
    @Published var selectedClientId: String? {
        didSet {
            if selectedClientId != opened?.clientID { talkStays() }
            MainActor.assumeIsolated {
                if schedules.isShown, selectedClientId.flatMap(hubManager.hostID(clientID:)) != schedules.host { schedules.closeAll() }
            }
        }
    }
    /// The group whose page shows in place of the host's, by its ID.
    @Published var selectedGroup: String? {
        didSet {
            guard selectedGroup != nil else { return }
            talkStays()
            MainActor.assumeIsolated { schedules.closeAll() }
        }
    }
    @Published private(set) var opened: Opened?
    /// The open agent's tab.
    @Published var tab = AgentPageTab.chat {
        didSet {
            terminal.isShown = tab == .terminal
            if tab != .chat {
                help.reader.stop()
                // Nothing opens once the chat is out of sight.
                hubManager.chatFiles.fetcher.stop()
            }
            if tab != .tasks { MainActor.assumeIsolated { tasks.leave(); schedules.form?.box.leave() } }
        }
    }
    @Published private(set) var composer = Composer()
    @Published private(set) var canStop = false
    @Published private(set) var session: OpenSession?
    /// What the Screen tab shows, kept while an agent is open.
    @Published private(set) var terminalView: NSView?
    @Published var prompt = "" {
        didSet {
            if prompt.isEmpty != oldValue.isEmpty { help.clearNote() }
            if prompt != oldValue { files.textChanged() }
            recall.boxChanged(prompt)
        }
    }
    private(set) lazy var help = ChatHelp(prompt: Binding { [weak self] in self?.prompt ?? "" } set: { [weak self] in self?.prompt = $0 }) {
        [hubManager] in try await hubManager.askAI($0)
    }
    private(set) lazy var recall = ChatRecall(prompt: Binding { [weak self] in self?.prompt ?? "" } set: { [weak self] in self?.prompt = $0 },
        store: hubManager.earlierMessages)
    /// The files in the Chat tab's message box.
    private(set) lazy var files = {
        let box = ChatFileBox(prompt: Binding { [weak self] in self?.prompt ?? "" } set: { [weak self] in self?.prompt = $0 },
            sender: hubManager.chatFiles)
        box.source = { [weak self] in
            guard let self, let chat else { return nil }
            return (chat, sessions)
        }
        return box
    }()
    private(set) lazy var canvas = OpenCanvas(store: hubManager.earlierMessages)
    let place = ChatPlace()
    /// The canvas of the discussion's chat while another page is open.
    private lazy var otherCanvas = OpenCanvas(store: hubManager.earlierMessages)
    /// While everybody in the discussion draws on its canvas.
    @MainActor private(set) lazy var sharedCanvas = SharedCanvas(canvas: { [unowned self] in canvas(of: $0) }, wire: { [unowned self] in canvasWire() })
    lazy var canvasWire: () -> CanvasWire = { SignalingWire() }
    /// Its microphone and the AI's voice, and its line to the Station.
    lazy var talkVoice: @MainActor () -> RemoteRoomVoice & TalkPictures = { [hubManager] in TalkVoice(channel: hubManager.rtcManager) }
    lazy var talkLink: @MainActor () throws -> RemoteTalkLink = { [hubManager] in try hubManager.talkLink() }
    lazy var talkRooms: @MainActor () throws -> RemoteRoomHTTP = { [hubManager] in try hubManager.talkRooms() }
    /// Whose windows can be shared.
    var talkMac = TalkScreen.Mac.real
    lazy var offersTalk: @MainActor () async throws -> Bool = { [hubManager] in try await hubManager.offersTalk() }
    @MainActor private(set) lazy var talk = makeTalk()
    private var accountChange: AnyCancellable?
    private var signedOut: AnyCancellable?
    private var messagesBack: AnyCancellable?
    /// The open chat, also while its host is away.
    private(set) var chat: AtemSessionTarget? {
        didSet {
            showCanvas()
            if chat != oldValue { canvasRead = nil; place.reset() }
            recall.show(chat)
            if chat != oldValue { files.takeBack(for: chat, through: sessions) }
            if let chat, chat != oldValue { MainActor.assumeIsolated {
                help.question.text = hubManager.earlierMessages.unsentText(in: .init(chat), .question)
                if tasks.text.isEmpty { tasks.text = hubManager.earlierMessages.unsentText(in: .init(chat), .task) }
            } }
        }
    }
    /// The open chat while the owner is in this app. A message that goes out later mustn't leave this Mac in control.
    private var chatInFront: AtemSessionTarget? {
        isOpen && appIsActive() && terminalView?.window?.isMiniaturized != true ? session?.target : nil
    }
    var appIsActive = { NSApp.isActive }
    /// The Tasks tab's field.
    @MainActor private(set) lazy var tasks = TaskBox(isOn: { [hubManager] in hubManager.checksTasks }, check: { [hubManager] in try await hubManager.checkTask($0, everyHours: $1) },
        give: { [weak self] in try await self?.giveTask($0, hours: $1) }, changed: { [weak self] in
            guard let self, let chat else { return }
            hubManager.earlierMessages.keep($0, in: .init(chat), .task)
        })
    /// Beside the Tasks tab, or the host's page.
    @MainActor private(set) lazy var schedules = makeSchedules()

    private let hubManager: AstationHubManager
    private var isOpen = false
    private var hostName = "Atem"
    private var agentID: String?
    private var targetClientId: String?
    private var targetAtemId: String?
    private var renderer: RemoteTerminalRenderer?
    private var timeoutTimer: Timer?
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let modeLabel = NSTextField(labelWithString: "VIEWING")
    private let sessionPicker = NSPopUpButton()
    private var viewButton: NSButton!
    private var controlButton: NSButton!
    private var releaseButton: NSButton!
    private var modelButton: NSPopUpButton!
    private var displayedModels: [String] = []
    private var displayedModel: String?
    private var pasteAndGoButton: NSButton!
    private var displayedSessions: [RemoteTerminalSession] = []
    private var lastInputEpoch = ""
    private var lastInputEnabled = false
    /// The state of the chat that was last looked at for what the agent draws.
    private var canvasRead: (client: ObjectIdentifier, changes: UInt64)?

    func select(client: String?) {
        selectedGroup = nil
        selectedClientId = client
    }

    /// The selected host's row changed, or its host is gone. An open page waits for its host, and goes along when the host
    /// comes back by another connection.
    func follow(row: String?) {
        guard row != selectedClientId else { return }
        guard let agent = opened, agent.clientID == selectedClientId, let host = AtemClientListModel.host(clientID: agent.clientID),
              let row, AtemClientListModel.host(clientID: row) == host else { return selectedClientId = row }
        guard hubManager.client(withId: row) != nil else { return }
        targetClientId = row
        opened = Opened(clientID: row, agentID: agent.agentID, kind: agent.kind, name: agent.name)
        selectedClientId = row
        terminal.sessionClient = sessions
        terminal.connectionChanged()
        terminal.sessionStateChanged()
    }

    /// An agent's chat at the card with its question or plan. What is typed in a chat that is already open stays.
    @MainActor func show(_ entry: ApprovalInboxEntry) {
        hubManager.approvalInbox.shown = entry.id
        select(client: entry.sourceID)
        if opened?.clientID == entry.sourceID, opened?.agentID == entry.target.session_id { tab = .chat }
        else if let agent = hubManager.agentsByClientId[entry.sourceID]?.first(where: { $0.id == entry.target.session_id }) {
            open(clientId: entry.sourceID, agent: agent)
        } else { close() }
    }

    /// The discussion opens an agent's chat, as a click on it does.
    @MainActor func show(_ agent: Opened) {
        guard opened?.clientID != agent.clientID || opened?.agentID != agent.agentID else { return }
        select(client: agent.clientID)
        load(clientId: agent.clientID, agent: agent)
    }

    private var promptTarget: AtemSessionTarget? {
        terminal.session.flatMap { sessions.target(sessionId: $0.terminalId, process: $0.generation) }
    }

    private lazy var offlineSessions = AtemSessionClient(context: { nil }, send: { _, _ in false }, openChannel: { _ in })
    private var sessions: AtemSessionClient {
        guard let id = targetClientId else { return offlineSessions }
        return hubManager.sessionClient(for: id, atemId: targetAtemId) ?? offlineSessions
    }

    private lazy var terminal = RemoteTerminalController(
        currentConnection: { [weak self] in
            guard let self, let id = self.targetClientId else { return nil }
            return self.hubManager.terminalConnection(for: id, atemId: self.targetAtemId)
        },
        send: { [weak self] message, route in self?.hubManager.sendTerminalMessage(message, to: route) ?? false }
    )

    init(hubManager: AstationHubManager) {
        self.hubManager = hubManager
        super.init()
        // One panel at a time stands beside the chat.
        help.question.keep = { [weak self] in
            if let self, let chat { hubManager.earlierMessages.keep($0, in: .init(chat), .question) }
        }
        help.willExplain = { [weak self] in
            self?.recall.close()
            MainActor.assumeIsolated { self?.talk.giveWay() }
        }
        recall.willOpen = { [weak self] in
            self?.help.closeExplanation()
            MainActor.assumeIsolated { self?.talk.giveWay() }
        }
        messagesBack = hubManager.chatFiles.$messages.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, let chat else { return }
            for message in hubManager.chatFiles.messages { canvas.follow(message.id, as: message.requestID) }
            files.takeBack(for: chat, through: sessions)
        }
        accountChange = hubManager.$signedInAccount.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.closeTalk()
            MainActor.assumeIsolated { self?.schedules.closeAll() }
            self?.canvas.show(nil)
            self?.otherCanvas.show(nil)
        }
        signedOut = hubManager.$isSignedOut.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            self?.closeTalk()
            MainActor.assumeIsolated { self?.schedules.closeAll() }
            self?.close()
            self?.selectedGroup = nil
        }
        NotificationCenter.default.addObserver(self, selector: #selector(releaseForegroundControl),
            name: NSApplication.didResignActiveNotification, object: nil)
        terminal.sessionClient = sessions
        hubManager.sessionStateDidChange = { [weak self] id in
            guard let self, self.sessions.context?.route.clientId == id else { return }
            self.terminal.sessionClient = self.sessions
            self.terminal.sessionStateChanged()
            self.refresh()
        }
        hubManager.chatInFront = { [weak self] in self?.chatInFront }
        terminal.onChange = { [weak self] in self?.refresh() }
        hubManager.terminalMessageHandler = { [weak self] message, source in self?.terminal.receive(message, from: source) }
        hubManager.terminalConnectionsDidChange = { [weak self] in
            guard let self else { return }
            self.terminal.sessionClient = self.sessions
            self.terminal.connectionChanged()
            self.terminal.sessionStateChanged()
        }
    }

    /// Opens `agent`'s session on `clientId`, viewing only. With no agent, the host's first terminal.
    func open(clientId: String, agent: AtemAgentInfo?, tab: AgentPageTab = .chat) {
        load(clientId: clientId, agent: agent.map { Opened(clientID: clientId, agentID: $0.id, kind: $0.kind, name: $0.name) }, tab: tab)
        if let opened { MainActor.assumeIsolated { talk.go(to: opened) } }
    }

    private func load(clientId: String, agent: Opened?, tab: AgentPageTab = .chat) {
        if opened?.clientID != clientId || opened?.agentID != agent?.agentID { talkStays() }
        sessions.releaseAll()
        terminal.close()
        help.reset()
        files.reset()
        chat = nil
        recall.reset()
        prompt = ""
        MainActor.assumeIsolated {
            schedules.closeAll()
            tasks.text = ""
            tasks.open(agent.map { clientId + "/" + $0.agentID })
        }
        targetClientId = clientId
        targetAtemId = hubManager.client(withId: clientId)?.atemId
        agentID = agent?.agentID
        terminal.sessionClient = sessions
        hostName = hubManager.client(withId: clientId)?.label ?? "Atem"
        if terminalView == nil { createTerminalView() }
        recall.name = agent?.name ?? hostName
        isOpen = true
        self.tab = tab
        opened = agent
        sessions.start()
        terminal.open(preferredTerminalId: nil, preferredAgentId: agent?.agentID)
        refresh()
    }

    private func createTerminalView() {
        let content = NSView()
        sessionPicker.target = self
        sessionPicker.action = #selector(selectSession)
        sessionPicker.controlSize = .small
        sessionPicker.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sessionPicker.toolTip = "This agent's processes on the host"
        modeLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        modeLabel.textColor = .secondaryLabelColor
        viewButton = button("View", symbol: "eye", action: #selector(viewSession))
        controlButton = button("Take Control", symbol: "keyboard", action: #selector(takeControl))
        releaseButton = button("Release", symbol: "keyboard.badge.ellipsis", action: #selector(releaseControl))
        modelButton = NSPopUpButton(frame: .zero, pullsDown: true)
        modelButton.controlSize = .small
        modelButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        modelButton.target = self
        modelButton.action = #selector(selectModel)
        modelButton.isHidden = true
        pasteAndGoButton = button("Paste & Go", symbol: "arrow.turn.down.left", action: #selector(pasteAndGo))
        pasteAndGoButton.toolTip = "Paste the clipboard into the selected remote terminal and press Enter"
        let controls = NSStackView(views: [modeLabel, viewButton, controlButton, releaseButton, modelButton, sessionPicker, spacer(), pasteAndGoButton])
        controls.orientation = .horizontal
        controls.spacing = 8
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        let renderer = RemoteTerminalRenderer()
        self.renderer = renderer
        renderer.onAction = { [weak self, weak renderer] action in
            guard let self, let renderer, self.renderer === renderer else { return }
            self.handleRenderer(action)
        }
        renderer.onFailure = { [weak self, weak renderer] in
            guard let self, let renderer, self.renderer === renderer else { return }
            self.terminal.rendererFailed()
        }
        for view in [controls, renderer.webView, statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: content.topAnchor),
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            renderer.webView.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 10),
            renderer.webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            renderer.webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            renderer.webView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -8),
            statusLabel.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8)
        ])
        if timeoutTimer == nil { timeoutTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.terminal.connectionChanged()
            self?.terminal.checkTimeouts()
        } }
        lastInputEpoch = ""
        lastInputEnabled = false
        renderer.load()
        terminalView = content
    }

    /// Leaves the agent: its view and this Mac's lease go, and the agent keeps running.
    func close() {
        guard isOpen else { return }
        isOpen = false
        talkStays()
        help.reset()
        files.reset()
        chat = nil
        recall.reset()
        opened = nil
        MainActor.assumeIsolated { schedules.closeAll(); tasks.open(nil) }
        terminal.close()
        terminal.render = nil
        sessions.releaseAll()
        renderer = nil
        terminalView = nil
        displayedSessions = []
        publish(session: nil, composer: Composer(), canStop: false)
    }

    /// Only a real change reaches SwiftUI: this runs on every terminal and session event.
    private func publish(session: OpenSession?, composer: Composer, canStop: Bool) {
        chat = session?.target ?? chat
        if self.session != session { self.session = session }
        if self.composer != composer { self.composer = composer }
        if self.canStop != canStop { self.canStop = canStop }
    }

    private func button(_ title: String, symbol: String, action: Selector) -> NSButton {
        let result = NSButton(title: title, target: self, action: action)
        result.bezelStyle = .rounded
        result.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        result.imagePosition = .imageLeading
        result.controlSize = .small
        return result
    }

    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    private var inputEpoch: String {
        guard let stream = terminal.stream, let lease = terminal.leaseId else { return "" }
        return stream.streamId + ":" + lease
    }

    private func refresh() {
        guard isOpen, terminalView != nil else { return }
        // A process that restarted is the same agent with another generation.
        let listed = terminal.sessions.filter { agentID == nil || $0.agentId == agentID }
        if displayedSessions != listed {
            displayedSessions = listed
            sessionPicker.removeAllItems()
            for session in displayedSessions {
                let name = session.provider == "claude" ? "Claude Code" : session.provider == "codex" ? "Codex" : session.provider
                let identifier = String(session.terminalId.prefix(12))
                let detail = session.label.flatMap { $0.isEmpty ? nil : $0 + " [" + identifier + "]" } ?? identifier
                sessionPicker.addItem(withTitle: name + " - " + detail + (session.exitStatus == nil ? " - live" : " - exited"))
                sessionPicker.lastItem?.toolTip = session.terminalId + " / " + session.generation
            }
        }
        if let index = displayedSessions.firstIndex(where: { $0.id == terminal.session?.id }) { sessionPicker.selectItem(at: index) }
        else { sessionPicker.select(nil) }
        sessionPicker.isHidden = displayedSessions.count < 2
        let blockReason = targetClientId.flatMap { hubManager.remoteAccessBlockReason(for: $0) }
        let descriptor = terminal.session.flatMap { sessions.registry[$0.terminalId] }
        let signInNeeded = descriptor?.sign_in == "needed" && promptTarget != nil
        statusLabel.stringValue = (signInNeeded ? AgentAuthText.provider(descriptor?.provider ?? "") + " isn't signed in on this host. " : "")
            + (terminal.phase == .offline ? blockReason?.localizedDescription ?? terminal.status : terminal.status)
        statusLabel.textColor = terminal.phase == .failed ? .systemOrange : .secondaryLabelColor
        modeLabel.stringValue = terminal.canInput ? "CONTROLLING" : terminal.phase == .offline ? "OFFLINE" : "VIEWING"
        modeLabel.textColor = terminal.canInput ? .controlAccentColor : .secondaryLabelColor
        viewButton.isEnabled = terminal.session?.isSupported == true && terminal.connection != nil
            && [.ready, .failed, .viewing, .exited].contains(terminal.phase)
            && terminal.session.flatMap { sessions.target(sessionId: $0.terminalId, process: $0.generation) } != nil
        controlButton.isEnabled = terminal.canTakeControl
        releaseButton.isEnabled = terminal.canRelease
        refreshModel(descriptor)
        pasteAndGoButton.isEnabled = terminal.canInput
        let supportsPrompts = descriptor?.capabilities.contains("chat-v1") == true
        var composer = Composer(canSend: promptTarget.map(sessions.takesMessages) == true, waits: chat != nil && !sessions.hasRegistrySnapshot,
            placeholder: supportsPrompts || terminal.session == nil ? "Message " + (opened?.kind ?? "this agent")
                : "This agent takes input on its Screen tab only",
            receipt: sessions.status == AtemSessionClient.viewing ? "" : sessions.status)
        if let receipt = sessions.latestReceipt, receipt.target.session_id == terminal.session?.terminalId,
           receipt.target.process_gen == terminal.session?.generation {
            composer.receipt = receipt.kind.capitalized + " - " + receipt.state.rawValue.replacingOccurrences(of: "_", with: " ")
                + (receipt.detail.map { " - " + $0 } ?? "")
                + (receipt.result.map { " - replies " + $0.replies + ($0.more ? " (more available)" : "") } ?? "")
            composer.receiptID = receipt.request_id
        }
        let open = promptTarget.flatMap { target in
            sessions.context.map { OpenSession(clientID: $0.route.clientId, target: target) }
        }
        publish(session: open, composer: composer, canStop: terminal.canInput)
        readCanvas()
        MainActor.assumeIsolated { talk.refresh() }
        if renderer?.isReady == true && (lastInputEnabled != terminal.canInput || lastInputEpoch != inputEpoch) {
            lastInputEnabled = terminal.canInput
            lastInputEpoch = inputEpoch
            renderer?.setControl(terminal.canInput, epoch: inputEpoch)
        }
    }

    private func handleRenderer(_ action: RemoteTerminalRendererAction) {
        switch action {
        case .ready:
            terminal.render = { [weak self] frame, token in self?.renderer?.render(frame, token: token) }
            terminal.rendererAvailable()
            renderer?.setControl(terminal.canInput, epoch: inputEpoch)
        case .input(let bytes, let epoch):
            if epoch == inputEpoch { terminal.input(bytes) }
        case .consumed(let token): terminal.consumed(token)
        case .size(let rows, let cols): terminal.resize(rows: rows, cols: cols)
        case .copy(let text):
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .paste(let epoch): if epoch == inputEpoch { pasteClipboard(submit: false) }
        case .oversizedPaste: terminal.input(Data(repeating: 0, count: 16 * 1024 + 1))
        }
    }

    /// Offered for a session listing `models` on a host with `session.model`; switching needs this
    /// Mac's lease and an idle agent, and no switch for this process may still await its receipt.
    private func refreshModel(_ descriptor: AtemSessionDescriptor?) {
        let models = sessions.features.contains("session.model") && promptTarget != nil ? descriptor?.models ?? [] : []
        modelButton.isHidden = models.count < 2
        if models != displayedModels || descriptor?.model != displayedModel {
            displayedModels = models
            displayedModel = descriptor?.model
            modelButton.removeAllItems()
            modelButton.addItem(withTitle: descriptor?.model.map { "Model: " + AgentAuthText.modelLabel($0) } ?? "Model")
            for name in models {
                modelButton.addItem(withTitle: AgentAuthText.modelLabel(name))
                modelButton.lastItem?.toolTip = name
                modelButton.lastItem?.representedObject = name
                modelButton.lastItem?.state = name == descriptor?.model ? .on : .off
            }
        }
        guard let target = promptTarget, models.count > 1 else { modelButton.isEnabled = false; return }
        let switching = sessions.journal.snapshot.requests.contains {
            $0.target == target && $0.kind == "model" && $0.receipt?.state.final != true && $0.refusal == nil
        }
        let idle = descriptor?.activity == "ready"
        let controlling = sessions.controls(target) && sessions.controlOwner(for: target) == "native"
        modelButton.isEnabled = idle && controlling && !switching && sessions.canSubmitModel(target)
        modelButton.toolTip = !controlling ? "Take Control to switch models"
            : !idle ? "Switch models when the agent is idle" : switching ? "Switching models" : "Switch this agent's model"
    }

    @objc private func selectModel() {
        guard let target = promptTarget, let name = modelButton.selectedItem?.representedObject as? String,
              name != sessions.registry[target.session_id]?.model else { return }
        _ = sessions.submit(target, kind: "model", text: name)
        refresh()
    }

    /// The Chat tab's message box takes the keyboard when it comes up.
    var boxTakesKeyboard = false

    /// Puts a command and its output in front of what is in the Chat tab's message box. The owner sends it.
    @MainActor func sendToAgent(_ run: AtemSessionCommands.Run) {
        let message = AtemSessionCommands.message(run, before: prompt)
        prompt = message.text
        boxTakesKeyboard = true
        tab = .chat
        if let file = message.file { files.add([ChatFileSource(text: file, name: AtemSessionCommands.outputFile)]) }
    }

    /// Sends the Chat tab's message. It waits in the chat until the agent has it.
    func send() {
        if let command = ChatCommand.of(prompt) { recall.open(command); return }
        guard files.reading == 0, composer.canSend, let target = promptTarget else { return }
        if run(for: target) { return }
        if let text = files.send(to: target, through: sessions) { sent(text, to: target) }
        refresh()
    }

    /// Asks for the `!` command in the message box. False: it says something else.
    private func run(for target: AtemSessionTarget, hasDrawing: Bool = false) -> Bool {
        guard let command = AtemSessionCommands.chatCommand(prompt), let id = targetClientId else { return false }
        MainActor.assumeIsolated {
            files.run(command, hubManager.commands(clientID: id), in: hubManager.commandChat(target, clientID: id), hasDrawing: hasDrawing)
        }
        return true
    }

    private func sent(_ text: String, to target: AtemSessionTarget) {
        recall.sent(text)
        place.goToNewest()
        // A canvas that came back to the message box goes this way too.
        if let message = files.sender.messages(for: target).last, message.files.contains(where: { $0.name == ChatCanvas.list }) { canvas.sent(message.id, as: message.requestID) }
    }

    func openCanvas() { canvas.open() }

    /// An empty paper goes with words that ask for a drawing.
    var canSendCanvas: Bool {
        let hasSomething = !canvas.canvas.things.isEmpty || prompt.contains { !$0.isWhitespace }
        return hasSomething && composer.canSend && files.reading == 0 && !canvas.isSending
    }

    /// Sends the message in the box with the canvas as its last files.
    @MainActor func sendCanvas() async {
        canvas.finish()
        guard canSendCanvas, let chat = canvas.chat else { return }
        if let target = promptTarget, run(for: target, hasDrawing: true) { return }
        canvas.isSending = true
        var drafts: [ChatFileDraft] = []
        do { drafts = try await canvas.drafts() } catch { files.say(error.localizedDescription) }
        canvas.isSending = false
        guard !drafts.isEmpty, canvas.chat == chat, canvas.isOpen, canSendCanvas, let target = promptTarget,
              let text = files.send(drafts, to: target, through: sessions) else { drafts.forEach { $0.discard() }; return }
        sent(text, to: target)
        refresh()
    }

    /// Draws what the open chat's agent has drawn by now.
    private func readCanvas() {
        let client = sessions, state = (client: ObjectIdentifier(client), changes: client.changes)
        guard let chat, canvas.canvas.sent != nil, canvasRead.map({ $0 == state }) != true else { return }
        canvasRead = state
        guard let messages = client.activitySnapshot(chat), messages.loaded else { return }
        canvas.read(messages.messages, writing: client.registry[chat.session_id]?.activity == "working")
    }

    /// The sound wave beside Send. In any chat it brings back the discussion that runs.
    @MainActor func openTalk() { talk.open() }
    /// Large again, at its own chat.
    @MainActor func showTalk() {
        if let agent = talk.chats?.about.agent { show(agent) }
        talk.show()
    }
    @MainActor func openEarlierTalks() { talk.openEarlier() }

    func closeTalk() { MainActor.assumeIsolated { talk.close() } }
    private func talkStays() { MainActor.assumeIsolated { talk.pageChanged() } }

    /// A chat's canvas, also while another page is open.
    func canvas(of chat: EarlierMessages.ChatID) -> OpenCanvas {
        guard canvas.chat != chat else { return canvas }
        otherCanvas.show(chat)
        return otherCanvas
    }

    /// The open page's canvas. The discussion goes on with its own.
    private func showCanvas() {
        let id = chat.map(EarlierMessages.ChatID.init), about = MainActor.assumeIsolated { talk.chats?.about.chat }
        guard id != canvas.chat else { return }
        canvas.close()
        if about != nil, about == canvas.chat { otherCanvas.goOn(from: canvas) }
        if id != nil, id == otherCanvas.chat {
            canvas.goOn(from: otherCanvas)
            otherCanvas.show(nil)
        } else { canvas.show(id) }
        MainActor.assumeIsolated { talk.chats?.objectWillChange.send() }
    }

    /// The canvas has its window with its chat's page.
    @MainActor private func openTalkCanvas() {
        guard let agent = talk.chats?.about.agent else { return }
        show(agent)
        canvas.open()
    }

    @MainActor private func makeTalk() -> ChatTalk {
        let repo = { [weak self, hubManager] in self?.opened.map { hubManager.talkRepo(of: $0) } ?? "" }
        let talk = ChatTalk(.init(
            refusal: { [hubManager] in hubManager.session?.isRunning == true ? "End your session first." : TalkVoice.refusal(hubManager.rtcManager) },
            isAllowed: { [hubManager] in hubManager.talkRepos?.contains(repo()) == true },
            allow: { [hubManager] in hubManager.talkRepos?.add(repo()) },
            isSetUp: { [weak self] in try await self?.offersTalk() == true },
            make: { [weak self] in
                guard let self, let opened else { throw AgentTalkChat.Refused() }
                let chats = TalkChats(opened, page: self, hub: hubManager)
                let voice = talkVoice(), rooms = RemoteTalk.Rooms(voice: voice, portal: talkRooms)
                let talk = RemoteTalk(chat: chats.chat(of: opened), canvas: chats.remoteCanvas, chats: chats, voice: voice, link: try talkLink(), rooms: rooms)
                chats.follow(talk)
                sharedCanvas.follow(talk) { chats.about.chat }
                self.talk.chats = chats
                return (talk, voice)
            },
            mac: talkMac,
            earlier: { [weak self, hubManager] in
                guard let opened = self?.opened else { return ("", EarlierRounds([])) }
                return (opened.name, EarlierRounds(hubManager.earlierMessages.talks(in: TalkChats.about(opened, hubManager).chat)))
            }))
        hubManager.discussion = talk
        canvas.used = { [weak self, weak talk] in
            MainActor.assumeIsolated { if let chats = talk?.chats, self?.canvas.chat == chats.about.chat { talk?.usesCanvas() } }
        }
        for one in [canvas, otherCanvas] {
            one.changed = { [weak self, weak one] maker in MainActor.assumeIsolated { if let one { self?.sharedCanvas.changed(one, by: maker) } } }
        }
        otherCanvas.showWindow = { [weak self] isOpen in
            guard isOpen, let self else { return }
            otherCanvas.close()
            MainActor.assumeIsolated { self.openTalkCanvas() }
        }
        talk.willOpen = { [weak self] in
            self?.help.closeExplanation()
            self?.recall.close()
            self?.schedules.closeAll()
        }
        return talk
    }

    /// Gives the open agent a task. Its text stays in the field until the host has it.
    @MainActor private func giveTask(_ text: String, hours: Int) async throws {
        guard let session else { throw ActivityFailure.notSent }
        try await hubManager.sendTask(text, hours: hours, clientID: session.clientID, to: session.target)
        given(text, .init(session.target))
    }

    /// The host has the text of the Tasks tab's field. Another agent may be open by now.
    private func given(_ text: String, _ chat: EarlierMessages.ChatID) {
        let store = hubManager.earlierMessages
        if store.unsentText(in: chat, .task) == text { store.keep("", in: chat, .task) }
    }

    /// A question is no task: it goes to the agent's chat, where it waits when something is in the message box.
    @MainActor func sendInChat(_ box: TaskBox) {
        let words = box.text, isFree = prompt.allSatisfy(\.isWhitespace) && files.drafts.isEmpty && files.reading == 0
        prompt = isFree ? words : prompt + "\n" + words
        box.text = ""
        schedules.closeAll()
        tab = .chat
        if isFree { send() }
    }

    @MainActor private func makeSchedules() -> SchedulePanel {
        let panel = SchedulePanel(store: hubManager.schedules) { [weak self] in self?.scheduleForm($0, $1, $2) }
        panel.willOpen = { [weak self] in self?.talk.giveWay() }
        return panel
    }

    @MainActor private func scheduleForm(_ kind: ScheduleForm.Kind, _ schedule: ScheduleInfo?, _ host: String) -> ScheduleForm? {
        let messages = hubManager.earlierMessages, store = hubManager.schedules
        let session = { [weak self] in
            self?.session.flatMap { $0.target.atem_device_id == host ? ScheduleSession(sessionId: $0.target.session_id, processGen: $0.target.process_gen) : nil }
        }
        guard let schedule else {
            guard let chat = chat.map(EarlierMessages.ChatID.init) else { return nil }
            let form = ScheduleForm(.new, host: host, box: tasks, store: store, session: session)
            form.sent = { [weak self] in self?.given($0, chat) }
            return form
        }
        // What is typed in the Tasks tab's field stays there.
        let draft = EarlierMessages.ChatID(host: host, session: schedule.scheduleId)
        weak var form: ScheduleForm?
        let box = TaskBox(isOn: { [hubManager] in hubManager.checksTasks }, check: { [hubManager] in try await hubManager.checkTask($0, everyHours: $1) },
            give: { [weak self] in try await self?.giveTask($0, hours: $1) }, changed: { form?.textChanged($0) })
        box.text = messages.unsentText(in: draft, .schedule)
        box.open("schedule/" + schedule.scheduleId)
        let new = ScheduleForm(kind, schedule, host: host, box: box, store: store, session: session)
        new.keep = { messages.keep($0, in: draft, .schedule) }
        form = new
        return new
    }

    /// The host has what the form asked for. Its note, when it has a text of its own, stands at the tasks' field.
    @MainActor func finished(_ form: ScheduleForm) {
        if form.box !== tasks, let note = form.box.note { tasks.say(note) }
        schedules.finished(form)
    }

    @MainActor func actions(_ schedule: ScheduleInfo, _ host: String) -> ScheduleActions {
        let panel = schedules
        return ScheduleActions(isOn: panel.store.items(host) != nil, canStart: session?.target.atem_device_id == host,
            open: { panel.show(schedule.scheduleId, host) }, change: { panel.change(schedule, host) },
            startAgain: { panel.startAgain(schedule, host) }, hide: { panel.hide(schedule, host) })
    }

    /// A schedule's page, beside its agent's tasks. Without that agent, beside its host's page.
    @MainActor func show(schedule id: String, host: String) {
        let session = hubManager.schedules.schedule(id, host)?.agent.session?.sessionId
        if let opened, opened.agentID == session, hubManager.hostID(clientID: opened.clientID) == host { tab = .tasks } else {
            let client = hubManager.clientID(host: host)
            select(client: client)
            if let agent = hubManager.agentsByClientId[client]?.first(where: { $0.id == session }) { open(clientId: client, agent: agent, tab: .tasks) }
            else { close() }
        }
        schedules.show(id, host)
    }

    @objc private func selectSession() {
        let index = sessionPicker.indexOfSelectedItem
        if displayedSessions.indices.contains(index) {
            sessions.releaseAll()
            files.reset()
            chat = nil
            prompt = ""
            terminal.select(displayedSessions[index])
        }
    }
    @objc private func viewSession() { terminal.view() }
    @objc private func takeControl() { terminal.takeControl() }
    @objc private func releaseControl() { terminal.release() }
    /// Another app in front, or the window in the Dock: this Mac stops holding the session.
    @objc func releaseForegroundControl() {
        sessions.releaseAll()
        terminal.sessionStateChanged()
    }
    @objc private func pasteAndGo() { pasteClipboard(submit: true) }
    private func pasteClipboard(submit: Bool) {
        guard terminal.canInput, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        if text.utf8.count + 12 + (submit ? 1 : 0) > 16 * 1024 {
            terminal.input(Data(repeating: 0, count: 16 * 1024 + 1))
        } else { renderer?.paste(text, epoch: inputEpoch, submit: submit) }
    }

    static func stopText(kind: String, workspace: String?, host: String) -> String {
        "\(kind)\(workspace.map { " in " + $0 } ?? "") on \(host) will end. Its files stay as they are, and a running task becomes Paused."
    }

    /// Asks, then stops the agent's process on the host. Needs this Mac in control of its terminal.
    func stopAgent() {
        guard terminal.canInput, let window = terminalView?.window, let session = terminal.session else { return }
        let originalStream = terminal.stream
        let alert = NSAlert()
        alert.messageText = "Stop this agent?"
        alert.informativeText = Self.stopText(kind: session.provider == "claude" ? "Claude Code" : "Codex",
            workspace: opened?.name, host: hostName)
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop Agent")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertSecondButtonReturn, let self, self.terminal.stream == originalStream else { return }
            self.terminal.stop()
        }
    }
}

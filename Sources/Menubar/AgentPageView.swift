import AstationRemote
import SwiftUI

enum AgentPageTab: String, CaseIterable, Identifiable {
    case chat = "Chat", tasks = "Tasks", cmd = "CMD", terminal = "Terminal"
    var id: String { rawValue }
}

/// One agent in the Agents window: its chat, its tasks and its terminal, on one page.
struct AgentPageView: View {
    @ObservedObject var hub: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var activity: ActivityModel
    @ObservedObject var groups: AccountGroups
    @ObservedObject var help: ChatHelp
    @ObservedObject var recall: ChatRecall
    @ObservedObject var talk: ChatTalk
    @ObservedObject var commands: AtemSessionCommands
    let opened: AgentTerminalController.Opened
    /// Wide enough for a panel to stand beside the chat. In a narrower window it covers a part of it.
    @State private var isWide = true

    private var tab: AgentPageTab { terminal.tab }
    private var explanation: ChatHelp.Explanation? { tab == .chat ? help.explanation : nil }
    private var list: ChatCommand? { tab == .chat ? recall.list : nil }
    /// Taken from the header and the chat, not from the terminal behind them, which keeps its size.
    private var beside: CGFloat { (explanation != nil || list != nil || talk.isShown) && isWide ? ExplainPanel.width : 0 }

    /// What this agent asks the owner to allow, oldest first.
    private var approvals: [ApprovalInboxEntry] {
        terminal.session.map { inbox.pending(sourceID: $0.clientID, target: $0.target) } ?? []
    }

    /// The agent as the host lists it now; nil once the host no longer does.
    private var agent: AtemAgentInfo? {
        hub.agentsByClientId[opened.clientID]?.first { $0.id == opened.agentID }
    }

    private var tabs: [AgentPageTab] { AgentPageTab.allCases.filter { $0 != .cmd || commands.on == true } }

    private var tasks: [ActivityEntry] { hub.tasks(clientID: opened.clientID).filter { $0.sessions.contains(opened.agentID) } }

    /// Whoever reads further up keeps the chat while its host is away.
    private var chatSession: AgentTerminalController.OpenSession? {
        terminal.session ?? (terminal.place.isAway ? terminal.chat.map { .init(clientID: opened.clientID, target: $0) } : nil)
    }

    private var hostName: String { hub.hostName(clientID: opened.clientID, device: terminal.chat?.atem_device_id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.trailing, beside)
            ZStack {
                // The terminal stays in the window while another tab shows, so it keeps its size and its screen.
                AgentTerminalHost(view: terminal.terminalView)
                    .padding(.trailing, tab == .terminal ? beside : 0)
                    .opacity(tab == .terminal ? 1 : 0)
                    .allowsHitTesting(tab == .terminal)
                    .accessibilityHidden(tab != .terminal)
                if tab != .terminal {
                    VStack(spacing: 0) {
                        if tab == .tasks {
                            AgentTasksView(hub: hub, activity: activity, clientID: opened.clientID, target: terminal.session?.target,
                                tasks: tasks)
                            if let session = terminal.session, hub.canSendTask(clientID: session.clientID, to: session.target) {
                                Divider()
                                taskField
                            }
                        } else if tab == .cmd {
                            CommandsView(commands: commands, session: opened.agentID, host: hostName, device: { id in
                                let name = hub.accountDeviceName(id)
                                return id == AstationIdentity.shared.id || name == id ? nil : name
                            }, sendToAgent: { [weak terminal] in terminal?.sendToAgent($0) })
                            .id(opened.clientID + "/" + opened.agentID)
                        } else if let session = chatSession {
                            AgentChatView(hub: hub, clientID: session.clientID, target: session.target, help: help, narrow: beside > 0,
                                files: terminal.files, canvas: terminal.canvas, place: terminal.place, host: hostName, recall: recall, openTerminal: { [weak terminal] in terminal?.tab = .terminal })
                                .frame(minHeight: approvals.isEmpty ? nil : 110)
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 9) {
                                    Text("Waiting for this agent's session on \(hostName). The Terminal tab shows what the host reports.")
                                        .foregroundStyle(.secondary)
                                    if let chat = terminal.chat {
                                        WaitingMessages(terminal.files, client: nil, target: chat, host: hostName, narrow: beside > 0)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 22)
                            }
                        }
                        if tab == .chat {
                            let approvals = approvals
                            if !approvals.isEmpty { ApprovalCards(entries: approvals, inbox: inbox).layoutPriority(1) }
                            Divider()
                            ChatComposer(terminal: terminal, help: help, files: terminal.files, recall: recall, commands: commands, host: hostName,
                                agent: AgentAuthText.provider(opened.kind), talk: talk)
                        }
                    }
                    .padding(.trailing, beside)
                    .background(Color(WindowLook.page))
                }
            }
        }
        .overlay(alignment: .trailing) {
            if let explanation { ExplainPanel(help: help, explanation: explanation).id(explanation.id) }
            if let list {
                EarlierPanel(recall, list: list, agent: opened.kind,
                    client: terminal.session.flatMap { hub.sessionClient(for: $0.clientID, at: $0.target) }, target: terminal.session?.target).id(list)
            }
        }
        .overlay { if tab == .chat { ChatDropArea(box: terminal.files, isOn: terminal.composer.canSend) } }
        .onGeometryChange(for: Bool.self) { $0.size.width >= ExplainPanel.width + 380 } action: { isWide = $0 }
        .onChange(of: tabs.contains(tab), initial: true) { _, there in if !there { terminal.tab = .chat } }
        // A terminal out of sight must not keep taking the keyboard.
        .onChange(of: tab) { _, tab in
            if tab != .terminal, let view = terminal.terminalView, let window = view.window,
               (window.firstResponder as? NSView)?.isDescendant(of: view) == true {
                window.makeFirstResponder(nil)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button("‹ " + hostName, action: terminal.close)
                .buttonStyle(.link)
                .help("Back to this host's agents. The agent keeps running.")
            HStack(alignment: .top, spacing: 10) {
                AgentIcon(kind: opened.kind)
                VStack(alignment: .leading, spacing: 3) {
                    Text(opened.name).font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(opened.agentID)
                    HStack(spacing: 8) {
                        AgentStatusView(agent: agent)
                        Text(agent?.detail ?? opened.kind).foregroundColor(.secondary).lineLimit(1)
                        if let load = hub.hostLoad(clientID: opened.clientID) { HostLoadView(parts: load.parts(session: opened.agentID)) }
                        if let group = groups.name(agent?.groupID) { GroupPill(group) }
                    }
                    .font(.callout)
                }
                Spacer()
                if agent?.isRunning == true {
                    Button("Stop Agent…", action: terminal.stopAgent)
                        .disabled(!terminal.canStop)
                        .help(terminal.canStop ? "Stop this agent's process on the host"
                            : "Take Control in Terminal first to stop this agent")
                }
            }
            Picker("View", selection: $terminal.tab) {
                ForEach(tabs) { tab in
                    let open = tab == .tasks ? tasks.filter { !$0.isFinal }.count : 0
                    Text(tab.rawValue + (open > 0 ? " (\(open))" : "")).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private var taskField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                MessageBox(placeholder: "Give this agent a task", text: $terminal.task) { Task { await terminal.sendTask() } }
                    .disabled(terminal.sendingTask)
                    .accessibilityLabel("Task")
                Button("Send") { Task { await terminal.sendTask() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(terminal.sendingTask || terminal.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let failure = terminal.taskFailure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }
}

/// What the agent asks, over the message box. As tall as it needs to be while some of the chat stays in sight.
private struct ApprovalCards: View {
    let entries: [ApprovalInboxEntry]
    @ObservedObject var inbox: ApprovalInbox
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(entries) { entry in
                        if entry.request.isAsk {
                            AskCard(entry: entry, inbox: inbox, drafts: inbox.drafts) { scroll.scrollTo($0) }.padding(.top, 6)
                        } else { ApprovalRequestCard(entry: entry, inbox: inbox, inChat: true) }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .modifier(NoScrollEdge())
            .frame(maxHeight: height)
            .onChange(of: inbox.shown, initial: true) { _, card in
                guard let card, entries.contains(where: { $0.id == card }) else { return }
                DispatchQueue.main.async {
                    inbox.shown = nil
                    scroll.scrollTo(card, anchor: .top)
                }
            }
        }
    }
}

private struct ChatComposer: View {
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var help: ChatHelp
    @ObservedObject var files: ChatFileBox
    @ObservedObject var recall: ChatRecall
    @ObservedObject var commands: AtemSessionCommands
    let host: String
    let agent: String
    @ObservedObject var talk: ChatTalk

    var body: some View {
        let isShell = AtemSessionCommands.chatCommand(terminal.prompt) != nil
        VStack(alignment: .leading, spacing: 6) {
            ChatFileTray(box: files)
            if let walk = recall.walk { WalkLine(walk: walk, stop: recall.stopWalking) }
            if isShell, files.refusal == nil, commands.isReady, commands.on == true {
                Text("Shell command on \(host), run by \(agent)").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ChatFileMenu(box: files, openCanvas: terminal.openCanvas) { [weak terminal] in terminal?.terminalView?.window }
                    .disabled(!terminal.composer.canSend)
                MessageBox(placeholder: terminal.composer.placeholder, text: $terminal.prompt, send: terminal.send, pasteFiles: { board in
                    let pasted = ChatFileSource.read(board)
                    files.add(pasted)
                    return !pasted.isEmpty
                }, press: recall.press, focus: recall.focus, isFixedWidth: isShell)
                .disabled(!terminal.composer.canSend)
                .accessibilityLabel("Message")
                TalkButton(isRunning: talk.isRunning, talk: terminal.openTalk, earlier: terminal.openEarlierTalks).disabled(!terminal.composer.canSend && !talk.isRunning)
                Button("Send", action: terminal.send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!terminal.composer.canSend || files.reading > 0)
            }
            if let note = help.note {
                Text(note).font(.caption).foregroundStyle(.red)
            }
            if !terminal.composer.receipt.isEmpty {
                Text(terminal.composer.receipt)
                    .font(.caption.monospaced()).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .help(terminal.composer.receiptID ?? terminal.composer.receipt)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .onAppear {
            guard terminal.boxTakesKeyboard else { return }
            terminal.boxTakesKeyboard = false
            recall.focusBox()
        }
        .sheet(item: Binding(get: { commands.question?.isInChat == true ? commands.question : nil }, set: { if $0 == nil { commands.cancelQuestion() } })) {
            CommandSheet(commands: commands, question: $0, host: host)
        }
        .onDisappear { if commands.question?.isInChat == true { commands.cancelQuestion() } }
        .overlay(alignment: .topLeading) {
            if !recall.offered.isEmpty, terminal.composer.canSend {
                // Above the line, over the chat.
                ChatCommandMenu(recall: recall).fixedSize().padding(.leading, 22).frame(height: 0, alignment: .bottom)
            }
        }
    }
}

/// Shows the controller's terminal view, which outlives a tab switch.
private struct AgentTerminalHost: NSViewRepresentable {
    let view: NSView?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard container.subviews.first !== view || container.subviews.count > 1 else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }
}

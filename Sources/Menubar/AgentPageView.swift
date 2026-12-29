import AstationRemote
import SwiftUI

enum AgentPageTab: String, CaseIterable, Identifiable {
    case chat = "Chat", tasks = "Tasks", terminal = "Terminal"
    var id: String { rawValue }
}

/// One agent in the Agents window: its chat, its tasks and its terminal, on one page.
struct AgentPageView: View {
    @ObservedObject var hub: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var activity: ActivityModel
    @ObservedObject var groups: AccountGroups
    let opened: AgentTerminalController.Opened

    private var tab: AgentPageTab { terminal.tab }

    /// What this agent asks the owner to allow, oldest first.
    private var approvals: [ApprovalInboxEntry] {
        terminal.session.map { inbox.pending(sourceID: $0.clientID, target: $0.target) } ?? []
    }

    /// The agent as the host lists it now; nil once the host no longer does.
    private var agent: AtemAgentInfo? {
        hub.agentsByClientId[opened.clientID]?.first { $0.id == opened.agentID }
    }

    private var tasks: [ActivityEntry] { hub.tasks(clientID: opened.clientID).filter { $0.sessions.contains(opened.agentID) } }

    private var hostName: String {
        guard let client = hub.client(withId: opened.clientID) else { return "Host" }
        return HostDisplayName.read(client.displayName) ?? client.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ZStack {
                // The terminal stays in the window while another tab shows, so it keeps its size and its screen.
                AgentTerminalHost(view: terminal.terminalView)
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
                        } else if let session = terminal.session {
                            AgentChatView(hub: hub, clientID: session.clientID, target: session.target)
                        } else {
                            Text("Waiting for this agent's session on \(hostName). The Terminal tab shows what the host reports.")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 22)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        if tab == .chat {
                            let approvals = approvals
                            if !approvals.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(approvals) { ApprovalRequestCard(entry: $0, inbox: inbox, inChat: true) }
                                }
                                .padding(.horizontal, 22)
                                .padding(.bottom, 10)
                            }
                            Divider()
                            composer
                        }
                    }
                    .background(Color(WindowLook.page))
                }
            }
        }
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
                ForEach(AgentPageTab.allCases) { tab in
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

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                MessageBox(placeholder: terminal.composer.placeholder, text: $terminal.prompt, send: terminal.send)
                    .disabled(!terminal.composer.editable)
                    .accessibilityLabel("Message")
                Button(terminal.composer.title, action: terminal.send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!terminal.composer.canSend)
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
    }
}

/// Return sends, Shift-Return starts a new line, and the box grows with the lines.
struct MessageBox: View {
    let placeholder: String
    @Binding var text: String
    let send: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool
    @State private var returnsCursor = false

    var body: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .lineLimit(1...8)
            .textFieldStyle(.roundedBorder)
            .onKeyPress(keys: [.return], phases: [.down, .repeat]) { press in
                // An input method takes Return itself while one still composes.
                guard press.modifiers.contains(.shift), let editor = NSApp.currentEvent?.window?.firstResponder as? NSTextView,
                      !editor.hasMarkedText() else { return .ignored }
                editor.insertNewlineIgnoringFieldEditor(nil)
                return .handled
            }
            .onSubmit(send)
            .focused($focused)
            // The box is off while a message is on its way, which takes the cursor from it.
            .onChange(of: isEnabled) { _, enabled in
                guard enabled else { returnsCursor = focused; return }
                if returnsCursor, NSApp.keyWindow.map({ $0.firstResponder === $0 }) != false { focused = true }
            }
            .help("Return sends. Shift-Return starts a new line.")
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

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
    @ObservedObject var projects: AccountProjects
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
            Divider()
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
                                .padding(16)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        if tab == .chat {
                            let approvals = approvals
                            if !approvals.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(approvals) { ApprovalRequestCard(entry: $0, inbox: inbox, inChat: true) }
                                }
                                .padding(.horizontal, 14)
                                .padding(.bottom, 10)
                            }
                            Divider()
                            composer
                        }
                    }
                    .background(Color(NSColor.windowBackgroundColor))
                }
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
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
                    Text(opened.name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(opened.agentID)
                    HStack(spacing: 8) {
                        AgentStatusView(agent: agent)
                        Text(agent?.detail ?? opened.kind).foregroundColor(.secondary).lineLimit(1)
                        if let project = projects.name(agent?.projectID) { ProjectPill(project) }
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor))
    }

    private var taskField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Give this agent a task", text: $terminal.task, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .disabled(terminal.sendingTask)
                    .onSubmit { Task { await terminal.sendTask() } }
                    .accessibilityLabel("Task")
                Button("Send") { Task { await terminal.sendTask() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(terminal.sendingTask || terminal.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let failure = terminal.taskFailure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(terminal.composer.placeholder, text: $terminal.prompt, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!terminal.composer.editable)
                    .onSubmit(terminal.send)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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

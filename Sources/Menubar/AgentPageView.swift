import SwiftUI

/// One agent in the Agents window: its chat, its tasks and its terminal, on one page.
struct AgentPageView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case chat = "Chat", tasks = "Tasks", terminal = "Terminal"
        var id: String { rawValue }
    }

    @ObservedObject var hub: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var inbox: ApprovalInbox
    let opened: AgentTerminalController.Opened
    @State private var tab = Tab.chat

    /// What this agent asks the owner to allow, oldest first.
    private var approvals: [ApprovalInboxEntry] {
        terminal.session.map { inbox.pending(sourceID: $0.clientID, target: $0.target) } ?? []
    }

    /// The agent as the host lists it now; nil once the host no longer does.
    private var agent: AtemAgentInfo? {
        hub.agentsByClientId[opened.clientID]?.first { $0.id == opened.agentID }
    }

    private var hostName: String { hub.client(withId: opened.clientID)?.label ?? "Host" }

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
                        if let session = terminal.session {
                            AgentActivityView(hub: hub, clientID: session.clientID, target: session.target,
                                part: tab == .chat ? .chat : .tasks)
                                .id(tab)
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
            Button(action: terminal.close) {
                Label(hostName, systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help("Back to this host's agents. The agent keeps running.")
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(opened.name).font(.headline).lineLimit(1).truncationMode(.middle).help(opened.agentID)
                    Text(opened.kind + " · " + (agent?.activityLabel ?? "Stopped"))
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button("Stop Agent…", action: terminal.stopAgent)
                    .controlSize(.small)
                    .disabled(!terminal.canStop)
                    .help(terminal.canStop ? "Stop this agent's process on the host"
                        : "Take Control in Terminal first to stop this agent")
            }
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor))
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

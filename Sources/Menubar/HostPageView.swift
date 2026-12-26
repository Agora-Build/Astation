import AstationRemote
import SwiftUI

/// What the host page shows in place of the host's agents, with at most one button.
struct HostPageNotice: Equatable {
    enum Action: String, Equatable { case connect = "Connect", tryAgain = "Try Again" }

    /// An SF Symbol; nil shows a spinner.
    var symbol: String?
    var title: String
    var text: String
    var action: Action? = nil
}

enum HostPage {
    static let reachable = "The host is online, so messages between hosts still reach it."
    static let notInProject = "Not in a project. Add it in Projects"
    static let noAgents = "No agents yet. Start one here, or run Claude Code or Codex through Atem on the host."

    /// nil once the host's agents can show. `opened`: this Mac holds a link or a Station session to the host.
    /// `station`: the page is a listed host's Station row.
    static func notice(status: RemoteHostStatus?, session: AtemSessionClient.ConnectionStatus?, opened: Bool,
        station: Bool, stationNotice: String?, blocked: RemoteAccessBlockReason?) -> HostPageNotice? {
        if station, !opened {
            // Until Station first answers, nothing says whether the host is there.
            guard let status else { return HostPageNotice(title: "", text: "") }
            if status == .offline { return offline(nil) }
            if let stationNotice { return failed(stationNotice, retry: true) }
            return available(connect: true)
        }
        if let blocked {
            return HostPageNotice(symbol: "lock.shield",
                title: blocked == .verificationRequired ? "Verify this Atem" : "Remote access unavailable",
                text: blocked.localizedDescription)
        }
        guard let session, !session.hasRegistrySnapshot else { return nil }
        switch session.phase {
        case .connecting, .reconnecting, .ready:
            return HostPageNotice(title: RemoteHostStatus.connecting.label, text: "Opening a secure session.")
        case .offline, .failed:
            if status == .offline { return offline(session.message) }
            if session.confirmationIncomplete { return available(connect: session.canReconnect) }
            // Disconnected means Station or this Mac's own link still reaches the host.
            return failed(session.message + (status == .disconnected ? " " + reachable : ""), retry: session.canReconnect)
        }
    }

    private static func available(connect: Bool) -> HostPageNotice {
        HostPageNotice(symbol: "network", title: "Online, and not open on this Mac",
            text: "Connect to see its agents and terminals.", action: connect ? .connect : nil)
    }

    private static func failed(_ reason: String, retry: Bool) -> HostPageNotice {
        HostPageNotice(symbol: "exclamationmark.triangle", title: "The connection failed", text: reason,
            action: retry ? .tryAgain : nil)
    }

    private static func offline(_ reason: String?) -> HostPageNotice {
        HostPageNotice(symbol: "network", title: "Station can’t reach this host",
            text: [reason, "Check that the machine is on and connected. Messages wait for it at Relayed."].compactMap { $0 }.joined(separator: " "))
    }
}

// MARK: - Host page

struct AgentListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var activity: ActivityModel
    @ObservedObject var projects: AccountProjects
    let clientId: String?
    let onOpenAgent: (String, AtemAgentInfo, AgentPageTab) -> Void
    var onShowProjects: () -> Void = {}
    @State private var showingLaunch = false
    @State private var revoke: Revoke?
    @State private var confirmingRevoke = false
    @State private var refusal: String?
    @State private var showingRefusal = false

    /// The pairing the owner is asked about; the generation comes from the device list, not from this view.
    private struct Revoke: Equatable {
        let host: String
        let name: String
        let generation: UInt64
    }

    private var agents: [AtemAgentInfo] {
        guard let id = clientId else { return [] }
        return hubManager.agentsByClientId[id] ?? []
    }

    private var selectedClient: ConnectedClient? {
        guard let id = clientId else { return nil }
        return hubManager.client(withId: id)
    }

    private var stationHost: String? { clientId.flatMap(StationHostSessions.host(clientID:)) }

    private var hostID: String? { selectedClient?.atemId ?? stationHost }

    private var clientIsOnline: Bool { selectedClient != nil }

    private var accessBlockReason: RemoteAccessBlockReason? {
        clientId.flatMap { hubManager.remoteAccessBlockReason(for: $0) }
    }

    private var sessionStatus: AtemSessionClient.ConnectionStatus? {
        clientId.flatMap { hubManager.sessionStatusByClientId[$0] }
    }

    private var status: RemoteHostStatus? { clientId.flatMap(hubManager.hostStatus(clientID:)) }

    /// On the device list, so it has a pairing to name and to revoke.
    private var listed: Bool { !hubManager.needsAccountSignIn && hostID.map(hubManager.listedHostIDs.contains) == true }

    /// The host as its lock's views show it; nil for one that isn't on the device list.
    private var lockHost: ProjectHost? { listed ? hostID.map(hubManager.lockHost) : nil }

    private var hostName: String? {
        HostDisplayName.read(selectedClient?.displayName ?? stationHost.flatMap(hubManager.stationHostName))
    }

    private var title: String { hostName ?? hostID ?? clientId.map { String($0.prefix(8)) + "…" } ?? "" }

    private var canAct: Bool { accessBlockReason == nil && sessionStatus?.phase == .ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let id = clientId {
                header(id)
                Divider()
                if let lockHost {
                    HostLockBarView(locks: hubManager.hostLocks, host: lockHost).padding(.horizontal, 10).padding(.top, 10)
                }
            }
            if let message = hubManager.remoteInputStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
            }
            content
        }
        .background(Color(NSColor.windowBackgroundColor))
        .sheet(isPresented: $showingLaunch) {
            if let id = clientId {
                AgentLaunchView(hub: hubManager, clientID: id, projects: hostID.map { host in
                    projects.projects.filter { $0.hosts.contains(host) }
                } ?? [], onAttach: { agent in
                    showingLaunch = false
                    onOpenAgent(id, agent, .chat)
                })
                .id(id)
            }
        }
        .alert(HostRevoke.title(revoke?.name ?? ""), isPresented: $confirmingRevoke, presenting: revoke) { revoke in
            Button("Revoke with Touch ID", role: .destructive) {
                hubManager.removeHostFromAccount(revoke.host, generation: revoke.generation)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(HostRevoke.text) }
        .alert("Can’t Revoke This Host", isPresented: $showingRefusal, presenting: refusal) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        .task(id: lockHost?.id) { if let lockHost { await hubManager.hostLocks.read(lockHost.id) } }
        // Another host's page asks nothing about this one.
        .onChange(of: clientId) { _, _ in confirmingRevoke = false; showingRefusal = false }
    }

    private func header(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(AtemClientListModel.displayName(displayName: hostName, atemId: hostID, fallbackId: id))
                Spacer()
                if canAct {
                    Button("New Agent…") { showingLaunch = true }.buttonStyle(.borderedProminent)
                }
                Menu {
                    if let hostID {
                        Button("Copy Host ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(hostID, forType: .string)
                        }
                    }
                    if let lockHost { HostLockMenuItems(locks: hubManager.hostLocks, host: lockHost) }
                    Divider()
                    Button("Revoke Host from Account…", role: .destructive, action: askRevoke)
                        .disabled(!listed)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More for this host")
                .accessibilityLabel("More for \(title)")
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    StatusDot(status: status)
                    Text(status?.label ?? "")
                }
                .fixedSize()
                if let lockHost { HostLockStatusView(locks: hubManager.hostLocks, host: lockHost) }
                if listed, let hostID { Text(hubManager.pairedOnLabel(host: hostID)).layoutPriority(1) }
                if canAct { HostFoldersView(hub: hubManager, clientID: id).id(id) }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
            if listed, let hostID, projects.revision != nil {
                let own = projects.projects.filter { $0.hosts.contains(hostID) }
                if own.isEmpty {
                    Button(HostPage.notInProject, action: onShowProjects).buttonStyle(.link).font(.caption)
                } else {
                    HStack(spacing: 6) { ForEach(own) { ProjectPill($0.name) } }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor))
    }

    /// A task that waits for the owner's decision. Once the host no longer lists its agent, it is decided here.
    private func pausedTask(_ task: ActivityEntry, _ id: String) -> some View {
        let agent = hubManager.agent(of: task, clientID: id)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                (Text("Task paused").fontWeight(.semibold) + Text(task.reason.map { " · " + $0.text } ?? ""))
                    .fixedSize(horizontal: false, vertical: true)
                Text("From \(hubManager.activityName(task.from))" + (agent.map { ", for \($0.kind) in \($0.name)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let agent { Button("Review") { onOpenAgent(id, agent, .tasks) }.controlSize(.small) }
            else { ActivityActions(model: activity, entry: task) }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private var content: some View {
        if let id = clientId {
            if let notice = HostPage.notice(status: status, session: sessionStatus, opened: clientIsOnline,
                station: stationHost != nil, stationNotice: stationHost.flatMap { hubManager.stationHostNotices[$0] },
                blocked: accessBlockReason) {
                noticeView(notice, id)
            } else {
                let paused = hubManager.pausedTasks(clientID: id)
                if agents.isEmpty, paused.isEmpty {
                    centered(symbol: "cpu", text: HostPage.noAgents)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(paused, id: \.row) { pausedTask($0, id) }
                            VStack(spacing: 0) {
                                ForEach(agents) { agent in
                                    if agent.id != agents.first?.id { Divider() }
                                    AgentRow(agent: agent, project: projects.name(agent.projectID), onOpen: { onOpenAgent(id, agent, .chat) })
                                }
                            }
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
                        }
                        .padding(10)
                    }
                }
            }
        } else if hubManager.supportedAtemClients.isEmpty && hubManager.listedHostIDs.isEmpty {
            centered(symbol: "antenna.radiowaves.left.and.right.slash", title: "No Atem hosts",
                text: "Run atem pair on a machine, then choose Pair Host.")
        } else {
            centered(symbol: "arrow.left", text: "Select a host to see its agents.")
        }
    }

    private func noticeView(_ notice: HostPageNotice, _ id: String) -> some View {
        VStack(spacing: 12) {
            if let symbol = notice.symbol {
                Image(systemName: symbol).font(.system(size: 32)).foregroundColor(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            if !notice.title.isEmpty { Text(notice.title).font(.headline) }
            if !notice.text.isEmpty {
                Text(notice.text)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            if let action = notice.action {
                Button(action.rawValue) {
                    NSApp.activate(ignoringOtherApps: true)
                    // A Station row with no session opens one; a failed session reconnects.
                    if !clientIsOnline, let host = stationHost { hubManager.openStationHost(host) }
                    else { hubManager.requestAgentList(from: id) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func centered(symbol: String, title: String? = nil, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 32)).foregroundColor(.secondary)
            if let title { Text(title).font(.headline) }
            Text(text).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func askRevoke() {
        guard let hostID else { return }
        switch hubManager.hostRevoke(hostID) {
        case .ready(let generation):
            revoke = Revoke(host: hostID, name: title, generation: generation)
            confirmingRevoke = true
        case .refused(let reason):
            refusal = reason
            showingRefusal = true
        }
    }
}

/// "Agents start in ~/Dev", once the host's open session has said.
private struct HostFoldersView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    @State private var work: RemoteHostWork?
    @State private var folders: [String] = []

    /// The host answers for its folders once its agents are read.
    private var ready: String? { work.flatMap { $0.loadingProfiles || $0.profiles.isEmpty ? nil : $0.workspaceAttachment } }

    var body: some View {
        let _ = hub.hostWorkRevision
        Text(folders.isEmpty ? "" : "Agents start in " + folders.joined(separator: ", "))
            .truncationMode(.middle)
            .help("Set on the host, in runtime.toml")
            .task { work = hub.hostWorkClient(for: clientID) }
            .task(id: ready) {
                guard ready != nil else { return }
                work?.readWorkspaces(folder: nil) { answer in
                    if case .success(let listing) = answer { folders = listing["roots"] as? [String] ?? [] }
                }
            }
    }
}

// MARK: - Agents

struct ProjectPill: View {
    let name: String

    init(_ name: String) { self.name = name }

    var body: some View {
        Text(name).font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
    }
}

struct AgentIcon: View {
    let kind: String

    var body: some View {
        Text(kind == "Codex" ? "X" : String(kind.prefix(1)))
            .font(.callout.weight(.bold)).foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(kind == "Claude Code" ? Color(red: 0.8, green: 0.39, blue: 0.26) : Color(white: 0.27),
                in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

/// "● Working"; Stopped for an agent its host no longer lists.
struct AgentStatusView: View {
    let agent: AtemAgentInfo?

    private var label: String { agent?.activityLabel ?? "Stopped" }

    private var color: Color {
        switch label {
        case "Ready": return .green
        case "Working": return .blue
        case "Waiting": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).fontWeight(.medium)
        }
        .foregroundColor(color)
        .fixedSize()
        .help(label == "Unknown" ? "Atem has no reliable report for this agent. Its terminal still works."
            : label == "Stopped" ? "The process has ended." : "")
    }
}

private struct AgentRow: View {
    let agent: AtemAgentInfo
    let project: String?
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgentIcon(kind: agent.kind)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(agent.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if let project { ProjectPill(project) }
                }
                Text(agent.detail).font(.caption).foregroundColor(.secondary)
                if let message = agent.lastMessage { Text(message).lineLimit(1) }
            }
            Spacer(minLength: 8)
            AgentStatusView(agent: agent)
        }
        .padding(12)
        .opacity(agent.isRunning ? 1 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onOpen)
        .help(agent.id)
    }
}

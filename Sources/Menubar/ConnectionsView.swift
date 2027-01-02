import AstationRemote
import SwiftUI

enum AtemClientListModel {
    /// The name in an isolate beside the atem_id, else the atem_id.
    static func displayName(displayName: String? = nil, atemId: String?, fallbackId: String) -> String {
        guard let atemId, !atemId.isEmpty else { return String(fallbackId.prefix(8)) + "…" }
        return HostDisplayName.label(name: displayName, atemID: atemId)
    }

    static func onlineClients(_ connectedClients: [ConnectedClient]) -> [ConnectedClient] {
        connectedClients.filter { $0.clientType == "Atem" }.sorted {
            let left = $0.hostname.localizedCaseInsensitiveCompare($1.hostname)
            return left == .orderedSame ? $0.id < $1.id : left == .orderedAscending
        }
    }

    /// One host, however this Mac reaches it: its own link's client, else its Station session's.
    struct HostRow: Identifiable, Equatable {
        let atemId: String
        let clientID: String
        /// The host's name, with its ID beside it when another row has the same name.
        let label: String
        /// nil until Station first answers for a host this Mac reaches only through Station.
        let status: RemoteHostStatus?
        /// "Paired on …"; nil for a host linked to this Mac but not on the device list.
        var pairing: String? = nil
        /// Running agents, and how much on the host waits for the owner: agents that wait for an approval or an answer
        /// or have a paused task, and the host itself while it asks to be unlocked.
        var agents = 0
        var waiting = 0
        var id: String { clientID }
        var route: HostRoute { .of(clientID: clientID) }
        /// What needs the owner comes before the plain count.
        var count: String? {
            if waiting > 0 { return "\(waiting) need\(waiting == 1 ? "s" : "") you" }
            return agents > 0 ? "\(agents) agent\(agents == 1 ? "" : "s")" : nil
        }
    }

    /// Hosts linked to this Mac and the device list's other hosts, best status first.
    static func hostRows(
        online: [ConnectedClient],
        listed: [String],
        displayName: (String) -> String? = { _ in nil },
        pairedOn: (String) -> String? = { _ in nil },
        agents: (String) -> (running: Int, waiting: Int) = { _ in (0, 0) },
        asks: (String) -> Bool = { _ in false },
        status: (String) -> RemoteHostStatus?
    ) -> [HostRow] {
        let onList = Set(listed)
        func pairing(_ host: String) -> String? { onList.contains(host) ? pairedOn(host) : nil }
        // Only an open session says what a host's agents are doing now.
        func counted(_ row: HostRow) -> HostRow {
            var row = row
            if row.status == .connected { (row.agents, row.waiting) = agents(row.clientID) }
            if asks(row.atemId) { row.waiting += 1 }
            return row
        }
        let others = onList.subtracting(onlineAtemIds(online))
        let names = (online.map(\.displayName) + others.map(displayName)).compactMap(HostDisplayName.read)
        func label(_ name: String?, atemId: String?, fallbackId: String) -> String {
            if let name = HostDisplayName.read(name), names.filter({ $0 == name }).count == 1 { return HostDisplayName.isolated(name) }
            return Self.displayName(displayName: name, atemId: atemId, fallbackId: fallbackId)
        }
        var rows = online.map { client in
            HostRow(atemId: client.atemId ?? client.id, clientID: client.id,
                label: label(client.displayName, atemId: client.atemId, fallbackId: client.id),
                status: status(client.id), pairing: pairing(client.atemId ?? client.id))
        }
        rows += others.map { host in
            let id = StationHostSessions.clientID(host)
            return HostRow(atemId: host, clientID: id,
                label: label(displayName(host), atemId: host, fallbackId: host), status: status(id),
                pairing: pairing(host))
        }
        rows = rows.map(counted)
        return rows.sorted {
            // A host whose status isn't known yet sorts with the offline ones.
            let ranks = [$0, $1].map { $0.status?.rank ?? RemoteHostStatus.offline.rank }
            if ranks[0] != ranks[1] { return ranks[0] < ranks[1] }
            let order = $0.label.localizedCaseInsensitiveCompare($1.label)
            return order == .orderedSame ? $0.atemId < $1.atemId : order == .orderedAscending
        }
    }

    /// The host behind a row's client ID, also while it isn't connected.
    static func host(clientID: String) -> String? {
        StationHostSessions.host(clientID: clientID) ?? (clientID.hasPrefix("relay-") ? String(clientID.dropFirst("relay-".count)) : nil)
    }

    /// The row to select when hosts come and go.
    static func selected(_ selected: String?, online: [ConnectedClient], listed: [String], pinned: String?) -> String? {
        if let selected, online.contains(where: { $0.id == selected }) { return selected }
        // A host stays selected while it is listed. Without a connection of its own it has a Station row.
        if let host = selected.flatMap(host(clientID:)) {
            if let own = online.first(where: { $0.atemId == host }) { return own.id }
            if listed.contains(host) { return StationHostSessions.clientID(host) }
        }
        // Never a Station row: opening one asks for the owner's confirmation.
        return (online.first { $0.id == pinned } ?? online.first(where: \.isFocused) ?? online.first)?.id
    }

    private static func onlineAtemIds(_ clients: [ConnectedClient]) -> Set<String> {
        Set(clients.filter { $0.clientType == "Atem" }.compactMap(\.atemId))
    }
}

extension AstationHubManager {
    /// The list of hosts in the Agents window.
    @MainActor var hostRows: [AtemClientListModel.HostRow] {
        AtemClientListModel.hostRows(
            online: AtemClientListModel.onlineClients(supportedAtemClients),
            listed: needsAccountSignIn ? [] : listedHostIDs,
            displayName: stationHostName,
            pairedOn: pairedOnLabel(host:),
            agents: { [self] id in
                let agents = agentsByClientId[id] ?? []
                return (agents.filter(\.isRunning).count, approvalInbox.waitingAgents(sourceID: id)
                    .union(agents.filter(\.isWaiting).map(\.id)).union(pausedTasks(clientID: id).map { $0.sessions.first ?? $0.id }).count)
            },
            asks: { [self] in hostLocks.locks[$0]?.request != nil },
            status: hostStatus(clientID:))
    }
}

// MARK: - Main window view

struct ConnectionsView: View {
    static let smallestWidth: CGFloat = 790

    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var pages: CredentialPages
    @ObservedObject var groups: AccountGroups
    var onSignIn: () -> Void = {}
    var onPairHost: () -> Void = {}
    var showConnections: () -> Void = {}
    @StateObject private var work = GroupWork()
    @State private var addingGroup = false
    /// Which client's agents are shown on the right panel.
    private var selectedClientId: String? { terminal.selectedClientId }

    /// The group whose page is open, while the account has it.
    private var group: AccountGroup? { groups.groups.first { $0.id == terminal.selectedGroup } }
    /// The agent whose page is open.
    private var opened: AgentTerminalController.Opened? {
        group == nil && terminal.opened?.clientID == selectedClientId ? terminal.opened : nil
    }

    var body: some View {
        Group {
            if hubManager.isSignedOut { SignedOutCard(isSigningIn: hubManager.accountSignInInProgress, onSignIn: onSignIn) }
            else { hosts }
        }
        .frame(minWidth: Self.smallestWidth, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
        .background(Color(WindowLook.page))
        .overlay(alignment: .top) { Rectangle().fill(Color(WindowLook.line)).frame(height: 1) }
    }

    private var hosts: some View {
        HStack(spacing: 0) {
            ClientListPanel(hubManager: hubManager, inbox: hubManager.approvalInbox, locks: hubManager.hostLocks,
                activity: hubManager.activity, groups: groups, terminal: terminal, group: group?.id,
                onNewGroup: { addingGroup = true }, onPairHost: onPairHost)
                .frame(width: 262)
            Rectangle().fill(Color(WindowLook.line)).frame(width: 1)

            Group {
                if let group {
                    GroupsPage(hubManager: hubManager, inbox: hubManager.approvalInbox, locks: hubManager.hostLocks, pages: pages,
                        groups: groups, work: work, group: group,
                        showHost: { terminal.select(client: hubManager.clientID(host: $0)) }, showConnections: showConnections)
                } else if let opened {
                    AgentPageView(hub: hubManager, terminal: terminal, inbox: hubManager.approvalInbox, activity: hubManager.activity,
                        groups: groups, help: terminal.help, recall: terminal.recall, talk: terminal.talk,
                        commands: hubManager.commands(clientID: opened.clientID), schedules: terminal.schedules, opened: opened)
                } else {
                    AgentListPanel(hubManager: hubManager, activity: hubManager.activity, groups: groups,
                        schedules: terminal.schedules, clientId: selectedClientId,
                        onOpenAgent: { client, agent, tab in terminal.open(clientId: client, agent: agent, tab: tab) },
                        onShowGroup: { terminal.selectedGroup = $0 })
                        .modifier(BesideSchedules(hub: hubManager, terminal: terminal, panel: terminal.schedules))
                }
            }
                .frame(minWidth: 520, maxWidth: .infinity)
                .modifier(BesideTalk(talk: terminal.talk, agent: opened?.kind))
        }
        .modifier(HostLockWindow(hubManager: hubManager, locks: hubManager.hostLocks))
        .sheet(isPresented: $addingGroup) {
            GroupAddSheet(hosts: GroupPage.offered(hubManager.pairedHosts(keys: groups.hostKeys)), repoSeen: hubManager.seenRepos,
                existing: groups.groups) { group, reason in
                addingGroup = false
                work.run(groups.saving) { try await groups.saving.set(group, reason); terminal.selectedGroup = group.id }
            }
            .groupBoxStyle(CardGroupBoxStyle())
            .onAppear { hubManager.readRepos() }
        }
        .modifier(GroupFailureAlert(work: work))
        // The page belongs to its host's row: another row, or none, leaves the agent.
        .onChange(of: selectedClientId) { _, selected in
            if terminal.opened?.clientID != selected { terminal.close() }
        }
        .onChange(of: terminal.selectedGroup) { _, group in if group != nil { terminal.close() } }
        .onAppear {
            hubManager.loadListedHosts()
            hubManager.hostListVisible(true)
            selectAvailableClientIfNeeded()
        }
        .onDisappear { hubManager.hostListVisible(false) }
        .task(id: hubManager.listedHostIDs) { await groups.refresh() }
        .task(id: hubManager.activityHosts) { await hubManager.readActivity() }
        .modifier(ActivityFailureAlert(model: hubManager.activity))
        .onChange(of: hubManager.connectedClients.map(\.id)) { _, _ in
            selectAvailableClientIfNeeded()
        }
        .onChange(of: hubManager.listedHostIDs) { _, _ in
            selectAvailableClientIfNeeded()
        }
        .onChange(of: hubManager.sessionStatusByClientId) { _, _ in
            selectAvailableClientIfNeeded()
        }
    }

    private func selectAvailableClientIfNeeded() {
        terminal.follow(row: AtemClientListModel.selected(selectedClientId, online: AtemClientListModel.onlineClients(hubManager.supportedAtemClients),
            listed: hubManager.listedHostIDs, pinned: hubManager.pinnedClientId))
    }
}

/// All that the Agents window and a page of Settings about the account show while this Mac is signed out.
struct SignedOutCard: View {
    static let title = "You’re signed out"
    let isSigningIn: Bool
    var sees = "your hosts and agents"
    let onSignIn: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "person.crop.circle.badge.exclamationmark").font(.system(size: 34)).foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(Self.title).font(.system(size: 16, weight: .semibold)).padding(.top, 12).accessibilityAddTraits(.isHeader)
            Text(isSigningIn ? "Finish signing in in your browser." : "Sign in to see \(sees).")
                .font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 5)
            Button(isSigningIn ? "Signing in…" : "Sign In", action: onSignIn)
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(isSigningIn).padding(.top, 18)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 28).padding(.horizontal, 24)
        .frame(width: 320)
        .card(radius: 12)
    }
}

/// A discussion stands at the right of every page. An agent's page makes room for it by itself.
private struct BesideTalk: ViewModifier {
    @ObservedObject var talk: ChatTalk
    let agent: String?
    /// In a narrower window it covers a part of the page.
    @State private var isWide = true

    func body(content: Content) -> some View {
        content.padding(.trailing, talk.isShown && isWide && agent == nil ? ExplainPanel.width : 0)
            .overlay(alignment: .trailing) { if talk.isShown { TalkPanel(talk: talk, agent: AgentAuthText.provider(agent ?? "")) } }
            .onGeometryChange(for: Bool.self) { $0.size.width >= ExplainPanel.width + 380 } action: { isWide = $0 }
    }
}

// MARK: - Client list panel

private struct ClientListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var locks: HostLocks
    @ObservedObject var activity: ActivityModel
    @ObservedObject var groups: AccountGroups
    @ObservedObject var terminal: AgentTerminalController
    /// The group whose page is open.
    let group: String?
    let onNewGroup: () -> Void
    let onPairHost: () -> Void

    var body: some View {
        let rows = hubManager.hostRows
        VStack(alignment: .leading, spacing: 0) {
            if hubManager.sessionStatusByClientId.values.contains(where: \.unsupportedVersion) {
                Text("This Atem version is not supported. Upgrade Atem.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if rows.isEmpty, groups.groups.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if groups.revision != nil || groups.unread != nil {
                            heading("Groups")
                            ForEach(groups.groups) { item in
                                GroupRowView(group: item, isSelected: group == item.id) { terminal.selectedGroup = item.id }
                            }
                            if let unread = groups.unread {
                                Text(unread).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.bottom, 6)
                            } else {
                                Button(action: onNewGroup) {
                                    Label("New Group…", systemImage: "plus").labelStyle(.titleAndIcon)
                                        .padding(.leading, 24).padding(.vertical, 6)
                                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                            }
                            heading("Hosts")
                        }
                        ForEach(rows) { row in
                            HostRowView(
                                row: row,
                                status: status(row),
                                isSelected: group == nil && terminal.selectedClientId.map { $0 == row.id || AtemClientListModel.host(clientID: $0) == row.atemId } == true,
                                isPinned: hubManager.pinnedClientId == row.id,
                                onSelect: { select(row) },
                                onTogglePin: row.route == .station ? nil : {
                                    if hubManager.pinnedClientId == row.id { hubManager.unpinClient() }
                                    else { hubManager.pinClient(id: row.id) }
                                },
                                onRefreshAgents: row.route == .station ? nil : { hubManager.requestAgentList(from: row.id) }
                            )
                        }
                    }
                    .padding(8)
                }
            }

            Divider()
            Button(action: onPairHost) {
                Label("Pair Host…", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .padding(8)
            .help("Enter the code that atem pair shows on the host")
        }
        .background(Color(WindowLook.sidebar))
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).tracking(0.6).textCase(.uppercase).foregroundStyle(.secondary)
            .padding(.horizontal, 9).padding(.top, title == "Groups" ? 3 : 10).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    /// "Connected · Locked"
    private func status(_ row: AtemClientListModel.HostRow) -> String {
        row.pairing == nil ? row.status?.label ?? "" : locks.status(hubManager.lockHost(row.atemId))
    }

    /// A Station row opens its session when it can; an offline host is only shown.
    private func select(_ row: AtemClientListModel.HostRow) {
        terminal.select(client: row.id)
        if row.route == .station, row.status == .available { hubManager.openStationHost(row.atemId) }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text("No Atem hosts")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text("Run atem pair on a host, then choose Pair Host.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - Group row

private struct GroupRowView: View {
    let group: AccountGroup
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 8) {
                Image(nsImage: SettingsWindowController.sidebarIcon("groups")).padding(.leading, -5).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).fontWeight(.semibold).lineLimit(2)
                    Text(group.summary).font(.callout).foregroundColor(isSelected ? .white.opacity(0.84) : .secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 9).padding(.vertical, 8)
            .background(Color(isSelected ? WindowLook.chosenItem : hovered ? WindowLook.hover : .clear), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Host row

private struct HostRowView: View {
    let row: AtemClientListModel.HostRow
    /// "Connected · Locked"
    let status: String
    let isSelected: Bool
    let isPinned: Bool
    let onSelect: () -> Void
    let onTogglePin: (() -> Void)?
    let onRefreshAgents: (() -> Void)?
    @State private var hovered = false

    private var quiet: Color { isSelected ? .white.opacity(0.84) : .secondary }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            StatusDot(status: row.status)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.label)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .help(row.atemId)
                    if isPinned {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                            .help("Pinned as the active host")
                    }
                    if let count = row.count {
                        // On the name's line, so the status under it keeps the row's width.
                        Spacer(minLength: 4)
                        let needed = row.waiting > 0
                        Text(count)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(isSelected ? .white : needed ? .orange : .secondary)
                            .padding(.horizontal, 7).padding(.vertical, 1)
                            .background(isSelected ? .white.opacity(0.22) : needed ? .orange.opacity(0.22) : Color(WindowLook.chip), in: Capsule())
                            .fixedSize()
                            .help(needed ? "Waiting for your approval, answer or decision" : "Agents running on this host")
                    }
                }
                ForEach([status, row.pairing ?? ""].filter { !$0.isEmpty }, id: \.self) { line in
                    Text(line).font(.callout).foregroundColor(quiet).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(Color(isSelected ? WindowLook.chosenItem : hovered ? WindowLook.hover : .clear), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(perform: onSelect)
        .contextMenu {
            if let onTogglePin { Button(isPinned ? "Unpin as Active" : "Pin as Active", action: onTogglePin) }
            if let onRefreshAgents { Button("Refresh Agents", action: onRefreshAgents) }
        }
    }
}

struct StatusDot: View {
    let status: RemoteHostStatus?

    var body: some View {
        switch status {
        case .connected?: Circle().fill(Color.green).frame(width: 8, height: 8)
        case .connecting?: ProgressView().controlSize(.mini).frame(width: 8, height: 8)
        case .disconnected?: Circle().fill(Color.orange).frame(width: 8, height: 8)
        // As on the phones: white with a green outline, apart from Offline's grey.
        case .available?: Circle().fill(Color.white)
            .overlay(Circle().strokeBorder(Color.green, lineWidth: 1.5)).frame(width: 8, height: 8)
        case .offline?: Circle().fill(Color.secondary.opacity(0.45)).frame(width: 8, height: 8)
        case nil: Color.clear.frame(width: 8, height: 8)
        }
    }
}

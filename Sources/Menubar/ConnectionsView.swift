import AstationRemote
import SwiftUI

enum AtemClientListModel {
    /// One format for every host row and prompt: the name in an isolate beside the atem_id, else the atem_id.
    static func displayName(displayName: String? = nil, atemId: String?, fallbackId: String) -> String {
        guard let atemId, !atemId.isEmpty else { return String(fallbackId.prefix(8)) + "…" }
        return HostDisplayName.label(name: displayName, atemID: atemId)
    }

    static func onlineClients(
        _ connectedClients: [ConnectedClient],
        preferredClientId: String? = nil
    ) -> [ConnectedClient] {
        var preferredByDevice: [String: ConnectedClient] = [:]

        for client in connectedClients where client.clientType == "Atem" {
            let deviceKey = client.atemId.map { "atem:\($0)" } ?? "client:\(client.id)"
            guard let existing = preferredByDevice[deviceKey] else {
                preferredByDevice[deviceKey] = client
                continue
            }

            if prefersClient(client, over: existing, preferredClientId: preferredClientId) {
                preferredByDevice[deviceKey] = client
            }
        }

        return preferredByDevice.values.sorted {
            let left = $0.hostname.localizedCaseInsensitiveCompare($1.hostname)
            return left == .orderedSame ? $0.id < $1.id : left == .orderedAscending
        }
    }

    private static func prefersClient(
        _ candidate: ConnectedClient,
        over existing: ConnectedClient,
        preferredClientId: String?
    ) -> Bool {
        if candidate.id == preferredClientId { return true }
        if existing.id == preferredClientId { return false }
        if candidate.isFocused != existing.isFocused { return candidate.isFocused }

        let candidateIsDirect = !candidate.id.hasPrefix("relay-")
        let existingIsDirect = !existing.id.hasPrefix("relay-")
        if candidateIsDirect != existingIsDirect { return candidateIsDirect }
        if candidate.connectedAt != existing.connectedAt {
            return candidate.connectedAt > existing.connectedAt
        }
        return candidate.id < existing.id
    }

    /// One host, however this Mac reaches it: its own link's client, else its Station session's.
    struct HostRow: Identifiable, Equatable {
        let atemId: String
        let clientID: String
        let label: String
        /// nil until Station first answers for a host this Mac reaches only through Station.
        let status: RemoteHostStatus?
        /// "Paired on …"; nil for a host linked to this Mac but not on the device list.
        var pairing: String? = nil
        /// Running agents, and how many of them wait for an answer.
        var agents = 0
        var waiting = 0
        var id: String { clientID }
        var route: HostRoute { .of(clientID: clientID) }
        var detail: String { [status?.label, pairing].compactMap { $0 }.joined(separator: " · ") }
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
        status: (String) -> RemoteHostStatus?
    ) -> [HostRow] {
        let onList = Set(listed)
        func pairing(_ host: String) -> String? { onList.contains(host) ? pairedOn(host) : nil }
        // Only an open session says what a host's agents are doing now.
        func counted(_ row: HostRow) -> HostRow {
            guard row.status == .connected else { return row }
            var row = row
            (row.agents, row.waiting) = agents(row.clientID)
            return row
        }
        var rows = online.map { client in
            HostRow(atemId: client.atemId ?? client.id, clientID: client.id,
                label: Self.displayName(displayName: client.displayName, atemId: client.atemId, fallbackId: client.id),
                status: status(client.id), pairing: pairing(client.atemId ?? client.id))
        }
        rows += onList.subtracting(onlineAtemIds(online)).map { host in
            let id = StationHostSessions.clientID(host)
            return HostRow(atemId: host, clientID: id,
                label: Self.displayName(displayName: displayName(host), atemId: host, fallbackId: host), status: status(id),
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

    /// "1 Connected · 3 Offline": the status labels the rows show, in status order.
    static func summary(_ rows: [HostRow]) -> String {
        let parts = RemoteHostStatus.allCases.compactMap { status -> String? in
            let count = rows.filter { $0.status == status }.count
            return count == 0 ? nil : "\(count) \(status.label)"
        }
        return parts.isEmpty ? "no hosts" : parts.joined(separator: " · ")
    }

    private static func onlineAtemIds(_ clients: [ConnectedClient]) -> Set<String> {
        Set(clients.filter { $0.clientType == "Atem" }.compactMap(\.atemId))
    }
}

// MARK: - Main window view

struct ConnectionsView: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    var onPairHost: () -> Void = {}
    /// Which client's agents are shown on the right panel.
    @State private var selectedClientId: String?

    var body: some View {
        HSplitView {
            ClientListPanel(hubManager: hubManager, inbox: hubManager.approvalInbox,
                selectedClientId: $selectedClientId, onPairHost: onPairHost)
                .frame(minWidth: 230, maxWidth: 310)

            Group {
                if let opened = terminal.opened, opened.clientID == selectedClientId {
                    AgentPageView(hub: hubManager, terminal: terminal, inbox: hubManager.approvalInbox, opened: opened)
                } else {
                    AgentListPanel(hubManager: hubManager, clientId: selectedClientId,
                        onOpenAgent: { client, agent in terminal.open(clientId: client, agent: agent) })
                }
            }
                .frame(minWidth: 520)
        }
        .frame(minWidth: 780, minHeight: 400)
        // The page belongs to its host's row: another row, or none, leaves the agent.
        .onChange(of: selectedClientId) { _, selected in
            if terminal.opened?.clientID != selected { terminal.close() }
        }
        .onAppear {
            hubManager.loadListedHosts()
            hubManager.hostListVisible(true)
            selectAvailableClientIfNeeded()
        }
        .onDisappear { hubManager.hostListVisible(false) }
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
        let onlineClients = AtemClientListModel.onlineClients(
            hubManager.supportedAtemClients,
            preferredClientId: hubManager.pinnedClientId
        )
        let onlineIds = Set(onlineClients.map(\.id))
        if let selectedClientId, onlineIds.contains(selectedClientId) {
            return
        }
        // A Station row stays selected while listed; its own connection, once there, takes over.
        if let host = selectedClientId.flatMap(StationHostSessions.host(clientID:)) {
            if let own = onlineClients.first(where: { $0.atemId == host }) {
                selectedClientId = own.id
                return
            }
            if hubManager.listedHostIDs.contains(host) { return }
        }
        // Never a Station row: opening one asks for the owner's confirmation.
        selectedClientId = onlineClients.first(where: { $0.id == hubManager.pinnedClientId })?.id
            ?? onlineClients.first(where: \.isFocused)?.id
            ?? onlineClients.first?.id
    }
}

// MARK: - Client list panel

private struct ClientListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var inbox: ApprovalInbox
    @Binding var selectedClientId: String?
    let onPairHost: () -> Void

    private var rows: [AtemClientListModel.HostRow] {
        AtemClientListModel.hostRows(
            online: AtemClientListModel.onlineClients(hubManager.supportedAtemClients, preferredClientId: hubManager.pinnedClientId),
            listed: hubManager.needsAccountSignIn ? [] : hubManager.listedHostIDs,
            displayName: hubManager.stationHostName,
            pairedOn: hubManager.pairedOnLabel(host:),
            agents: { id in
                ((hubManager.agentsByClientId[id] ?? []).filter(\.isRunning).count, inbox.waitingAgents(sourceID: id).count)
            },
            status: hubManager.hostStatus(clientID:))
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Atem Hosts")
                    .font(.headline)
                Spacer()
                Text(AtemClientListModel.summary(rows))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            if hubManager.sessionStatusByClientId.values.contains(where: \.unsupportedVersion) {
                Text("This Atem version is not supported. Upgrade Atem.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if rows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(rows) { row in
                            HostRowView(
                                row: row,
                                isSelected: selectedClientId == row.id,
                                isPinned: hubManager.pinnedClientId == row.id,
                                isFocused: hubManager.client(withId: row.id)?.isFocused == true && row.route != .station,
                                onSelect: { select(row) },
                                onTogglePin: row.route == .station ? nil : {
                                    if hubManager.pinnedClientId == row.id { hubManager.unpinClient() }
                                    else { hubManager.pinClient(id: row.id) }
                                },
                                onRefreshAgents: row.route == .station ? nil : { hubManager.requestAgentList(from: row.id) }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()
            Button(action: onPairHost) {
                Label("Pair Host…", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .padding(10)
            .help("Enter the code that atem pair shows on the host")
        }
        .background(Color(NSColor.windowBackgroundColor))
    }

    /// A Station row opens its session when it can; an offline host is only shown.
    private func select(_ row: AtemClientListModel.HostRow) {
        selectedClientId = row.id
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
            Text("Pair an Atem to add it here.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - Host row

private struct HostRowView: View {
    let row: AtemClientListModel.HostRow
    let isSelected: Bool
    let isPinned: Bool
    let isFocused: Bool
    let onSelect: () -> Void
    let onTogglePin: (() -> Void)?
    let onRefreshAgents: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(status: row.status)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(row.label)
                        .font(.subheadline)
                        .fontWeight(isPinned ? .semibold : .regular)
                        .lineLimit(2)
                        .help(row.label)
                    if isPinned {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                    } else if isFocused {
                        Text("active")
                            .font(.caption2)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(3)
                    }
                    if let count = row.count {
                        // On the name's line, so the status under it keeps the row's width.
                        Spacer(minLength: 4)
                        let tint: Color = row.waiting > 0 ? .orange : .secondary
                        Text(count)
                            .font(.caption2)
                            .fontWeight(row.waiting > 0 ? .semibold : .regular)
                            .foregroundColor(tint)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(tint.opacity(0.14), in: Capsule())
                            .fixedSize()
                            .help(row.waiting > 0 ? "An agent on this host waits for your approval" : "Agents running on this host")
                    }
                }
                Text(row.detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onTogglePin {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "star.fill" : "star")
                        .foregroundColor(isPinned ? .yellow : .secondary)
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help(isPinned ? "Unpin — revert to auto-routing" : "Pin as active routing target")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .cornerRadius(6)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            if let onTogglePin { Button(isPinned ? "Unpin as Active" : "Pin as Active", action: onTogglePin) }
            if let onRefreshAgents { Button("Refresh Agents", action: onRefreshAgents) }
        }
    }
}

private struct StatusDot: View {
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

// MARK: - Agent list panel

private struct AgentListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    let clientId: String?
    let onOpenAgent: (String, AtemAgentInfo) -> Void
    @State private var showingLaunch = false
    @State private var showingOutcomes = false

    private var agents: [AtemAgentInfo] {
        guard let id = clientId else { return [] }
        return hubManager.agentsByClientId[id] ?? []
    }

    private var selectedClient: ConnectedClient? {
        guard let id = clientId else { return nil }
        return hubManager.client(withId: id)
    }

    private var stationHost: String? { clientId.flatMap(StationHostSessions.host(clientID:)) }

    private var clientIsOnline: Bool { selectedClient != nil }

    private var accessBlockReason: RemoteAccessBlockReason? {
        clientId.flatMap { hubManager.remoteAccessBlockReason(for: $0) }
    }

    private var sessionStatus: AtemSessionClient.ConnectionStatus? {
        clientId.flatMap { hubManager.sessionStatusByClientId[$0] }
    }

    private var panelTitle: String {
        guard let c = selectedClient else {
            if let host = stationHost {
                return AtemClientListModel.displayName(displayName: hubManager.stationHostName(host), atemId: host, fallbackId: host)
            }
            return clientId.map { String($0.prefix(8)) + "…" } ?? "No client selected"
        }
        return AtemClientListModel.displayName(
            displayName: c.displayName,
            atemId: c.atemId,
            fallbackId: c.id
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ── Header ────────────────────────────────────────────────────
            HStack {
                Text("Agents")
                    .font(.headline)
                Spacer()
                if clientId != nil {
                    Text(panelTitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(panelTitle)
                    if clientIsOnline, let id = clientId {
                        Button {
                            showingLaunch = true
                        } label: {
                            Label("New Agent", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(accessBlockReason != nil || sessionStatus?.phase != .ready)
                        if hubManager.canReviewHostOutcomes(for: id) {
                            Button("Outcomes") { showingOutcomes = true }
                                .buttonStyle(.borderless).font(.caption)
                                .disabled(accessBlockReason != nil || sessionStatus?.phase != .ready)
                        }
                        Button("Refresh") { hubManager.requestAgentList(from: id) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(accessBlockReason != nil || (sessionStatus?.phase != .ready && sessionStatus?.canReconnect != true))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            // ── Body ──────────────────────────────────────────────────────
            if let message = hubManager.remoteInputStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
            }
            if clientId == nil {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    Text("Select a client to view its agents")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let host = stationHost, selectedClient == nil, let id = clientId {
                let notice = hubManager.stationHostNotices[host]
                let status = hubManager.hostStatus(clientID: id)
                let offline = status == .offline
                VStack(spacing: 12) {
                    Image(systemName: "network")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    // Until Station first answers, nothing says whether the host is there.
                    if let status {
                        Text(status.label)
                            .font(.headline)
                        Text(notice ?? (offline ? StationChannelSocket.notConnected
                            : "This host is connected to Station. Its agents open here once you confirm with Touch ID or your password."))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if status != nil, !offline {
                        Button(notice == nil ? "Connect" : "Retry") {
                            NSApp.activate(ignoringOtherApps: true)
                            hubManager.openStationHost(host)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let reason = accessBlockReason {
                VStack(spacing: 12) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text(reason == .verificationRequired ? "Verify this Atem" : "Remote access unavailable")
                        .font(.headline)
                    Text(reason.localizedDescription)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let sessionStatus, !sessionStatus.hasRegistrySnapshot {
                VStack(spacing: 12) {
                    if [.connecting, .reconnecting, .ready].contains(sessionStatus.phase) {
                        ProgressView()
                    } else {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                    }
                    Text(sessionStatus.phase == .failed ? clientId.flatMap { hubManager.hostStatus(clientID: $0)?.label } ?? "Disconnected"
                         : sessionStatus.phase == .reconnecting ? "Reconnecting sessions"
                         : sessionStatus.phase == .connecting ? "Connecting securely" : "Loading sessions")
                        .font(.headline)
                    Text(sessionStatus.message)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    if sessionStatus.canReconnect, let id = clientId {
                        Button("Retry Session Connection") {
                            NSApp.activate(ignoringOtherApps: true)
                            hubManager.requestAgentList(from: id)
                        }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if agents.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "cpu")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary)
                    Text("No agents registered")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("Agents appear when Claude Code or Codex\nare running on this Atem.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    if clientIsOnline, let id = clientId {
                        Button("Refresh Sessions") { hubManager.requestAgentList(from: id) }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(agents) { agent in
                            AgentRow(agent: agent, onOpen: {
                                guard let clientId else { return }
                                onOpenAgent(clientId, agent)
                            })
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                }
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .sheet(isPresented: $showingLaunch) {
            if let id = clientId {
                AgentLaunchView(hub: hubManager, clientID: id, onAttach: { agent in
                    showingLaunch = false
                    onOpenAgent(id, agent)
                })
                .id(id)
            }
        }
        .sheet(isPresented: $showingOutcomes) {
            if let id = clientId {
                HostOutcomeView(hub: hubManager, source: .connection(id)) { showingOutcomes = false }.id(id)
            }
        }
    }
}

// MARK: - Agent row

private struct AgentRow: View {
    let agent: AtemAgentInfo
    let onOpen: () -> Void

    private var statusColor: Color { agent.isRunning ? .green : .red }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor.opacity(0.6), radius: 3)
                .help(agent.isRunning ? "Agent process is running." : "Agent process is not running.")
                .accessibilityLabel(agent.isRunning ? "Running" : "Stopped")

            VStack(alignment: .leading, spacing: 4) {
                Text(agent.kind)
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack(spacing: 10) {
                    Text(agent.name + " [" + String(agent.id.suffix(12)) + "]")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .help(agent.id)

                    Text(agent.activityLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .help(!agent.isRunning ? "The agent process is not running."
                              : agent.activityLabel == "Unknown"
                              ? "Atem has no reliable activity report for this agent. Its terminal is still available."
                              : "Activity reported by Atem's agent integration.")
                }
            }

            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onOpen)
        .help("Open this agent's chat, tasks and terminal")
    }
}

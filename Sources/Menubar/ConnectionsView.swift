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

    struct StationHost: Identifiable, Equatable {
        let atemId: String
        let displayName: String?
        var id: String { StationHostSessions.clientID(atemId) }
        var label: String { AtemClientListModel.displayName(displayName: displayName, atemId: atemId, fallbackId: atemId) }
    }

    /// Hosts on the signed device list with no connection to this Mac, which it reaches through Station.
    static func stationHosts(
        listed: [String],
        connectedClients: [ConnectedClient],
        displayName: (String) -> String? = { _ in nil }
    ) -> [StationHost] {
        let online = onlineAtemIds(connectedClients)
        return Set(listed).subtracting(online).map { StationHost(atemId: $0, displayName: displayName($0)) }.sorted {
            let order = $0.label.localizedCaseInsensitiveCompare($1.label)
            return order == .orderedSame ? $0.atemId < $1.atemId : order == .orderedAscending
        }
    }

    /// A listed host is never offline here: it is online or offered through Station.
    static func offlineSessions(
        activeSessions: [SessionInfo],
        connectedClients: [ConnectedClient],
        listed: [String] = []
    ) -> [SessionInfo] {
        let hidden = onlineAtemIds(connectedClients).union(listed)

        var latestSessionByDevice: [String: SessionInfo] = [:]
        for session in activeSessions where session.isValid {
            let atemId = session.atemId
            if hidden.contains(atemId) {
                continue
            }

            let deviceKey = "atem:\(atemId)"
            if let existing = latestSessionByDevice[deviceKey],
               existing.lastActivity > session.lastActivity ||
               (existing.lastActivity == session.lastActivity && existing.id < session.id) {
                    continue
            }
            latestSessionByDevice[deviceKey] = session
        }

        return latestSessionByDevice.values.sorted {
            if $0.lastActivity != $1.lastActivity {
                return $0.lastActivity > $1.lastActivity
            }
            return $0.hostname.localizedCaseInsensitiveCompare($1.hostname) == .orderedAscending
        }
    }

    private static func onlineAtemIds(_ clients: [ConnectedClient]) -> Set<String> {
        Set(clients.filter { $0.clientType == "Atem" }.compactMap(\.atemId))
    }
}

// MARK: - Main window view

struct ConnectionsView: View {
    @ObservedObject var hubManager: AstationHubManager
    let onRemoteControl: (String, AtemAgentInfo?) -> Void
    /// Which client's agents are shown on the right panel.
    @State private var selectedClientId: String?

    var body: some View {
        HSplitView {
            ClientListPanel(hubManager: hubManager, selectedClientId: $selectedClientId)
                .frame(minWidth: 230, maxWidth: 310)

            AgentListPanel(
                hubManager: hubManager,
                clientId: selectedClientId,
                onRemoteControl: onRemoteControl
            )
                .frame(minWidth: 340)
        }
        .frame(minWidth: 620, minHeight: 400)
        .onAppear {
            hubManager.loadListedHosts()
            selectAvailableClientIfNeeded()
        }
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
    @Binding var selectedClientId: String?

    private var onlineAtems: [ConnectedClient] {
        AtemClientListModel.onlineClients(
            hubManager.supportedAtemClients,
            preferredClientId: hubManager.pinnedClientId
        )
    }

    private var listedHosts: [String] { hubManager.needsAccountSignIn ? [] : hubManager.listedHostIDs }

    private var stationHosts: [AtemClientListModel.StationHost] {
        AtemClientListModel.stationHosts(listed: listedHosts, connectedClients: hubManager.connectedClients,
            displayName: hubManager.stationHostName)
    }

    private var offlineAtems: [SessionInfo] {
        AtemClientListModel.offlineSessions(
            activeSessions: hubManager.deviceSessionStore.getAllActive(),
            connectedClients: hubManager.connectedClients,
            listed: listedHosts
        )
    }

    private var statusText: String {
        let parts = [(onlineAtems.count, "online"), (stationHosts.count, "through Station"),
                     (offlineAtems.count, "paired offline")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? "none paired" : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ── Header ────────────────────────────────────────────────────
            HStack {
                Text("Atem Clients")
                    .font(.headline)
                Spacer()
                Text(statusText)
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

            // ── Body ──────────────────────────────────────────────────────
            if onlineAtems.isEmpty && stationHosts.isEmpty && offlineAtems.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(onlineAtems) { client in
                            OnlineClientRow(
                                client: client,
                                isSelected: selectedClientId == client.id,
                                isPinned: hubManager.pinnedClientId == client.id,
                                onSelect: { selectedClientId = client.id },
                                onTogglePin: {
                                    if hubManager.pinnedClientId == client.id {
                                        hubManager.unpinClient()
                                    } else {
                                        hubManager.pinClient(id: client.id)
                                    }
                                },
                                onRefreshAgents: {
                                    hubManager.requestAgentList(from: client.id)
                                }
                            )
                        }

                        ForEach(stationHosts) { host in
                            StationHostRow(
                                host: host,
                                status: hubManager.sessionStatusByClientId[host.id],
                                isSelected: selectedClientId == host.id,
                                onSelect: {
                                    selectedClientId = host.id
                                    hubManager.openStationHost(host.atemId)
                                }
                            )
                        }

                        if !offlineAtems.isEmpty {
                            Text("Paired offline")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.top, onlineAtems.isEmpty && stationHosts.isEmpty ? 4 : 10)
                                .padding(.bottom, 3)

                            ForEach(offlineAtems, id: \.id) { session in
                                OfflineClientRow(session: session)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text("No Atem clients")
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

// MARK: - Online client row

private struct OnlineClientRow: View {
    let client: ConnectedClient
    let isSelected: Bool
    let isPinned: Bool
    let onSelect: () -> Void
    let onTogglePin: () -> Void
    let onRefreshAgents: () -> Void

    private var displayName: String {
        AtemClientListModel.displayName(
            displayName: client.displayName,
            atemId: client.atemId,
            fallbackId: client.id
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(displayName)
                        .font(.subheadline)
                        .fontWeight(isPinned ? .semibold : .regular)
                        .lineLimit(2)
                        .help(displayName)
                    if isPinned {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                    } else if client.isFocused {
                        Text("active")
                            .font(.caption2)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(3)
                    }
                }
                HStack(spacing: 6) {
                    if !client.tag.isEmpty {
                        Text(client.tag)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text("connected \(relativeTime(from: client.connectedAt))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            // Pin / unpin button
            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "star.fill" : "star")
                    .foregroundColor(isPinned ? .yellow : .secondary)
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin — revert to auto-routing" : "Pin as active routing target")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .cornerRadius(6)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button(isPinned ? "Unpin as Active" : "Pin as Active", action: onTogglePin)
            Button("Refresh Agents", action: onRefreshAgents)
        }
    }
}

// MARK: - Station host row

private struct StationHostRow: View {
    let host: AtemClientListModel.StationHost
    let status: AtemSessionClient.ConnectionStatus?
    let isSelected: Bool
    let onSelect: () -> Void

    private var detail: String {
        switch status?.phase {
        case .connecting?, .reconnecting?: return "Through Station · connecting"
        case .failed?: return "Through Station · not connected"
        default: return "Through Station"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            // Station reports no host presence, so only a live session shows a host as online.
            if status?.phase == .ready {
                Circle().fill(Color.green).frame(width: 8, height: 8)
            } else {
                Circle().strokeBorder(Color.secondary, lineWidth: 1).frame(width: 8, height: 8)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(host.label)
                    .font(.subheadline)
                    .lineLimit(2)
                    .help(host.label)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .cornerRadius(6)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

// MARK: - Paired offline client row

private struct OfflineClientRow: View {
    let session: SessionInfo

    private var displayName: String {
        AtemClientListModel.displayName(
            displayName: session.displayName,
            atemId: session.atemId,
            fallbackId: session.id
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color(NSColor.tertiaryLabelColor))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                Text(displayName)
                    .font(.subheadline)
                    .lineLimit(2)
                    .help(displayName)
                Text("Paired · last seen \(relativeTime(from: session.lastActivity))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Text("offline")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .help("Pairing expires after 7 days without activity")
    }
}

// MARK: - Agent list panel

private struct AgentListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    let clientId: String?
    let onRemoteControl: (String, AtemAgentInfo?) -> Void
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
                        Button {
                            onRemoteControl(id, nil)
                        } label: {
                            Label("Terminals", systemImage: "terminal")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(accessBlockReason != nil)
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
            } else if let host = stationHost, selectedClient == nil {
                let notice = hubManager.stationHostNotices[host]
                VStack(spacing: 12) {
                    Image(systemName: "network")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("Connect through Station")
                        .font(.headline)
                    Text(notice ?? "This host is on your device list but not connected to this Mac. Its agents open through Station once you confirm with Touch ID or your password.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Button(notice == nil ? "Connect" : "Retry") {
                        NSApp.activate(ignoringOtherApps: true)
                        hubManager.openStationHost(host)
                    }
                    .buttonStyle(.borderedProminent)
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
                    Text(sessionStatus.phase == .failed ? "Session connection failed"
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
                            AgentRow(
                                agent: agent,
                                onRemoteControl: {
                                    guard let clientId else { return }
                                    onRemoteControl(clientId, agent)
                                }
                            )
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
                    onRemoteControl(id, agent)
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
    let onRemoteControl: () -> Void

    private var statusColor: Color {
        switch agent.processStatus {
        case .running: return .green
        case .stopped: return .red
        case .unknown: return Color(NSColor.tertiaryLabelColor)
        }
    }

    private var protocolBadge: String {
        agent.agentProtocol == "Acp" ? "ACP" : "PTY"
    }

    private var endpointLabel: String {
        if let url = agent.acpUrl {
            // Show just host:port to keep it compact
            return URL(string: url).flatMap { parsed in
                parsed.host.map { host in
                    let port = parsed.port.map { ":\($0)" } ?? ""
                    return host + port
                }
            } ?? url
        }
        return "pty"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor.opacity(0.6), radius: 3)
                .help(agent.processStatus == .running ? "Agent process is running." : "Agent process is not running or its state is unavailable.")
                .accessibilityLabel(agent.processStatus == .running ? "Running" : agent.processStatus == .stopped ? "Stopped" : "Process state unknown")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(agent.kind)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text(protocolBadge)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .cornerRadius(4)
                }

                HStack(spacing: 10) {
                    Text(agent.name + " [" + String(agent.id.suffix(12)) + "]")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .help(agent.id)
                    Label(endpointLabel, systemImage: agent.agentProtocol == "Acp" ? "network" : "terminal")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    if !agent.sessionIds.isEmpty {
                        let s = agent.sessionIds.count
                        Label("\(s) session\(s == 1 ? "" : "s")",
                              systemImage: "bubble.left.and.bubble.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Text(agent.activityLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .help(agent.processStatus == .stopped ? "The agent process is not running."
                              : agent.status == "Unknown"
                              ? "Atem has no reliable activity report for this agent. Its terminal is still available."
                              : "Activity reported by Atem's agent integration.")
                }

                HStack(spacing: 14) {
                    Button(action: onRemoteControl) {
                        Label("Open Terminal", systemImage: "terminal")
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(agent.processStatus == .stopped)
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
        .cornerRadius(8)
    }
}

// MARK: - Utility

private func relativeTime(from date: Date) -> String {
    let secs = Int(-date.timeIntervalSinceNow)
    if secs < 5  { return "just now" }
    if secs < 60 { return "\(secs)s ago" }
    if secs < 3600 { return "\(secs / 60)m ago" }
    return "\(secs / 3600)h ago"
}

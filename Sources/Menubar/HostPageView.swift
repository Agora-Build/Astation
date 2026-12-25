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
            return failed(session.message + (status == .disconnected ? " The host is online." : ""), retry: session.canReconnect)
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
            text: [reason, "Check that the machine is on and connected."].compactMap { $0 }.joined(separator: " "))
    }
}

// MARK: - Host page

struct AgentListPanel: View {
    @ObservedObject var hubManager: AstationHubManager
    let clientId: String?
    let onOpenAgent: (String, AtemAgentInfo) -> Void
    @State private var showingLaunch = false
    @State private var showingOutcomes = false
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
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(AtemClientListModel.displayName(displayName: hostName, atemId: hostID, fallbackId: id))
                HStack(spacing: 6) {
                    StatusDot(status: status)
                    Text([status?.label, listed ? hostID.map(hubManager.pairedOnLabel(host:)) : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if let lockHost { HostLockStatusView(locks: hubManager.hostLocks, host: lockHost) }
                }
            }
            Spacer()
            if clientIsOnline {
                Button { showingLaunch = true } label: { Label("New Agent…", systemImage: "plus") }
                    .controlSize(.small)
                    .disabled(!canAct)
                if hubManager.canReviewHostOutcomes(for: id) {
                    Button("Outcomes") { showingOutcomes = true }
                        .controlSize(.small)
                        .disabled(!canAct)
                }
            }
            Menu {
                if let hostID {
                    Button("Copy Host ID") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hostID, forType: .string)
                    }
                }
                if let lockHost {
                    Divider()
                    HostLockMenuItems(locks: hubManager.hostLocks, host: lockHost)
                }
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor))
    }

    @ViewBuilder private var content: some View {
        if let id = clientId {
            if let notice = HostPage.notice(status: status, session: sessionStatus, opened: clientIsOnline,
                station: stationHost != nil, stationNotice: stationHost.flatMap { hubManager.stationHostNotices[$0] },
                blocked: accessBlockReason) {
                noticeView(notice, id)
            } else if agents.isEmpty {
                centered(symbol: "cpu", text: HostPage.noAgents)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(agents) { agent in
                            AgentRow(agent: agent, onOpen: { onOpenAgent(id, agent) })
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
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

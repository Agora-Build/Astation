import AstationRemote
import SwiftUI

/// New Agent: a project, a workspace, an agent, its sign-in and its model.
struct AgentLaunchView: View {
    static let byFolder = "Atem uses the project that holds the folder’s repo, if there is one."
    static let inProject = "Uses this project’s credentials, memory and vaults, and the repo’s own."

    @ObservedObject var hub: AstationHubManager
    let clientID: String
    /// The projects the host is in.
    let projects: [AccountProject]
    let onAttach: (AtemAgentInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var work: RemoteHostWork?
    @State private var project: String?
    @State private var workspace: HostFolder?
    @State private var selectedProfile: String?
    @State private var auth: String?
    @State private var model: String?
    @State private var credentials: [RemoteScopedItem]?
    @State private var launched = false
    @State private var launchError: String?

    private var hostName: String {
        guard let client = hub.client(withId: clientID) else { return "this host" }
        return HostDisplayName.read(client.displayName) ?? client.label
    }

    private var profile: RemoteLaunchProfile? { work?.profiles.first { $0.id == selectedProfile } ?? work?.profiles.first }

    /// nil on a host without `host.agent_options`; there a launch carries neither field, as before.
    private var options: RemoteAgentOptions? { profile.flatMap { work?.agentOptions(for: $0) } }
    private var optionsMissing: Bool { work?.supportsAgentOptions == true && options == nil }

    private var launchPending: Bool {
        work?.currentLaunches.contains { ($0.status == nil && $0.refusal == nil) || $0.status?.state == .starting } == true
    }

    var body: some View {
        let _ = hub.hostWorkRevision
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New agent on \(hostName)").font(.title3.weight(.semibold))
                Text("It starts in the workspace you pick and keeps running after you close this window.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let work {
                if work.loadingProfiles {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                } else if let profile, let attachment = work.workspaceAttachment {
                    form(work, profile, attachment)
                } else if work.available, !work.profiles.isEmpty, !work.needsReconnect, !work.storageFailed {
                    Text("Update Atem on this host to choose a workspace and launch an agent.").foregroundStyle(.secondary)
                } else {
                    Text(work.status).foregroundStyle(.secondary).textSelection(.enabled)
                    if work.needsReconnect {
                        Button("Reconnect to Check") { hub.sessionClient(for: clientID)?.reconnectForHostWorkRecovery() }
                    } else {
                        Button("Try Again") { work.refreshProfiles() }.disabled(!work.available)
                    }
                }
                if !work.currentLaunches.isEmpty { launches(work) }
            } else {
                Text("Reconnect and verify this Atem before launching an agent.").foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Spacer()
                Button(launched ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Agent", action: start)
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace == nil || profile == nil || work?.workspaceAttachment == nil || launchPending || optionsMissing
                        || work?.loadingProfiles == true)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task(id: hub.sessionContext(for: clientID)) {
            selectedProfile = nil
            work = hub.hostWorkClient(for: clientID)
            work?.refreshProfiles()
        }
        .task { credentials = await hub.namedCredentials() }
        .onChange(of: profile?.id) { _, _ in auth = nil; model = nil }
        .onChange(of: work?.workspaceAttachment) { _, _ in workspace = nil }
    }

    @ViewBuilder
    private func form(_ work: RemoteHostWork, _ profile: RemoteLaunchProfile, _ attachment: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !projects.isEmpty {
                field("Project") {
                    Picker("Project", selection: $project) {
                        Text("By folder").tag(String?.none)
                        ForEach(projects) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Text(project == nil ? Self.byFolder : Self.inProject).font(.caption).foregroundStyle(.secondary)
                }
            }
            field("Workspace") { AgentLaunchWorkspaceView(work: work, attachment: attachment, selected: $workspace) }
            field("Agent") {
                Picker("Agent", selection: Binding(get: { profile.id }, set: { selectedProfile = $0 })) {
                    ForEach(work.profiles) { Text($0.label).tag($0.id) }
                }
            }
            if let options {
                field("Sign-in") {
                    Picker("Sign-in", selection: Binding(get: { auth ?? options.auth[0] }, set: { auth = $0 })) {
                        ForEach(options.auth, id: \.self) { Text(AgentAuthText.modeLabel($0, provider: profile.provider)).tag($0) }
                    }
                    Text(signInLine(auth ?? options.auth[0], profile)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                field("Model") {
                    Picker("Model", selection: Binding(get: { model ?? options.model }, set: { model = $0 })) {
                        if options.model == nil { Text("Agent default").tag(String?.none) }
                        ForEach(options.models, id: \.self) { Text(AgentAuthText.modelLabel($0)).tag(Optional($0)) }
                    }
                }
            } else if optionsMissing {
                Text("Atem did not return this agent's sign-in options.").foregroundStyle(.secondary)
                Button("Try Again") { work.refreshProfiles() }
            }
            if let launchError { Text(launchError).font(.caption).foregroundStyle(.orange) }
        }
        .labelsHidden()
        .disabled(launchPending)
    }

    /// Atem Credentials' line says whose scope has the key, once a folder is chosen and the credentials are read.
    private func signInLine(_ mode: String, _ profile: RemoteLaunchProfile) -> String {
        guard mode == "credentials", let credentials, hub.accountProjects.revision != nil, let workspace,
              let host = hub.client(withId: clientID)?.atemId else {
            return AgentAuthText.modeLine(mode, provider: profile.provider)
        }
        let places = RemoteConnectionPlace.session(on: host, repo: workspace.repo, project: project,
            projects: projects.map { ($0.id, $0.repos) })
        let codex = AgentAuthText.provider(profile.provider) == "Codex"
        let key = RemoteScopedItem.signInKey(codex: codex, in: places, of: credentials).flatMap { ScopedItem($0) }
        return AgentAuthText.keyLine(key.map {
            ($0.name, ScopedList.name($0.scope, projects: projects, hosts: [hub.lockHost(host)]))
        }, provider: profile.provider)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
            content()
        }
    }

    private func start() {
        guard let work, let profile, let workspace, !workspace.path.isEmpty, work.workspaceAttachment != nil, !optionsMissing else { return }
        let mode = options.map { options in auth.flatMap { options.auth.contains($0) ? $0 : nil } ?? options.auth[0] }
        let chosen = options.flatMap { options in (model ?? options.model).flatMap { options.models.contains($0) ? $0 : nil } }
        let started = work.launch(profile, workspace: workspace.selection, auth: mode, model: chosen,
            project: projects.first { $0.id == project }?.id) != nil
        launchError = started ? nil : "Could not start the agent. Choose a workspace and try again."
        if started { launched = true }
    }

    @ViewBuilder
    private func launches(_ work: RemoteHostWork) -> some View {
        Divider()
        HStack {
            Text("Launches").font(.headline)
            Spacer()
            Button("Check Status") { work.refresh() }.disabled(!work.available)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(work.currentLaunches) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.profile.label).font(.body.weight(.medium))
                            Text(record.refusal.map(AgentAuthText.launchRefusal) ?? launchLabel(record.status)).font(.caption).foregroundStyle(.secondary)
                            if let report = record.report {
                                if let refusal = report.refusal, !waiting(record) {
                                    Text(AgentAuthText.refusal(refusal, mode: report.auth.mode, provider: record.profile.provider)).font(.caption).foregroundStyle(.orange)
                                } else if let line = AgentAuthText.summary(report, provider: record.profile.provider) {
                                    Text(line).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(record.requestID).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                        Spacer()
                        if let launch = record.status, launch.state == .started,
                           hub.sessionClient(for: clientID)?.registry[launch.session_id]?.process_gen == launch.process_gen,
                           let agent = hub.agentsByClientId[clientID]?.first(where: { $0.id == launch.session_id }) {
                            Button("Attach") { onAttach(agent) }
                        }
                    }
                    if waiting(record), let signIn = record.report?.sign_in {
                        AgentSignInCard(work: work, requestID: record.requestID, signIn: signIn,
                            hostName: hostName)
                            .id(record.requestID)
                    }
                }
            }
        }
        .frame(maxHeight: work.currentLaunches.contains { waiting($0) && $0.report?.sign_in != nil } ? 420 : 210)
    }

    private func waiting(_ record: RemoteLaunchRecord) -> Bool {
        record.refusal == nil && (record.status == nil || record.status?.state == .starting)
    }

    private func launchLabel(_ launch: RemoteLaunchStatus?) -> String {
        switch launch?.state {
        case .starting: return "Starting agent"
        case .started: return "Started - waiting for its session if Attach is unavailable"
        case .failed: return launch?.detail.map { "Launch failed - \($0)" } ?? "Launch failed - check the host"
        case .outcome_unknown: return "Outcome unknown - check the host before launching again"
        case nil: return "Awaiting confirmation - the original launch will be queried"
        }
    }
}

import AstationRemote
import SwiftUI

struct AgentLaunchView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    let onAttach: (AtemAgentInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedProfile: String?
    @State private var work: RemoteHostWork?

    var body: some View {
        let _ = hub.hostWorkRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("New Agent").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Text("Choose an approved agent profile and a workspace on this Atem.")
                    .foregroundStyle(.secondary)
                if let work {
                    Text(work.status).font(.callout).textSelection(.enabled)
                    if work.needsReconnect {
                        Button("Reconnect to Check") { hub.sessionClient(for: clientID)?.reconnectForHostWorkRecovery() }
                    }
                    if work.loadingProfiles { ProgressView().controlSize(.small) }
                    if !work.profiles.isEmpty {
                        Picker("Launch profile", selection: $selectedProfile) {
                            Text("Choose a profile").tag(String?.none)
                            ForEach(work.profiles) { profile in
                                Text("\(profile.label) - \(profile.provider)").tag(Optional(profile.id))
                            }
                        }
                        if let attachment = work.workspaceAttachment,
                           let profile = work.profiles.first(where: { $0.id == selectedProfile }), !work.loadingProfiles {
                            AgentLaunchWorkspaceView(work: work, attachment: attachment, profile: profile,
                                launchPending: work.currentLaunches.contains {
                                    ($0.status == nil && $0.refusal == nil) || $0.status?.state == .starting
                                })
                                .id(profile.revision).id(profile.id).id(attachment)
                        } else if work.available && !work.needsReconnect && !work.storageFailed && work.workspaceAttachment == nil {
                            Text("Update Atem on this host to choose a workspace and launch an agent.")
                                .foregroundStyle(.secondary)
                        }
                        Button("Refresh Profiles") { work.refreshProfiles() }
                            .disabled(!work.available || work.loadingProfiles || work.needsReconnect || work.storageFailed)
                    } else if !work.loadingProfiles {
                        Button("Refresh Profiles") { work.refreshProfiles() }.disabled(!work.available)
                    }
                    if !work.currentLaunches.isEmpty {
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
                                            hostName: hub.connectedClients.first(where: { $0.id == clientID })?.label ?? "this host")
                                            .id(record.requestID)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: work.currentLaunches.contains { waiting($0) && $0.report?.sign_in != nil } ? 420 : 210)
                    }
                } else {
                    Text("Reconnect and verify this Atem before launching an agent.").foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .frame(minHeight: 320, idealHeight: 540, maxHeight: 650)
        .task(id: hub.sessionContext(for: clientID)) {
            selectedProfile = nil
            work = hub.hostWorkClient(for: clientID)
        }
    }

    private func waiting(_ record: RemoteLaunchRecord) -> Bool {
        record.refusal == nil && (record.status == nil || record.status?.state == .starting)
    }

    private func launchLabel(_ launch: RemoteLaunchStatus?) -> String {
        switch launch?.state {
        case .starting: return "Starting agent"
        case .started: return "Started - waiting for its session if Attach is unavailable"
        case .failed: return launch?.detail.map { "Launch failed - \($0)" } ?? "Launch failed - check the host profile"
        case .outcome_unknown: return "Outcome unknown - check the host before launching again"
        case nil: return "Awaiting confirmation - the original launch will be queried"
        }
    }
}

import AstationRemote
import SwiftUI

struct HostOutcomeView: View {
    enum Source {
        case connection(String)
        case notification(OutcomePushHint)
    }

    @ObservedObject var hub: AstationHubManager
    let source: Source
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Host Outcomes").font(.title2.weight(.semibold))
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.cancelAction)
            }
            Group {
                switch source {
                case .connection(let id):
                    HostOutcomeConnectionView(hub: hub, clientID: id, notification: nil)
                case .notification(let notification):
                    if !hub.isCurrentOutcomeNotification(notification) {
                        Text("The account or Station for this notification has changed.")
                            .foregroundStyle(.secondary)
                    } else if let route = hub.outcomeConnection(for: notification) {
                        HostOutcomeConnectionView(hub: hub, clientID: route.clientId, notification: notification)
                            .id(route)
                    } else {
                        Text("Waiting for a verified connection to the host to check this outcome.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(24).frame(width: 600, height: 520)
    }
}

private struct HostOutcomeConnectionView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    let notification: OutcomePushHint?

    var body: some View {
        let work = hub.outcomeReviewClient(for: clientID)
        ScrollView {
            VStack(alignment: .leading) {
                if let work {
                    if work.canReviewOutcomes {
                        AgentOutcomeListView(work: work, revision: hub.hostWorkRevision,
                                             notificationAlertID: notification?.alert.alertId)
                            .id(ObjectIdentifier(work))
                    } else {
                        Text("Reconnect with control permission to review this host's outcomes.")
                            .foregroundStyle(.secondary)
                    }
                    if work.needsReconnect {
                        Button("Reconnect to Check") { hub.sessionClient(for: clientID)?.reconnectForHostWorkRecovery() }
                    }
                } else {
                    Text("Waiting for a verified connection to check this host's outcomes.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: work.map(ObjectIdentifier.init)) {
            guard let notification, hub.outcomeConnection(for: notification)?.clientId == clientID else { return }
            work?.refreshAlerts()
        }
    }
}

struct AgentOutcomeListView: View {
    let work: RemoteHostWork
    let revision: UInt64
    var notificationAlertID: String? = nil
    @State private var showingAll = false
    @State private var review: RemoteOutcomeReview?

    var body: some View {
        let _ = revision
        let selectedID = showingAll ? nil : notificationAlertID
        let alerts = selectedID.map { id in work.alerts.filter { $0.id == id } } ?? work.alerts
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(selectedID == nil ? "Unknown Outcomes" : "Task Outcome", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Spacer()
                Button("Refresh") { work.refreshAlerts() }
                    .disabled(!work.canReviewOutcomes || work.loadingAlerts)
            }
            if selectedID == nil || !alerts.isEmpty {
                Text("These tasks may have run. Review the host before recording an outcome.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if work.loadingAlerts { ProgressView("Checking host outcomes...").controlSize(.small) }
            if let status = work.alertStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
            if alerts.count >= 32 {
                Text("\(alerts.count) tasks need review on this host.").font(.callout.weight(.semibold))
            }
            ForEach(alerts) { alert in
                VStack(alignment: .leading, spacing: 6) {
                    Label(alert.reason, systemImage: "questionmark.circle")
                        .font(.callout.weight(.medium))
                    Text("Host: \(alert.host_id)\nSession: \(alert.session_id)\nTask: \(alert.task_id)\nSender: \(alert.sender)")
                        .font(.caption.monospaced()).textSelection(.enabled)
                    if work.canResolveOutcomes {
                        Button("Review Outcome") { review = work.reviewOutcome(alert) }
                            .disabled(!work.alertsLoaded || work.isCheckingOutcome(alert.task_id))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            if work.alertsLoaded && !work.loadingAlerts && alerts.isEmpty && work.alertStatus == nil {
                Text(selectedID == nil ? "No unresolved outcomes reported by this host."
                                       : "This outcome is no longer pending on the host.")
                    .foregroundStyle(.secondary)
            }
            if !alerts.isEmpty && !work.canResolveOutcomes {
                Text("Outcome resolution is not enabled on this connection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selectedID != nil && work.alertsLoaded && work.alerts.count > alerts.count {
                Button("Show All Host Outcomes") { showingAll = true }
            }
        }
        .sheet(item: $review) { review in
            AgentOutcomeReviewView(work: work, revision: revision, review: review) { self.review = nil }
        }
    }
}

struct AgentOutcomeReviewView: View {
    let work: RemoteHostWork
    let revision: UInt64
    let review: RemoteOutcomeReview
    let onClose: () -> Void
    @State private var markDone = false
    @State private var detail = ""
    @State private var snapshot = ""

    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: 16) {
            Text("Record Task Outcome").font(.title2.weight(.semibold))
            Text("\(review.alert.host_id) / \(review.alert.session_id)").font(.caption)
            Text("Task: \(review.alert.task_id)\nSender: \(review.alert.sender)\nReason: \(review.alert.reason)")
                .font(.caption.monospaced()).textSelection(.enabled)
            Text("Confirm what happened on the host. Recording an outcome settles this task without running it again.")
            Picker("Outcome", selection: $markDone) {
                Text("Mark failed").tag(false)
                Text("Mark done").tag(true)
            }.pickerStyle(.segmented)
            if markDone {
                Text("Paste the published memory or vault result snapshot, including kind, id, version, digest and text.")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $snapshot).font(.body.monospaced()).frame(height: 150)
            } else {
                TextField("Why the task failed", text: $detail).textFieldStyle(.roundedBorder)
            }
            if !work.canResolve(review) {
                Text("The connection or task changed. Close this review and refresh outcomes before deciding.")
                    .foregroundStyle(.secondary)
            }
            if let status = work.alertStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button(markDone ? "Confirm Done" : "Confirm Failed") {
                    let sent = markDone ? work.resolve(review, done: snapshot) : work.resolve(review, failed: detail)
                    if sent { onClose() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!work.canResolve(review)
                    || (markDone ? snapshot : detail).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 560)
    }
}

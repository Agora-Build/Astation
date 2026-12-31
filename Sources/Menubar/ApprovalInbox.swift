import AppKit
import SwiftUI

struct ApprovalInboxEntry: Identifiable {
    let id: String
    let sourceID: String
    let target: AtemSessionTarget
    let request: AtemApprovalRequest
    let host: String
    let provider: String
    let client: AtemSessionClient
    var available: Bool
    var resolution: String?

    var canAnswer: Bool { available && resolution == nil && client.canAnswer(request) }
    private var record: AtemSessionRequestRecord? {
        client.journal.snapshot.requests.last { $0.target == target && $0.approvalID == request.approval_id }
    }
    /// Why the last answer to a question or a plan didn't arrive.
    var refusal: String? { request.isAsk ? record.flatMap { AskText.refusal($0, from: provider.capitalized) } : nil }
    var status: String {
        if let receipt = record?.receipt {
            switch receipt.state {
            case .accepted: return "Accepted by Atem; waiting for the agent."
            case .executing: return "Applying your decision."
            case .completed: return "Decision applied by the agent."
            case .rejected: return "The decision could not be applied. Check the agent before retrying."
            case .outcome_unknown: return "Outcome unknown. Check the agent before answering again."
            }
        }
        if let resolution {
            switch resolution {
            case "answered_remote": return "Answered remotely."
            case "answered_terminal": return "Already answered in the terminal."
            case "timed_out": return "This request expired."
            case "process_ended": return "The agent session ended."
            default: return "This request is closed."
            }
        }
        guard available else { return "Reconnect to check this request. Its status is unconfirmed." }
        return canAnswer ? "Waiting for your decision." : "Checking the decision receipt; it will not be sent again."
    }
}

struct ApprovalRuleEntry: Identifiable {
    let sourceID: String
    let target: AtemSessionTarget
    let rule: AtemApprovalRule
    let host: String
    let provider: String
    let client: AtemSessionClient
    // Capture presentation values so receipt changes invalidate the SwiftUI row.
    let available: Bool
    let canRevoke: Bool
    private let record: AtemSessionRequestRecord?

    init(sourceID: String, target: AtemSessionTarget, rule: AtemApprovalRule,
         host: String, provider: String, client: AtemSessionClient) {
        self.sourceID = sourceID
        self.target = target
        self.rule = rule
        self.host = host
        self.provider = provider
        self.client = client
        available = client.hasRule(rule, target: target)
        canRevoke = client.canRevoke(rule, target: target)
        record = client.revokeRecord(rule, target: target)
    }

    var id: String { [sourceID, target.account_id, target.atem_device_id, String(target.host_trust_gen),
                      target.session_id, target.process_gen, rule.rule_id].joined(separator: "\u{0}") }
    var status: String {
        guard available else { return "Reconnect and refresh to check this rule." }
        if let record {
            switch record.receipt?.state {
            case nil, .accepted, .executing: return "Revocation pending. Checking its receipt without resending."
            case .completed: return "Revoked. Waiting for the updated rules list."
            case .outcome_unknown: return "Revocation outcome unknown. Check the agent before retrying."
            case .rejected: return "Revocation rejected. Check the rule before retrying."
            }
        }
        return "Only this agent process; matches the exact command and working directory."
    }
}

struct ApprovalActivityEntry: Identifiable {
    let sourceID: String
    let activity: AtemApprovalActivity
    let host: String
    let provider: String
    var id: String { [sourceID, activity.target.session_id, activity.target.process_gen, activity.messageID].joined(separator: "\u{0}") }
}

/// Only the authenticated session registry populates this inbox. Push hints
/// can open it, but cannot create actionable cards or resolve a host request.
final class ApprovalInbox: ObservableObject {
    @Published private(set) var entries: [ApprovalInboxEntry] = []
    @Published private(set) var rules: [ApprovalRuleEntry] = []
    @Published private(set) var activities: [ApprovalActivityEntry] = []
    @Published var notificationHint: ApprovalPushHint?
    /// The card a chat was opened for.
    @Published var shown: String?
    let drafts = AskDrafts()
    var onNew: ((ApprovalInboxEntry) -> Void)?
    private var seen: [String] = []

    var pendingCount: Int { entries.filter { $0.available && $0.resolution == nil }.count }

    /// One agent process's requests still waiting for an answer, oldest first.
    func pending(sourceID: String, target: AtemSessionTarget) -> [ApprovalInboxEntry] {
        entries.filter { $0.sourceID == sourceID && $0.target == target && $0.available && $0.resolution == nil }
            .sorted { $0.request.created_at < $1.request.created_at }
    }

    /// The agents on one host that wait for an answer.
    func waitingAgents(sourceID: String) -> Set<String> {
        Set(entries.filter { $0.sourceID == sourceID && $0.available && $0.resolution == nil }.map(\.target.session_id))
    }

    func sync(sourceID: String, client: AtemSessionClient, host: String) {
        var next = entries
        for index in next.indices where next[index].sourceID == sourceID {
            next[index].available = false
            if let context = client.context, context.account == next[index].target.account_id,
               context.device == next[index].target.atem_device_id,
               client.welcome?.host_trust_gen == next[index].target.host_trust_gen {
                next[index].resolution = client.closedApprovals[next[index].request.approval_id] ?? next[index].resolution
            }
        }
        var newEntries: [ApprovalInboxEntry] = []
        if client.canReviewApprovals {
            for request in client.approvals.values.sorted(by: { $0.created_at < $1.created_at }) {
                guard let target = client.target(sessionId: request.session_id, process: request.process_gen) else { continue }
                let id = [target.account_id, target.atem_device_id, String(target.host_trust_gen), target.session_id,
                          target.process_gen, request.approval_id].joined(separator: "\u{0}")
                let entry = ApprovalInboxEntry(id: id, sourceID: sourceID, target: target, request: request,
                    host: host, provider: client.registry[request.session_id]?.provider ?? "Agent", client: client, available: true)
                if let index = next.firstIndex(where: { $0.id == id }) { next[index] = entry }
                else { next.insert(entry, at: 0) }
                if !seen.contains(id) { seen.append(id); newEntries.append(entry) }
            }
        }
        // Never evict a live pending request to make room for history. Each host has at most 64.
        entries = next.filter { $0.available && $0.resolution == nil }
            + Array(next.filter { !$0.available || $0.resolution != nil }.prefix(64))
        // A host that is away can still have the card.
        drafts.keep(only: Set(entries.filter { $0.resolution == nil }.map(\.id)))
        if seen.count > 1024 { seen.removeFirst(seen.count - 1024) }
        rules.removeAll { $0.sourceID == sourceID }
        activities.removeAll { $0.sourceID == sourceID }
        if client.canReviewApprovals {
            for (session, sessionRules) in client.approvalRules.sorted(by: { $0.key < $1.key }) {
                guard let descriptor = client.registry[session],
                      let target = client.target(sessionId: session, process: descriptor.process_gen) else { continue }
                rules += sessionRules.map { ApprovalRuleEntry(sourceID: sourceID, target: target, rule: $0,
                    host: host, provider: descriptor.provider, client: client) }
            }
            activities += client.approvalActivities.map { ApprovalActivityEntry(sourceID: sourceID, activity: $0,
                host: host, provider: client.registry[$0.target.session_id]?.provider ?? "Agent") }
            activities.sort { $0.activity.createdAt > $1.activity.createdAt }
            activities = Array(activities.prefix(128))
        }
        for entry in newEntries { onNew?(entry) }
    }

    @discardableResult
    func answer(_ entry: ApprovalInboxEntry, decision: AtemApprovalAnswer.Decision,
                rule: AtemApprovalRule? = nil, message: String? = nil, answers: [AtemAnswer]? = nil) -> String? {
        guard let current = entries.first(where: { $0.id == entry.id }), current.canAnswer,
              current.request == entry.request else { return nil }
        return current.client.answerApproval(current.request, decision: decision, ruleID: rule?.rule_id, message: message, answers: answers)
    }
}

struct ApprovalNotificationsView: View {
    @ObservedObject var notifications: ApprovalNotifications
    @ObservedObject var inbox: ApprovalInbox

    var body: some View {
        let requests = notifications.agentRequests?.waiting ?? [], hosts = requests.isEmpty ? [] : notifications.pairedHosts()
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge").font(.system(size: 26)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Approval Notifications").font(.title2.weight(.semibold))
                    Text("Review requests from your verified Atem hosts.").foregroundStyle(.secondary)
                }
                Spacer()
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("In-app alerts", isOn: Binding(get: { notifications.inAppEnabled }, set: { notifications.setInAppEnabled($0) }))
                    Text("Show an alert while Astation is running. No push provisioning is required.")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    Toggle("Offline APNs push", isOn: Binding(get: { notifications.pushEnabled }, set: { notifications.setPushEnabled($0) }))
                        .disabled(!notifications.supportsPush)
                    Text(notifications.pushStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(8)
            }
            HStack {
                Text("Requests").font(.headline)
                Spacer()
                Text("\(notifications.pendingCount) pending").foregroundStyle(.secondary)
            }
            if let hint = inbox.notificationHint,
               !inbox.entries.contains(where: { $0.target.atem_device_id == hint.atemDeviceID && $0.request.approval_id == hint.approvalID }) {
                Label("Reconnecting to check the notification. Its status has not been confirmed.", systemImage: "arrow.clockwise")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if requests.isEmpty && inbox.entries.isEmpty && inbox.rules.isEmpty && inbox.activities.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.bubble").font(.system(size: 28)).foregroundStyle(.secondary)
                            Text("No approval requests received").font(.headline)
                            Text("Connect a verified Atem with approval hooks enabled. Requests appear here even when no device holds control.")
                                .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        }.padding(32).frame(maxWidth: .infinity)
                    }
                    ForEach(requests) { request in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(request.title(hosts: hosts)).font(.headline)
                                Text(request.quote).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Review…") { notifications.openRequests(AgentRequests.page(request)) }.buttonStyle(.borderedProminent)
                        }
                        .padding(16).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                    }
                    ForEach(inbox.entries) { entry in
                        if entry.request.isAsk { AskRow(entry: entry, inbox: inbox, openChat: notifications.openChat) } else { ApprovalRequestCard(entry: entry, inbox: inbox) }
                    }
                    if !inbox.rules.isEmpty {
                        Text("Session Rules").font(.headline).padding(.top, 12)
                        ForEach(inbox.rules) { rule in ApprovalRuleCard(entry: rule) }
                    }
                    if !inbox.activities.isEmpty {
                        Text("Automatically Allowed").font(.headline).padding(.top, 12)
                        ForEach(inbox.activities) { entry in ApprovalActivityCard(entry: entry) }
                    }
                }
            }
            Text("Answering keeps the current operator's control. Notifications never approve a command automatically.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(minWidth: 560, minHeight: 520)
            .task { await notifications.agentRequests?.read() }
    }
}

struct ApprovalRequestCard: View {
    let entry: ApprovalInboxEntry
    @ObservedObject var inbox: ApprovalInbox
    /// In the asking agent's own chat: no host line or reason field, and the answers sit in one row.
    var inChat = false
    @State private var denial = ""

    /// A rule that lasts for the agent's process is "for This Agent"; any other is the agent's own to name.
    static func alwaysTitle(_ rules: [AtemApprovalRule]) -> String {
        rules.allSatisfy { $0.scope == "session" } ? "Always Allow for This Agent" : "Always Allow…"
    }

    var body: some View {
        let words = ToolWords(entry.request.tool, entry.request.summary)
        VStack(alignment: .leading, spacing: inChat ? 8 : 10) {
            HStack {
                Text(inChat ? entry.request.tool == "Bash" ? "Approve this command?" : "\(entry.provider.capitalized) asks to use \(words.name)"
                    : "\(entry.provider.capitalized) on \(entry.host)").font(.headline)
                Spacer()
                if !inChat { Text(words.name).font(.caption.monospaced()).foregroundStyle(.secondary) }
            }
            if inChat {
                if !words.detail.isEmpty {
                    Text(words.detail).font(.callout.monospaced()).textSelection(.enabled)
                }
            } else {
                Text(words.detail.isEmpty ? "Permission requested" : words.detail).textSelection(.enabled)
            }
            if !inChat || !entry.canAnswer { Text(entry.status).font(.caption).foregroundStyle(.secondary) }
            if entry.canAnswer {
                if inChat {
                    HStack {
                        allowOnce
                        always(Self.alwaysTitle(entry.request.always_rules))
                        deny
                        Spacer()
                    }
                } else {
                    TextField("Optional reason for denying", text: $denial)
                    HStack {
                        deny
                        Spacer()
                        always("Always Allow")
                        allowOnce
                    }
                }
            }
        }.padding(inChat ? 12 : 16).frame(maxWidth: .infinity, alignment: .leading)
            .background(inChat ? AnyShapeStyle(Color.orange.opacity(0.14)) : AnyShapeStyle(.quaternary.opacity(0.4)), in: RoundedRectangle(cornerRadius: 12))
            .background(ApprovalAttendanceView(entry: entry))
    }

    private var allowOnce: some View {
        Button("Allow Once") { _ = inbox.answer(entry, decision: .allowOnce) }.buttonStyle(.borderedProminent)
    }

    private var deny: some View {
        Button("Deny", role: .destructive) {
            _ = inbox.answer(entry, decision: .deny, message: denial.isEmpty ? nil : denial)
        }.disabled(!AtemApprovalRequest.text(denial, minimum: 0, maximum: AtemApprovalAnswer.mostMessageBytes, newlines: true, tabs: true))
    }

    /// One offered rule is a button; several are a menu. Either way the rule is confirmed before it is saved.
    @ViewBuilder private func always(_ title: String) -> some View {
        let rules = entry.request.always_rules
        if rules.count == 1, inChat {
            Button(title) { confirm(rules[0]) }
        } else if !rules.isEmpty {
            Menu(title) {
                ForEach(rules, id: \.rule_id) { rule in
                    Button("\(rule.label) - \(rule.scope)") { confirm(rule) }
                }
            }.fixedSize()
        }
    }

    private func confirm(_ rule: AtemApprovalRule) {
        let alert = NSAlert()
        alert.messageText = "Always allow this \(entry.provider.capitalized) rule?"
        let explanation = rule.scope == "session"
            ? "This answers the current request and allows the exact command in the same working directory for this agent process only. You can revoke it in Session Rules."
            : "This answers the current request and saves the exact rule offered by \(entry.provider.capitalized)."
        alert.informativeText = "\(rule.label)\nScope: \(rule.scope)\nHost: \(entry.host)\nSession: \(entry.target.session_id)\n\n\(explanation)"
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { _ = inbox.answer(entry, decision: .allowAlways, rule: rule) }
    }
}

private struct ApprovalRuleCard: View {
    let entry: ApprovalRuleEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("\(entry.provider.capitalized) on \(entry.host)", systemImage: "checkmark.shield").font(.headline)
                Spacer()
                Text("Session only").font(.caption).foregroundStyle(.secondary)
            }
            Text(entry.rule.label).textSelection(.enabled)
            Text(entry.target.session_id).font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack {
                Text(entry.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Revoke", role: .destructive) { confirmRevoke() }.disabled(!entry.canRevoke)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private func confirmRevoke() {
        let alert = NSAlert()
        alert.messageText = "Revoke this session rule?"
        alert.informativeText = "\(entry.rule.label)\nHost: \(entry.host)\nSession: \(entry.target.session_id)\n\nFuture matching commands will ask for approval. The current operator keeps control. Commands already consumed by the agent cannot be undone."
        alert.addButton(withTitle: "Revoke"); alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { _ = entry.client.revokeRule(entry.rule, target: entry.target) }
    }
}

private struct ApprovalActivityCard: View {
    let entry: ApprovalActivityEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Allowed by session rule", systemImage: "checkmark.shield.fill").foregroundStyle(.green)
                Spacer()
                Text(entry.activity.createdAt, style: .time).foregroundStyle(.secondary)
            }.font(.caption)
            Text("\(entry.provider.capitalized) on \(entry.host)").font(.headline)
            Text(entry.activity.part.summary ?? "").textSelection(.enabled)
            Text("\(entry.activity.target.session_id) / \(entry.activity.part.rule_id ?? "")")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            if let note = entry.activity.part.note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}

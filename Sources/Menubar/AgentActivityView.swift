import AstationRemote
import SwiftUI

/// The Chat tab of an agent's page.
struct AgentChatView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    let target: AtemSessionTarget
    @State private var historyPageID: String?
    @State private var historyBefore: String?
    @State private var historyNext: String?

    private var client: AtemSessionClient? { hub.sessionClient(for: clientID, at: target) }

    var body: some View {
        let _ = hub.hostWorkRevision
        let client = self.client
        let snapshot = client?.activitySnapshot(target)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 9) {
                if let client {
                    chat(client, snapshot)
                } else {
                    Text("This agent's connection is no longer available. Go back and open the agent again.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 4)
        }
        .task(id: client?.welcome?.attachment_gen) {
            _ = client?.readChat(target)
        }
        .onChange(of: snapshot?.chat_id) { _, _ in
            historyPageID = nil; historyBefore = nil; historyNext = nil
        }
    }

    @ViewBuilder
    private func chat(_ client: AtemSessionClient, _ snapshot: AtemSessionChat.Snapshot?) -> some View {
        let history = historyPageID.flatMap { client.chatPage(target, pageID: $0) }
        if let snapshot {
            if let detail = snapshot.status?.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            historyNotice(snapshot)
            if !snapshot.loaded && !snapshot.closed {
                ProgressView("Loading messages...")
            }
            if snapshot.loaded, client.features.contains("chat.history"),
               let first = snapshot.messages.first?.messageId, !snapshot.locally_truncated,
               snapshot.messages.count < 500,
               history?.page?.end != true,
               !(historyPageID == nil && snapshot.page?.selector == "newest" && snapshot.page?.end == true) {
                Button(history?.error == nil ? "Load Earlier Messages" : "Retry Earlier Messages") {
                    if history?.error == nil {
                        historyNext = history?.page?.next
                        historyBefore = historyNext == nil ? first : nil
                    }
                    historyPageID = client.chatHistory(target, before: historyBefore, next: historyNext)
                }.disabled(history?.pending == true || snapshot.closed)
            }
            if history?.pending == true { ProgressView().controlSize(.small) }
            if let error = history?.error {
                Text("Earlier messages are unavailable: \(error.replacingOccurrences(of: "_", with: " ")).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(snapshot.messages, id: \.messageId) { message in
                AgentActivityMessageView(message: message).equatable()
            }
            if snapshot.loaded && snapshot.messages.isEmpty {
                Text("No messages yet.").foregroundStyle(.secondary)
            }
            if let error = snapshot.error {
                Text("Chat: \(error.replacingOccurrences(of: "_", with: " ")).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("Chat isn't available for this agent. Use its terminal.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func historyNotice(_ snapshot: AtemSessionChat.Snapshot) -> some View {
        if snapshot.truncated {
            Text("Atem no longer retains some earlier activity.").font(.caption).foregroundStyle(.secondary)
        }
        if !snapshot.holes.isEmpty || snapshot.holes_more {
            Text("Atem reports gaps in this history. The available activity is shown.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if snapshot.locally_truncated {
            Text("This view has reached its history limit. The most recent retained activity is shown.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !snapshot.unavailable.isEmpty {
            Text("Not captured by this agent: " + snapshot.unavailable.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension AstationHubManager {
    /// The host's session client while it still lists this process of the agent.
    func sessionClient(for clientID: String, at target: AtemSessionTarget) -> AtemSessionClient? {
        guard let client = sessionClient(for: clientID, atemId: target.atem_device_id),
              client.target(sessionId: target.session_id, process: target.process_gen) == target else { return nil }
        return client
    }
}

private extension AgentChatWire {
    /// A task Atem framed for the agent shows the sender's words, not the framing.
    var framed: FramedTask? {
        guard role == "user", let parts, !parts.isEmpty, parts.allSatisfy({ $0.kind == "text" }) else { return nil }
        return FramedTask.parse(parts.compactMap(\.markdown).joined())
    }
}

private struct AgentActivityMessageView: View, Equatable {
    let message: AgentChatWire

    private func markdownText(_ markdown: String) -> Text {
        Text((try? AttributedString(markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown))
    }

    var body: some View {
        let framed = message.framed, own = message.role == "user"
        VStack(alignment: own ? .trailing : .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                if let framed {
                    Label("Task", systemImage: "checklist").font(.caption.weight(.semibold)).help("Task " + framed.taskID)
                    markdownText(framed.prompt)
                }
                ForEach(framed == nil ? message.parts ?? [] : [], id: \.id) { part in
                    if part.kind == "text", let markdown = part.markdown { markdownText(markdown) } else { tool(part) }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .foregroundStyle(own ? Color.white : Color.primary)
            .background(Color(own ? WindowLook.chosenItem : WindowLook.card), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(own ? .clear : Color(WindowLook.line)))
            if own, let date = message.createdAt?.date {
                Text(ActivityListView.when(date)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(own ? .leading : .trailing, 90)
        .frame(maxWidth: .infinity, alignment: own ? .trailing : .leading)
    }

    private func tool(_ part: AgentChatPart) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(part.name ?? part.tool ?? "Approval", systemImage: part.kind == "approval" ? "checkmark.shield" : "wrench.and.screwdriver")
                .font(.callout.weight(.medium))
            if let summary = part.summary { Text(summary).font(.callout.monospaced()) }
            if let state = part.state {
                Text(state.replacingOccurrences(of: "_", with: " ").capitalized)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let note = part.note { Text(note).font(.caption) }
            if let reason = part.reason {
                Text(reason.replacingOccurrences(of: "_", with: " ")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The Tasks tab: what the host lists for this agent, with the decisions that apply. A listed task has no text;
/// its words are the chat's once it has them, and before that what this Mac sent.
struct AgentTasksView: View {
    static let none = "No tasks yet. A task keeps going after you close this window."

    @ObservedObject var hub: AstationHubManager
    @ObservedObject var activity: ActivityModel
    let clientID: String
    /// The agent's process, once its host lists it.
    let target: AtemSessionTarget?
    let tasks: [ActivityEntry]

    private var client: AtemSessionClient? { target.flatMap { hub.sessionClient(for: clientID, at: $0) } }

    var body: some View {
        let words = Dictionary(target.flatMap { client?.activitySnapshot($0) }?.messages.compactMap(\.framed).map { ($0.taskID, $0.prompt) } ?? [],
            uniquingKeysWith: { first, _ in first })
        ScrollView {
            VStack(spacing: 0) {
                if tasks.isEmpty { Text(Self.none).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(12) }
                ForEach(tasks, id: \.row) { task in
                    if task.row != tasks.first?.row { Divider() }
                    row(task, words: words[task.id] ?? activity.words[task.id])
                }
            }
            .card()
            .padding(.horizontal, 22).padding(.vertical, 4)
        }
        .task(id: client?.welcome?.attachment_gen) { if let target { _ = client?.readChat(target) } }
    }

    private func row(_ task: ActivityEntry, words: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("From \(hub.activityName(task.from))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(ActivityListView.when(task.createdAt)).font(.caption).foregroundStyle(.tertiary).fixedSize()
                Spacer(minLength: 8)
                ActivityActions(model: activity, entry: task)
            }
            if let words { Text(words).lineLimit(3).help(words) }
            if let current = task.current { MessageStatusBar(steps: task.steps, current: current, tone: task.tone) }
            (Text(task.status.label).fontWeight(.semibold) + Text(task.shownReason(name: hub.activityName).map { " · " + $0 } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
                .help("Task " + task.id)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

import AstationRemote
import SwiftUI

/// The Chat tab of an agent's page.
struct AgentChatView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    let target: AtemSessionTarget

    var body: some View {
        AgentChatTimeline(client: hub.sessionClient(for: clientID, at: target), target: target)
    }
}

struct AgentChatTimeline: View {
    let client: AtemSessionClient?
    let target: AtemSessionTarget
    /// SwiftUI draws this again only when one of its values differs, and the client stays the same object.
    private let changes: UInt64
    @State private var historyPageID: String?

    init(client: AtemSessionClient?, target: AtemSessionTarget) {
        (self.client, self.target, changes) = (client, target, client?.changes ?? 0)
    }

    var body: some View {
        let snapshot = client?.activitySnapshot(target), messages = snapshot.map(shown) ?? []
        ScrollView {
            // A lazy list guesses the heights it hasn't drawn, and once it is resized it can show no message at all.
            VStack(alignment: .leading, spacing: 9) {
                if let client {
                    chat(client, snapshot, messages)
                } else {
                    Text("This agent's connection is no longer available. Go back and open the agent again.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 4)
            .background(PlaceKeeper(first: messages.first?.rowID))
        }
        // A chat opens at its newest message and follows new ones from there.
        .defaultScrollAnchor(.bottom)
        .modifier(NoScrollEdge())
        .task(id: client?.welcome?.attachment_gen) {
            _ = client?.readChat(target)
        }
        .onChange(of: snapshot?.chat_id) { _, _ in historyPageID = nil }
    }

    /// The first page shows as a whole, not message by message.
    private func shown(_ snapshot: AtemSessionChat.Snapshot) -> [AgentChatWire] {
        snapshot.loaded || snapshot.closed ? snapshot.messages.filter(\.isShown) : []
    }

    @ViewBuilder
    private func chat(_ client: AtemSessionClient, _ snapshot: AtemSessionChat.Snapshot?, _ messages: [AgentChatWire]) -> some View {
        let history = historyPageID.flatMap { client.chatPage(target, pageID: $0) }
        if let snapshot {
            historyNotice(snapshot)
            if !snapshot.loaded && !snapshot.closed {
                ProgressView("Loading messages...")
            }
            if snapshot.loaded, !snapshot.closed, client.features.contains("chat.history"),
               let first = snapshot.messages.first?.messageId, !snapshot.locally_truncated,
               snapshot.messages.count < 500,
               history?.page?.end != true,
               !(historyPageID == nil && snapshot.page?.selector == "newest" && snapshot.page?.end == true) {
                // Lazy, so it asks only once the reader is near.
                LazyVStack {
                    if history?.error == nil {
                        ProgressView().controlSize(.small)
                            .task(id: history?.pending) {
                                // First a moment for the reader's place to come back: then this row may be out of sight again.
                                while (try? await Task.sleep(for: .milliseconds(100))) != nil, !loadOlder(client, before: first) {}
                            }
                    } else {
                        HStack(spacing: 8) {
                            Text("Couldn't load older messages.").font(.caption).foregroundStyle(.secondary)
                            Button("Retry") { _ = loadOlder(client, before: first) }.controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .id("older than " + first)
            }
            ForEach(messages, id: \.rowID) { message in
                AgentActivityMessageView(message: message).equatable()
            }
            if snapshot.loaded && snapshot.messages.isEmpty {
                Text("No messages yet.").foregroundStyle(.secondary)
            }
            if let detail = snapshot.status?.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if let error = snapshot.error {
                Text("Chat: \(error.replacingOccurrences(of: "_", with: " ")).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if client.hasChat(target) {
            ProgressView("Loading messages...")
        } else {
            Text("Chat isn't available for this agent. Use its terminal.")
                .foregroundStyle(.secondary)
        }
    }

    /// False when it has to be asked again.
    private func loadOlder(_ client: AtemSessionClient, before first: String) -> Bool {
        let last = historyPageID.flatMap { client.chatPage(target, pageID: $0) }
        guard last?.pending != true else { return true }
        let next = last?.page?.next
        guard let page = client.chatHistory(target, before: next == nil ? first : nil, next: next, replacing: historyPageID) else { return false }
        historyPageID = page
        return true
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

/// macOS 26 draws an edge across the space above a short chat.
private struct NoScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
    }
}

/// Keeps what one reads in place when older messages load above it, and the newest message in sight when the message
/// box grows. SwiftUI's own scroll position does so only while nobody scrolls, and can pull the reader back later.
private struct PlaceKeeper: NSViewRepresentable {
    /// The oldest message shown.
    let first: String?

    func makeNSView(context: Context) -> Keeper { Keeper() }

    func updateNSView(_ view: Keeper, context: Context) {
        if view.first != nil, view.first != first { view.hold() }
        view.first = first
    }

    final class Keeper: NSView {
        var first: String?
        private var fromEnd: CGFloat?
        private var height: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            height = clip.bounds.height
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
        }

        @objc private func resized() {
            guard let scroll = enclosingScrollView, let content = scroll.documentView else { return }
            let clip = scroll.contentView, before = height
            height = clip.bounds.height
            guard content.frame.height > height, abs(content.frame.height - clip.bounds.minY - before) < 2 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: content.frame.height - height))
            scroll.reflectScrolledClipView(clip)
        }

        /// The new rows aren't laid out yet.
        func hold() {
            guard let scroll = enclosingScrollView, let content = scroll.documentView else { return }
            fromEnd = content.frame.height - scroll.contentView.bounds.minY
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            guard let fromEnd, let scroll = enclosingScrollView, let content = scroll.documentView else { return }
            self.fromEnd = nil
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: content.frame.height - fromEnd))
            scroll.reflectScrolledClipView(scroll.contentView)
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

extension AgentChatWire {
    /// A task Atem framed for the agent shows the sender's words, not the framing.
    fileprivate var framed: FramedTask? {
        guard role == "user", let parts, !parts.isEmpty, parts.allSatisfy({ $0.kind == "text" }) else { return nil }
        return FramedTask.parse(parts.compactMap(\.markdown).joined())
    }

    /// The parts somebody sent, and a line for each note Claude Code put among them.
    var shown: (parts: [AgentChatPart], notes: [PromptNote]) {
        guard role == "user" else { return (parts ?? [], []) }
        var notes: [PromptNote] = []
        let parts = (parts ?? []).compactMap { part -> AgentChatPart? in
            guard part.kind == "text", let markdown = part.markdown else { return part }
            let split = PromptNote.split(markdown)
            notes += split.notes
            var part = part
            part.markdown = split.words
            return split.words.isEmpty ? nil : part
        }
        return (parts, notes)
    }

    fileprivate var rowID: String { messageId ?? "" }

    fileprivate var isShown: Bool {
        let shown = shown
        return role != "user" || !shown.parts.isEmpty || !shown.notes.isEmpty
    }
}

enum ChatText {
    private static let links = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Web addresses are links even inside code. Only addresses written in full count: README.md isn't one.
    static func styled(_ markdown: String) -> AttributedString {
        var text = (try? AttributedString(markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown)
        let plain = String(text.characters)
        for match in links.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let found = Range(match.range, in: plain), plain[found].lowercased().hasPrefix("http"),
                  let range = Range(found, in: text), text[range].runs.allSatisfy({ $0.link == nil }) else { continue }
            text[range].link = url
        }
        for run in text.runs where run.link != nil { text[run.range].underlineStyle = .single }
        return text
    }

    /// An agent's link opens a web page and nothing else on this Mac.
    static func opens(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false }
}

private struct AgentActivityMessageView: View, Equatable {
    let message: AgentChatWire

    var body: some View {
        let framed = message.framed, own = message.role == "user"
        let (parts, notes) = framed == nil ? message.shown : ([], [])
        VStack(spacing: 9) {
            ForEach(Array(notes.enumerated()), id: \.offset) { note($0.element) }
            if framed != nil || !parts.isEmpty { bubble(framed, parts, own: own) }
        }
    }

    private func bubble(_ framed: FramedTask?, _ parts: [AgentChatPart], own: Bool) -> some View {
        VStack(alignment: own ? .trailing : .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                if let framed {
                    Label("Task", systemImage: "checklist").font(.caption.weight(.semibold)).help("Task " + framed.taskID)
                    Text(ChatText.styled(framed.prompt))
                }
                ForEach(parts, id: \.id) { part in
                    if part.kind == "text", let markdown = part.markdown { Text(ChatText.styled(markdown)) } else { tool(part) }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .foregroundStyle(own ? Color.white : Color.primary)
            .tint(own ? .white : nil)
            .environment(\.openURL, OpenURLAction { ChatText.opens($0) ? .systemAction : .discarded })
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

    private func note(_ note: PromptNote) -> some View {
        let (symbol, label) = switch note.outcome {
        case .done: ("checkmark", "Completed")
        case .failed: ("xmark", "Failed")
        case .news: ("bell", "Update")
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).accessibilityLabel(label)
            Text(note.summary + (message.createdAt?.date.map { " · " + ActivityListView.when($0) } ?? ""))
                .lineLimit(3).help(note.summary).textSelection(.enabled)
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 60)
        .frame(maxWidth: .infinity)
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

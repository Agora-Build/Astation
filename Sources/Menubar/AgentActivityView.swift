import AstationRemote
import SwiftUI

/// The Chat tab of an agent's page.
struct AgentChatView: View {
    @ObservedObject var hub: AstationHubManager
    let clientID: String
    let target: AtemSessionTarget
    let help: ChatHelp
    /// The explanation stands beside it.
    let narrow: Bool
    let files: ChatFileBox
    let canvas: OpenCanvas
    let place: ChatPlace
    let host: String
    let recall: ChatRecall
    let openTerminal: () -> Void

    var body: some View {
        AgentChatTimeline(client: hub.sessionClient(for: clientID, at: target), target: target, help: help, narrow: narrow, files: files, canvas: canvas,
            place: place, host: host, recall: recall, openTerminal: openTerminal)
    }
}

struct AgentChatTimeline: View {
    let client: AtemSessionClient?
    let target: AtemSessionTarget
    /// SwiftUI draws this again only when one of its values differs, and the client stays the same object.
    private let changes: UInt64
    private let narrow: Bool
    /// What waits here for the host, and the host's name.
    private let files: ChatFileBox?
    private let canvas: OpenCanvas?
    private let host: String
    private let recall: ChatRecall?
    private let openTerminal: () -> Void
    @ObservedObject private var help: ChatHelp
    @ObservedObject private var reader: MessageReader
    @ObservedObject private var place: ChatPlace
    @State private var spots = ChatSpots()

    init(client: AtemSessionClient?, target: AtemSessionTarget, help: ChatHelp, narrow: Bool = false, files: ChatFileBox? = nil,
         canvas: OpenCanvas? = nil, place: ChatPlace = ChatPlace(), host: String = "the host", recall: ChatRecall? = nil, openTerminal: @escaping () -> Void = {}) {
        (self.client, self.target, changes, self.narrow, self.files, self.host) = (client, target, client?.changes ?? 0, narrow, files, host)
        (self.canvas, self.place) = (canvas, place)
        (self.recall, self.openTerminal) = (recall, openTerminal)
        (self.help, reader) = (help, help.reader)
    }

    var body: some View {
        let snapshot = client?.activitySnapshot(target)
        let messages = place.follow(snapshot.map(shown) ?? [], isLoaded: snapshot?.loaded == true || snapshot?.closed == true)
        let _ = connect(spots)
        ScrollView {
            // A lazy list guesses the heights it hasn't drawn, and once it is resized it can show no message at all.
            VStack(alignment: .leading, spacing: 9) {
                if let client, let snapshot {
                    historyNotice(snapshot)
                    if !snapshot.loaded && !snapshot.closed && messages.isEmpty {
                        ProgressView("Loading messages...")
                    }
                    OlderMessages(client: client, target: target, snapshot: snapshot)
                }
                rows(messages)
                end(snapshot, messages)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 4)
            .background(PlaceKeeper(first: messages.first?.rowID, place: place))
            .overlay(ChatMenuArea(spots: spots, narrow: narrow, explained: help.explanation?.message.id))
            .coordinateSpace(.named(ChatMenuArea.space))
        }
        .environment(\.chatCanvas, canvas)
        .environment(\.chatFiles, files)
        // A chat opens at its newest message and follows new ones from there.
        .defaultScrollAnchor(.bottom)
        .modifier(NoScrollEdge())
        .overlay(alignment: .bottom) { NewMessagesButton(news: place.news, goToNewest: place.goToNewest) }
        .onDisappear(perform: place.leave)
        .task(id: client?.welcome?.attachment_gen) {
            _ = client?.readChat(target)
        }
        .onChange(of: changes, initial: true) { recall?.read(messages, of: target, working: Self.writing(client, target)) }
    }

    /// The first page shows as a whole, not message by message.
    private func shown(_ snapshot: AtemSessionChat.Snapshot) -> [AgentChatWire] {
        snapshot.loaded || snapshot.closed ? snapshot.messages.compactMap(withoutOpenCards).filter(\.isShown) : []
    }

    /// An open question or plan has its card over the message box, and stands here once it is answered.
    private func withoutOpenCards(_ message: AgentChatWire) -> AgentChatWire? {
        func isOpen(_ part: AgentChatPart) -> Bool {
            guard part.state == "pending", part.questions != nil || part.plan != nil, let client, let id = part.approval_id else { return false }
            return client.approvals[id] != nil || client.closedApprovals[id] != nil
        }
        guard let parts = message.parts, parts.contains(where: isOpen) else { return message }
        var message = message
        message.parts = parts.filter { !isOpen($0) }
        return message.parts?.isEmpty == true ? nil : message
    }

    @ViewBuilder
    private func waiting(_ shown: Set<String>?, _ snapshot: AtemSessionChat.Snapshot? = nil) -> some View {
        if let files {
            WaitingMessages(files, client: client, target: target, host: host, narrow: narrow, shown: shown, snapshot: snapshot, openTerminal: openTerminal)
        }
    }

    /// The agent still writes its newest message.
    private static func writing(_ client: AtemSessionClient?, _ target: AtemSessionTarget) -> Bool {
        client?.registry[target.session_id]?.activity == "working"
    }

    /// What stands under each message.
    private func feet(_ messages: [AgentChatWire]) -> [MessageFoot] {
        let writing = Self.writing(client, target)
        return messages.indices.map { index in
            let message = messages[index], unfinished = writing && index == messages.count - 1
            if message.messageId != nil, message.messageId == reader.message {
                return .reader(paused: reader.paused, speed: reader.speedName)
            }
            guard message.hasButtons(before: index + 1 < messages.count ? messages[index + 1] : nil, writing: unfinished) else { return .empty }
            return .actions(ai: unfinished ? .none : help.drafting == nil ? .offered
                : help.drafting == message.messageId ? .drafting : .busy)
        }
    }

    /// The spots live as long as this view, so what they hold must not hold it.
    private func connect(_ spots: ChatSpots) {
        spots.reader = reader
        spots.offers = { [client, target] spot in
            guard let messages = client?.activitySnapshot(target)?.messages,
                  let index = messages.lastIndex(where: { $0.messageId == spot.message }) else { return nil }
            let done = index < messages.count - 1 || !Self.writing(client, target)
            return (done && messages[index].words(at: spot).fromAgent, done)
        }
        spots.perform = { [client, target, help, weak spots] action, spot, words in
            guard let messages = client?.activitySnapshot(target)?.messages,
                  let message = messages.last(where: { $0.messageId == spot.message })?.words(at: spot) else { return }
            var before: [RemoteAIAsk.Said] {
                ChatHelp.before(spot.message, in: messages.map { ChatWords(id: $0.messageId ?? "", text: $0.written, fromAgent: $0.role != "user") })
            }
            switch action {
            case .copyMessage: ChatMenuView.copy(message.text)
            case .share: spots?.view?.share(words ?? message.text)
            case .listen: help.reader.read(words ?? message.text, of: spot.message)
            case .reply: help.reply(to: message, before: before)
            case .explain: help.explain(message, words: words, before: before)
            case .openLink, .copyLink, .copy, .lookUp: break
            }
        }
    }

    private func rows(_ messages: [AgentChatWire]) -> some View {
        let newest = messages.last?.messageId, writing = Self.writing(client, target)
        return ForEach(Array(zip(messages, feet(messages))), id: \.0.rowID) { message, foot in
            AgentActivityMessageView(message: message, foot: foot, isUnfinished: writing && message.messageId == newest, narrow: narrow, host: host,
                agent: client?.registry[target.session_id].map { AgentAuthText.provider($0.provider) } ?? "the agent",
                discussed: files?.sender.isDiscussed(request: message.requestId) == true, canvas: canvas, spots: spots).equatable()
        }
    }

    @ViewBuilder
    private func end(_ snapshot: AtemSessionChat.Snapshot?, _ messages: [AgentChatWire]) -> some View {
        if let snapshot {
            // The first page shows as a whole, and may have one of these.
            if snapshot.loaded || snapshot.closed {
                waiting(snapshot.loaded && snapshot.messages.isEmpty ? nil : Set(messages.compactMap(\.requestId)), snapshot)
                if !snapshot.closed, Self.writing(client, target) { AgentWorkingLine() }
            }
            if let detail = snapshot.status?.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if let error = snapshot.error {
                Text("Chat: \(error.replacingOccurrences(of: "_", with: " ")).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if client?.hasChat(target) == true, messages.isEmpty {
            ProgressView("Loading messages...")
        } else if !messages.isEmpty {
            // Its host is away, and the page says so.
            waiting(Set(messages.compactMap(\.requestId)))
        } else {
            Text(client == nil ? "This agent's connection is no longer available. Go back and open the agent again."
                : "Chat isn't available for this agent. Use its Screen tab.")
                .foregroundStyle(.secondary)
            waiting([])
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

/// Loads older messages from the agent's host, page by page, while it is in sight. The chat has it at its top, a list
/// of the chat's messages at its end.
struct OlderMessages: View {
    private let client: AtemSessionClient
    private let target: AtemSessionTarget
    private let snapshot: AtemSessionChat.Snapshot
    /// A page that fails changes nothing else here.
    private let changes: UInt64
    @State private var pageID: String?

    init(client: AtemSessionClient, target: AtemSessionTarget, snapshot: AtemSessionChat.Snapshot) {
        (self.client, self.target, self.snapshot, changes) = (client, target, snapshot, client.changes)
    }

    var body: some View {
        let history = pageID.flatMap { client.chatPage(target, pageID: $0) }
        if snapshot.loaded, !snapshot.closed, client.features.contains("chat.history"),
           let first = snapshot.messages.first?.messageId, !snapshot.locally_truncated,
           snapshot.messages.count < 500,
           history?.page?.end != true,
           !(history == nil && ["newest", "before"].contains(snapshot.page?.selector ?? "") && snapshot.page?.end == true) {
            // Lazy, so it asks only once the reader is near.
            LazyVStack {
                if history?.error == nil {
                    ProgressView().controlSize(.small)
                        .task(id: history?.pending) {
                            // First a moment for the reader's place to come back: then this row may be out of sight again.
                            while (try? await Task.sleep(for: .milliseconds(100))) != nil, !load(before: first) {}
                        }
                } else {
                    HStack(spacing: 8) {
                        Text("Couldn't load older messages.").font(.caption).foregroundStyle(.secondary)
                        Button("Retry") { _ = load(before: first) }.controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .id("older than " + first)
        }
    }

    /// False when it has to be asked again.
    private func load(before first: String) -> Bool {
        let last = pageID.flatMap { client.chatPage(target, pageID: $0) }
        guard last?.pending != true else { return true }
        let next = last?.page?.next
        guard let page = client.chatHistory(target, before: next == nil ? first : nil, next: next, replacing: pageID) else { return false }
        pageID = page
        return true
    }
}

/// macOS 26 draws an edge across the space above a short chat.
struct NoScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
    }
}

/// Keeps what one reads in place when older messages load above it, and the newest message in sight when the message
/// box grows. SwiftUI's own scroll position does so only while nobody scrolls, and can pull the reader back later.
struct PlaceKeeper: NSViewRepresentable {
    /// The oldest message shown, or round of a discussion.
    let first: String?
    var place: ChatPlace?

    func makeNSView(context: Context) -> Keeper { Keeper() }

    func updateNSView(_ view: Keeper, context: Context) {
        if view.first != nil, view.first != first { view.hold() }
        (view.first, view.place) = (first, place)
        place?.toEnd = { [weak view] in view?.goToEnd($0) ?? $0() }
    }

    final class Keeper: NSView {
        var first: String?
        weak var place: ChatPlace?
        private var fromEnd: CGFloat?
        private var height: CGFloat = 0
        private var isLooking = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            height = clip.bounds.height
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: clip)
        }

        /// SwiftUI may still be at work on what the chat shows.
        @objc private func moved() {
            guard place != nil, !isLooking else { return }
            isLooking = true
            DispatchQueue.main.async { [weak self] in
                self?.isLooking = false
                guard let self, let scroll = enclosingScrollView, let content = scroll.documentView else { return }
                place?.stands(content.frame.height - scroll.contentView.bounds.maxY)
            }
        }

        /// From far up, it shows only the last stretch of the way. With less motion it is there at once, and only then
        /// waits as long, for a second click on the button.
        func goToEnd(_ done: @escaping () -> Void) {
            Task { @MainActor [weak self] in
                defer { done() }
                guard let self, let scroll = enclosingScrollView, let content = scroll.documentView else { return }
                window?.layoutIfNeeded()
                let clip = scroll.contentView
                let isCalm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                var left = isCalm ? clip.bounds.height : min(content.frame.height - clip.bounds.maxY, clip.bounds.height)
                while true {
                    left = left < 1 ? 0 : left * 0.75
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, content.frame.height - clip.bounds.height - (isCalm ? 0 : left))))
                    scroll.reflectScrolledClipView(clip)
                    guard left > 0, (try? await Task.sleep(for: .milliseconds(16))) != nil else { return }
                }
            }
        }

        @objc private func resized() {
            guard let scroll = enclosingScrollView, let content = scroll.documentView else { return }
            let clip = scroll.contentView, before = height
            height = clip.bounds.height
            // Messages that all fitted end above the lower edge.
            guard content.frame.height > height, content.frame.height - clip.bounds.minY - before < 2 else { return }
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
            moved()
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
    /// Buttons stand under an agent's answer. As on the phones, a step on the way to it needs none.
    /// `writing`: the agent isn't done with this message.
    func hasButtons(before next: AgentChatWire?, writing: Bool) -> Bool {
        guard role == "assistant", hasText else { return false }
        let next = next?.role == role ? next : nil
        return parts?.contains { $0.kind != "text" } == true ? next == nil && !writing : next?.hasText != false
    }

    var hasText: Bool {
        parts?.contains { $0.kind == "text" && $0.markdown?.contains { !$0.isWhitespace } == true } == true
    }

    /// What a menu opened there is about. A tool's row or a note is nobody's message to answer.
    fileprivate func words(at spot: ChatSpot) -> ChatWords {
        if let note = spot.note {
            let notes = shown.notes
            return ChatWords(id: spot.message, text: notes.indices.contains(note) ? notes[note].summary : "", fromAgent: false)
        }
        if let ran {
            return ChatWords(id: spot.message, text: [ran.command, ran.output?.text ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"), fromAgent: false)
        }
        let written = written
        guard written.isEmpty else { return ChatWords(id: spot.message, text: written, fromAgent: role != "user") }
        if let files, !files.isEmpty { return ChatWords(id: spot.message, text: files.withoutCanvasList(\.name).map(\.name).joined(separator: "\n"), fromAgent: false) }
        let tools = shown.parts.map {
            AskOutcome($0, agent: "")?.text ?? [$0.toolWords.name, $0.toolWords.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return ChatWords(id: spot.message, text: tools.joined(separator: "\n"), fromAgent: false)
    }

    fileprivate var rowID: String { messageId ?? "" }

    fileprivate var isShown: Bool {
        let shown = shown
        return role != "user" || ran != nil || !shown.parts.isEmpty || !shown.notes.isEmpty || files?.isEmpty == false
    }
}

enum ChatText {
    private static let links = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Web addresses are links even inside code. Only addresses written in full count: README.md isn't one.
    static func styled(_ markdown: String) -> AttributedString {
        linked((try? AttributedString(markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown))
    }

    static func linked(_ text: AttributedString) -> AttributedString {
        var text = text
        let plain = String(text.characters)
        for match in links.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let found = Range(match.range, in: plain), plain[found].lowercased().hasPrefix("http"),
                  let range = Range(found, in: text), text[range].runs.allSatisfy({ $0.link == nil }) else { continue }
            text[range].link = url
        }
        for run in text.runs where run.link != nil { text[run.range].underlineStyle = .single }
        return text
    }

    /// A plan has headings, lists and code blocks, which a message's text shows with their signs.
    static func plan(_ markdown: String) -> AttributedString {
        var lines: [AttributedString] = [], words: [Substring] = [], isCode = false, afterTitle = false
        func finish() {
            guard !words.isEmpty else { return }
            lines.append(styled(words.joined(separator: "\n").replacingOccurrences(of: "(?m)^( *)[-*+] ", with: "$1•  ", options: .regularExpression)))
            words = []
        }
        // A tab far to the right would break its line.
        for line in markdown.replacingOccurrences(of: "\t", with: "    ").split(separator: "\n", omittingEmptySubsequences: false) {
            let start = line.drop { $0 == " " }
            if start.hasPrefix("```") {
                finish()
                isCode.toggle()
            } else if isCode {
                var code = AttributedString(line)
                code.inlinePresentationIntent = .code
                lines.append(code)
            } else if let signs = start.range(of: "^#{1,6} +", options: .regularExpression) {
                finish()
                var title = styled(String(start[signs.upperBound...]))
                title.font = .body.weight(.semibold)
                lines.append(title)
                afterTitle = true
                continue
            } else if !afterTitle || !start.isEmpty { words.append(line) }
            afterTitle = false
        }
        finish()
        return lines.enumerated().reduce(into: AttributedString()) { $0 += AttributedString($1.offset == 0 ? "" : "\n") + $1.element }
    }

    /// An agent's link opens a web page and nothing else on this Mac.
    static func opens(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false }
}

extension View {
    /// The coloured field of a message.
    func bubble(own: Bool) -> some View {
        padding(.horizontal, 11).padding(.vertical, 7)
            .foregroundStyle(own ? Color.white : Color.primary)
            .tint(own ? .white : nil)
            .environment(\.openURL, OpenURLAction { ChatText.opens($0) ? .systemAction : .discarded })
            .background(Color(own ? WindowLook.chosenItem : WindowLook.card), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(own ? .clear : Color(WindowLook.line)))
    }
}

private struct AgentActivityMessageView: View, Equatable {
    let message: AgentChatWire
    let foot: MessageFoot
    /// The agent works on it or on what follows it.
    let isUnfinished: Bool
    let narrow: Bool
    let host: String
    let agent: String
    let discussed: Bool
    let canvas: OpenCanvas?
    let spots: ChatSpots

    static func == (a: Self, b: Self) -> Bool {
        a.message == b.message && a.foot == b.foot && a.isUnfinished == b.isUnfinished && a.narrow == b.narrow && a.host == b.host && a.agent == b.agent
            && a.discussed == b.discussed
    }

    var body: some View {
        if let ran = message.ran {
            TerminalCard(command: ran.command, output: ran.output, isRunning: isUnfinished && ran.output == nil)
                .spot(ChatSpot(message: message.rowID), in: spots)
                .padding(.trailing, narrow ? 40 : 90)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if message.command == true { command } else { content }
    }

    /// A command of the agent's own is no message to it.
    private var command: some View {
        (Text("You sent ") + Text(message.written).font(.callout.monospaced()).foregroundColor(.primary)
            + Text(" to " + agent + (message.createdAt?.date.map { " · " + ActivityListView.when($0) } ?? "")))
            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .lineLimit(3).help(message.written).textSelection(.enabled)
            .spot(ChatSpot(message: message.rowID), in: spots)
            .padding(.horizontal, 60)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        let framed = message.framed, own = message.role == "user"
        let (parts, notes) = framed == nil ? message.shown : ([], []), files = (message.files ?? []).withoutCanvasList(\.name).map { ChatFileItem($0) }
        VStack(spacing: 9) {
            ForEach(Array(notes.enumerated()), id: \.offset) { index, item in
                note(item).spot(ChatSpot(message: message.rowID, note: index), in: spots)
            }
            let outcomes = parts.compactMap { AskOutcome($0, agent: agent) }
            ForEach(Array(outcomes.enumerated()), id: \.offset) { AskOutcomeView(outcome: $1).spot(ChatSpot(message: message.rowID), in: spots) }
            let parts = outcomes.isEmpty ? parts : parts.filter { AskOutcome($0, agent: "") == nil }
            if framed != nil || !parts.isEmpty || !files.isEmpty { bubble(framed, parts, files, own: own) }
        }
    }

    private func bubble(_ framed: FramedTask?, _ parts: [AgentChatPart], _ files: [ChatFileItem], own: Bool) -> some View {
        VStack(alignment: own ? .trailing : .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                if let framed {
                    Label("Task", systemImage: "checklist").font(.caption.weight(.semibold)).help("Task " + framed.taskID)
                    Text(ChatText.styled(framed.prompt))
                }
                let drawing = own ? nil : parts.first { $0.canvasPieces.contains { if case .block = $0 { true } else { false } } }?.id
                ForEach(parts, id: \.id) { part in
                    if part.kind == "text", let markdown = part.markdown {
                        if own { Text(ChatText.styled(markdown)) } else { agentText(part, draws: part.id == drawing) }
                    } else { tool(part) }
                }
                if !files.isEmpty { ChatFileRow(files: files, host: host) }
            }
            .bubble(own: own)
            if own, let date = message.createdAt?.date {
                Text(((discussed ? ChatFileItem.discussed : ChatFileItem.place(files, host: host)).map { $0 + " · " } ?? "") + ActivityListView.when(date))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if foot != .empty {
                MessageFootView(foot: foot, narrow: narrow, spots: spots, message: message.rowID)
                    .textSelection(.disabled)
            }
        }
        .textSelection(.enabled)
        .spot(ChatSpot(message: message.rowID), in: spots)
        .padding(own ? .leading : .trailing, narrow ? 40 : 90)
        .frame(maxWidth: .infinity, alignment: own ? .trailing : .leading)
    }

    /// The canvas stands where the message begins to draw on it.
    @ViewBuilder
    private func agentText(_ part: AgentChatPart, draws: Bool) -> some View {
        let pieces = part.canvasPieces, first = draws ? pieces.firstIndex { if case .block = $0 { true } else { false } } : nil
        ForEach(Array(pieces.enumerated()), id: \.offset) { index, piece in
            if case .words(let words) = piece {
                ForEach(Array(CodeBlocks.split(words).enumerated()), id: \.offset) {
                    switch $1 {
                    case .words(let words): Text(ChatText.styled(words))
                    case .code(let code): CodeBlock(code: code)
                    }
                }
            } else if index == first, let canvas { CanvasMarks(canvas: canvas, message: message.rowID, blocks: message.canvasBlocks, agent: agent) }
        }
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
        let words = part.toolWords
        return VStack(alignment: .leading, spacing: 6) {
            Label(words.name, systemImage: part.kind == "approval" ? "checkmark.shield" : "wrench.and.screwdriver")
                .font(.callout.weight(.medium))
            if !words.detail.isEmpty { Text(words.detail).font(.callout.monospaced()) }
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

/// Code in a message, with a button that copies only that.
private struct CodeBlock: View {
    let code: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(ChatText.linked(AttributedString(code))).font(.callout.monospaced())
            Button {
                ChatMenuView.copy(code)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : ChatAction.copy.symbol).font(.system(size: 12)).frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(copied ? "Copied" : "Copy This Code").accessibilityLabel(copied ? "Copied" : "Copy This Code")
        }
        .padding(EdgeInsets(top: 8, leading: 11, bottom: 8, trailing: 9))
        .background(Color(WindowLook.page), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(WindowLook.line)))
    }
}

/// A `!` command, as a terminal shows it, and what it printed.
private struct TerminalCard: View {
    let command: String
    let output: AgentChatPart?
    let isRunning: Bool

    /// The host may know no exit code.
    private var state: (text: String, isFailed: Bool)? {
        if isRunning { return ("Running", false) }
        guard let code = output?.exit_code, code != 0 else { return nil }
        return ("Exit \(code)", true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(WindowLook.terminalPrompt)
                    .accessibilityLabel("Command")
                Text(command).fontWeight(.semibold).foregroundStyle(WindowLook.terminalText).frame(maxWidth: .infinity, alignment: .leading)
                if let state {
                    Text(state.text).font(.callout).fixedSize()
                        .foregroundStyle(state.isFailed ? WindowLook.terminalErrors : WindowLook.terminalOutput)
                }
            }
            if let text = output?.text {
                if text.contains(where: { !$0.isWhitespace }) { Printed(text: text.trimmingCharacters(in: .newlines)).foregroundStyle(WindowLook.terminalOutput) }
                else { Text("No output").font(.callout).foregroundStyle(WindowLook.terminalOutput) }
            }
        }
        .font(.callout.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: 640, alignment: .leading)
        .padding(EdgeInsets(top: 10, leading: 14, bottom: 11, trailing: 14))
        .background(WindowLook.terminal, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Much output starts folded, so the reply after it is near.
    private struct Printed: View {
        let text: String
        @State private var open = false

        /// Folding away only a little would be more in the way than the text.
        private var start: String? {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count > 9 || text.count > 600 else { return nil }
            let start = lines.prefix(6).joined(separator: "\n")
            return start.count > 400 ? start.prefix(400) + "…" : start
        }

        var body: some View {
            let start = start
            VStack(alignment: .leading, spacing: 5) {
                Text(open ? text : start ?? text)
                if start != nil {
                    Button(open ? "Show less" : "Show all") { open.toggle() }
                        .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(WindowLook.terminalPrompt)
                }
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
    /// Nil where this agent has none.
    var schedules: ScheduleCards?

    private var client: AtemSessionClient? { target.flatMap { hub.sessionClient(for: clientID, at: $0) } }

    var body: some View {
        let words = Dictionary(target.flatMap { client?.activitySnapshot($0) }?.messages.compactMap(\.framed).map { ($0.taskID, $0.prompt) } ?? [],
            uniquingKeysWith: { first, _ in first })
        ScrollView {
            if let schedules {
                VStack(alignment: .leading, spacing: 8) {
                    heading("Schedules")
                    schedules
                    heading("Tasks").padding(.top, 10)
                }
                .padding(.horizontal, 22).padding(.top, 4)
            }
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

    private func heading(_ name: String) -> some View {
        Text(name).font(.headline).frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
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

import SwiftUI

/// The owner's earlier messages in the open chat's message box: the arrow keys go through the last ones, and the
/// commands open the lists of them all and of the links, beside the chat.
final class ChatRecall: ObservableObject {
    struct Walk: Equatable {
        let messages: [EarlierMessages.Message]
        let index: Int
        /// What stood in the box before.
        let typed: String
        var text: String { ChatCommand.typed(messages[index].text) }
        var title: String { "Your message \(index + 1) of \(messages.count) · \(ChatRecall.when(messages[index].at))" }
    }
    static let most = 10

    let store: EarlierMessages
    /// The open chat and its name.
    private(set) var chat: EarlierMessages.ChatID?
    var name = ""
    @Published private(set) var walk: Walk?
    /// The commands in the menu above the box, and the highlighted one.
    @Published private(set) var offered: [ChatCommand] = []
    @Published var highlighted = 0
    /// The list beside the chat.
    @Published private(set) var list: ChatCommand?
    /// Counts what a list put in the box, which then takes the keyboard.
    @Published private(set) var focus = 0
    /// Something else may stand where the list opens.
    var willOpen: () -> Void = {}
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private let prompt: Binding<String>

    init(prompt: Binding<String>, store: EarlierMessages) { (self.prompt, self.store) = (prompt, store) }

    /// The box gets back what stood there when this chat was left, or when the app ended.
    func show(_ target: AtemSessionTarget?) {
        let before = chat
        chat = target.map(EarlierMessages.ChatID.init)
        guard let chat, chat != before else { return }
        if prompt.wrappedValue.isEmpty { prompt.wrappedValue = store.unsentText(in: chat) } else { keepText() }
    }

    func keepText() {
        if let chat { store.keep(walk?.typed ?? prompt.wrappedValue, in: chat) }
    }

    /// Another agent, or none.
    func reset() { (chat, walk, offered, list) = (nil, nil, [], nil) }

    func read(_ messages: [AgentChatWire], of target: AtemSessionTarget, working: Bool) {
        guard let chat, chat == .init(target) else { return }
        store.read(messages, of: chat, name: name, working: working)
    }

    // MARK: - The box

    /// Text that changed is the owner's own again.
    func boxChanged(_ text: String) {
        if let walk, walk.text != text { self.walk = nil }
        let commands = walk == nil ? ChatCommand.offered(for: text) : []
        if commands != offered { offered = commands }
        if highlighted != 0 { highlighted = 0 }
        keepText()
    }

    func sent(_ text: String) {
        walk = nil
        guard let chat else { return }
        store.send(text, to: chat, name: name)
        store.keep("", in: chat)
    }

    /// False when the box does with the key what it always does.
    func press(_ key: MessageBoxKey) -> Bool {
        if !offered.isEmpty {
            switch key {
            case .up: highlighted = max(highlighted - 1, 0)
            case .down: highlighted = min(highlighted + 1, offered.count - 1)
            case .enter: open(offered[highlighted])
            case .escape: offered = []
            }
            return true
        }
        switch key {
        case .up(let onFirstLine): return onFirstLine && go(1)
        case .down(let onLastLine): return onLastLine && go(-1)
        case .enter, .escape: return false
        }
    }

    private func go(_ step: Int) -> Bool {
        let messages = walk?.messages ?? chat.map { Array(store.chat($0).messages.prefix(Self.most)) } ?? []
        guard step < 0 ? walk != nil : !messages.isEmpty else { return false }
        if let walk, step > 0, walk.index == messages.count - 1 { showAll(); return true }
        let index = min((walk?.index ?? -1) + step, messages.count - 1)
        guard index >= 0 else { stopWalking(); return true }
        let next = Walk(messages: messages, index: index, typed: walk?.typed ?? prompt.wrappedValue)
        walk = next
        prompt.wrappedValue = next.text
        return true
    }

    /// Past the last one the list goes on. The box keeps what it has.
    private func showAll() {
        guard list != .history else { return }
        willOpen()
        list = .history
    }

    func stopWalking() {
        guard let typed = walk?.typed else { return }
        prompt.wrappedValue = typed
        walk = nil
    }

    // MARK: - The lists

    func open(_ command: ChatCommand) {
        willOpen()
        prompt.wrappedValue = ""
        list = command
    }

    func close() { if list != nil { list = nil } }

    func pick(_ message: EarlierMessages.Message) {
        if let chat { store.use(message, of: chat) }
        fill(ChatCommand.typed(message.text))
    }

    func pick(_ sent: EarlierMessages.Sent) {
        store.use(sent)
        fill(ChatCommand.typed(sent.message.text))
    }

    func put(_ link: EarlierMessages.Link) {
        if let chat { store.use(link, of: chat) }
        let text = prompt.wrappedValue
        fill(text + (text.last?.isWhitespace == false ? " " : "") + link.url)
    }

    func open(_ link: EarlierMessages.Link) {
        guard let url = URL(string: link.url), ChatText.opens(url) else { return }
        if let chat { store.use(link, of: chat) }
        openURL(url)
    }

    private func fill(_ text: String) {
        list = nil
        prompt.wrappedValue = text
        focusBox()
    }

    func focusBox() { focus += 1 }

    /// "Today, 7:58 AM PST", "Monday, 6:40 PM PST", or an earlier one with its date.
    static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let day = switch days {
        case ...0: "Today"
        case 1: "Yesterday"
        case ...6: date.formatted(.dateTime.weekday(.wide))
        default: date.formatted(date: .abbreviated, time: .omitted)
        }
        return day + ", " + date.formatted(date: .omitted, time: .shortened) + ActivityListView.zone(date)
    }
}

extension EarlierMessages.ChatID {
    init(_ target: AtemSessionTarget) { self.init(host: target.atem_device_id, session: target.session_id) }
}

/// Which of the earlier messages stands in the box.
struct WalkLine: View {
    let walk: ChatRecall.Walk
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(walk.title).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(action: stop) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Color(WindowLook.chip), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Back to what you were writing").accessibilityLabel("Back to what you were writing")
        }
        .padding(.horizontal, 2)
    }
}

/// The menu above the box, while it holds the start of a command.
struct ChatCommandMenu: View {
    @ObservedObject var recall: ChatRecall

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(recall.offered.enumerated()), id: \.element) { index, command in
                let isHighlighted = index == recall.highlighted
                Button { recall.open(command) } label: {
                    HStack(spacing: 14) {
                        Text(command.rawValue).fontWeight(.semibold)
                        Spacer(minLength: 0)
                        Text(command.title).font(.system(size: 11)).foregroundStyle(isHighlighted ? Color.white : Color.secondary)
                    }
                    .foregroundStyle(isHighlighted ? Color.white : Color.primary)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(isHighlighted ? Color(WindowLook.chosenItem) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { if $0 { recall.highlighted = index } }
                .accessibilityAddTraits(isHighlighted ? .isSelected : [])
            }
        }
        .padding(5)
        .frame(width: 250)
        .background { RoundedRectangle(cornerRadius: 10).fill(Color(WindowLook.menu)).shadow(color: .black.opacity(0.25), radius: 12, y: 6) }
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(WindowLook.line)))
    }
}

/// "Your messages" or "Links in this chat", where an explanation stands otherwise.
struct EarlierPanel: View {
    @ObservedObject private var recall: ChatRecall
    @ObservedObject private var store: EarlierMessages
    private let list: ChatCommand
    private let agent: String
    private let client: AtemSessionClient?
    private let target: AtemSessionTarget?
    /// SwiftUI draws this again only when one of its values differs, and the client stays the same object.
    private let changes: UInt64
    @State private var showsAll = false
    @State private var wanted = ""

    init(_ recall: ChatRecall, list: ChatCommand, agent: String, client: AtemSessionClient?, target: AtemSessionTarget?) {
        (self.recall, store, self.list, self.agent) = (recall, recall.store, list, agent)
        (self.client, self.target, changes) = (client, target, client?.changes ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: list.title, hint: list == .history ? "Click one to put it in the message box." : "Yours and the agent’s. Click one to open it.",
                close: recall.close)
            Rectangle().fill(Color(WindowLook.line)).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    switch list {
                    case .history: messages
                    case .links: links
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .sidePanel()
    }

    private var chat: EarlierMessages.Chat { recall.chat.map(store.chat) ?? .init() }

    @ViewBuilder
    private var messages: some View {
        HStack(spacing: 0) { tab("This chat", all: false); tab("All chats", all: true) }
            .padding(2)
            .background(Color(WindowLook.chip), in: RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 8)
        search.padding(.bottom, 4)
        if showsAll {
            let sent = store.sentMessages().compactMap { sent in Self.found(wanted, in: sent.message.text).map { (sent: sent, text: $0) } }
            ForEach(Array(sent.enumerated()), id: \.offset) { _, found in
                let sent = found.sent
                row(found.text, lines: 3, sent.chat + " · " + ChatRecall.when(sent.message.at)) { recall.pick(sent) }
            }
            if sent.isEmpty { empty(none) }
        } else {
            let messages = chat.messages.compactMap { message in Self.found(wanted, in: message.text).map { (message: message, text: $0) } }
            ForEach(messages, id: \.message.text) { found in
                row(found.text, lines: 3, ChatRecall.when(found.message.at)) { recall.pick(found.message) }
            }
            if messages.isEmpty { empty(none) }
            older
        }
    }

    private var none: String { wanted.isEmpty ? "No messages yet." : "No messages found." }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search your messages", text: $wanted).textFieldStyle(.plain)
            if !wanted.isEmpty {
                Button { wanted = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear").accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color(WindowLook.chip), in: RoundedRectangle(cornerRadius: 8))
    }

    /// The text to show for a message that has `wanted`: from a little before it, where it stands far down.
    static func found(_ wanted: String, in text: String) -> String? {
        let wanted = wanted.trimmingCharacters(in: .whitespaces)
        if wanted.isEmpty { return text }
        guard let place = text.range(of: wanted, options: .caseInsensitive) else { return nil }
        guard let start = text.index(place.lowerBound, offsetBy: -40, limitedBy: text.startIndex),
              text.index(start, offsetBy: -80, limitedBy: text.startIndex) != nil else { return text }
        return "…" + text[start...]
    }

    @ViewBuilder
    private var links: some View {
        let links = chat.links
        ForEach(links, id: \.url) { link in
            let from = switch link.from { case .you: "You"; case .agent: agent; case .other: "Another agent" }
            row(link.about ?? link.title, lines: 2, address: link.about == nil ? nil : link.title, from + " · " + ChatRecall.when(link.at), act: { recall.open(link) }) {
                Button { recall.put(link) } label: {
                    Image(systemName: "arrow.turn.down.left").foregroundStyle(.secondary).frame(width: 31, height: 31).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Put in Message").accessibilityLabel("Put in Message")
            }
            .help(link.url)
        }
        if links.isEmpty { empty("No links yet.") }
        older
    }

    @ViewBuilder
    private var older: some View {
        if let client, let target, let snapshot = client.activitySnapshot(target) {
            OlderMessages(client: client, target: target, snapshot: snapshot).padding(.vertical, 8)
        }
    }

    private func tab(_ title: String, all: Bool) -> some View {
        Button { showsAll = all } label: {
            Text(title).frame(maxWidth: .infinity).padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if showsAll == all { RoundedRectangle(cornerRadius: 6).fill(Color(WindowLook.page)).shadow(color: .black.opacity(0.2), radius: 1, y: 1) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(showsAll == all ? .isSelected : [])
    }

    private func row(_ text: String, lines: Int, address: String? = nil, _ about: String, act: @escaping () -> Void,
                     @ViewBuilder beside: () -> some View = { EmptyView() }) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(action: act) {
                    VStack(alignment: .leading, spacing: 1) {
                        // Laying out all of a long one for a few lines takes time.
                        Text(text.prefix(600)).fontWeight(.medium).lineLimit(lines).multilineTextAlignment(.leading)
                        if let address { Text(address).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        Text(about).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                beside()
            }
            Rectangle().fill(Color(WindowLook.line)).frame(height: 1)
        }
    }

    private func empty(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).padding(.vertical, 9) }
}

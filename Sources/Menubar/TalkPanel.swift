import AstationRemote
import SwiftUI

/// "Real-time discussion", beside the page.
struct TalkPanel: View {
    @ObservedObject var talk: ChatTalk
    /// Of the open page.
    let agent: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .earlier(let chat, _) = talk.page {
                PanelHeader(title: "Earlier discussions", hint: "What you and the voice AI said about \(chat).", close: talk.close)
            } else {
                PanelHeader(title: "Real-time discussion", hint: "In any language. The agents don’t hear it.", shrinks: talk.isRunning, close: talk.shrink)
            }
            TalkLine()
            switch talk.page {
            case .earlier(_, let rounds):
                TalkScroll(earlier: rounds) { if rounds.shown.isEmpty { Text("No discussions yet.").foregroundStyle(.secondary) } }
                    .id(ObjectIdentifier(rounds))
            case .talk(let live): if let chats = talk.chats { LiveTalk(talk: live, chats: chats, end: talk.close) }
            case .ask: start
            case .refused(let why): Text(why).foregroundStyle(.secondary).modifier(TalkText()); Spacer(minLength: 0)
            case .checking, nil: Spacer(minLength: 0)
            }
        }
        .sidePanel()
    }

    private var start: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Talk about the work in any language. When you decide something, the voice AI gives it to \(agent).")
                Text("From this repo, Atem will share:").bold()
                Text("•  This chat")
                Text("Credentials, vaults and memory are never shared. The voice AI runs in the cloud and uses minutes of your Agora project. You are asked once per repo.")
                    .foregroundStyle(.secondary)
                Button("Allow and start", action: talk.allow)
                    .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle).controlSize(.large)
                    .padding(.top, 6)
            }
            .modifier(TalkText())
        }
    }
}

private struct TalkText: ViewModifier {
    func body(content: Content) -> some View {
        content.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 12)
    }
}

private struct TalkLine: View {
    var body: some View { Rectangle().fill(Color(WindowLook.line)).frame(height: 1) }
}

private struct TalkNote: View {
    let symbol: String
    let text: String

    init(_ symbol: String, _ text: String) { (self.symbol, self.text) = (symbol, text) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).frame(width: 14).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
    }
}

/// What is said, below the loaded rounds of earlier discussions. It follows new words, except while one reads further up.
private struct TalkScroll<Content: View>: View {
    @ObservedObject var earlier: EarlierRounds
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { room in
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    rounds
                    content()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                // A few words stand at the top, although it opens at its end.
                .frame(maxWidth: .infinity, minHeight: room.size.height, alignment: .topLeading)
                .background(PlaceKeeper(first: earlier.shown.first?.id ?? ""))
            }
            .defaultScrollAnchor(.bottom)
            .modifier(NoScrollEdge())
        }
    }

    @ViewBuilder
    private var rounds: some View {
        let shown = earlier.shown
        if let first = shown.first?.id, earlier.hasMore {
            // Lazy, so more come only once the reader is near.
            LazyVStack {
                ProgressView().controlSize(.small).task(id: first) {
                    // First a moment for the reader's place to come back: then this row may be out of sight again.
                    if (try? await Task.sleep(for: .milliseconds(150))) != nil { earlier.more() }
                }
            }
        }
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, round in
            if index == 0 || shown[index - 1].talk.at != round.talk.at {
                TalkDay(round.talk.title).padding(.top, index == 0 ? 0 : 9)
            }
            ForEach(Array(round.lines.enumerated()), id: \.offset) { EarlierLine(line: $1) }
        }
    }
}

private struct TalkDay: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View { Text(text).font(.system(size: 12)).foregroundStyle(.secondary).frame(maxWidth: .infinity) }
}

/// As it looked in its discussion.
private struct EarlierLine: View {
    let line: EarlierTalk.Line

    var body: some View {
        switch line {
        case .user(let words): OwnWords(words)
        case .voice(let words): Text(words).textSelection(.enabled)
        case .sent(let text, let agent, let hasCanvas):
            VStack(alignment: .leading, spacing: 7) {
                TalkCardTitle("checkmark", "Sent to \(agent)")
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if hasCanvas { Text(TalkCard.withCanvas).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .talkCard().opacity(0.75)
        case .asked(let text): TalkNote("paperplane", text)
        case .news(let text): TalkNote("checkmark", text)
        case .drew: TalkNote("scribble", CanvasBlocks.only)
        case .switched(let chat): TalkNote("checkmark", "Switched to \(chat)")
        }
    }
}

private struct LiveTalk: View {
    @ObservedObject var talk: RemoteTalk
    @ObservedObject var chats: TalkChats
    let end: () -> Void

    private var canvas: OpenCanvas { chats.canvas(of: chats.about.chat) }
    /// The newest entry of its kind.
    private func newest(_ isIt: (RemoteTalk.Entry.Item) -> Bool) -> Int? { talk.entries.last { isIt($0.item) }?.id }
    private var asks: Bool { newest { if case .allow = $0 { true } else { false } } != nil }

    var body: some View {
        let drawing = newest { if case .drawing = $0 { true } else { false } }
        let switched = newest { if case .switched = $0 { true } else { false } } ?? -1
        TalkChatRow(talk: talk, chats: chats, hub: chats.hub)
        TalkLine()
        TalkScroll(earlier: chats.earlier) {
            if chats.earlier.shown.isEmpty, chats.earlier.hasMore, !talk.isOver {
                Button("Load earlier discussion", action: chats.earlier.more).disabled(talk.state != .on).frame(maxWidth: .infinity)
            }
            TalkDay("Now")
            TalkNote("checkmark", "Knows \(talk.firstAgent)’s latest: this chat" + (talk.knownUpTo.map { " up to " + ActivityListView.when($0) } ?? ""))
            if !talk.remembered.isEmpty {
                TalkNote("checkmark", "Also knows our last " + (talk.remembered.count == 1 ? "round" : "\(talk.remembered.count) rounds"))
            }
            ForEach(talk.entries) { entry in
                row(entry.item, isNewest: entry.id == drawing, isEarlier: entry.id < switched).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        TalkLine()
        if case .over(let why) = talk.state {
            Text(why).foregroundStyle(.secondary).modifier(TalkText())
        } else {
            live
        }
    }

    @ViewBuilder
    private func row(_ item: RemoteTalk.Entry.Item, isNewest: Bool, isEarlier: Bool) -> some View {
        switch item {
        case .user(let words): OwnWords(words)
        case .voice(let words): Text(words).textSelection(.enabled)
        case .asked(let text): TalkNote("paperplane", text)
        case .news(let text): TalkNote("checkmark", text)
        case .trouble(let text): TalkNote("exclamationmark.circle", text)
        case .card(let card): TalkCard(talk: talk, canvas: canvas, card: card)
        case .allow(let chat): AllowCard(talk: talk, chat: chat)
        case .switched(let chat, let agent, let upTo):
            TalkNote("checkmark", "Switched to \(chat)." + (upTo.map { " Knows \(agent)’s latest: its chat up to \(ActivityListView.when($0))" } ?? ""))
        // The canvas of a chat it was about before.
        case .drawing where isEarlier: TalkNote("scribble", CanvasBlocks.only)
        case .drawing(let drawing) where isNewest:
            let words = drawing.isDone ? OpenCanvas.drew("The voice AI", drawing.drawn, out: drawing.leftOut) : "The voice AI is drawing"
            CanvasCard(canvas: canvas, words: words, isDrawing: !drawing.isDone)
        case .drawing: CanvasLine(canvas: canvas, words: CanvasBlocks.only).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private var live: some View {
        HStack(spacing: 11) {
            TalkBars(isStill: talk.isMuted || talk.state == .starting || asks).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(doing).fontWeight(.semibold)
                TalkTime(talk: talk)
            }
            Spacer(minLength: 0)
            RoundButton(symbol: "scribble", name: "Canvas", action: canvas.open)
            MuteButton(talk: talk)
            RoundButton(symbol: "xmark", name: "End", isRed: true, action: end)
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
    }

    private var doing: String {
        if asks, talk.activity != .ending { return "Waiting for you" }
        return switch talk.activity {
        case .starting: "Starting…"
        case .listening: "Listening"
        case .speaking: "Speaking"
        case .drawing: "Drawing"
        case .asking: "Asking \(talk.agent)"
        case .confirming: "Say “send it”"
        case .muted: "Muted"
        case .ending: "Ending…"
        }
    }
}

/// The discussion's buttons, in the panel and in the small bar.
struct RoundButton: View {
    let symbol: String
    let name: String
    var isRed = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(isRed ? Color.white : .primary)
                .frame(width: 31, height: 31).background(Color(isRed ? WindowLook.rgb(0xD0302A) : WindowLook.chip), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).help(name).accessibilityLabel(name)
    }
}

struct MuteButton: View {
    @ObservedObject var talk: RemoteTalk

    var body: some View {
        RoundButton(symbol: talk.isMuted ? "mic.slash" : "mic", name: talk.isMuted ? "Unmute" : "Mute") { talk.setMuted(!talk.isMuted) }
            .disabled(talk.state != .on)
    }
}

/// The chat it is about, and a menu with the user's others.
private struct TalkChatRow: View {
    @ObservedObject var talk: RemoteTalk
    let chats: TalkChats
    @ObservedObject var hub: AstationHubManager

    var body: some View {
        let others = talk.state == .on ? talk.others : []
        Group {
            if others.isEmpty { name(isMenu: false) } else {
                Menu { TalkMenu(talk: talk, chats: chats, others: others) } label: { name(isMenu: true) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .help("Talk about another agent")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 11)
    }

    private func name(isMenu: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(talk.chatName).fontWeight(.semibold).truncationMode(.middle)
            Text(chats.place(of: chats.about.agent)).font(.system(size: 12)).foregroundStyle(.secondary).layoutPriority(1)
            if isMenu { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true) }
        }
        .lineLimit(1)
        .contentShape(Rectangle())
    }
}

struct TalkMenu: View {
    let talk: RemoteTalk
    let chats: TalkChats
    let others: [RemoteTalkOther]

    var body: some View {
        ForEach(others) { other in
            Button { talk.go(to: other) } label: {
                Text(other.chat)
                Text("\(chats.status(of: other)) · \(other.about)")
            }
        }
    }
}

/// The voice AI knows nothing of this chat before the owner's yes.
private struct AllowCard: View {
    let talk: RemoteTalk
    let chat: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Let the voice AI read \(chat)’s chat?").fontWeight(.semibold)
            Text("You are asked once per repo. Credentials, vaults and memory are never shared.")
            HStack(spacing: 7) {
                Button("Allow") { talk.allowChat(true) }.buttonStyle(.borderedProminent)
                Button("Not now") { talk.allowChat(false) }
            }
            .padding(.top, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .talkCard()
    }
}

private extension View {
    func talkCard() -> some View {
        padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).card(radius: 12)
    }
}

private struct TalkCardTitle: View {
    let symbol: String
    let text: String

    init(_ symbol: String, _ text: String) { (self.symbol, self.text) = (symbol, text) }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
            Text(text).fontWeight(.semibold)
        }
    }
}

/// What the voice AI wants to send. Nothing goes without the owner's yes.
private struct TalkCard: View {
    static let withCanvas = "With the canvas"

    let talk: RemoteTalk
    let canvas: OpenCanvas
    let card: RemoteTalk.Card
    @State private var isEdited = false
    @State private var focus = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            TalkCardTitle(symbol, title)
            if isEdited, card.state == .open {
                MessageBox(placeholder: "Message", text: Binding { card.text } set: { talk.edit($0) }, send: talk.sendCard, focus: focus)
                    .accessibilityLabel("Message").onAppear { focus += 1 }
            } else {
                Text(card.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if card.hasCanvas, card.state == .open {
                CanvasFrame(canvas: canvas, words: Self.withCanvas) {
                    Button("Leave It Out", action: talk.leaveOutCanvas).buttonStyle(.plain).fontWeight(.medium).foregroundStyle(Color.accentColor)
                }
                .foregroundStyle(Color.secondary)
            } else if card.hasCanvas { note(Self.withCanvas) }
            switch card.state {
            case .open:
                let problem = RemoteTalk.problem(with: card.text)
                if let problem { note(problem) }
                HStack(spacing: 7) {
                    Button("Send", action: talk.sendCard).buttonStyle(.borderedProminent).disabled(problem != nil)
                    Button("Edit") { talk.edit(); isEdited = true }.disabled(isEdited)
                    Button("Not now", action: talk.dropCard)
                }
                .padding(.top, 2)
            case .failed(let reason): note(reason + " It waits in the chat.")
            case .sending, .sent: EmptyView()
            }
        }
        .talkCard()
        .opacity(card.state == .sent ? 0.75 : 1)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        let agent = card.agent ?? talk.agent
        return switch card.state {
        case .open: "Send this to \(agent)?"
        case .sending: "Sending to \(agent)"
        case .sent: "Sent to \(agent)"
        case .failed: "Not sent to \(agent)"
        }
    }

    private var symbol: String {
        switch card.state {
        case .open, .sending: "paperplane"
        case .sent: "checkmark"
        case .failed: "exclamationmark.circle"
        }
    }
}

struct TalkBars: NSViewRepresentable {
    let isStill: Bool
    var count = 7
    var height: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func makeNSView(context: Context) -> Bars { Bars(count: count, height: height) }
    func updateNSView(_ bars: Bars, context: Context) { bars.show(moves: !isStill && !reducesMotion, rest: reducesMotion ? 0.6 : 0.3) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Bars, context: Context) -> CGSize? { nsView.size }

    /// Core Animation moves them. SwiftUI would go through the whole page again for every frame.
    final class Bars: NSView {
        let size: CGSize
        private let bars: [CALayer]
        private var moves = false

        init(count: Int, height: CGFloat) {
            size = CGSize(width: CGFloat(count) * 6 - 3, height: height)
            bars = (0..<count).map { _ in CALayer() }
            super.init(frame: CGRect(origin: .zero, size: size))
            wantsLayer = true
            for (index, bar) in bars.enumerated() {
                bar.frame = CGRect(x: CGFloat(index) * 6, y: 0, width: 3, height: height)
                bar.cornerRadius = 1.5
                layer?.addSublayer(bar)
            }
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        func show(moves: Bool, rest: CGFloat) {
            self.moves = moves
            for bar in bars { bar.transform = CATransform3DMakeScale(1, rest, 1) }
            animate()
        }

        private func animate() {
            for (index, bar) in bars.enumerated() {
                guard moves else { bar.removeAllAnimations(); continue }
                guard bar.animation(forKey: "voice") == nil else { continue }
                let up = CABasicAnimation(keyPath: "transform.scale.y")
                (up.fromValue, up.toValue) = (0.3, 1)
                up.duration = [0.9, 0.6, 0.75][index % 3]
                (up.autoreverses, up.repeatCount) = (true, .infinity)
                up.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                bar.add(up, forKey: "voice")
            }
        }

        /// A layer loses its animations when it leaves the window.
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); animate() }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { for bar in bars { bar.backgroundColor = WindowLook.chosenItem.cgColor } }
    }
}

/// Starts a discussion, or comes back to the one that runs. Held, it shows the earlier ones.
struct TalkButton: View {
    let isRunning: Bool
    let talk: () -> Void
    let earlier: () -> Void
    @State private var hold: Task<Void, Never>?
    @State private var wasHeld = false

    var body: some View {
        Button { if !wasHeld { talk() } } label: {
            Image(systemName: "waveform").font(.system(size: 13, weight: .medium)).foregroundStyle(isRunning ? Color.white : .primary)
                .frame(width: 26, height: 26).background(Color(isRunning ? WindowLook.chosenItem : WindowLook.chip), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(Press { isPressed in
            hold?.cancel()
            guard isPressed else { return }
            wasHeld = false
            hold = Task {
                guard (try? await Task.sleep(for: .milliseconds(450))) != nil else { return }
                wasHeld = true
                earlier()
            }
        })
        .help("Click to talk, hold for earlier talks").accessibilityLabel("Real-time discussion")
        .accessibilityAction(named: "Earlier discussions", earlier)
        .onDisappear { hold?.cancel() }
    }

    private struct Press: ButtonStyle {
        let changed: (Bool) -> Void
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.6 : 1).onChange(of: configuration.isPressed) { changed($1) }
        }
    }
}

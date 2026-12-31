import AstationRemote
import SwiftUI

/// "Real-time discussion", beside the chat.
struct TalkPanel: View {
    @ObservedObject var talk: ChatTalk
    let canvas: OpenCanvas
    let agent: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "Real-time discussion", hint: "In any language. The agents don’t hear it.", close: talk.close)
            TalkLine()
            switch talk.page {
            case .talk(let live): LiveTalk(talk: live, canvas: canvas, end: talk.close)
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

private struct LiveTalk: View {
    @ObservedObject var talk: RemoteTalk
    let canvas: OpenCanvas
    let end: () -> Void
    private let newest = "newest"

    var body: some View {
        let drawing = talk.entries.last { if case .drawing = $0.item { true } else { false } }?.id
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    Text("Now").font(.system(size: 12)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    line("checkmark", "Knows \(talk.agent)’s latest: this chat" + (talk.knownUpTo.map { " up to " + ActivityListView.when($0) } ?? ""))
                    ForEach(talk.entries) { row($0.item, isNewest: $0.id == drawing).frame(maxWidth: .infinity, alignment: .leading) }
                    Color.clear.frame(height: 0).id(newest)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            .onChange(of: talk.entries, initial: true) { scroll.scrollTo(newest, anchor: .bottom) }
        }
        TalkLine()
        if case .over(let why) = talk.state {
            Text(why).foregroundStyle(.secondary).modifier(TalkText())
        } else {
            live
        }
    }

    @ViewBuilder
    private func row(_ item: RemoteTalk.Entry.Item, isNewest: Bool) -> some View {
        switch item {
        case .user(let words): OwnWords(words)
        case .voice(let words): Text(words).textSelection(.enabled)
        case .asked(let text): line("paperplane", text)
        case .news(let text): line("checkmark", text)
        case .trouble(let text): line("exclamationmark.circle", text)
        case .card(let card): TalkCard(talk: talk, canvas: canvas, card: card)
        case .drawing(let drawing) where isNewest:
            let words = drawing.isDone ? OpenCanvas.drew("The voice AI", drawing.drawn, out: drawing.leftOut) : "The voice AI is drawing"
            CanvasCard(canvas: canvas, words: words, isDrawing: !drawing.isDone)
        case .drawing: CanvasLine(canvas: canvas, words: CanvasBlocks.only).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).frame(width: 14).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
    }

    private var live: some View {
        HStack(spacing: 11) {
            TalkBars(isStill: talk.isMuted || talk.state == .starting).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(doing).fontWeight(.semibold)
                Group {
                    if let startedAt = talk.startedAt { Text(startedAt, style: .timer) } else { Text("0:00") }
                }
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            round("scribble", "Canvas", Color(WindowLook.chip), .primary, canvas.open)
            round(talk.isMuted ? "mic.slash" : "mic", talk.isMuted ? "Unmute" : "Mute", Color(WindowLook.chip), .primary) { talk.setMuted(!talk.isMuted) }
                .disabled(talk.state != .on)
            round("xmark", "End", Color(WindowLook.rgb(0xD0302A)), .white, end)
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
    }

    private var doing: String {
        switch talk.activity {
        case .starting: "Starting…"
        case .listening: "Listening"
        case .speaking: "Speaking"
        case .drawing: "Drawing"
        case .asking: "Asking \(talk.agent)"
        case .confirming: "Say “send it”"
        case .muted: "Muted"
        }
    }

    private func round(_ symbol: String, _ name: String, _ fill: Color, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(color)
                .frame(width: 31, height: 31).background(fill, in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).help(name).accessibilityLabel(name)
    }
}

/// What the voice AI wants to send. Nothing goes without the owner's yes.
private struct TalkCard: View {
    let talk: RemoteTalk
    let canvas: OpenCanvas
    let card: RemoteTalk.Card
    @State private var isEdited = false
    @State private var focus = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium)).accessibilityHidden(true)
                Text(title).fontWeight(.semibold)
            }
            if isEdited, card.state == .open {
                MessageBox(placeholder: "Message", text: Binding { card.text } set: { talk.edit($0) }, send: talk.sendCard, focus: focus)
                    .accessibilityLabel("Message").onAppear { focus += 1 }
            } else {
                Text(card.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if card.hasCanvas, card.state == .open {
                CanvasFrame(canvas: canvas, words: "With the canvas") {
                    Button("Leave It Out", action: talk.leaveOutCanvas).buttonStyle(.plain).fontWeight(.medium).foregroundStyle(Color.accentColor)
                }
                .foregroundStyle(Color.secondary)
            } else if card.hasCanvas { note("With the canvas") }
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
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 12)
        .opacity(card.state == .sent ? 0.75 : 1)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        switch card.state {
        case .open: "Send this to \(talk.agent)?"
        case .sending: "Sending to \(talk.agent)"
        case .sent: "Sent to \(talk.agent)"
        case .failed: "Not sent to \(talk.agent)"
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

private struct TalkBars: NSViewRepresentable {
    let isStill: Bool
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func makeNSView(context: Context) -> Bars { Bars() }
    func updateNSView(_ bars: Bars, context: Context) { bars.show(moves: !isStill && !reducesMotion, rest: reducesMotion ? 0.6 : 0.3) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Bars, context: Context) -> CGSize? { Bars.size }

    /// Core Animation moves them. SwiftUI would go through the whole page again for every frame.
    final class Bars: NSView {
        static let size = CGSize(width: 39, height: 18)
        private let bars = (0..<7).map { _ in CALayer() }
        private var moves = false

        init() {
            super.init(frame: CGRect(origin: .zero, size: Self.size))
            wantsLayer = true
            for (index, bar) in bars.enumerated() {
                bar.frame = CGRect(x: index * 6, y: 0, width: 3, height: 18)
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

/// Starts a discussion, or comes back to the one that runs.
struct TalkButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "waveform").font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26).background(Color(WindowLook.chip), in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).help("Real-time discussion").accessibilityLabel("Real-time discussion")
    }
}

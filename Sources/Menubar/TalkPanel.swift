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
            case .talk(let live): if let chats = talk.chats, let screen = talk.screen { LiveTalk(talk: live, chats: chats, screen: screen, end: talk.close) }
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
                Text("Credentials, vaults and memory are never shared. The voice AI runs in the cloud. You are asked once per repo.")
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

struct TalkLine: View {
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
    /// It comes into sight wherever one reads.
    var asked: AnyHashable?
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { room in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        rounds
                        content()
                    }
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    // A few words stand at the top, although it opens at its end.
                    .frame(maxWidth: .infinity, minHeight: room.size.height, alignment: .topLeading)
                    .background(PlaceKeeper(first: earlier.shown.first?.id ?? ""))
                    .id("all")
                }
                .defaultScrollAnchor(.bottom)
                .modifier(NoScrollEdge())
                .onChange(of: asked) { if $1 != nil { scroll.scrollTo("all", anchor: .bottom) } }
            }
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
        case .guest(let name, let words): GuestWords(name, words)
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
    @ObservedObject var screen: TalkScreen
    let end: () -> Void
    /// The screen was to be shared before anybody else came.
    @State private var isAlone = false

    private var canvas: OpenCanvas { chats.canvas(of: chats.about.chat) }
    /// The newest entry of its kind.
    private func newest(_ isIt: (RemoteTalk.Entry.Item) -> Bool) -> Int? { talk.entries.last { isIt($0.item) }?.id }
    /// What the owner's hand opened at the end, and why nothing is shared any more.
    private var asked: AnyHashable? {
        let invite = newest { if case .invite = $0 { true } else { false } }
        return screen.list.map(AnyHashable.init) ?? invite.map(AnyHashable.init) ?? screen.trouble.map(AnyHashable.init) ?? (isAlone ? AnyHashable("alone") : nil)
    }
    /// There is a choice only while somebody else is in.
    private var heard: String? {
        guard talk.voiceAI == .here, !talk.guests.isEmpty else { return nil }
        let name = talk.hears.map { uid in talk.guests.first { $0.id == uid }?.name ?? "them" } ?? "you"
        return talk.isChanging ? "The voice AI is changing to \(name)…" : "The voice AI hears \(name)."
    }
    private var asks: Bool { newest { if case .allow = $0 { true } else { false } } != nil }

    var body: some View {
        let drawing = newest { if case .drawing = $0 { true } else { false } }
        let switched = newest { if case .switched = $0 { true } else { false } } ?? -1
        TalkChatRow(talk: talk, chats: chats, hub: chats.hub)
        TalkLine()
        if talk.isInRoom, !talk.isOver {
            TalkPeople(talk: talk, add: addPeople)
            TalkLine()
            if let heard {
                HearsLine(text: heard, action: talk.hears == nil || talk.isChanging ? nil : "Talk to It Myself") { talk.letHear(nil) }
                TalkLine()
            }
        }
        TalkScroll(earlier: chats.earlier, asked: asked) {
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
            if let list = screen.list { TalkWindows(list: list, share: screen.share) }
            if let trouble = screen.trouble { TalkNote("exclamationmark.circle", trouble) }
            if isAlone, !talk.isInRoom, !talk.isOver { TalkNote("exclamationmark.circle", "Nobody else is here yet. Add people first, then they can see your screen.") }
        }
        TalkLine()
        if case .over(let why) = talk.state {
            Text(why).foregroundStyle(.secondary).modifier(TalkText())
        } else {
            voiceAI
            if let shared = screen.shared { SharingStrip(seen: shared.seen, stop: screen.stop) }
            live
        }
    }

    @ViewBuilder
    private func row(_ item: RemoteTalk.Entry.Item, isNewest: Bool, isEarlier: Bool) -> some View {
        switch item {
        case .user(let words): OwnWords(words)
        case .voice(let words): if talk.isInRoom { Said(by: "Voice AI", words) } else { Text(words).textSelection(.enabled) }
        case .guest(let name, let words): GuestWords(name, words)
        case .invite(let link):
            TalkInvite(link: link, about: "Anyone with the link can join until this discussion ends. They hear you and the voice AI, which answers from what it knows of this chat. It hears one person at a time, and you choose whom. They can’t send anything to \(talk.agent).",
                turnOff: talk.turnLinkOff)
        case .asked(let text): TalkNote("paperplane", text)
        case .news(let text): TalkNote("checkmark", text)
        case .trouble(let text): TalkNote("exclamationmark.circle", text)
        case .card(let card): TalkCard(talk: talk, canvas: canvas, card: card)
        case .allow(let chat): AllowCard(talk: talk, chat: chat)
        case .wish(let guest): WishCard(talk: talk, guest: guest)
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

    /// It can be gone while the people go on.
    @ViewBuilder private var voiceAI: some View {
        switch talk.voiceAI {
        case .here: EmptyView()
        case .coming: TalkStrip(text: "The voice AI is coming back…")
        case .gone(let why): TalkStrip(text: why, action: "Bring it back", perform: talk.bringVoiceAIBack)
        }
    }

    private var live: some View {
        HStack(spacing: 9) {
            TalkBars(isStill: talk.isStill || asks).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(doing).fontWeight(.semibold)
                TalkTime(talk: talk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Close together, so that "Waiting for you" fits on one line.
            HStack(spacing: 5) {
                RoundButton(symbol: "person.badge.plus", name: "Add people", action: addPeople).disabled(!talk.canAddPeople)
                RoundButton(symbol: "dock.arrow.up.rectangle", name: "Share your screen", action: shareScreen).disabled(talk.state != .on || screen.shared != nil)
                RoundButton(symbol: "scribble", name: "Canvas", action: canvas.open)
                MuteButton(talk: talk)
                RoundButton(symbol: "xmark", name: "End", isRed: true, action: end)
            }
        }
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
    }

    private func addPeople() {
        isAlone = false
        screen.closeList()
        talk.addPeople()
    }

    private func shareScreen() {
        guard talk.isInRoom else { return isAlone = true }
        talk.closeInvite()
        Task { await screen.choose() }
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
        case .talking: "Talking"
        case .ending: "Ending…"
        }
    }
}

extension RemoteTalk {
    var isStill: Bool { isMuted || state != .on }
}

/// Words with their speaker's name.
struct Said: View {
    let name: String
    let words: String

    init(by name: String, _ words: String) { (self.name, self.words) = (name, words) }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
            Text(words).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GuestWords: View {
    let name: String
    let words: String

    init(_ name: String, _ words: String) { (self.name, self.words) = (name, words) }

    var body: some View { Said(by: name, words).padding(.horizontal, 11).padding(.vertical, 6).card(radius: 12).padding(.trailing, 32) }
}

/// Above the row with End.
struct TalkStrip: View {
    let text: String
    var action: String?
    var perform: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let action { Button(action, action: perform).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Color(WindowLook.chosenItem)) }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 18).padding(.vertical, 7)
        .background(Color(WindowLook.chip))
    }
}

/// What the others see of this Mac.
struct SharingStrip: View {
    let seen: String
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(.red).frame(width: 8, height: 8).accessibilityHidden(true)
            Text("The others see \(seen)").lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button("Stop", action: stop).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(.red)
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 18).padding(.vertical, 7)
        .background(.red.opacity(0.12))
    }
}

/// "Share your screen", with the windows to choose from.
struct TalkWindows: View {
    let list: [TalkScreen.Source]
    let share: (TalkScreen.Source) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Share your screen").font(.system(size: 14, weight: .semibold)).padding(.bottom, 5)
            ForEach(list) { source in
                Button { share(source) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(source.title).fontWeight(.medium).lineLimit(2)
                        Text(source.detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if source != list.last { TalkLine() }
            }
        }
        .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 12)
    }
}

/// Who is there.
private struct TalkPeople: View {
    @ObservedObject var talk: RemoteTalk
    let add: () -> Void

    var body: some View {
        PeopleRow(others: talk.guests.map { guest in
            let isHeard = talk.voiceAI == .here && talk.hears == guest.id
            return .init(id: guest.id, name: guest.name, isHeard: isHeard, hear: talk.voiceAI == .here ? { talk.letHear(isHeard ? nil : guest.id) } : nil, takeOut: { talk.takeOut(guest) })
        }, add: add, canAdd: talk.canAddPeople)
    }
}

/// Whom the one voice AI hears, and what one can do about it.
struct HearsLine: View {
    let text: String
    var action: String?
    var perform: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(WindowLook.chosenItem)).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let action { Button(action, action: perform).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Color(WindowLook.chosenItem)).fixedSize() }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 18).padding(.vertical, 8)
    }
}

/// The names of those who are there, and "Add people". The owner has a menu behind a guest's name.
struct PeopleRow<Dot: View>: View {
    struct Person: Identifiable {
        let id: UInt32, name: String
        /// By the voice AI, whom `hear` gives to them or back to the owner.
        var isHeard = false
        var hear: (() -> Void)?
        var takeOut: (() -> Void)?
    }

    let others: [Person]
    /// Before a name.
    @ViewBuilder let dot: (Person) -> Dot
    var add: (() -> Void)?
    var canAdd = true

    var body: some View {
        FlowLayout(spacing: 6) {
            Text("You").foregroundStyle(.white).padding(.horizontal, 11).padding(.vertical, 3)
                .background(Color(WindowLook.chosenItem), in: Capsule())
            ForEach(others) { person in
                Group {
                    if let takeOut = person.takeOut {
                        Menu { GuestMenu(name: person.name, isHeard: person.isHeard, hear: person.hear, takeOut: takeOut) } label: { name(person) }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).labelStyle(.titleAndIcon)
                    } else { name(person) }
                }
                .background(person.isHeard ? Color(WindowLook.chosenItem).opacity(0.17) : Color(WindowLook.chip), in: Capsule())
            }
            if let add {
                Button(action: add) {
                    Label("Add people", systemImage: "person.badge.plus").labelStyle(.titleAndIcon).fontWeight(.semibold)
                        .padding(.horizontal, 4).padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Color(WindowLook.chosenItem)).disabled(!canAdd)
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 9)
    }

    private func name(_ person: Person) -> some View {
        HStack(spacing: 6) {
            dot(person)
            if person.isHeard { Image(systemName: "waveform").font(.system(size: 10, weight: .medium)).accessibilityLabel("The voice AI hears") }
            Text(person.name).lineLimit(1)
        }
        .padding(.horizontal, 11).padding(.vertical, 3)
        .contentShape(Capsule())
    }
}

extension PeopleRow where Dot == EmptyView {
    init(others: [Person], add: @escaping () -> Void, canAdd: Bool) { self.init(others: others, dot: { _ in EmptyView() }, add: add, canAdd: canAdd) }
}

struct GuestMenu: View {
    let name: String
    let isHeard: Bool
    let hear: (() -> Void)?
    let takeOut: () -> Void

    var body: some View {
        if let hear { Button(action: hear) { Label(isHeard ? "Talk to It Myself" : "Let the Voice AI Hear \(name)", systemImage: "waveform") } }
        Button(action: takeOut) { Label("Take \(name) Out", systemImage: "xmark") }
    }
}

/// "Add people", with the link that lets them in.
struct TalkInvite: View {
    let link: String?
    /// What they get with it.
    let about: String
    let turnOff: () -> Void
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Add people").font(.system(size: 14, weight: .semibold))
            Text(link ?? "Making a link…").font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(WindowLook.chip), in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 7) {
                Button(copied == link && link != nil ? "Copied" : "Copy Link") {
                    if let link { ChatMenuView.copy(link) }
                    copied = link
                }
                .buttonStyle(.borderedProminent)
                if let url = link.flatMap(URL.init(string:)) { ShareLink(item: url) { Text("Share…") } } else { Button("Share…") {} }
                Spacer(minLength: 0)
                Button("Turn link off", action: turnOff).buttonStyle(.plain).foregroundStyle(.red)
            }
            .disabled(link == nil)
            Text(about)
                .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 12)
    }
}

/// The discussion's buttons, in the panel and in the small bar.
struct RoundButton: View {
    let symbol: String
    let name: String
    var isRed = false
    /// Blue.
    var isOn = false
    /// Its name stands under it.
    var isNamed = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(isRed || isOn ? Color.white : .primary)
                    .frame(width: 31, height: 31)
                    .background(Color(isRed ? WindowLook.rgb(0xD0302A) : isOn ? WindowLook.chosenItem : WindowLook.chip), in: Circle())
                if isNamed { Text(name).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize().frame(minWidth: 62) }
            }
            .contentShape(isNamed ? AnyShape(Rectangle()) : AnyShape(Circle()))
        }
        .buttonStyle(.plain).opacity(isEnabled ? 1 : 0.45).help(name).accessibilityLabel(name)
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

/// The voice AI hears one person, and only the owner says whom.
private struct WishCard: View {
    @ObservedObject var talk: RemoteTalk
    let guest: RemoteTalk.Guest

    var body: some View {
        let heard = talk.hears.flatMap { uid in talk.guests.first { $0.id == uid }?.name } ?? "you"
        VStack(alignment: .leading, spacing: 7) {
            TalkCardTitle("waveform", "\(guest.name) wants to talk to the voice AI")
            Text("It then hears \(guest.name) and not \(heard), until \(guest.name) is done or you talk to it yourself. Only you can send something to \(talk.agent).")
            HStack(spacing: 7) {
                Button("Allow") { talk.letHear(guest.id) }.buttonStyle(.borderedProminent)
                Button("Not Now") { talk.notNow(guest.id) }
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
                if let asked = card.note { note(asked) }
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
    var count = 5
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

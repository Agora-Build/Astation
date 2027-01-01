import AppKit
import AstationRemote
import SwiftUI
import UniformTypeIdentifiers

/// "Session": who is there, and below them the faces, the canvas or a screen.
struct SessionView: View {
    static let size = NSSize(width: 845, height: 691)
    /// The canvas's room in a window of that size.
    static let paper = NSSize(width: 845, height: 528)

    @ObservedObject var open: OpenSession

    var body: some View {
        VStack(spacing: 0) {
            TalkLine()
            switch open.page {
            case .looking: SessionNote("One moment…")
            case .there(let there):
                SessionNote("You already have a session open.", there.people > 0 ? "\(there.people) \(there.people == 1 ? "person is" : "people are") in it. You can have one at a time." : "You can have one at a time.") {
                    Button("Open It") { open.goIn(there) }.buttonStyle(.borderedProminent)
                    Button("End It and Start a New One") { open.endAndMakeNew(there) }
                }
            case .refused(let why): SessionNote(why)
            case .join: JoinForm(open: open)
            case .session(let session): if let screen = open.screen { LiveSession(open: open, session: session, screen: screen, shared: open.shared, canvas: open.canvas) }
            case nil: Spacer(minLength: 0)
            }
        }
        // The emoji fit beside the words.
        .frame(minWidth: 712, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .background(Color(WindowLook.page))
    }
}

/// Words in the middle, and what one can do.
private struct SessionNote<Buttons: View>: View {
    let title: String
    let text: String?
    @ViewBuilder let buttons: () -> Buttons

    init(_ title: String, _ text: String? = nil, @ViewBuilder buttons: @escaping () -> Buttons) { (self.title, self.text, self.buttons) = (title, text, buttons) }

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 14, weight: .semibold))
            if let text { Text(text).foregroundStyle(.secondary) }
            HStack(spacing: 8, content: buttons).padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension SessionNote where Buttons == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// "Join Session…"
private struct JoinForm: View {
    @ObservedObject var open: OpenSession
    private var isWhole: Bool { open.form.token != nil && !open.form.shortName.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Join a session").font(.system(size: 17, weight: .semibold))
            Text("You talk with everybody in it, and with its voice AI if it has one. The voice AI hears one person at a time. You can ask to talk to it. You need no account.").foregroundStyle(.secondary).padding(.top, 5)
            field("Link", "https://agora.build/stoa/j/…", $open.form.link)
            if open.form.token == nil, !open.form.link.isEmpty { Text("This isn’t the link of a session.").font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 4) }
            field("Your name", "Name", $open.form.name)
            Toggle("Start with my microphone on", isOn: $open.form.hasMicrophone).toggleStyle(.checkbox).padding(.vertical, 13)
            Button(action: open.goIn) { Text("Join").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle).controlSize(.large).keyboardShortcut(.defaultAction).disabled(!isWhole)
            if let problem = open.form.problem { Text(problem).padding(.top, 12) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 300)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func field(_ name: String, _ example: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.system(size: 12.5, weight: .semibold)).accessibilityHidden(true)
            TextField(name, text: text, prompt: Text(example)).labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
        }
        .padding(.top, 14)
    }
}

private struct LiveSession: View {
    @ObservedObject var open: OpenSession
    @ObservedObject var session: RemoteSession
    @ObservedObject var screen: TalkScreen
    @ObservedObject var shared: SharedCanvas
    @ObservedObject var canvas: OpenCanvas

    var body: some View {
        switch session.state {
        case .starting: SessionNote("Starting…")
        case .over(let why):
            SessionNote(why) {
                if session.isGuest, session.isLost { Button("Join Again") { open.join() }.buttonStyle(.borderedProminent) }
                if !canvas.canvas.things.isEmpty { Button("Save the Canvas as a Picture…", action: save) }
            }
        case .on:
            PeopleRow(others: others, dot: { if open.stage == .canvas { InkDot(maker: maker($0.id), shared: shared, canvas: canvas) } }, add: session.isGuest ? nil : { open.invite() }, canAdd: session.others.count < 7)
            TalkLine()
            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 9)
                TalkLine()
            }
            HStack(spacing: 0) {
                stage.frame(maxWidth: .infinity, maxHeight: .infinity).overlay { cards }
                if session.hasVoiceAI {
                    Color(WindowLook.line).frame(width: 1)
                    SessionWords(words: session.words).frame(width: 268)
                }
            }
            TalkLine()
            if open.stage == .canvas {
                CanvasTools(canvas: canvas, save: save).padding(.top, 9).padding(.bottom, 9)
                TalkLine()
            }
            if let trouble = open.notice ?? session.trouble ?? screen.trouble { TalkStrip(text: trouble) }
            if let shared = screen.shared { SharingStrip(seen: shared.seen, stop: screen.stop) }
            if session.isGuest, session.hasVoiceAI { hears }
            tools
        }
    }

    // MARK: - Who is there

    private var others: [PeopleRow<InkDot?>.Person] {
        session.others.map { one in .init(id: one.id, name: one.name, takeOut: one.isOwner || session.isGuest ? nil : { session.takeOut(one) }) }
            + (session.hasVoiceAI ? [.init(id: 0, name: "Voice AI", takeOut: nil)] : [])
    }

    /// Only the owner decides whom the voice AI hears. A guest can ask.
    @ViewBuilder private var hears: some View {
        let owner = session.owner ?? "The owner"
        let ask = "Ask to Talk to It"
        if session.hears == nil { HearsLine(text: "The voice AI isn’t here right now.") }
        else if session.hears == session.me { HearsLine(text: "The voice AI hears you. So do the others.", action: "Done") { session.ask(false) } }
        else if session.asks { HearsLine(text: "You asked to talk to the voice AI. \(owner) decides.", action: "Cancel") { session.ask(false) } }
        else if session.wasRefused { HearsLine(text: "\(owner) said not now.", action: ask) { session.ask(true) } }
        else { HearsLine(text: "The voice AI hears \(session.others.first { $0.id == session.hears }?.name ?? "somebody else").", action: ask) { session.ask(true) } }
    }

    private func maker(_ uid: UInt32) -> CanvasThing.Maker { uid == 0 ? .voice : session.others.contains { $0.id == uid && $0.isOwner } ? .owner : .guest(uid) }

    /// Why one can't draw now.
    private var note: String? {
        guard open.stage == .canvas else { return nil }
        if shared.isRefused { return SharedCanvas.refusal }
        return session.live != nil && session.live?.keeper == nil ? "Drawing waits until \(session.owner ?? "the owner") is back." : nil
    }

    // MARK: - Faces, canvas or screen

    @ViewBuilder private var stage: some View {
        switch open.stage {
        case .faces: SessionFaces(session: session)
        case .canvas:
            CanvasBoard(canvas: canvas) {
                NamesOnPaper(people: names, shared: shared, canvas: canvas)
            }
        case .screen:
            ZStack(alignment: .bottomLeading) {
                Color(WindowLook.rgb(0x232724))
                if let picture { SharedPicture(picture: picture).clipShape(RoundedRectangle(cornerRadius: 8)).padding(16) }
                Text(caption).font(.system(size: 11.5)).foregroundStyle(.white).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(.black.opacity(0.67), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 12).padding(.vertical, 9)
            }
        }
    }

    /// The owner's devices draw under one name.
    private var names: [NamesOnPaper.Person] {
        (session.others.first(where: \.isOwner).map { [.init(name: $0.name, maker: .owner)] } ?? [])
            + session.others.filter { !$0.isOwner }.map { .init(name: $0.name, maker: .guest($0.id)) }
            + (session.hasVoiceAI ? [.init(name: "Voice AI", maker: .voice), .init(name: "Agent", maker: .agent)] : [])
    }

    private var picture: SharedPicture.Source? {
        if screen.shared != nil { return open.pictures.map { .layer($0.own) } }
        return session.screen.flatMap { open.pictures?.picture(of: $0) }.map { .view($0) }
    }

    private var caption: String {
        if let own = screen.shared { return (own.seen == "your screen" ? "Your screen" : own.seen) + ". The others see it." }
        return "\(session.others.first { $0.id == session.screen }?.name ?? "The owner")’s screen"
    }

    // MARK: - What stands over them

    @ViewBuilder private var cards: some View {
        if open.isInviting || screen.list != nil {
            ZStack(alignment: open.isInviting ? .topLeading : .bottom) {
                // A click beside it closes it.
                Color.black.opacity(0.001).onTapGesture(perform: open.closeCards)
                Group {
                    if open.isInviting {
                        TalkInvite(link: session.link, about: "Anyone with the link can join until this session ends. They need no account.", turnOff: open.turnLinkOff)
                    } else if let list = screen.list {
                        ScrollView { TalkWindows(list: list, share: screen.share) }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 380).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(width: 370)
                .compositingGroup()
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                .padding(12)
            }
        }
    }

    private var tools: some View {
        HStack(spacing: 24) {
            RoundButton(symbol: "scribble", name: "Canvas", isOn: open.stage == .canvas, isNamed: true) { open.toggle(.canvas) }.disabled(session.live == nil)
            if session.screen != nil {
                RoundButton(symbol: "display", name: "Screen", isOn: open.stage == .screen, isNamed: true) { open.toggle(.screen) }
            } else if !session.isGuest {
                RoundButton(symbol: "dock.arrow.up.rectangle", name: "Share Screen", isOn: open.stage == .screen, isNamed: true) {
                    if screen.shared == nil { open.chooseScreen() } else { open.toggle(.screen) }
                }
            }
            RoundButton(symbol: session.isMuted ? "mic.slash" : "mic", name: session.isMuted ? "Unmute" : "Mute", isNamed: true) { session.setMuted(!session.isMuted) }
            RoundButton(symbol: "xmark", name: session.isGuest ? "Leave" : "End", isRed: true, isNamed: true, action: open.end)
        }
        .padding(.top, 11).padding(.bottom, 12)
    }

    /// The picture is made before the panel asks where it goes, as somebody may draw on meanwhile.
    private func save() {
        canvas.finish()
        guard let picture = canvas.sheet.png(), let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        (panel.nameFieldStringValue, panel.allowedContentTypes) = (ChatCanvas.picture, [.png])
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try picture.write(to: url) } catch { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }
}

/// Everybody with their initial. A green ring is around those who speak.
private struct SessionFaces: View {
    @ObservedObject var session: RemoteSession
    private struct Face: Identifiable { let id: UInt32, name: String, color: NSColor, speaks: Bool }

    private var faces: [Face] {
        [Face(id: session.me, name: "You", color: WindowLook.rgb(0x5A5F68), speaks: session.speaking.contains(session.me))]
            + session.others.map { Face(id: $0.id, name: $0.name, color: $0.isOwner ? WindowLook.rgb(0x3F5F8A) : CanvasThing.Ink.own($0.place).color, speaks: session.speaking.contains($0.id)) }
            + (session.hasVoiceAI ? [Face(id: 0, name: "Voice AI", color: CanvasThing.Ink.purple.color, speaks: session.hearsAnswer)] : [])
    }

    var body: some View {
        GeometryReader { room in
            let faces = faces, each = max(1, Int((room.size.width - 40) / 130))
            VStack(spacing: 34) {
                ForEach(Array(stride(from: 0, to: faces.count, by: each)), id: \.self) { first in
                    HStack(spacing: 18) { ForEach(faces[first..<min(first + each, faces.count)]) { face($0) } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func face(_ one: Face) -> some View {
        VStack(spacing: 11) {
            Group { if one.id == 0 { Image(systemName: "waveform") } else { Text(one.name.prefix(1).uppercased()) } }
                .font(.system(size: 33, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 96, height: 96).background(Color(one.color), in: Circle())
                .overlay { if one.speaks { Circle().inset(by: -4.5).stroke(Color(WindowLook.rgb(0x2AA24A)), lineWidth: 3) } }
            Text(one.name).font(.system(size: 13.5)).lineLimit(1)
        }
        .frame(width: 112)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(one.name).accessibilityValue(one.speaks ? "speaks" : "")
    }
}

/// What everybody says. It follows new words, except while one reads further up.
private struct SessionWords: View {
    let words: [RemoteSession.Words]

    var body: some View {
        GeometryReader { room in
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if words.isEmpty { Text("What the voice AI hears and says stands here.").foregroundStyle(.secondary) }
                    ForEach(words) { Said(by: name($0.by), $0.text) }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: room.size.height, alignment: .topLeading)
            }
            .defaultScrollAnchor(.bottom)
        }
    }

    private func name(_ by: RemoteSession.Words.By) -> String {
        switch by {
        case .me: "You"
        case .person(let name): name
        case .voiceAI: "Voice AI"
        }
    }
}

/// The shared screen: a view that Agora draws in, or this Mac's own pictures.
private struct SharedPicture: NSViewRepresentable {
    enum Source { case view(NSView), layer(CALayer) }
    let picture: Source

    func makeNSView(context: Context) -> Frame { Frame() }
    func updateNSView(_ frame: Frame, context: Context) { frame.show(picture) }

    final class Frame: NSView {
        private var view: NSView?, own: CALayer?

        func show(_ picture: Source) {
            wantsLayer = true
            switch picture {
            case .view(let new) where new !== view || new.superview !== self:
                clear()
                view = new
                new.frame = bounds
                new.autoresizingMask = [.width, .height]
                addSubview(new)
            case .layer(let new) where new !== own || new.superlayer !== layer:
                clear()
                own = new
                layer?.addSublayer(new)
                needsLayout = true
            default: break
            }
        }

        private func clear() {
            view?.removeFromSuperview()
            own?.removeFromSuperlayer()
            (view, own) = (nil, nil)
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            own?.frame = bounds
            CATransaction.commit()
        }
    }
}

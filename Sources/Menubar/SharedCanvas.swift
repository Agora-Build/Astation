import AstationRemote
import Combine
import SwiftUI

/// A canvas while everybody in its discussion or session draws on it. This Mac keeps it for all, or shows the one that
/// another device keeps.
@MainActor
final class SharedCanvas: ObservableObject {
    typealias Chat = EarlierMessages.ChatID

    /// What each of the others, and each AI, drew or changed last.
    @Published private(set) var newest: [CanvasThing.Maker: String] = [:]
    /// Agora's project has no Signaling.
    @Published private(set) var isRefused = false
    /// Whose canvas it is.
    private(set) var chat: Chat?

    static let refusal = "The canvas can’t be shared right now."

    private let canvas: (Chat) -> OpenCanvas
    private let makeWire: () -> CanvasWire
    private var wire: CanvasWire?
    private var keeper: CanvasKeeper?
    private var follower: CanvasFollower?
    private var canBeTaken = false
    private var clock: Timer?
    private var watch: AnyCancellable?

    /// `canvas` has a chat's canvas, whatever page is open.
    init(canvas: @escaping (Chat) -> OpenCanvas, wire: @escaping () -> CanvasWire) { (self.canvas, makeWire) = (canvas, wire) }

    /// `about`: the chat the discussion is about.
    func follow(_ talk: RemoteTalk, about: @escaping () -> Chat) {
        watch = talk.$sharing.removeDuplicates().sink { [weak self] sharing in
            // A chat's is on the Mac that made the room.
            if case .together(let place) = sharing, place.keeper == place.uid { self?.draw(at: place, on: about()) } else { self?.end() }
        }
    }

    /// `about`: where a session's canvas is, once it has one.
    func follow(_ session: RemoteSession, about: @escaping () -> Chat) {
        watch = session.$live.removeDuplicates().sink { [weak self, weak session] place in
            guard let self, let session else { return }
            guard let place else { return end() }
            let chat = about()
            canvas(chat).join(as: place.uid, isOwner: place.owners.contains(place.uid), pen: session.place.map(CanvasThing.Ink.own) ?? .black)
            // The owner of a discussion takes theirs back. Without an agent, it goes only with the session.
            canBeTaken = session.hasVoiceAI
            draw(at: place, on: chat)
        }
    }

    private func draw(at place: RemoteRoomLive, on chat: Chat) {
        let wire = wire ?? begin(chat), canvas = canvas
        guard place.keeper == place.uid else {
            if let follower { follower.go(to: place) } else {
                let follower = CanvasFollower(place, line: wire)
                follower.changed = { [weak self, weak follower] in self?.show(follower?.sheet) }
                follower.drew = { [weak self] in self?.newest[$0] = $1 }
                (self.follower, keeper) = (follower, nil)
            }
            return canvas(chat).isWaiting = place.keeper == nil || follower?.sheet == nil
        }
        if let keeper { return keeper.go(to: place) }
        // The device that kept it is gone.
        let last = follower?.last
        follower = nil
        canvas(chat).drawTogether()
        canvas(chat).isWaiting = false
        keeper = CanvasKeeper(place, line: wire, after: last, sheet: { canvas(chat).sheet }, draw: { canvas(chat).draw($0, by: $1) })
        keeper?.drew = { [weak self] in self?.newest[$0] = $1 }
    }

    private func begin(_ chat: Chat) -> CanvasWire {
        let wire = makeWire()
        wire.refused = { [weak self] refused in MainActor.assumeIsolated { self?.isRefused = refused } }
        (self.chat, self.wire) = (chat, wire)
        clock = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.keeper?.tick()
                self?.follower?.tick()
            }
        }
        return wire
    }

    /// The one that another device keeps.
    private func show(_ sheet: CanvasSheet?) {
        guard let chat, let follower else { return }
        let canvas = canvas(chat)
        if let sheet { canvas.show(sheet) } else if canBeTaken { canvas.show(CanvasSheet(things: [], height: canvas.sheet.height, text: canvas.text)) }
        canvas.isWaiting = sheet == nil || follower.isAlone
    }

    /// Somebody here or an AI changed a canvas.
    func changed(_ canvas: OpenCanvas, by maker: CanvasThing.Maker) {
        guard let chat, canvas.chat == chat else { return }
        keeper?.changed(by: maker)
        follower?.change(to: canvas.sheet)
    }

    private func end() {
        guard let chat else { return }
        keeper?.end()
        follower?.end()
        canvas(chat).drawAlone()
        clock?.invalidate()
        (self.chat, wire, keeper, follower, clock, newest, isRefused) = (nil, nil, nil, nil, nil, [:], false)
    }
}

/// On top of the canvas while other people are in its discussion: who draws on it.
struct CanvasPeople: View {
    @ObservedObject var talk: ChatTalk
    @ObservedObject var shared: SharedCanvas
    @ObservedObject var canvas: OpenCanvas

    var body: some View {
        if case .talk(let now) = talk.page, let chats = talk.chats { Row(talk: now, shared: shared, canvas: canvas, chats: chats) }
    }

    private struct Row: View {
        @ObservedObject var talk: RemoteTalk
        let shared: SharedCanvas
        let canvas: OpenCanvas
        let chats: TalkChats

        var body: some View {
            if talk.isInRoom, chats.about.chat == canvas.chat {
                FlowLayout(spacing: 6) {
                    if case .together = talk.sharing, shared.isRefused {
                        Text(SharedCanvas.refusal).foregroundStyle(.secondary).padding(.vertical, 2)
                        press("Draw Alone", talk.drawAlone)
                    } else if case .together = talk.sharing {
                        Text("You").foregroundStyle(.white).padding(.horizontal, 11).padding(.vertical, 2).background(Color(WindowLook.chosenItem), in: Capsule())
                        ForEach(talk.guests) { chip($0.name, .guest($0.id)) }
                        if talk.voiceAI == .here { chip("Voice AI", .voice) }
                        press("Draw Alone", talk.drawAlone).help("Only you see this canvas then, with everything that is on it")
                    } else {
                        Text(reason ?? "Only you see this canvas").foregroundStyle(.secondary).padding(.vertical, 2)
                        press("Draw Together", talk.drawTogether).disabled(talk.sharing == .starting).help("Everybody in the discussion sees this canvas and draws on it")
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 18).padding(.vertical, 9)
                Color(WindowLook.line).frame(height: 1)
            }
        }

        private var reason: String? { if case .alone(let why) = talk.sharing { why } else { nil } }

        /// With the colour of what they drew last.
        private func chip(_ name: String, _ maker: CanvasThing.Maker) -> some View {
            HStack(spacing: 6) {
                InkDot(maker: maker, shared: shared, canvas: canvas)
                Text(name).lineLimit(1)
            }
            .padding(.horizontal, 11).padding(.vertical, 2).background(Color(WindowLook.chip), in: Capsule())
        }

        private func press(_ name: String, _ action: @escaping () -> Void) -> some View {
            Button(action: action) { Text(name).fontWeight(.medium).padding(.horizontal, 4).padding(.vertical, 2).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(Color(WindowLook.chosenItem))
        }
    }
}

/// The colour of what somebody drew last.
struct InkDot: View {
    let maker: CanvasThing.Maker
    let shared: SharedCanvas
    let canvas: OpenCanvas
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let things = canvas.canvas.things.filter { $0.by == maker }
        let thing = things.first { $0.id == shared.newest[maker] } ?? things.last ?? CanvasThing(.words, id: "", by: maker)
        Circle().fill(Color(thing.color)).frame(width: 8, height: 8)
            .overlay { if colorScheme == .dark { Circle().inset(by: -0.5).stroke(Color.primary.opacity(0.4)) } }
    }
}

extension CanvasSheet {
    /// Where the name of who made a thing stands: the end of a line or an arrow, or the right side.
    func spot(_ thing: CanvasThing) -> CGPoint {
        switch thing.kind {
        case .line: return thing.points?.last ?? .zero
        case .arrow: return route(thing).heads.last?.to ?? .zero
        case .box, .circle, .words:
            let rect = rect(thing)
            return CGPoint(x: rect.maxX, y: rect.midY)
        }
    }
}

/// The names of the others in a discussion.
struct CanvasNames: View {
    @ObservedObject var talk: ChatTalk
    @ObservedObject var shared: SharedCanvas
    @ObservedObject var canvas: OpenCanvas
    let agent: String

    var body: some View {
        if case .talk(let now) = talk.page, let chat = shared.chat, chat == canvas.chat {
            Names(talk: now, shared: shared, canvas: canvas, agent: agent)
        }
    }

    private struct Names: View {
        @ObservedObject var talk: RemoteTalk
        let shared: SharedCanvas
        let canvas: OpenCanvas
        let agent: String

        var body: some View {
            NamesOnPaper(people: talk.guests.map { .init(name: $0.name, maker: .guest($0.id)) } + [.init(name: "Voice AI", maker: .voice), .init(name: agent, maker: .agent)],
                shared: shared, canvas: canvas)
        }
    }
}

/// The others' names on the paper, each at what they drew last.
struct NamesOnPaper: View {
    struct Person { let name: String, maker: CanvasThing.Maker }

    let people: [Person]
    @ObservedObject var shared: SharedCanvas
    @ObservedObject var canvas: OpenCanvas

    var body: some View {
        let sheet = canvas.sheet
        NamePlaces(canvas: canvas) {
            ForEach(people, id: \.maker) { person in
                if let thing = shared.newest[person.maker].flatMap({ sheet[$0] }) {
                    Text(person.name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        .frame(maxWidth: 160).fixedSize()
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color(thing.color), in: UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: 9, bottomTrailingRadius: 9, topTrailingRadius: 9))
                        .layoutValue(key: Spot.self, value: sheet.spot(thing))
                }
            }
        }
        .animation(.easeOut(duration: 0.3), value: shared.newest)
        .allowsHitTesting(false)
    }

    private struct Spot: LayoutValueKey { static let defaultValue = CGPoint.zero }

    /// None goes over the paper's edge.
    private struct NamePlaces: Layout {
        let canvas: OpenCanvas

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let paper = canvas.paper(in: bounds.size), scale = paper.width / 1000
            for name in subviews {
                let size = name.sizeThatFits(.unspecified), spot = name[Spot.self]
                let x = max(paper.minX, min(paper.maxX - size.width, paper.minX + spot.x * scale)), y = max(0, min(paper.maxY - size.height, spot.y * scale))
                name.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: .unspecified)
            }
        }
    }
}

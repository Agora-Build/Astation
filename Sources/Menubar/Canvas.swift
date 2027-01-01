import AppKit

/// A chat's canvas, as it is saved.
struct ChatCanvas: Codable, Equatable {
    static let picture = "Canvas.png", list = "Canvas.json"

    /// The message this canvas went to the agent with. What the agent draws after it belongs here.
    struct Sent: Codable, Equatable {
        /// By the message's own ID, as one that was refused goes out as another request. Once the chat shows a message,
        /// only that one is left.
        var requests: [String: String]
        var isSeen = false
        /// How high the agent was told it is.
        var height: CGFloat
        /// The owner has changed something since the agent got it last.
        var isChanged = false
    }
    /// One of the agent's blocks: the message and its number in it.
    struct Block: Codable, Hashable {
        let message: String
        let number: Int
    }
    struct Drawing: Codable, Equatable {
        let block: Block
        /// How many things it drew or changed. Nil when it couldn't be read.
        let things: Int?
        /// How many of its changes didn't fit.
        let out: Int
    }

    var things: [CanvasThing] = []
    /// The next number for one of the owner's things.
    var next = 1
    var sent: Sent?
    /// The agent's blocks that were read, the newest last.
    var drawings: [Drawing] = []
    /// The AI that drew or changed something last.
    var last: CanvasThing.Maker?
}

/// The canvas of the open chat, also while its window is closed.
final class OpenCanvas: ObservableObject {
    typealias Ink = CanvasThing.Ink
    enum Tool { case select, pen, eraser, text }
    /// What one can drag from the row onto the paper.
    enum Shape: Equatable { case box, circle, arrow, text, emoji(String) }
    /// What can stand over the tools.
    enum Panel { case line, emoji }

    /// One step of the owner's: the things it touched, as they were before and after it.
    private struct Step {
        typealias Side = (things: [String: CanvasThing], order: [String])
        let touched: Set<String>
        let before: Side, after: Side
        /// Of Clear: what else the canvas on the other side of it knows.
        var other: ChatCanvas?
    }

    /// What the voice AI draws now: its arrows that wait for a thing, and what came of the other changes.
    private struct Voice {
        var late: [Any] = []
        var drawn = 0, out = 0
    }

    /// The ID of a thing that isn't on the canvas yet. No AI can give this one.
    static let new = ""

    private(set) var chat: EarlierMessages.ChatID?
    @Published private(set) var canvas = ChatCanvas() {
        didSet {
            guard canvas != oldValue else { return }
            if canvas.things != oldValue.things { lowest = canvas.things.map(low).max() ?? 0 }
            if let height = sharedHeight, lowest > height { sharedHeight = lowest }
            if let chat, !me.isGuest { store.keep(canvas, in: chat) }
        }
    }
    /// The height that its things need.
    private var lowest: CGFloat = 0
    /// How high it is for everybody who draws on it. Nil while it is the owner's alone.
    @Published private(set) var sharedHeight: CGFloat?
    /// The normal size of text on somebody else's canvas.
    @Published private var sharedText: CGFloat?
    /// Who draws here.
    private(set) var me = CanvasThing.Maker.owner
    /// In a session, what the IDs of new things begin with, as nobody else may take the same one.
    private var first: String?
    /// Drawing waits: nobody takes what is drawn now, or it isn't here yet.
    @Published var isWaiting = false
    /// Somebody here or an AI changed its things.
    var changed: (CanvasThing.Maker) -> Void = { _ in }
    @Published private(set) var isOpen = false
    /// The message in which the agent writes a block right now.
    @Published private var writing: String?
    @Published private var voice: Voice?
    /// How high the voice AI was told it is.
    private var told: CGFloat = 0
    /// The agent's things that are on the canvas and come into sight only now, one after the other.
    @Published private(set) var coming: [String] = []
    /// Its picture is being made.
    @Published var isSending = false
    @Published private(set) var tool = Tool.pen
    @Published private(set) var selected: String?
    @Published var panel: Panel?
    /// The mouse moves something, or something is typed.
    @Published private(set) var isBusy = false
    /// What was chosen last, for the next thing.
    @Published private(set) var ink = CanvasThing.Ink.black
    @Published private(set) var wide = CanvasThing.Wide.medium
    @Published private(set) var dash = CanvasThing.Dash.solid
    /// Those in the row. A guest starts with one of their own.
    private(set) var pens = Ink.pens
    /// The room for the paper in the window.
    var room = NSSize.zero
    weak var paperView: CanvasPaper?
    /// Opens the window, or closes it.
    var showWindow: (Bool) -> Void = { _ in }

    /// The owner opened it or changed something, which a discussion wants to know.
    var used: () -> Void = {}
    /// Everything comes into sight at once.
    var isStill = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private let store: EarlierMessages
    private let clock: () -> Date
    @Published private var steps: [Step] = []
    @Published private var undone: [Step] = []
    /// Every block that was read here, also before Clear.
    private var taken: Set<ChatCanvas.Block> = []
    /// The newest state of each message that was looked at for blocks.
    private var looked: [String: String] = [:]
    /// What the chat had when it was opened is known, so a block that is new now comes in front of the owner's eyes.
    private var isLive = false
    private var play: Timer?

    init(store: EarlierMessages, clock: @escaping () -> Date = Date.init) { (self.store, self.clock) = (store, clock) }

    /// In milliseconds since 1970.
    var now: Int { Int(clock().timeIntervalSince1970 * 1000) }

    // MARK: - Its chat and its window

    func show(_ chat: EarlierMessages.ChatID?) {
        guard chat != self.chat else { return }
        close()
        paperView?.letGo()
        (self.chat, sharedHeight) = (nil, nil)
        canvas = chat.map(store.canvas) ?? ChatCanvas()
        self.chat = chat
        (sharedText, me, first, isWaiting, pens) = (nil, .owner, nil, false, Ink.pens)
        (steps, undone, taken, looked, isLive) = ([], [], Set(canvas.drawings.map(\.block)), [:], false)
        (writing, coming, voice, told) = (nil, [], nil, 0)
    }

    /// Goes on where another one was with the same chat.
    func goOn(from other: OpenCanvas) {
        show(other.chat)
        (voice, told, sharedHeight) = (other.voice, other.told, other.sharedHeight)
        if paperView == nil { room = other.room }
    }

    func open() {
        guard chat != nil else { return }
        isOpen = true
        showWindow(true)
        takeKeyboard()
        used()
    }

    /// For Delete, Return and Undo.
    private func takeKeyboard() {
        if let paperView { paperView.window?.makeFirstResponder(paperView) }
    }

    /// The canvas stays with its chat.
    func close() {
        guard isOpen else { return }
        finish()
        (isOpen, tool, panel, selected, ink, wide, dash) = (false, .pen, nil, nil, .black, .medium, .solid)
        showWindow(false)
    }

    /// Puts what is typed on the canvas now.
    func finish() { paperView?.finish() }

    private func change(to new: ChatCanvas, by maker: CanvasThing.Maker) {
        let old = canvas.things
        canvas = new
        if new.things != old { changed(maker) }
    }

    // MARK: - Everybody in the discussion

    /// From now on it has the same height for all, and what an AI was told still fits.
    func drawTogether() { sharedHeight = max(sheet.height, told, canvas.sent?.height ?? 0) }
    func drawAlone() { (sharedHeight, isWaiting) = (nil, false) }

    /// From now on it is a session's canvas, and this device has this uid.
    func join(as uid: UInt32, isOwner: Bool, pen: Ink = .black) {
        let first = (isOwner ? "o" : "") + "\(uid)-"
        guard first != self.first else { return }
        (self.first, me, ink, pens) = (first, isOwner ? .owner : .guest(uid), pen, Ink.pens.contains(pen) ? Ink.pens : [pen] + Ink.pens)
    }

    /// As another device keeps it, with what was drawn here on top.
    func show(_ sheet: CanvasSheet) {
        var new = canvas
        let old = Dictionary(canvas.things.map { ($0.id, $0) }) { first, _ in first }
        new.things = sheet.things.map { thing in
            var thing = thing
            // The others don't have these.
            if let old = old[thing.id] { (thing.at, thing.took) = (old.at, old.took) }
            return thing
        }
        (sharedHeight, sharedText) = (sheet.height, sheet.text)
        canvas = new
        if let selected, sheet[selected] == nil { self.selected = nil }
    }

    /// A guest only what is their own.
    func mayChange(_ thing: CanvasThing) -> Bool { me == .owner || thing.by == me }

    /// What somebody else drew, as far as the rules allow.
    func draw(_ changes: [Any], by guest: CanvasThing.Maker) -> [[String: Any]] {
        var sheet = sheet, new = canvas
        let taken = sheet.draw(changes, by: guest, at: now)
        guard !taken.isEmpty else { return [] }
        new.things = sheet.things
        new.sent?.isChanged = true
        canvas = new
        if let selected, sheet[selected] == nil { self.selected = nil }
        used()
        return taken
    }

    // MARK: - The paper

    /// Where it lies. It has the room's width, and less only when a thing from a higher one would be out of sight.
    var paper: NSRect { paper(in: room) }

    func paper(in room: NSSize) -> NSRect {
        if let sharedHeight {
            let width = min(room.width, room.height * 1000 / sharedHeight)
            return NSRect(x: (room.width - width) / 2, y: 0, width: width, height: width * sharedHeight / 1000)
        }
        let width = min(room.width, room.height * 1000 / max(lowest - 1, 1))
        return NSRect(x: (room.width - width) / 2, y: 0, width: width, height: room.height)
    }

    /// An arrow on two things finds its way by itself.
    private func low(_ thing: CanvasThing) -> CGFloat {
        let sheet = CanvasSheet(things: [], height: 0, text: text)
        guard thing.kind == .arrow else { return sheet.rect(thing).maxY + (thing.kind == .words ? 0 : sheet.stroke(thing.wide) / 2) }
        return [thing.from, thing.to].map { if case .at(let place) = $0 { place.y } else { 0 } }.max() ?? 0
    }

    var sheet: CanvasSheet {
        let paper = paper
        return CanvasSheet(things: canvas.things, height: sharedHeight ?? (paper.width > 0 ? paper.height * 1000 / paper.width : canvas.sent?.height ?? 650), text: text)
    }

    /// New things are as large as its text.
    var text: CGFloat { sharedText ?? 22 }
    var k: CGFloat { text / 22 }

    // MARK: - The steps

    /// Does something as one step.
    private func step(_ change: (inout ChatCanvas) -> Void) {
        var new = canvas
        change(&new)
        func byID(_ canvas: ChatCanvas) -> [String: CanvasThing] { Dictionary(canvas.things.map { ($0.id, $0) }) { first, _ in first } }
        let was = byID(canvas), now = byID(new)
        let touched = Set(was.keys).union(now.keys).filter { was[$0] != now[$0] }
        guard !touched.isEmpty else { return }
        let before = Step.Side(was.filter { touched.contains($0.key) }, canvas.things.map(\.id))
        let after = Step.Side(now.filter { touched.contains($0.key) }, new.things.map(\.id))
        steps.append(Step(touched: touched, before: before, after: after))
        undone = []
        new.sent?.isChanged = true
        self.change(to: new, by: me)
        if let selected, now[selected] == nil { self.selected = nil }
        takeKeyboard()
        used()
    }

    /// Puts a thing in place of what it was, unless the agent took it away meanwhile.
    func put(_ thing: CanvasThing) {
        step { canvas in
            if let index = canvas.things.firstIndex(where: { $0.id == thing.id }) { canvas.things[index] = thing }
        }
    }

    /// Puts a new thing on top, under the next number or an ID that was never there.
    @discardableResult
    func add(_ thing: CanvasThing) -> String {
        var thing = thing
        step { canvas in
            repeat {
                if let first { thing.id = first + String(UInt32.random(in: 0...UInt32.max), radix: 36) } else {
                    thing.id = String(canvas.next)
                    canvas.next += 1
                }
            } while canvas.things.contains { $0.id == thing.id }
            canvas.things.append(thing)
        }
        return thing.id
    }

    func remove(_ ids: Set<String>) {
        var sheet = sheet
        sheet.remove(ids)
        step { $0.things = sheet.things }
    }

    /// Starts a new canvas.
    func clear() {
        finish()
        let old = canvas
        guard !old.things.isEmpty else { return }
        step { $0 = ChatCanvas() }
        steps[steps.count - 1].other = old
        (writing, coming) = (nil, [])
    }

    /// Everything of the AI that drew last.
    func takeBack() {
        finish()
        let drawer = drawer
        remove(Set(canvas.things.filter { $0.by == drawer }.map(\.id)))
    }

    var canStepBack: Bool { !steps.isEmpty }
    var canStepForward: Bool { !undone.isEmpty }

    func stepBack() {
        finish()
        if let step = steps.popLast() { undone.append(take(step, from: step.after, to: step.before, isBack: true)) }
    }

    func stepForward() {
        finish()
        if let step = undone.popLast() { steps.append(take(step, from: step.before, to: step.after, isBack: false)) }
    }

    private func take(_ step: Step, from: Step.Side, to: Step.Side, isBack: Bool) -> Step {
        var step = step, new = canvas
        let old = sheet
        if let other = step.other {
            (step.other, new.next, new.sent, new.drawings, new.last) = (canvas, other.next, other.sent, other.drawings, other.last)
            // What the agent drew since then stays.
            if isBack { (new.sent, new.drawings, new.last) = (other.sent ?? canvas.sent, other.drawings + canvas.drawings, canvas.last ?? other.last) }
        } else { new.sent?.isChanged = true }
        let now = Dictionary(canvas.things.map { ($0.id, $0) }) { first, _ in first }
        // A thing that the agent took away meanwhile, or made anew, is the agent's step.
        let touched = step.touched.filter { id in
            guard let here = now[id], let left = from.things[id] else { return now[id] == nil && from.things[id] == nil }
            return here.at == left.at
        }
        new.things.removeAll { touched.contains($0.id) && to.things[$0.id] == nil }
        for id in touched {
            guard let index = new.things.firstIndex(where: { $0.id == id }), let left = from.things[id], let thing = to.things[id] else { continue }
            new.things[index].take(from: left, to: thing)
        }
        for (place, id) in to.order.enumerated() where touched.contains(id) && now[id] == nil {
            let below = to.order[..<place].last { before in new.things.contains { $0.id == before } }
            let index = below.flatMap { below in new.things.firstIndex { $0.id == below } }.map { $0 + 1 } ?? 0
            if let thing = to.things[id] { new.things.insert(thing, at: index) }
        }
        let ids = Set(new.things.map(\.id))
        for index in new.things.indices {
            let here = now[new.things[index].id]
            new.things[index].from = kept(new.things[index].from, ids, else: here?.from, old)
            new.things[index].to = kept(new.things[index].to, ids, else: here?.to, old)
        }
        change(to: new, by: me)
        if let selected, !ids.contains(selected) { self.selected = nil }
        return step
    }

    /// An arrow's end on a thing that is gone stays where the arrow has it now, or in the middle of the thing.
    private func kept(_ end: CanvasThing.End?, _ ids: Set<String>, else now: CanvasThing.End?, _ old: CanvasSheet) -> CanvasThing.End? {
        guard case .on(let id) = end, !ids.contains(id) else { return end }
        if case .at = now { return now }
        let place = old[id].map(old.rect) ?? CGRect(x: 0, y: 0, width: 1000, height: old.height)
        return .at(CanvasSheet.tenth(CGPoint(x: place.midX, y: place.midY)))
    }

    // MARK: - Tools

    func use(_ tool: Tool) {
        finish()
        (self.tool, panel) = (tool, nil)
        if tool != .select { selected = nil }
    }

    func setBusy(_ busy: Bool) { if isBusy != busy { isBusy = busy } }

    func select(_ id: String?) { if selected != id { selected = id } }

    var selection: CanvasThing? { selected.flatMap { id in canvas.things.first { $0.id == id } } }

    /// A pen gives the selected thing its colour, and else it is the one to draw with.
    func use(_ ink: CanvasThing.Ink) {
        finish()
        self.ink = ink
        if selection != nil { change { $0.ink = ink } } else { tool = .pen }
    }

    func use(_ wide: CanvasThing.Wide) {
        self.wide = wide
        change { if $0.kind != .words { $0.wide = wide == .medium ? nil : wide } }
    }

    func use(_ dash: CanvasThing.Dash) {
        self.dash = dash
        change { if $0.kind != .words { $0.dash = dash == .solid ? nil : dash } }
    }

    func use(_ form: CanvasThing.Form) {
        change { if $0.kind == .arrow { $0.form = form == .straight ? nil : form } }
    }

    private func change(_ change: (inout CanvasThing) -> Void) {
        guard var thing = selection else { return }
        change(&thing)
        put(thing)
    }

    /// A new thing, begun now and as the tools are set.
    func new(_ kind: CanvasThing.Kind) -> CanvasThing {
        var thing = CanvasThing(kind, id: Self.new, by: me)
        thing.at = now
        thing.ink = ink == .black ? nil : ink
        if kind != .words { (thing.wide, thing.dash) = (wide == .medium ? nil : wide, dash == .solid ? nil : dash) }
        return thing
    }

    /// Adds a thing that the owner may want to change next.
    func addSelected(_ thing: CanvasThing) {
        tool = .select
        selected = add(thing)
    }

    /// A shape's thing around a place.
    func make(_ shape: Shape, at place: CGPoint) -> CanvasThing {
        var thing: CanvasThing
        func side(_ far: CGFloat) -> CanvasThing.End { .at(CanvasSheet.tenth(CGPoint(x: place.x + far * k, y: place.y))) }
        switch shape {
        case .box: thing = new(.box); (thing.w, thing.h) = (180 * k, 100 * k)
        case .circle: thing = new(.circle); (thing.w, thing.h) = (160 * k, 110 * k)
        case .arrow: thing = new(.arrow); (thing.from, thing.to) = (side(-90), side(90))
        case .text: thing = new(.words); (thing.words, thing.size) = ("Text", 26 * k)
        case .emoji(let emoji): thing = new(.words); (thing.words, thing.size) = (emoji, 72 * k)
        }
        guard shape != .arrow else { return thing }
        let size = sheet.rect(thing).size
        (thing.x, thing.y) = (CanvasSheet.tenth(place.x - size.width / 2), CanvasSheet.tenth(place.y - size.height / 2))
        return thing
    }

    /// A shape's button was pressed: it stands in the middle, each next one a little lower and to the right.
    func press(_ shape: Shape) {
        guard shape != .text else { return use(.text) }
        finish()
        let next = CGFloat(canvas.things.count % 6) * text, sheet = sheet
        addSelected(sheet.onPaper(make(shape, at: CGPoint(x: 470 + next, y: sheet.height / 2 - 35 + next))))
    }

    /// What the tools show: the selected thing's, or else what comes next.
    var shownInk: CanvasThing.Ink? {
        if let selection { return selection.shownInk }
        return tool == .pen ? ink : nil
    }
    var shownWide: CanvasThing.Wide { lined.map { $0.wide ?? .medium } ?? wide }
    var shownDash: CanvasThing.Dash { lined.map { $0.dash ?? .solid } ?? dash }
    private var lined: CanvasThing? { selection.flatMap { $0.kind == .words ? nil : $0 } }

    // MARK: - The voice AI

    /// Its changes, as they come.
    func draw(_ changes: String) {
        guard chat != nil else { return }
        take((try? JSONSerialization.jsonObject(with: Data(changes.utf8))) as? [Any] ?? [], isLast: false)
    }

    /// All of a drawing has come.
    func endDrawing() -> (drawn: Int, out: Int) {
        guard let late = voice?.late else { return (0, 0) }
        take(late, isLast: true)
        defer { voice = nil }
        return voice.map { ($0.drawn, $0.out) } ?? (0, 0)
    }

    private func take(_ changes: [Any], isLast: Bool) {
        var voice = voice ?? Voice(), sheet = sheet, new = canvas
        sheet.height = max(sheet.height, told)
        for change in changes {
            switch sheet.take(change, by: .voice, at: now) {
            case .drawn: (voice.drawn, new.last) = (voice.drawn + 1, .voice)
            case .waits where !isLast: voice.late.append(change)
            case .out, .waits: voice.out += 1
            }
        }
        self.voice = voice
        new.things = sheet.things
        change(to: new, by: .voice)
        if let selected, sheet[selected] == nil { self.selected = nil }
    }

    /// What it sees: the list of the things, and a picture where somebody drew by hand.
    @MainActor func see(_ then: @escaping @MainActor (String) -> Void) {
        let sheet = sheet, list = String(sheet.list(for: .voice).dropLast(2))
        told = sheet.height
        guard sheet.things.contains(where: { !$0.by.isAI && $0.kind == .line }) else { return then(list + "}") }
        Task.detached(priority: .userInitiated) {
            let sizes: [CGFloat] = [800, 400]
            let picture = sizes.lazy.compactMap { sheet.png(wide: $0)?.base64EncodedString() }.first { $0.utf8.count <= 160_000 }
            await then(list + (picture.map { ",\"picture\":\"\($0)\"" } ?? "") + "}")
        }
    }

    // MARK: - The agent

    /// The canvas goes to the agent with this message.
    func sent(_ message: String, as request: String) {
        isLive = true
        var sent = canvas.sent ?? .init(requests: [:], height: 0)
        (sent.height, sent.isChanged) = (sheet.height, false)
        if !sent.isSeen { sent.requests[message] = request }
        canvas.sent = sent
    }

    /// Its message went out as another request.
    func follow(_ message: String, as request: String) {
        if let old = canvas.sent?.requests[message], old != request { canvas.sent?.requests[message] = request }
    }

    /// Draws what is new of the agent's blocks after the message the canvas went with. `isWriting`: the newest message isn't done.
    func read(_ messages: [AgentChatWire], writing isWriting: Bool) {
        let message = draw(messages, isWriting)
        if writing != message { writing = message }
        isLive = true
    }

    /// The newest message, while it has a block without its end.
    private func draw(_ messages: [AgentChatWire], _ isWriting: Bool) -> String? {
        guard let sent = canvas.sent else { return nil }
        var new = canvas, first = 0
        if let index = messages.firstIndex(where: { $0.role == "user" && $0.requestId.map(sent.requests.values.contains) == true }) {
            first = index + 1
            if !sent.isSeen {
                new.sent?.requests = sent.requests.filter { $0.value == messages[index].requestId }
                new.sent?.isSeen = true
            }
        } else if !sent.isSeen { return nil }

        // The agent was told how high it is. The window may have changed since.
        var sheet = sheet, writing: String?
        sheet.height = max(sheet.height, sent.height)
        for (index, message) in messages.enumerated().dropFirst(first) where message.role == "assistant" {
            guard let id = message.messageId else { continue }
            let isLast = index == messages.count - 1, state = message.conversationId + "\(message.sequence ?? 0)"
            guard looked[id] != state || isLast else { continue }
            looked[id] = state
            for (number, block) in message.canvasBlocks.enumerated() {
                let place = ChatCanvas.Block(message: id, number: number)
                guard block.isWhole else { writing = isLast && isWriting ? id : nil; continue }
                guard taken.insert(place).inserted else { continue }
                let outcome = sheet.take(block.text, at: now)
                new.drawings.append(.init(block: place, things: outcome?.things, out: outcome?.out ?? 0))
                if let things = outcome?.things, things > 0 { new.last = .agent }
            }
        }
        let old = Set(canvas.things.map(\.id))
        if isLive, !isStill() { bring(sheet.things.map(\.id).filter { !old.contains($0) }) }
        new.things = sheet.things
        if new != canvas { change(to: new, by: .agent) }
        if let selected, sheet[selected] == nil { self.selected = nil }
        return writing
    }

    private func bring(_ things: [String]) {
        guard !things.isEmpty else { return }
        coming += things
        play?.invalidate()
        let all = coming, start = Date(), each = min(0.15, 2 / Double(all.count))
        let play = Timer(timeInterval: each, repeats: true) { [weak self] play in
            // A busy Mac leaves some of these out.
            if self?.coming.isEmpty == false { self?.coming = Array(all.dropFirst(Int(Date().timeIntervalSince(start) / each))) }
            if self?.coming.isEmpty != false { play.invalidate() }
        }
        RunLoop.main.add(play, forMode: .common)
        self.play = play
    }

    var isAgentDrawing: Bool { writing != nil || !coming.isEmpty }
    var isDrawing: Bool { voice != nil || isAgentDrawing }

    /// The AI that draws now, or else the one that drew last, of those that have something here.
    var drawer: CanvasThing.Maker? {
        guard !isDrawing else { return voice != nil ? .voice : .agent }
        return [canvas.last, .agent, .voice].compactMap { $0 }.first { by in canvas.things.contains { $0.by == by } }
    }

    /// What can be seen of it now.
    var visible: [CanvasThing] { coming.isEmpty ? canvas.things : canvas.things.filter { !coming.contains($0.id) } }

    /// What stands in the chat for the blocks of a message.
    enum Mark: Equatable {
        /// The canvas as it is now, under it these words.
        case card(String)
        /// Words that open it.
        case line(String)
        case note(String)
    }

    func marks(_ message: String, _ blocks: [CanvasBlocks.Block], agent: String) -> [Mark] {
        let own = canvas.drawings.filter { $0.block.message == message }, drawn = own.filter { $0.things != nil }
        let newest = writing ?? canvas.drawings.last { $0.things != nil }?.block.message
        var marks: [Mark] = []
        if message == newest {
            let words: String
            if isAgentDrawing { words = "\(agent) is drawing" }
            else if canvas.sent?.isChanged == true { words = "\(agent) hasn’t seen your changes" }
            else {
                let things = drawn.reduce(0) { $0 + ($1.things ?? 0) }, out = drawn.reduce(0) { $0 + $1.out }
                words = Self.drew(agent, things, out: out)
            }
            marks.append(.card(words))
        } else if !drawn.isEmpty { marks.append(.line(CanvasBlocks.only)) }
        else if own.isEmpty, blocks.contains(where: \.isWhole) { marks.append(.note("\(agent) drew on a canvas.")) }
        if own.count > drawn.count || message != writing && blocks.contains(where: { !$0.isWhole }) {
            marks.append(.note("\(agent)’s drawing couldn’t be read."))
        }
        return marks
    }

    static func drew(_ who: String, _ things: Int, out: Int = 0) -> String {
        if things == 0, out == 0 { return "\(who) changed the canvas" }
        let drew = things > 0 ? "\(who) drew \(things) \(things == 1 ? "thing" : "things")" : nil
        let left = out > 0 ? "\(out) \(out == 1 ? "change" : "changes") didn’t fit." : nil
        return [drew, left].compactMap { $0 }.joined(separator: ". ")
    }

    // MARK: - Files

    /// Its picture, and the list of its things.
    private var files: [ChatFileSource] {
        let sheet = sheet
        return [ChatFileSource(name: ChatCanvas.picture) { sheet.png() }, ChatFileSource(text: sheet.list, name: ChatCanvas.list)]
    }

    /// Copies of them to send.
    func drafts() async throws -> [ChatFileDraft] {
        let sources = files
        return try await Task.detached(priority: .userInitiated) {
            var drafts: [ChatFileDraft] = []
            do {
                for source in sources { drafts.append(try await source.draft()) }
                return drafts
            } catch {
                drafts.forEach { $0.discard() }
                throw error
            }
        }.value
    }
}

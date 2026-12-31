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
    }
    /// One of the agent's blocks: the message and its number in it.
    struct Block: Codable, Hashable {
        let message: String
        let number: Int
    }

    var things: [CanvasThing] = []
    /// The next number for one of the owner's things.
    var next = 1
    var sent: Sent?
    /// The agent's blocks it has, each with how many of its changes didn't fit.
    var taken: [Block: Int] = [:]
}

/// The canvas of the open chat, also while its window is closed.
final class OpenCanvas: ObservableObject {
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

    /// The name of a thing that isn't on the canvas yet.
    static let new = "new"

    private(set) var chat: EarlierMessages.ChatID?
    @Published private(set) var canvas = ChatCanvas() {
        didSet {
            guard canvas != oldValue else { return }
            if canvas.things != oldValue.things { lowest = canvas.things.map(low).max() ?? 0 }
            if let chat { store.keep(canvas, in: chat) }
        }
    }
    /// The height that its things need.
    private var lowest: CGFloat = 0
    @Published private(set) var isOpen = false
    /// The agent writes a block right now.
    @Published private(set) var isAgentDrawing = false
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
    /// The room for the paper in the window.
    var room = NSSize.zero
    weak var paperView: CanvasPaper?
    /// Opens the window, or closes it.
    var showWindow: (Bool) -> Void = { _ in }

    private let store: EarlierMessages
    private let clock: () -> Date
    @Published private var steps: [Step] = []
    @Published private var undone: [Step] = []
    /// Every block that was drawn here, also before Clear.
    private var drawn: Set<ChatCanvas.Block> = []
    /// The newest state of each message that was looked at for blocks.
    private var looked: [String: String] = [:]

    init(store: EarlierMessages, clock: @escaping () -> Date = Date.init) { (self.store, self.clock) = (store, clock) }

    /// In milliseconds since 1970.
    var now: Int { Int(clock().timeIntervalSince1970 * 1000) }

    // MARK: - Its chat and its window

    func show(_ chat: EarlierMessages.ChatID?) {
        guard chat != self.chat else { return }
        close()
        paperView?.letGo()
        self.chat = nil
        canvas = chat.map(store.canvas) ?? ChatCanvas()
        self.chat = chat
        (steps, undone, drawn, looked, isAgentDrawing) = ([], [], Set(canvas.taken.keys), [:], false)
    }

    func open() {
        guard chat != nil else { return }
        isOpen = true
        showWindow(true)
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

    // MARK: - The paper

    /// Where it lies. It has the room's width, and less only when a thing from a higher one would be out of sight.
    var paper: NSRect { paper(in: room) }

    func paper(in room: NSSize) -> NSRect {
        let width = min(room.width, room.height * 1000 / max(lowest - 1, 1))
        return NSRect(x: (room.width - width) / 2, y: 0, width: width, height: room.height)
    }

    /// An arrow on two things finds its way by itself.
    private func low(_ thing: CanvasThing) -> CGFloat {
        let sheet = CanvasSheet(things: [], height: 0)
        guard thing.kind == .arrow else { return sheet.rect(thing).maxY + (thing.kind == .words ? 0 : sheet.stroke(thing.wide) / 2) }
        return [thing.from, thing.to].map { if case .at(let place) = $0 { place.y } else { 0 } }.max() ?? 0
    }

    var sheet: CanvasSheet {
        let paper = paper
        return CanvasSheet(things: canvas.things, height: paper.width > 0 ? paper.height * 1000 / paper.width : canvas.sent?.height ?? 650)
    }

    // MARK: - The owner's steps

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
        canvas = new
        if let selected, now[selected] == nil { self.selected = nil }
    }

    /// Puts a thing in place of what it was, unless the agent took it away meanwhile.
    func put(_ thing: CanvasThing) {
        step { canvas in
            if let index = canvas.things.firstIndex(where: { $0.id == thing.id }) { canvas.things[index] = thing }
        }
    }

    /// Puts a new thing on top, under the owner's next number.
    @discardableResult
    func add(_ thing: CanvasThing) -> String {
        var thing = thing
        step { canvas in
            repeat { thing.id = String(canvas.next); canvas.next += 1 } while canvas.things.contains { $0.id == thing.id }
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
        isAgentDrawing = false
    }

    func takeBack() {
        finish()
        remove(Set(canvas.things.filter { $0.by == .agent }.map(\.id)))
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
        if let other = step.other {
            (step.other, new.next, new.sent, new.taken) = (canvas, other.next, other.sent, other.taken)
            // What the agent drew since then stays.
            if isBack { (new.sent, new.taken) = (other.sent ?? canvas.sent, other.taken.merging(canvas.taken) { old, _ in old }) }
        }
        let now = Dictionary(canvas.things.map { ($0.id, $0) }) { first, _ in first }
        // A thing that the agent took away meanwhile, or made anew, is the agent's step.
        let touched = step.touched.filter { (now[$0] == nil) == (from.things[$0] == nil) }
        new.things.removeAll { touched.contains($0.id) && to.things[$0.id] == nil }
        for id in touched where to.things[id] != nil {
            if let index = new.things.firstIndex(where: { $0.id == id }) { new.things[index] = to.things[id]! }
        }
        for (place, id) in to.order.enumerated() where touched.contains(id) && now[id] == nil {
            let below = to.order[..<place].last { before in new.things.contains { $0.id == before } }
            let index = below.flatMap { below in new.things.firstIndex { $0.id == below } }.map { $0 + 1 } ?? 0
            if let thing = to.things[id] { new.things.insert(thing, at: index) }
        }
        let ids = Set(new.things.map(\.id))
        for index in new.things.indices {
            let old = now[new.things[index].id]
            new.things[index].from = kept(new.things[index].from, ids, else: old?.from)
            new.things[index].to = kept(new.things[index].to, ids, else: old?.to)
        }
        canvas = new
        if let selected, !ids.contains(selected) { self.selected = nil }
        return step
    }

    /// An arrow's end on a thing that is gone stays where the arrow has it now.
    private func kept(_ end: CanvasThing.End?, _ ids: Set<String>, else now: CanvasThing.End?) -> CanvasThing.End? {
        guard case .on(let id) = end, !ids.contains(id) else { return end }
        if case .at = now { return now }
        return .at(CGPoint(x: 500, y: sheet.height / 2))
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

    /// A new thing of the owner's, begun now and as the tools are set.
    func new(_ kind: CanvasThing.Kind) -> CanvasThing {
        var thing = CanvasThing(kind, id: Self.new)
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
        func side(_ far: CGFloat) -> CanvasThing.End { .at(CanvasSheet.tenth(CGPoint(x: place.x + far, y: place.y))) }
        switch shape {
        case .box: thing = new(.box); (thing.w, thing.h) = (180, 100)
        case .circle: thing = new(.circle); (thing.w, thing.h) = (160, 110)
        case .arrow: thing = new(.arrow); (thing.from, thing.to) = (side(-90), side(90))
        case .text: thing = new(.words); (thing.words, thing.size) = ("Text", 26)
        case .emoji(let emoji): thing = new(.words); (thing.words, thing.size) = (emoji, 72)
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
        let next = CGFloat(canvas.things.count % 6) * 22, sheet = sheet
        addSelected(sheet.onPaper(make(shape, at: CGPoint(x: 470 + next, y: sheet.height / 2 - 35 + next))))
    }

    /// What the tools show: the selected thing's, or else what comes next.
    var shownInk: CanvasThing.Ink? {
        if let selection { return selection.ink ?? (selection.by == .owner ? .black : .purple) }
        return tool == .pen ? ink : nil
    }
    var shownWide: CanvasThing.Wide { lined.map { $0.wide ?? .medium } ?? wide }
    var shownDash: CanvasThing.Dash { lined.map { $0.dash ?? .solid } ?? dash }
    private var lined: CanvasThing? { selection.flatMap { $0.kind == .words ? nil : $0 } }

    // MARK: - The agent

    var agentThings: Int { canvas.things.count { $0.by == .agent } }

    /// The canvas goes to the agent with this message.
    func sent(_ message: String, as request: String) {
        guard canvas.sent?.isSeen != true else { canvas.sent?.height = sheet.height; return }
        canvas.sent = .init(requests: canvas.sent?.requests ?? [:], height: sheet.height)
        canvas.sent?.requests[message] = request
    }

    /// Its message went out as another request.
    func follow(_ message: String, as request: String) {
        if let old = canvas.sent?.requests[message], old != request { canvas.sent?.requests[message] = request }
    }

    /// Draws what is new of the agent's blocks after the message the canvas went with. `writing`: the newest message isn't done.
    func read(_ messages: [AgentChatWire], writing: Bool) {
        let isDrawing = draw(messages, writing)
        if isAgentDrawing != isDrawing { isAgentDrawing = isDrawing }
    }

    /// True while the newest message has a block without its end.
    private func draw(_ messages: [AgentChatWire], _ writing: Bool) -> Bool {
        guard let sent = canvas.sent else { return false }
        var new = canvas, first = 0
        if let index = messages.firstIndex(where: { $0.role == "user" && $0.requestId.map(sent.requests.values.contains) == true }) {
            first = index + 1
            if !sent.isSeen {
                new.sent?.requests = sent.requests.filter { $0.value == messages[index].requestId }
                new.sent?.isSeen = true
            }
        } else if !sent.isSeen { return false }

        // The agent was told how high it is. The window may have changed since.
        var sheet = sheet, isDrawing = false
        sheet.height = max(sheet.height, sent.height)
        for (index, message) in messages.enumerated().dropFirst(first) where message.role == "assistant" {
            guard let id = message.messageId else { continue }
            let isLast = index == messages.count - 1, state = message.conversationId + "\(message.sequence ?? 0)"
            guard looked[id] != state || isLast else { continue }
            looked[id] = state
            for (number, block) in message.canvasBlocks.enumerated() {
                let place = ChatCanvas.Block(message: id, number: number)
                guard block.isWhole else { isDrawing = isLast && writing; continue }
                guard !drawn.contains(place), let outcome = sheet.take(block.text, at: now) else { continue }
                drawn.insert(place)
                new.taken[place] = outcome.out
            }
        }
        new.things = sheet.things
        if new != canvas { canvas = new }
        if let selected, sheet[selected] == nil { self.selected = nil }
        return isDrawing
    }

    // MARK: - Files

    /// Its picture, and the list of its things.
    var files: [ChatFileSource] {
        let sheet = sheet
        return [ChatFileSource(name: ChatCanvas.picture) { sheet.png() }, ChatFileSource(text: sheet.list, name: ChatCanvas.list)]
    }
}

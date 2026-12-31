import Combine
import Foundation

/// What carries both voices: Agora's channel, with the microphone.
@MainActor public protocol RemoteTalkVoice: AnyObject {
    /// The channel's data stream.
    var received: (Data) -> Void { get set }
    /// It can't go on, and why.
    var failed: (String) -> Void { get set }
    func join(_ started: RemoteTalkReply.Started)
    func setMuted(_ muted: Bool)
    func leave()
}

/// The agent's chat, as this device has it.
@MainActor public protocol RemoteTalkChat: AnyObject {
    var context: RemoteTalkContext { get }
    /// No turn runs, and the chat has something that `context` didn't have when it was read last.
    var hasNews: Bool { get }
    /// The approvals that wait on their cards.
    var approvals: Set<String> { get }
    /// Sends it like a message of the user's, who can try it again or cancel it there.
    func send(_ text: String) throws -> String
    func delivery(of message: String) -> RemoteTalkDelivery
}

public enum RemoteTalkDelivery: Equatable, Sendable {
    case sending
    case failed(String)
    case delivered
    /// The agent's turn has ended, with its last message.
    case done(String)
    /// Cancelled in the chat.
    case withdrawn
}

@MainActor public protocol RemoteTalkLink: AnyObject {
    var heard: (RemoteTalkReply) -> Void { get set }
    func start(about: String, agent: String, chat: String, language: String, canvas: Bool)
    func send(_ request: RemoteTalkRequest)
    func stop()
}

extension RemoteTalkSocket: RemoteTalkLink {}

/// A real-time discussion about one agent's work. The voice AI talks only with the user. What it wants to tell the
/// agent goes through here, and the user's yes is checked here.
@MainActor
public final class RemoteTalk: ObservableObject {
    public enum State: Equatable { case starting, on, over(String) }
    public enum Activity: Equatable { case starting, listening, speaking, drawing, asking, confirming, muted }

    public struct Card: Equatable {
        /// A failed one stands in the chat, with Try Again.
        public enum State: Equatable { case open, sending, sent, failed(String) }
        public var text: String
        public var state: State
        /// The canvas goes along.
        public var hasCanvas = false
    }

    /// Something the voice AI draws on the canvas.
    public struct Drawing: Equatable {
        public var isDone = false
        public var drawn = 0
        public var leftOut = 0
    }

    public struct Entry: Identifiable, Equatable {
        public enum Item: Equatable {
            case user(String), voice(String), card(Card), drawing(Drawing)
            /// Lines.
            case asked(String), news(String), trouble(String)
        }
        public let id: Int
        public var item: Item
    }

    /// Something of the discussion's that went to the agent.
    private struct Sent {
        let message: String
        let entry: Int
        let isQuestion: Bool
        /// The tool call that waits for the host's answer, and until when.
        var call: (id: String, until: Date)?
        var byHand = false
        var delivery = RemoteTalkDelivery.sending
    }

    /// So long without a word, and the voice asks whether the user is still there.
    static let quiet: TimeInterval = 60
    /// So long without an answer to that, and the discussion ends.
    static let quietAfterAsking: TimeInterval = 20
    /// The Station waits 15 seconds for a call's result.
    static let answerTime: TimeInterval = 10
    static let mostTold = 4_000
    /// An interrupted drawing has no end. So long without a change, and it counts as done.
    static let drawingTime: TimeInterval = 5

    @Published public private(set) var state = State.starting
    @Published public private(set) var entries: [Entry] = []
    @Published public private(set) var isMuted = false
    /// The newest message the voice AI knows of.
    @Published public private(set) var knownUpTo: Date?
    @Published public private(set) var startedAt: Date?
    @Published private var isSpeaking = false
    @Published private var sent: [Sent] = []

    public let agent: String
    private let chat: RemoteTalkChat, canvas: RemoteTalkCanvas?, voice: RemoteTalkVoice, link: RemoteTalkLink
    private let now: () -> Date
    private var words = RemoteTalkWords()
    private var turns: [Int: Int] = [:], answers: [Int: Int] = [:]
    private var next = 0
    private var newestTurn = -1
    /// The user's turns up to here were before the card's words, so they aren't a yes to them.
    private var beforeCard = -1
    private var lastWords = Date()
    /// The voice has asked whether the user is still there.
    private var wasAsked = false
    private var known = ""
    private var approvals: Set<String> = []
    /// The voice AI may see the canvas: the owner opened it, or it asked for it.
    private var sees = false
    /// The newest drawing's call, its entry, and when its last change came.
    private var drawing: (call: String, entry: Int, last: Date)?
    private var clock: Task<Void, Never>?

    public init(chat: RemoteTalkChat, canvas: RemoteTalkCanvas? = nil, voice: RemoteTalkVoice, link: RemoteTalkLink, now: @escaping () -> Date = Date.init) {
        (self.chat, self.canvas, self.voice, self.link, self.now) = (chat, canvas, voice, link, now)
        agent = chat.context.agent
    }

    public var isOver: Bool { if case .over = state { true } else { false } }

    public var activity: Activity {
        if state == .starting { return .starting }
        if isMuted { return .muted }
        if isDrawing { return .drawing }
        if isSpeaking { return .speaking }
        if openCard != nil { return .confirming }
        return isAsking ? .asking : .listening
    }

    // MARK: Its beginning and end

    public func start(language: String) {
        let context = chat.context
        (known, knownUpTo, approvals, sees) = (context.about(), context.latest, chat.approvals, canvas?.isOpen() == true)
        link.heard = { [weak self] in self?.heard($0) }
        voice.received = { [weak self] in self?.received($0) }
        voice.failed = { [weak self] in self?.end($0) }
        link.start(about: known, agent: agent, chat: context.chat, language: language, canvas: sees)
    }

    /// `why` is for an end the user didn't ask for.
    public func end(_ why: String = "") {
        guard !isOver else { return }
        endDrawing()
        state = .over(why)
        isSpeaking = false
        clock?.cancel()
        link.stop()
        voice.leave()
    }

    public func setMuted(_ muted: Bool) {
        guard state == .on else { return }
        isMuted = muted
        voice.setMuted(muted)
        isHere()
    }

    private func heard(_ reply: RemoteTalkReply) {
        guard !isOver else { return }
        switch reply {
        case .started(let started):
            state = .on
            (startedAt, lastWords) = (now(), now())
            clock = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.tick()
                }
            }
            // It may fail at once, which ends this and the clock.
            voice.join(started)
        case .resumed: break
        case .call(let id, let tool): carryOut(tool, for: id)
        case .draw(let call, let changes): draw(changes, for: call)
        case .ended(let reason): end(Self.ending(reason))
        case .error(let code):
            if state == .starting { end(Self.problem(code)) }
            else if code == "ai_unavailable" { add(.trouble("The voice AI couldn’t answer.")) }
        }
    }

    func tick() {
        guard state == .on else { return }
        for index in sent.indices {
            guard let call = sent[index].call, call.until <= now() else { continue }
            sent[index].call = nil
            answer(call.id, .error("\(agent)’s host hasn’t taken it yet. You’ll get news when it has."))
        }
        if let drawing, now().timeIntervalSince(drawing.last) >= Self.drawingTime { endDrawing() }
        refresh()
        share()
        let silence = now().timeIntervalSince(lastWords)
        if wasAsked {
            if silence >= Self.quietAfterAsking { end(Self.ending("quiet")) }
        } else if silence >= Self.quiet {
            (wasAsked, lastWords) = (true, now())
            tell("[The user has been quiet]")
        }
    }

    /// The user's hand counts like a word.
    private func isHere() { (wasAsked, lastWords) = (false, now()) }

    // MARK: Words

    private func received(_ data: Data) {
        guard state == .on, let event = words.add(data) else { return }
        switch event {
        case .speaking(let speaking): isSpeaking = speaking
        case .words(.user, let turn, let text):
            newestTurn = max(newestTurn, turn)
            // "Yes, I'm here" isn't a yes to the card.
            if wasAsked { (wasAsked, beforeCard) = (false, newestTurn) }
            say(.user(text), &turns[turn])
        case .words(.voice, let turn, let text): say(.voice(text), &answers[turn])
        }
    }

    private func say(_ item: Entry.Item, _ entry: inout Int?) {
        guard let there = entry else { entry = add(item); lastWords = now(); return }
        // The voice says its last words again every second.
        guard let index = entries.firstIndex(where: { $0.id == there }), entries[index].item != item else { return }
        entries[index].item = item
        lastWords = now()
    }

    @discardableResult private func add(_ item: Entry.Item) -> Int {
        defer { next += 1 }
        entries.append(Entry(id: next, item: item))
        return next
    }

    // MARK: The card

    public var openCard: Card? { openIndex.flatMap { card(at: $0) } }

    private var openIndex: Int? {
        entries.lastIndex { if case .card(let card) = $0.item { card.state == .open } else { false } }
    }

    private func card(at index: Int) -> Card? {
        if case .card(let card) = entries[index].item { card } else { nil }
    }

    /// The user's own words for the card, who then says yes to those.
    public func edit(_ text: String? = nil) {
        guard let index = openIndex, var card = card(at: index) else { return }
        isHere()
        beforeCard = newestTurn
        guard let text, text != card.text else { return }
        card.text = text
        entries[index].item = .card(card)
    }

    /// The card's message goes without the canvas.
    public func leaveOutCanvas() {
        guard let index = openIndex, var card = card(at: index) else { return }
        isHere()
        beforeCard = newestTurn
        card.hasCanvas = false
        entries[index].item = .card(card)
    }

    public func sendCard() {
        guard state == .on, let index = openIndex else { return }
        isHere()
        if let reason = send(cardAt: index, for: nil) { tell("\(failure) \(reason)") }
    }

    public func dropCard() {
        guard let index = openIndex else { return }
        isHere()
        entries.remove(at: index)
        tell("[The user pressed Not now. The message isn’t sent.]")
    }

    /// Why it wasn't sent.
    private func send(cardAt index: Int, for call: String?) -> String? {
        guard var card = card(at: index) else { return nil }
        let text = card.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.problem(with: text) { return problem }
        let entry = entries[index].id
        (card.text, card.state) = (text, .sending)
        if card.hasCanvas, let canvas {
            entries[index].item = .card(card)
            let waiting = waiting(call)
            Task {
                do { went(try await canvas.send(text), entry, waiting, byHand: call == nil) } catch {
                    if let index = entries.firstIndex(where: { $0.id == entry }), var card = self.card(at: index) {
                        card.state = .open
                        entries[index].item = .card(card)
                    }
                    let reason = refused(error)
                    if let call { answer(call, .error(reason)) } else { tell("\(failure) \(reason)") }
                }
            }
            return nil
        }
        do {
            let message = try chat.send(text)
            entries[index].item = .card(card)
            went(message, entry, waiting(call), byHand: call == nil)
            return nil
        } catch { return refused(error) }
    }

    private func went(_ message: String, _ entry: Int, _ call: (id: String, until: Date)?, byHand: Bool) {
        sent.append(Sent(message: message, entry: entry, isQuestion: false, call: call, byHand: byHand))
        refresh()
    }

    private func refused(_ error: Error) -> String {
        add(.trouble(error.localizedDescription))
        return error.localizedDescription
    }

    /// Why this can't go to the agent as a message.
    public nonisolated static func problem(with text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "The message is empty." }
        // Those are commands for the agent, some of them for a shell.
        if text.hasPrefix("/") || text.hasPrefix("!") { return "A message can’t start with / or !" }
        return text.utf8.count > 32_768 ? "The message is too long." : nil
    }

    // MARK: Tools

    private var isAsking: Bool { sent.contains { $0.isQuestion && [.sending, .delivered].contains($0.delivery) } }

    private func carryOut(_ tool: RemoteTalkReply.Tool, for call: String) {
        switch tool {
        case .showMessage(let text, let hasCanvas):
            if let problem = Self.problem(with: text) { return answer(call, .error(problem)) }
            show(text.trimmingCharacters(in: .whitespacesAndNewlines), hasCanvas: hasCanvas && canvas != nil)
            answer(call, .shown)
        case .sendMessage:
            guard let index = openIndex else { return answer(call, .error("no card")) }
            guard newestTurn > beforeCard else { return answer(call, .error("not confirmed")) }
            if let reason = send(cardAt: index, for: call) { answer(call, .error(reason)) }
        case .askAgent(let question):
            let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
            if isAsking { return answer(call, .error("still waiting for the first answer")) }
            if let problem = Self.problem(with: question) { return answer(call, .error(problem)) }
            do {
                let message = try chat.send(question)
                sent.append(Sent(message: message, entry: add(.asked("Asked \(agent): “\(question)”")), isQuestion: true, call: waiting(call)))
                refresh()
            } catch { answer(call, .error(error.localizedDescription)) }
        case .seeCanvas:
            guard let canvas else { return answer(call, .error("no canvas")) }
            letSee()
            canvas.see { [weak self] seen in
                let fields = try? JSONDecoder().decode([String: RemoteTalkJSON].self, from: Data(seen.utf8))
                self?.answer(call, fields.map { .canvas($0) } ?? .error("The canvas can’t be read."))
            }
        case .draw:
            guard let drawing, drawing.call == call else { return answer(call, .drew(drawn: 0, leftOut: 0)) }
            endDrawing { [weak self] in self?.answer(call, .drew(drawn: $0.drawn, leftOut: $0.leftOut)) }
        case .unknown: answer(call, .error("unknown tool"))
        }
    }

    private func show(_ text: String, hasCanvas: Bool) {
        // The same words again are still what the user said yes to.
        if openCard?.text == text, openCard?.hasCanvas == hasCanvas { return }
        if let index = openIndex { entries.remove(at: index) }
        beforeCard = newestTurn
        add(.card(Card(text: text, state: .open, hasCanvas: hasCanvas)))
    }

    // MARK: The canvas

    /// The owner opened the canvas, or drew on it.
    public func usesCanvas() {
        guard !isOver else { return }
        isHere()
        letSee()
    }

    private func letSee() {
        guard !sees else { return }
        sees = true
        link.send(.context(about: known, canvas: true))
    }

    private var isDrawing: Bool { drawing.flatMap { drawing in self[drawing.entry] }?.isDone == false }

    private subscript(entry: Int) -> Drawing? {
        get { if case .drawing(let drawing) = entries.first(where: { $0.id == entry })?.item { drawing } else { nil } }
        set { if let newValue, let index = entries.firstIndex(where: { $0.id == entry }) { entries[index].item = .drawing(newValue) } }
    }

    private func draw(_ changes: [RemoteTalkJSON], for call: String) {
        guard state == .on, let canvas, let data = try? JSONEncoder().encode(changes) else { return }
        if drawing?.call == call { drawing?.last = now() } else {
            endDrawing()
            drawing = (call, add(.drawing(Drawing())), now())
        }
        // It goes on after a pause that looked like its end.
        if let entry = drawing?.entry { self[entry]?.isDone = false }
        canvas.draw(String(decoding: data, as: UTF8.self))
    }

    private func endDrawing(_ then: @escaping (Drawing) -> Void = { _ in }) {
        guard let entry = drawing?.entry, let now = self[entry] else { return }
        guard !now.isDone, let canvas else { return then(now) }
        self[entry]?.isDone = true
        canvas.finish { [weak self] drawn, leftOut in
            guard let self, var done = self[entry] else { return }
            (done.drawn, done.leftOut) = (done.drawn + drawn, done.leftOut + leftOut)
            self[entry] = done
            then(done)
        }
    }

    private func waiting(_ call: String?) -> (id: String, until: Date)? {
        call.map { ($0, now().addingTimeInterval(Self.answerTime)) }
    }

    private func answer(_ call: String, _ result: RemoteTalkRequest.Result) { link.send(.result(call: call, result)) }

    private func tell(_ text: String) { link.send(.tell(text)) }

    private var failure: String { "[The message couldn’t be sent to \(agent).]" }

    // MARK: News from the chat

    /// The app calls it when something of the chat has changed, so that the voice AI doesn't wait for the next second.
    public func refresh() {
        guard state == .on else { return }
        var ended: (question: Bool, last: String)?
        for var item in sent {
            let delivery = chat.delivery(of: item.message)
            guard delivery != item.delivery else { continue }
            let first = item.delivery == .sending
            switch delivery {
            case .sending: mark(item, .sending)
            case .failed(let reason):
                mark(item, .failed(reason))
                if let call = item.call { answer(call.id, .error(reason)) } else { tell("\(failure) \(reason)") }
                item.call = nil
            case .withdrawn:
                mark(item, nil)
                if let call = item.call { answer(call.id, .error("The user cancelled it.")) } else { tell("[The user cancelled the message to \(agent).]") }
            case .delivered, .done:
                if item.delivery != .delivered {
                    mark(item, .sent)
                    if let call = item.call { answer(call.id, item.isQuestion ? .asked : .sent) }
                    else { tell(item.byHand && first ? "[The user pressed Send. \(agent) has the message.]" : "[\(agent) has the message now.]") }
                    item.call = nil
                }
                if case .done(let last) = delivery {
                    ended = (item.isQuestion || ended?.question == true, last)
                    let line = Self.line(last)
                    add(.news(!item.isQuestion ? "\(agent) finished" : line.isEmpty ? "\(agent) answered" : "\(agent) answered: \(line)"))
                }
            }
            item.delivery = delivery
            guard let index = sent.firstIndex(where: { $0.message == item.message }) else { continue }
            switch delivery {
            case .withdrawn, .done: sent.remove(at: index)
            default: sent[index] = item
            }
        }
        if let ended {
            share()
            tell("[\(agent) \(ended.question ? "answered" : "finished")] \(ended.last.prefix(Self.mostTold))")
        }
        let waiting = chat.approvals
        if !waiting.isSubset(of: approvals) { tell("[\(agent) waits for an approval on the card.]") }
        approvals = waiting
    }

    /// What happened to the card or the question. Nothing takes it away.
    private func mark(_ item: Sent, _ state: Card.State?) {
        guard let index = entries.firstIndex(where: { $0.id == item.entry }) else { return }
        guard let state else { entries.remove(at: index); return }
        guard var card = card(at: index) else { return }
        card.state = state
        entries[index].item = .card(card)
    }

    /// What the voice AI knows, again, once the chat has something new and no turn runs.
    private func share() {
        guard chat.hasNews else { return }
        let context = chat.context, about = context.about()
        guard about != known else { return }
        (known, knownUpTo) = (about, context.latest)
        link.send(.context(about: about, canvas: sees))
    }

    private static func line(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > 160 ? line.prefix(160) + "…" : line
    }

    // MARK: Its words for an end

    static func ending(_ reason: String) -> String {
        switch reason {
        case "stopped": ""
        case "quiet": "The discussion ended because it was quiet."
        case "time_limit": "A discussion ends after 30 minutes. Start another one to go on."
        case "replaced": "Another discussion started on your account, so this one ended."
        case "lost": "The connection to your Station was lost."
        default: "The voice AI left the discussion."
        }
    }

    public static func problem(_ code: String) -> String {
        switch code {
        case "talk_not_set_up": "Voice isn’t set up on your Station yet."
        case "talk_daily_limit": "You’ve used today’s discussions. Try again tomorrow."
        case "sign_in_required": "Sign in to Agora.Build again."
        case "agora_refused": "Agora’s live voice didn’t start. Try again."
        case "unreachable": "Your Station can’t be reached. Try again."
        default: "The discussion couldn’t start. Try again."
        }
    }
}

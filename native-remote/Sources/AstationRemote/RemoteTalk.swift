import Combine
import Foundation

/// What carries both voices: Agora's channel, with the microphone.
@MainActor public protocol RemoteTalkVoice: AnyObject {
    /// The channel's data stream, and whose uid sent it.
    var received: (UInt32, Data) -> Void { get set }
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
    func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool, room: RemoteTalkRequest.Room?)
    func send(_ request: RemoteTalkRequest)
    func stop()
}

extension RemoteTalkSocket: RemoteTalkLink {}

/// A real-time discussion about one agent's work. The voice AI talks with the user, and with the people who come with
/// the link. What it wants to tell the agent goes through here, and the user's yes is checked here.
@MainActor
public final class RemoteTalk: ObservableObject {
    public enum State: Equatable { case starting, on, over(String) }
    /// `talking`: people without the voice AI.
    public enum Activity: Equatable { case starting, listening, speaking, drawing, asking, confirming, muted, talking, ending }
    /// In a room it can go, and the people stay.
    public enum VoiceAI: Equatable { case here, coming, gone(String) }

    /// Who has the canvas. `alone`: nobody else, perhaps with the reason why not.
    public enum Sharing: Equatable { case alone(String?), starting, together(RemoteRoomLive) }

    /// What it needs for a room with other people.
    public struct Rooms {
        let voice: RemoteRoomVoice
        let portal: () throws -> RemoteRoomHTTP

        public init(voice: RemoteRoomVoice, portal: @escaping () throws -> RemoteRoomHTTP) {
            (self.voice, self.portal) = (voice, portal)
        }
    }

    public struct Guest: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let name: String
    }

    public struct Card: Equatable {
        /// A failed one stands in the chat, with Try Again.
        public enum State: Equatable { case open, sending, sent, failed(String) }
        public var text: String
        public var state: State
        /// The canvas goes along.
        public var hasCanvas = false
        /// A question to the agent, not a message.
        public var isQuestion = false
        /// It came while other people were there: who asked for it. Only a tap sends it.
        public var note: String?
        /// Who it was for, once the discussion is about another chat.
        public var agent: String?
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
            case guest(String, String)
            /// "Add people" with the link, nil while it is made.
            case invite(String?)
            /// A guest wants the voice AI to hear them, which only the owner can allow.
            case wish(Guest)
            /// Lines.
            case asked(String), news(String), trouble(String)
            /// The owner's yes is needed before the voice AI reads this chat.
            case allow(String)
            /// It is about this chat from here on, which the voice AI knows up to then.
            case switched(chat: String, agent: String, upTo: Date?)
        }
        public let id: Int
        public var item: Item
    }

    /// Something of the discussion's that went to the agent.
    private struct Sent {
        let chat: RemoteTalkChat
        /// Claude in Portal: its name once the discussion is about another chat.
        let agent: String
        let message: String
        let entry: Int
        let isQuestion: Bool
        /// The tool call that waits for the host's answer, and until when.
        var call: (id: String, until: Date)?
        var byHand = false
        var delivery = RemoteTalkDelivery.sending
    }

    /// So long without a word, and the voice asks whether the user is still there. A guest loses it then, without a question.
    static let quiet: TimeInterval = 60
    /// So long without an answer to that, and the discussion ends.
    static let quietAfterAsking: TimeInterval = 20
    /// The Station waits 15 seconds for a call's result.
    static let answerTime: TimeInterval = 10
    static let mostTold = 4_000
    /// An interrupted drawing has no end. So long without a change, and it counts as done.
    static let drawingTime: TimeInterval = 5
    /// So long the voice has to begin its goodbye, and to finish it.
    static let goodbyeStart: TimeInterval = 3
    static let goodbye: TimeInterval = 10
    /// Of a new chat in a call's result, where JSON makes it longer.
    static let mostSwitched = 24 * 1024

    @Published public private(set) var state = State.starting
    @Published public private(set) var entries: [Entry] = []
    @Published public private(set) var isMuted = false
    /// The newest message the voice AI knows of.
    @Published public private(set) var knownUpTo: Date?
    @Published public private(set) var startedAt: Date?
    /// What it knows of earlier discussions, oldest first.
    @Published public private(set) var remembered: [RemoteTalkRound] = []
    /// The other people in the room.
    @Published public private(set) var guests: [Guest] = []
    @Published public private(set) var isInRoom = false
    @Published public private(set) var voiceAI = VoiceAI.here
    /// The guest whom the voice AI hears. Nil is the user.
    @Published public private(set) var hears: UInt32?
    /// It is on its way to them, and nobody is heard so long.
    @Published public private(set) var isChanging = false
    @Published public private(set) var sharing = Sharing.alone(nil)
    @Published private var isSpeaking = false
    @Published private var sent: [Sent] = []

    @Published public private(set) var agent: String
    /// Atem. The chat's name.
    @Published public private(set) var chatName: String
    public let firstAgent: String
    private var chat: RemoteTalkChat, canvas: RemoteTalkCanvas?
    private let chats: RemoteTalkChats?, voice: RemoteTalkVoice, link: RemoteTalkLink
    private let rooms: Rooms?
    private var room: RemoteRoom?
    /// From the making of the room to the end of the discussion. The voice AI gets no names of hosts, groups, repos or other
    /// chats then.
    private var guestsMayHear = false
    private var inviting: Task<Void, Never>?, ending: Task<Void, Never>?
    private var language = "en"
    private let now: () -> Date
    private var words = RemoteTalkWords()
    private var turns: [Int: Int] = [:], answers: [Int: Int] = [:]
    private var next = 0
    /// The user's newest turn in this channel, and how many there were in all.
    private var newestTurn = -1, spoken = 0
    /// The user's turns up to here were before the card's words, so they aren't a yes to them.
    private var beforeCard = 0
    private var lastWords = Date()
    /// The newest word between the voice AI and the person it hears.
    private var lastExchange = Date()
    /// Who speaks now, as far as the voice AI doesn't hear them: the guests, and the user.
    private var sounds: Set<UInt32> = [], hasOwnSound = false
    /// Whom the voice AI heard before. Nil is the user.
    private var heardLast: UInt32?
    /// The voice has asked whether the user is still there.
    private var wasAsked = false
    private var known = ""
    private var approvals: Set<String> = []
    /// The voice AI may see the canvas: the owner opened it, or it asked for it.
    private var sees = false
    /// The newest drawing's call, its entry, and when its last change came.
    private var drawing: (call: String, entry: Int, last: Date)?
    /// The call of a drawing that was under way at a switch. The rest of it isn't for the next chat's canvas.
    private var cutOff: String?
    /// The chat that waits for the owner's yes, and whether the voice AI asked for it.
    private var asksFor: (other: RemoteTalkOther, byVoice: Bool)?
    /// Only the newest switch counts.
    private var switches = 0
    /// Its tool call, until the answer or `until`.
    private var opening: (call: String, chat: String, until: Date)?
    /// Since when the voice says goodbye.
    @Published private var leaving: Date?
    private var clock: Task<Void, Never>?

    /// Without `rooms` nobody can be added.
    public init(chat: RemoteTalkChat, canvas: RemoteTalkCanvas? = nil, chats: RemoteTalkChats? = nil, voice: RemoteTalkVoice, link: RemoteTalkLink,
                rooms: Rooms? = nil, now: @escaping () -> Date = Date.init) {
        (self.chat, self.canvas, self.chats, self.voice, self.link, self.rooms, self.now) = (chat, canvas, chats, voice, link, rooms, now)
        let context = chat.context
        (agent, firstAgent, chatName) = (context.agent, context.agent, context.chat)
    }

    public var isOver: Bool { if case .over = state { true } else { false } }

    public var activity: Activity {
        if state == .starting { return .starting }
        if leaving != nil { return .ending }
        if isMuted { return .muted }
        if voiceAI != .here { return .talking }
        if isDrawing { return .drawing }
        if isSpeaking { return .speaking }
        if let openCard, !needsTap(openCard) { return .confirming }
        return isAsking ? .asking : .listening
    }

    // MARK: Its beginning and end

    public func start(language: String) {
        let context = context
        (known, knownUpTo, approvals, sees, self.language) = (context.about(), context.latest, chat.approvals, canvas?.isOpen() == true, language)
        link.heard = { [weak self] in self?.heard($0) }
        voice.received = { [weak self] in self?.received($1, from: $0) }
        voice.failed = { [weak self] in self?.end($0) }
        begin(in: nil)
    }

    private func begin(in room: RemoteTalkRequest.Room?) {
        link.start(about: known, agent: agent, chat: chatName, language: language, names: guestsMayHear ? [] : others.map(\.chat), canvas: sees, room: room)
    }

    /// `why` is for an end the user didn't ask for.
    public func end(_ why: String = "") {
        guard !isOver else { return }
        endDrawing()
        state = .over(why)
        (isSpeaking, sharing) = (false, .alone(nil))
        clock?.cancel()
        link.stop()
        voice.leave()
        removeInvite()
        // For everybody.
        if let room { ending = Task { await room.end() } }
    }

    /// Ends it, and waits until the Portal knows.
    public func finish() async {
        end()
        await inviting?.value
        await ending?.value
    }

    public func setMuted(_ muted: Bool) {
        guard state == .on else { return }
        isMuted = muted
        voice.setMuted(muted)
        isHere()
    }

    /// The user loaded these rounds of earlier discussions, oldest first, with those loaded before. The newest that fit count.
    public func remember(_ rounds: [RemoteTalkRound]) {
        guard state == .on else { return }
        isHere()
        remembered = RemoteTalkRound.fitting(rounds)
        known = context.about()
        link.send(.context(about: known, canvas: sees))
    }

    private func heard(_ reply: RemoteTalkReply) {
        guard !isOver else { return }
        switch reply {
        case .started(let started):
            // Back in the room, where the app's voice is already.
            if voiceAI == .coming { return isBack() }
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
        case .call(let id, let tool, let askedBy): carryOut(tool, for: id, askedBy: askedBy)
        case .room(let channel, let uid): room?.listens(in: channel, to: uid)
        case .draw(let call, let changes): draw(changes, for: call)
        case .ended(let reason): voiceAILeft(reason)
        case .error(let code):
            if state == .starting { end(Self.problem(code)) }
            else if voiceAI == .coming {
                voiceAI = .gone(Self.problem(code))
                room?.voiceLeft()
            }
            else if code == "ai_unavailable" { add(.trouble("The voice AI couldn’t answer.")) }
            else { room?.refused(code) }
        }
    }

    func tick() {
        guard state == .on else { return }
        room?.tick()
        if let leaving {
            let passed = now().timeIntervalSince(leaving)
            if passed >= (isSpeaking ? Self.goodbye : Self.goodbyeStart) { return sendAway("stopped") }
        }
        for index in sent.indices {
            guard let call = sent[index].call, call.until <= now() else { continue }
            sent[index].call = nil
            answer(call.id, .error("\(named(name(sent[index]), else: "The agent"))’s host hasn’t taken it yet. You’ll get news when it has."))
        }
        if let opening, opening.until <= now() { settle("\(named(opening.chat, else: "The chat")) isn’t open yet. You’ll get news when it is.") }
        if let drawing, now().timeIntervalSince(drawing.last) >= Self.drawingTime { endDrawing() }
        refresh()
        share()
        if isAnybodyLoud { isHere() }
        let silence = now().timeIntervalSince(lastWords)
        if voiceAI != .here {
            // Nobody is left to hear the user.
            if guests.isEmpty, voiceAI != .coming, silence >= Self.quiet { end(Self.ending("quiet")) }
        } else if hears != nil || isChanging {
            if !isChanging, now().timeIntervalSince(lastExchange) >= Self.quiet { room?.letHear(nil) }
        } else if wasAsked {
            if silence >= Self.quietAfterAsking { sendAway("quiet") }
        } else if silence >= Self.quiet {
            (wasAsked, lastWords) = (true, now())
            tell("[The user has been quiet]")
        }
    }

    /// The user's hand counts like a word.
    private func isHere() { (wasAsked, lastWords) = (false, now()) }

    /// The voice AI hears only one of those who talk. Alone with it, the user's words say enough.
    private var isAnybodyLoud: Bool { !guests.isEmpty && (hasOwnSound && !isMuted || guests.contains { sounds.contains($0.id) }) }

    // MARK: Words

    private func received(_ data: Data, from uid: UInt32) {
        guard state == .on else { return }
        // In a room anybody could send something.
        if isInRoom, room?.isVoice(uid) != true { return }
        guard let event = words.add(data) else { return }
        switch event {
        case .speaking(true): isSpeaking = true
        case .speaking(false):
            let spoke = isSpeaking
            isSpeaking = false
            // It has said goodbye.
            if leaving != nil, spoke { sendAway("stopped") }
        case .words(.user, let turn, let text):
            if isInRoom, let room, room.wordsOf?.uid != room.me?.uid {
                wasAsked = false
                // Of somebody it can't name it writes nothing.
                if let person = room.wordsOf { say(.guest(person.name, text), &turns[turn]) }
                return
            }
            if turn > newestTurn { (newestTurn, spoken) = (turn, spoken + 1) }
            // "Yes, I'm here" isn't a yes to the card.
            if wasAsked { (wasAsked, beforeCard) = (false, spoken) }
            say(.user(text), &turns[turn])
        case .words(.voice, let turn, let text): say(.voice(text), &answers[turn])
        }
    }

    /// The voice AI counts its turns anew, in another channel or for somebody else.
    private func forgetTurns() { (words, turns, answers, isSpeaking, newestTurn) = (RemoteTalkWords(), [:], [:], false, -1) }

    private func say(_ item: Entry.Item, _ entry: inout Int?) {
        if let there = entry {
            // The voice says its last words again every second.
            guard let index = entries.firstIndex(where: { $0.id == there }), entries[index].item != item else { return }
            entries[index].item = item
        } else { entry = add(item) }
        (lastWords, lastExchange) = (now(), now())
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
        beforeCard = spoken
        guard let text, text != card.text else { return }
        card.text = text
        entries[index].item = .card(card)
    }

    /// The card's message goes without the canvas.
    public func leaveOutCanvas() {
        guard let index = openIndex, var card = card(at: index) else { return }
        isHere()
        beforeCard = spoken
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
        let what = what(at: index)
        entries.remove(at: index)
        tell("[The user pressed Not now. The \(what) isn’t sent.]")
    }

    private func what(at index: Int) -> String { card(at: index)?.isQuestion == true ? "question" : "message" }

    /// Why it wasn't sent.
    private func send(cardAt index: Int, for call: String?) -> String? {
        guard var card = card(at: index) else { return nil }
        let text = card.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.problem(with: text) { return problem }
        let entry = entries[index].id
        (card.text, card.state) = (text, .sending)
        if card.hasCanvas, let canvas {
            entries[index].item = .card(card)
            let waiting = waiting(call), chat = chat, agent = "\(agent) in \(chatName)"
            Task {
                do { went(try await canvas.send(text), to: chat, of: agent, entry, waiting, byHand: call == nil) } catch {
                    if let index = entries.firstIndex(where: { $0.id == entry }), var card = self.card(at: index) {
                        card.state = .open
                        // An open card goes to the chat the discussion is about now.
                        if chat === self.chat { entries[index].item = .card(card) } else { entries.remove(at: index) }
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
            went(message, to: chat, of: "\(agent) in \(chatName)", entry, waiting(call), byHand: call == nil, isQuestion: card.isQuestion)
            return nil
        } catch { return refused(error) }
    }

    private func went(_ message: String, to chat: RemoteTalkChat, of agent: String, _ entry: Int, _ call: (id: String, until: Date)?, byHand: Bool, isQuestion: Bool = false) {
        sent.append(Sent(chat: chat, agent: agent, message: message, entry: entry, isQuestion: isQuestion, call: call, byHand: byHand))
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

    private var isAsking: Bool { sent.contains { $0.isQuestion && $0.chat === chat && [.sending, .delivered].contains($0.delivery) } }

    private func carryOut(_ tool: RemoteTalkReply.Tool, for call: String, askedBy: String?) {
        let other = askedBy.flatMap { $0 == room?.me?.name ? nil : $0 }
        let note = guests.isEmpty && other == nil ? nil : (other.map { "\($0) asked for it. " } ?? "") + "Only you can send it."
        switch tool {
        case .showMessage(let text, let hasCanvas):
            if let problem = Self.problem(with: text) { return answer(call, .error(problem)) }
            show(Card(text: text.trimmingCharacters(in: .whitespacesAndNewlines), state: .open, hasCanvas: hasCanvas && canvas != nil, note: note))
            answer(call, .shown)
        case .sendMessage:
            guard let index = openIndex, let card = card(at: index) else { return answer(call, .error("no card")) }
            // It can be anybody's yes.
            if needsTap(card) { return answer(call, .error("only the user’s tap on the card sends it")) }
            guard spoken > beforeCard else { return answer(call, .error("not confirmed")) }
            if let reason = send(cardAt: index, for: call) { answer(call, .error(reason)) }
        case .askAgent(let question):
            let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
            if isAsking { return answer(call, .error("still waiting for the first answer")) }
            if let problem = Self.problem(with: question) { return answer(call, .error(problem)) }
            if let note {
                show(Card(text: question, state: .open, isQuestion: true, note: note))
                return answer(call, .shown)
            }
            do {
                let message = try chat.send(question)
                sent.append(Sent(chat: chat, agent: "\(agent) in \(chatName)", message: message, entry: add(.asked("Asked \(agent): “\(question)”")), isQuestion: true, call: waiting(call)))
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
        case .switchChat where guestsMayHear: answer(call, .error("with other people here, only the user’s hand switches"))
        // Nobody else decides that.
        case .hangUp where other != nil: answer(call, .error("only the user can ask for that"))
        case .switchChat(let name):
            let others = chats?.others ?? [], fitting = others.named(name)
            if fitting.count == 1 { return go(to: fitting[0], for: call, byVoice: true) }
            answer(call, .error(fitting.isEmpty ? "No other chat has this name. There are: \(others.lines.joined(separator: "; "))"
                : "More than one chat has this name. Ask which one, and use its line."))
        case .hangUp:
            answer(call, .leaving)
            leaving = leaving ?? now()
        case .unknown: answer(call, .error("unknown tool"))
        }
    }

    private func show(_ card: Card) {
        // The same words again are still what the user said yes to.
        if openCard == card { return }
        if let index = openIndex { entries.remove(at: index) }
        beforeCard = spoken
        add(.card(card))
    }

    /// Only the user's hand sends it, not a word.
    private func needsTap(_ card: Card) -> Bool { !guests.isEmpty || card.note != nil }

    // MARK: Another chat

    /// The menu's.
    public var others: [RemoteTalkOther] { chats?.others ?? [] }

    /// The user picked it.
    public func go(to other: RemoteTalkOther) {
        guard state == .on else { return }
        isHere()
        go(to: other, for: nil, byVoice: false)
    }

    /// The owner's answer to the question whether the voice AI may read the chat.
    public func allowChat(_ allowed: Bool) {
        guard state == .on, let (other, byVoice) = asksFor else { return }
        isHere()
        dropQuestion()
        if allowed { go(to: other, allowed: true, for: nil, byVoice: byVoice) }
        else if byVoice { tell("[The user pressed Not now. This is still about \(chatName).]") }
    }

    private func dropQuestion() {
        asksFor = nil
        entries.removeAll { if case .allow = $0.item { true } else { false } }
    }

    private func go(to other: RemoteTalkOther, allowed: Bool = false, for call: String?, byVoice: Bool) {
        guard let chats else { return }
        dropQuestion()
        settle("Another switch came after this one.")
        opening = call.map { ($0, other.chat, now().addingTimeInterval(Self.answerTime)) }
        switches += 1
        let this = switches
        Task {
            do {
                let opened = try await chats.open(other, allowed: allowed)
                guard state == .on, switches == this else { return }
                if let opened { return use(opened.chat, opened.canvas, byVoice: byVoice) }
                asksFor = (other, byVoice)
                add(.allow(other.chat))
                settle("The user has to press Allow for \(named(other.chat, else: "it")) first. News tells you when they did.")
            } catch {
                guard state == .on, switches == this else { return }
                let reason = refused(error)
                if guestsMayHear {
                    if !settle("The chat couldn’t be opened."), byVoice { tell("[The chat couldn’t be opened. This is still about \(chatName).]") }
                } else if !settle(reason), byVoice { tell("[\(other.chat) couldn’t be opened. This is still about \(chatName).] \(reason)") }
            }
        }
    }

    /// Answers the switch's call, if it still waits.
    @discardableResult private func settle(_ problem: String) -> Bool {
        guard let call = opening?.call else { return false }
        opening = nil
        answer(call, .error(problem))
        return true
    }

    private func use(_ chat: RemoteTalkChat, _ canvas: RemoteTalkCanvas?, byVoice: Bool) {
        if let index = openIndex {
            let what = what(at: index)
            entries.remove(at: index)
            add(.trouble("The \(what) for \(agent) wasn’t sent."))
        }
        for index in entries.indices { if var card = card(at: index), card.agent == nil { card.agent = agent; entries[index].item = .card(card) } }
        endDrawing()
        // The others have the other chat's canvas, and don't get this one's by themselves.
        drawAlone()
        cutOff = drawing?.call
        (self.chat, self.canvas, sees, approvals, beforeCard) = (chat, canvas, canvas?.isOpen() == true, chat.approvals, spoken)
        let context = context
        (agent, chatName, known) = (context.agent, context.chat, context.about())
        add(.switched(chat: chatName, agent: agent, upTo: context.latest))
        // Agora has it from the next answer on, the result is for this one.
        link.send(.context(about: known, canvas: sees))
        if let call = opening?.call { answer(call, .switched(chatName, context: context.about(limit: Self.mostSwitched))) }
        else if byVoice { tell("[This is about \(chatName) now.]") }
        opening = nil
    }

    /// Of an agent the discussion may have left.
    private func name(_ item: Sent) -> String { item.chat === chat ? agent : item.agent }

    /// For the voice AI.
    private func named(_ name: String, else other: String) -> String { guestsMayHear ? other : name }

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
        guard state == .on, call != cutOff, let canvas, let data = try? JSONEncoder().encode(changes) else { return }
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

    /// Guests don't hear of an agent the discussion has left. The panel shows it.
    private func tell(_ text: String, of chat: RemoteTalkChat) { if !guestsMayHear || chat === self.chat { tell(text) } }

    private var failure: String { "[The message couldn’t be sent to \(agent).]" }

    // MARK: People

    public var canAddPeople: Bool { rooms != nil && state == .on }

    /// "Add people": the link, at the end of the panel. The first time it makes the room.
    public func addPeople() {
        guard state == .on, let rooms, inviting == nil else { return }
        isHere()
        removeInvite()
        let invite = add(.invite(room?.link))
        if room?.link != nil { return }
        inviting = Task {
            defer { inviting = nil }
            do {
                if let room { try await room.makeLink() } else { try await enter(rooms) }
                if !isOver { showLink() }
            } catch {
                entries.removeAll { $0.id == invite }
                if !isOver { add(.trouble(RemoteRoomError.words(error))) }
            }
        }
    }

    private func enter(_ rooms: Rooms) async throws {
        // Ended before this had its turn.
        if isOver { throw CancellationError() }
        let room = RemoteRoom(portal: try rooms.portal(), voice: rooms.voice, now: now) { [weak self] in self?.send($0) }
        room.heard = { [weak self] in self?.heard($0) }
        rooms.voice.spoke = { [weak self] in self?.sounds = $0 }
        // The microphone may hear the voice AI too, and its question would then answer itself.
        rooms.voice.ownSpoke = { [weak self] in
            guard let self else { return }
            hasOwnSound = $0 && !isSpeaking && !sounds.contains(where: room.isVoice)
        }
        self.room = room
        do { try await room.open() } catch {
            self.room = nil
            if guestsMayHear, !isOver {
                guestsMayHear = false
                share(anyway: true)
            }
            throw error
        }
    }

    /// The voice AI comes into the room with what it knows by then.
    private func send(_ room: RemoteTalkRequest.Room) {
        if !guestsMayHear {
            guestsMayHear = true
            share(anyway: true)
        }
        link.send(.room(room))
    }

    private func heard(_ event: RemoteRoom.Event) {
        guard !isOver, let room else { return }
        switch event {
        case .moved:
            isInRoom = true
            (sounds, hasOwnSound) = ([], false)
            forgetTurns()
        case .voiceCame: forgetTurns()
        case .hears: changed(to: room)
        case .joined(let names): add(.news(Self.list(names) + " joined"))
        case .left(let names): add(.news(Self.list(names) + " left"))
        case .trouble(let text): add(.trouble(text))
        case .canvas:
            if let live = room.live { sharing = .together(live) } else if case .together = sharing { sharing = .alone(nil) }
        case .people, .notNow: break
        case .over(let why): return end(RemoteRoomError.words(why))
        }
        showGuests(of: room)
    }

    private func showGuests(of room: RemoteRoom) {
        let wishes = room.wishes.map { Guest(id: $0.uid, name: $0.name) }
        entries.removeAll { if case .wish(let guest) = $0.item { !wishes.contains(guest) } else { false } }
        for guest in wishes where !entries.contains(where: { $0.item == .wish(guest) }) { add(.wish(guest)) }
        let there = room.guests.map { Guest(id: $0.uid, name: $0.name) }
        guard there != guests else { return }
        guests = there
        // Alone from now on, or not any more.
        lastWords = now()
    }

    public func takeOut(_ guest: Guest) {
        isHere()
        change { room in
            guard let person = room.guests.first(where: { $0.uid == guest.id }) else { return nil }
            try await room.takeOut(person)
            return "You took \(guest.name) out"
        }
    }

    public func turnLinkOff() {
        isHere()
        change { room in
            try await room.turnLinkOff()
            return "The link is off. Nobody new can join."
        }
    }

    private func change(_ change: @escaping (RemoteRoom) async throws -> String?) {
        guard let room, state == .on else { return }
        Task {
            let line: Entry.Item?
            do { line = try await change(room).map(Entry.Item.news) } catch { line = .trouble(RemoteRoomError.words(error)) }
            guard !isOver else { return }
            showGuests(of: room)
            showLink()
            if let line { add(line) }
        }
    }

    /// Something else takes its place. "Add people" shows it again.
    public func closeInvite() { removeInvite() }

    private var invite: Int? { entries.firstIndex { if case .invite = $0.item { true } else { false } } }
    private func removeInvite() { if let invite { entries.remove(at: invite) } }

    /// The card has the link that works now, if it is there.
    private func showLink() {
        guard let invite else { return }
        if let link = room?.link { entries[invite].item = .invite(link) } else { entries.remove(at: invite) }
    }

    private static func list(_ names: [String]) -> String {
        names.count < 2 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    // MARK: Whom the voice AI hears

    /// A guest, or nil for the user. The change takes a few seconds.
    public func letHear(_ guest: UInt32?) {
        guard state == .on, voiceAI == .here, let room else { return }
        isHere()
        room.letHear(guest)
    }

    /// The answer to a guest who asks for it. They may ask again.
    public func notNow(_ guest: UInt32) {
        isHere()
        change { room in
            try await room.refuse(guest)
            return nil
        }
    }

    private func changed(to room: RemoteRoom) {
        let uid = room.hears == room.me?.uid ? nil : room.hears
        if uid != hears { hears = uid }
        if room.isChanging != isChanging { isChanging = room.isChanging }
        guard !isChanging, room.isHere, uid != heardLast else { return }
        heardLast = uid
        // A minute of their own.
        (lastWords, lastExchange, wasAsked) = (now(), now(), false)
        // With nobody else left there is no choice.
        if !room.guests.isEmpty { add(.news("The voice AI hears \(room.guests.first { $0.uid == uid }?.name ?? "you") now")) }
    }

    // MARK: The canvas for everybody

    /// The others see the canvas and draw on it. What is sent to the agent stays the owner's to decide.
    public func drawTogether() {
        guard state == .on, let room, case .alone = sharing else { return }
        isHere()
        sharing = .starting
        Task {
            do { try await room.drawTogether() } catch {
                if sharing == .starting { sharing = .alone(isOver ? nil : RemoteRoomError.words(error)) }
            }
        }
    }

    /// Takes it back, with everything that is on it.
    public func drawAlone() {
        guard state == .on, let room, sharing == .starting || room.live != nil else { return }
        isHere()
        sharing = .alone(nil)
        room.drawAlone()
    }

    // MARK: The voice AI goes and comes

    /// Alone, that ends the discussion. With others there, they go on without it.
    private func voiceAILeft(_ reason: String) {
        guard isInRoom, !guests.isEmpty else { return end(Self.ending(reason)) }
        voiceAI = .gone(Self.leaving(reason))
        endDrawing()
        (wasAsked, lastWords, isSpeaking, leaving, opening, heardLast) = (false, now(), false, nil, nil, nil)
        room?.voiceLeft()
        for index in sent.indices { sent[index].call = nil }
    }

    private func sendAway(_ reason: String) {
        voiceAILeft(reason)
        if !isOver { link.stop() }
    }

    public func bringVoiceAIBack() {
        guard state == .on, case .gone = voiceAI, let room else { return }
        voiceAI = .coming
        isHere()
        Task {
            do {
                let place = try await room.voiceComes()
                guard !isOver else { return }
                let context = context
                known = context.about()
                knows(upTo: context.latest)
                begin(in: place)
            } catch { if !isOver { voiceAI = .gone(RemoteRoomError.words(error)) } }
        }
    }

    private func isBack() {
        voiceAI = .here
        forgetTurns()
        lastWords = now()
    }

    // MARK: News from the chat

    /// The app calls it when something of the chat has changed, so that the voice AI doesn't wait for the next second.
    public func refresh() {
        guard state == .on else { return }
        var ended: [(agent: String, chat: RemoteTalkChat, question: Bool, last: String)] = []
        for var item in sent {
            let delivery = item.chat.delivery(of: item.message), agent = name(item)
            guard delivery != item.delivery else { continue }
            let first = item.delivery == .sending
            switch delivery {
            case .sending: mark(item, .sending)
            case .failed(let reason):
                mark(item, .failed(reason))
                if let call = item.call { answer(call.id, .error(reason)) } else { tell("[The message couldn’t be sent to \(agent).] \(reason)", of: item.chat) }
                item.call = nil
            case .withdrawn:
                mark(item, nil)
                if let call = item.call { answer(call.id, .error("The user cancelled it.")) } else { tell("[The user cancelled the message to \(agent).]", of: item.chat) }
            case .delivered, .done:
                if item.delivery != .delivered {
                    mark(item, .sent)
                    if let call = item.call { answer(call.id, item.isQuestion ? .asked : .sent) }
                    else { tell(item.byHand && first ? "[The user pressed Send. \(agent) has the message.]" : "[\(agent) has the message now.]", of: item.chat) }
                    item.call = nil
                }
                if case .done(let last) = delivery {
                    let earlier = ended.firstIndex { $0.agent == agent }.map { ended.remove(at: $0) }
                    ended.append((agent, item.chat, item.isQuestion || earlier?.question == true, last))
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
        for ended in ended {
            if ended.chat === chat { share() }
            tell("[\(ended.agent) \(ended.question ? "answered" : "finished")] \(ended.last.prefix(Self.mostTold))", of: ended.chat)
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
    private func share(anyway: Bool = false) {
        guard anyway || chat.hasNews else { return }
        let context = context, about = context.about()
        guard about != known else { return }
        known = about
        knows(upTo: context.latest)
        link.send(.context(about: about, canvas: sees))
    }

    private func knows(upTo latest: Date?) {
        if let index = entries.lastIndex(where: { if case .switched = $0.item { true } else { false } }) {
            entries[index].item = .switched(chat: chatName, agent: agent, upTo: latest)
        } else { knownUpTo = latest }
    }

    /// The chat as it is now, with those the user can switch to. In a room without the names that are only for the user.
    private var context: RemoteTalkContext {
        var context = chat.context
        if guestsMayHear { (context.group, context.repo, context.host) = (nil, nil, nil) } else { context.others = others.lines }
        context.earlier = remembered
        return context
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

    /// The same for the voice AI alone.
    static func leaving(_ reason: String) -> String {
        switch reason {
        case "quiet": "The voice AI left because it was quiet."
        case "time_limit": "The voice AI left after 30 minutes."
        case "replaced": "The voice AI left: another discussion started on your account."
        case "lost": "The voice AI left: the connection to your Station was lost."
        default: "The voice AI left."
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

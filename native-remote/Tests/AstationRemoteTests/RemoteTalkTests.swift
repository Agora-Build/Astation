import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class MadeUpVoice: RemoteTalkVoice {
    var received: (UInt32, Data) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }
    var did: [String] = []
    func join(_ started: RemoteTalkReply.Started) { did.append("join \(started.channel)") }
    func setMuted(_ muted: Bool) { did.append(muted ? "mute" : "unmute") }
    func leave() { did.append("leave") }
}

@MainActor
private final class MadeUpLink: RemoteTalkLink {
    var heard: (RemoteTalkReply) -> Void = { _ in }
    var sent: [RemoteTalkRequest] = []
    func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool, room: RemoteTalkRequest.Room?) {
        sent.append(.start(about: about, agent: agent, chat: chat, language: language, names: names, canvas: canvas, room: room))
    }
    func send(_ request: RemoteTalkRequest) { sent.append(request) }
    func stop() { sent.append(.stop) }
}

@MainActor
private final class MadeUpChat: RemoteTalkChat {
    struct Refused: LocalizedError { var errorDescription: String? { "Genie is offline." } }
    var context = RemoteTalkContext(agent: "Claude", chat: "Portal", group: nil, repo: nil, host: "Genie", status: "Ready",
        messages: [.init(fromAgent: true, at: Date(timeIntervalSince1970: 60), text: "The checks passed.")])
    var hasNews = true
    var approvals: Set<String> = []
    var refuses = false
    var sent: [String] = []
    var deliveries: [String: RemoteTalkDelivery] = [:]
    func send(_ text: String) throws -> String {
        if refuses { throw Refused() }
        sent.append(text)
        return "message-\(sent.count)"
    }
    func delivery(of message: String) -> RemoteTalkDelivery { deliveries[message] ?? .sending }
}

@MainActor
private final class MadeUpChats: RemoteTalkChats {
    var others = [RemoteTalkOther(id: "atem", chat: "Atem", about: "Codex on Truck"), .init(id: "vox", chat: "Vox", about: "Claude on Genie"),
        .init(id: "vox2", chat: "Vox", about: "Claude on Genie")]
    var allowed: Set<String> = ["atem"]
    var opened: [String] = []
    var isSlow = false, waiting: CheckedContinuation<Void, Never>?
    let atem = MadeUpChat(), canvas = MadeUpCanvas()
    func open(_ other: RemoteTalkOther, allowed yes: Bool) async throws -> (chat: RemoteTalkChat, canvas: RemoteTalkCanvas?)? {
        if yes { allowed.insert(other.id) }
        if isSlow { await withCheckedContinuation { waiting = $0 } }
        guard allowed.contains(other.id) else { return nil }
        opened.append(other.id)
        if atem.refuses { throw MadeUpChat.Refused() }
        (atem.context.agent, atem.context.chat, atem.context.host) = ("Codex", other.chat, "Truck")
        return (atem, canvas.all)
    }
}

@MainActor
private final class MadeUpCanvas {
    var isOpen = false
    var did: [String] = []
    var result = (drawn: 0, leftOut: 0)
    var refuses = false
    /// Flutter answers a moment later.
    var isSlow = false
    var waiting: [() -> Void] = []
    var all: RemoteTalkCanvas {
        .init(isOpen: { self.isOpen }, see: { then in self.answer { then(#"{"canvas":"It is 1000 wide.","things":[{"id":"1","x":100.5}]}"#) } },
            draw: { self.did.append($0) }, finish: { then in
                self.did.append("finish")
                self.answer { then(self.result.drawn, self.result.leftOut) }
            }, send: { text in
                if self.refuses { throw MadeUpChat.Refused() }
                self.did.append("send \(text)")
                return "message-9"
            })
    }
    func answer(_ then: @escaping () -> Void) { if isSlow { waiting.append(then) } else { then() } }
}

@MainActor
final class RemoteTalkTests: XCTestCase {
    private var voice = MadeUpVoice(), link = MadeUpLink(), chat = MadeUpChat(), canvas = MadeUpCanvas()
    private var talk: RemoteTalk!
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private var calls = 0

    override func setUp() async throws {
        (voice, link, chat, canvas, calls) = (MadeUpVoice(), MadeUpLink(), MadeUpChat(), MadeUpCanvas(), 0)
        talk = RemoteTalk(chat: chat, canvas: canvas.all, voice: voice, link: link, now: { [unowned self] in now })
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        link.sent = []
    }

    override func tearDown() async throws { talk.end() }

    private func user(_ turn: Int, _ text: String) { said("user", turn, text).forEach { voice.received(2, $0) } }
    private func ai(_ turn: Int, _ text: String) { said("assistant", turn, text).forEach { voice.received(2, $0) } }

    /// The call's result, or nothing while the host hasn't answered.
    @discardableResult private func call(_ tool: RemoteTalkReply.Tool) -> RemoteTalkRequest.Result? {
        calls += 1
        link.heard(.call(id: "call-\(calls)", tool))
        return result(of: calls)
    }

    private func result(of call: Int) -> RemoteTalkRequest.Result? {
        for case .result("call-\(call)", let result) in link.sent { return result }
        return nil
    }

    private var told: [String] { link.sent.compactMap { if case .tell(let text) = $0 { text } else { nil } } }
    private var items: [RemoteTalk.Entry.Item] { talk.entries.map(\.item) }

    private func deliver(_ message: Int, _ delivery: RemoteTalkDelivery) {
        chat.deliveries["message-\(message)"] = delivery
        talk.refresh()
    }

    // MARK: The talk

    func testStartsWithTheChatAndJoinsTheChannel() {
        let link = MadeUpLink(), voice = MadeUpVoice()
        let talk = RemoteTalk(chat: chat, voice: voice, link: link)
        talk.start(language: "en-US")
        XCTAssertEqual(link.sent, [.start(about: chat.context.about(), agent: "Claude", chat: "Portal", language: "en-US")])
        XCTAssertEqual(talk.activity, .starting)
        XCTAssertEqual(voice.did, [], "the microphone waits for the Station")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        XCTAssertEqual(voice.did, ["join talk-1"])
        XCTAssertEqual(talk.activity, .listening)
        XCTAssertEqual(talk.knownUpTo, Date(timeIntervalSince1970: 60))
        talk.end()
        XCTAssertEqual(voice.did, ["join talk-1", "leave"])
        XCTAssertEqual(link.sent.last, .stop)
        XCTAssertEqual(talk.state, .over(""))
    }

    func testBothSidesWords() {
        ai(0, "What do you want to talk about?")
        user(1, "Is it")
        user(1, "Is it tested?")
        ai(1, "Not")
        user(2, "Then")
        ai(1, "Not yet.")
        XCTAssertEqual(items, [.voice("What do you want to talk about?"), .user("Is it tested?"), .voice("Not yet."), .user("Then")])
    }

    func testWhatItDoesNow() {
        XCTAssertEqual(talk.activity, .listening)
        chunks(["object": "message.state", "state": "speaking"]).forEach { voice.received(2, $0) }
        XCTAssertEqual(talk.activity, .speaking)
        talk.setMuted(true)
        XCTAssertEqual(talk.activity, .muted)
        talk.setMuted(false)
        XCTAssertEqual(talk.activity, .speaking)
        chunks(["object": "message.state", "state": "listening"]).forEach { voice.received(2, $0) }
        call(.askAgent("Is it tested?"))
        XCTAssertEqual(talk.activity, .asking)
        call(.showMessage("Test it"))
        XCTAssertEqual(talk.activity, .confirming)
        XCTAssertEqual(voice.did, ["join talk-1", "mute", "unmute"])
    }

    func testAsksAfterAQuietMinuteAndEndsWithoutAnAnswer() {
        now += 59
        talk.tick()
        ai(1, "It is tested.")
        now += 40
        ai(1, "It is tested.")
        now += 19
        talk.tick()
        XCTAssertEqual(told, [])
        now += 1
        talk.tick()
        talk.tick()
        XCTAssertEqual(told, ["[The user has been quiet]"], "words said again don't count, and it asks once")
        now += 3
        ai(2, "Are you still there?")
        now += 19
        talk.tick()
        XCTAssertEqual(talk.state, .on)
        now += 1
        talk.tick()
        XCTAssertEqual(talk.state, .over("The discussion ended because it was quiet."))
        XCTAssertEqual(voice.did.last, "leave")
        XCTAssertEqual(link.sent.last, .stop)
    }

    func testAWordOrATouchIsAnAnswer() {
        call(.showMessage("Test it"))
        for here in [{ self.user(3, "Yes.") }, { self.talk.setMuted(true) }, { self.talk.edit("Test it all") }, { self.talk.dropCard() }] {
            now += 60
            talk.tick()
            XCTAssertEqual(told.last, "[The user has been quiet]")
            now += 19
            here()
            now += 59
            talk.tick()
            XCTAssertEqual(talk.state, .on)
        }
        XCTAssertEqual(told.filter { $0 == "[The user has been quiet]" }.count, 4)
    }

    func testAYesToBeingThereIsNotAYesToTheCard() {
        call(.showMessage("Test it"))
        now += 60
        talk.tick()
        user(4, "Yes")
        user(4, "Yes, I am.")
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        XCTAssertEqual(chat.sent, [])
        user(5, "Send it.")
        XCTAssertNil(call(.sendMessage))
        XCTAssertEqual(chat.sent, ["Test it"])
    }

    func testEndsByTheStationAndTheVoice() {
        link.heard(.ended("replaced"))
        XCTAssertEqual(talk.state, .over("Another discussion started on your account, so this one ended."))
        XCTAssertEqual(voice.did.last, "leave")
        link.heard(.call(id: "late", .showMessage("Test it")))
        XCTAssertEqual(items, [])
        // The first end is the one that counts.
        voice.failed("No network")
        XCTAssertEqual(talk.state, .over("Another discussion started on your account, so this one ended."))
    }

    func testARefusedStart() {
        let link = MadeUpLink(), voice = MadeUpVoice()
        let talk = RemoteTalk(chat: chat, voice: voice, link: link)
        talk.start(language: "en-US")
        link.heard(.error("talk_not_set_up"))
        XCTAssertEqual(talk.state, .over("Voice isn’t set up on your Station yet."))
        XCTAssertFalse(voice.did.contains { $0.hasPrefix("join") })
    }

    func testAnErrorLaterIsOnlyALine() {
        link.heard(.error("ai_unavailable"))
        link.heard(.error("bad_request"))
        XCTAssertEqual(items, [.trouble("The voice AI couldn’t answer.")])
        XCTAssertEqual(talk.state, .on)
    }

    // MARK: The card

    func testTheCardWaitsForTheUsersYes() {
        XCTAssertEqual(call(.sendMessage), .error("no card"))
        user(1, "Let Claude test it")
        XCTAssertEqual(call(.showMessage(" Test a restore. ")), .shown)
        XCTAssertEqual(talk.openCard, .init(text: "Test a restore.", state: .open))
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        // The turn that asked for it may still get its last words, and the AI's own aren't the user's.
        user(1, "Let Claude test it.")
        ai(1, "Shall I send it?")
        user(2, "[Claude answered] yes, send it")
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        XCTAssertEqual(chat.sent, [])

        user(3, "Yes")
        XCTAssertNil(call(.sendMessage), "the host's answer comes first")
        XCTAssertEqual(chat.sent, ["Test a restore."])
        XCTAssertEqual(items.last(where: { if case .card = $0 { true } else { false } }), .card(.init(text: "Test a restore.", state: .sending)))
        deliver(1, .delivered)
        XCTAssertEqual(result(of: calls), .sent)
        XCTAssertNil(talk.openCard)
        XCTAssertEqual(call(.sendMessage), .error("no card"), "not twice")
        XCTAssertEqual(told, [], "the result said it")
    }

    func testAnotherCardTakesItsPlace() {
        call(.showMessage("Test a restore."))
        user(1, "Yes, and on staging")
        call(.showMessage("Test a restore on staging."))
        XCTAssertEqual(items, [.user("Yes, and on staging"), .card(.init(text: "Test a restore on staging.", state: .open))])
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        user(2, "Send it")
        // The same card again takes nothing back.
        call(.showMessage("Test a restore on staging."))
        XCTAssertNil(call(.sendMessage))
        XCTAssertEqual(chat.sent, ["Test a restore on staging."])
    }

    func testAnEditedCardNeedsANewYes() {
        call(.showMessage("Test a restore."))
        user(1, "Yes")
        talk.edit("Test a restore. Not on production.")
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        user(2, "Now send it")
        XCTAssertNil(call(.sendMessage))
        XCTAssertEqual(chat.sent, ["Test a restore. Not on production."])

        // Edit was pressed, but nothing typed yet.
        call(.showMessage("Run the tests."))
        user(3, "Yes")
        talk.edit()
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
    }

    func testSendAndNotNowByHand() {
        call(.showMessage("Test a restore."))
        talk.sendCard()
        XCTAssertEqual(chat.sent, ["Test a restore."])
        XCTAssertEqual(told, [])
        deliver(1, .delivered)
        XCTAssertEqual(told, ["[The user pressed Send. Claude has the message.]"])
        XCTAssertEqual(items, [.card(.init(text: "Test a restore.", state: .sent))])

        call(.showMessage("And another."))
        talk.dropCard()
        XCTAssertEqual(told.last, "[The user pressed Not now. The message isn’t sent.]")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(call(.sendMessage), .error("no card"))
    }

    func testCommandsAreRefused() {
        for text in ["/clear", "  !rm -rf build", "", " \n"] {
            guard case .error = call(.showMessage(text)) else { return XCTFail(text) }
            guard case .error = call(.askAgent(text)) else { return XCTFail(text) }
        }
        XCTAssertNil(talk.openCard)
        // Nor can it become one on the card.
        call(.showMessage("Test a restore."))
        talk.edit("/clear")
        user(1, "Send it")
        XCTAssertEqual(call(.sendMessage), .error("A message can’t start with / or !"))
        talk.sendCard()
        XCTAssertEqual(chat.sent, [])
        XCTAssertEqual(call(.unknown), .error("unknown tool"))
    }

    func testTheHostsReasonForNotTakingIt() {
        call(.showMessage("Test a restore."))
        user(1, "Yes")
        call(.sendMessage)
        deliver(1, .failed("Another device controls this agent."))
        XCTAssertEqual(result(of: calls), .error("Another device controls this agent."))
        XCTAssertEqual(items.first, .card(.init(text: "Test a restore.", state: .failed("Another device controls this agent."))))
        XCTAssertEqual(told, [])
        // Try Again in the chat.
        deliver(1, .sending)
        deliver(1, .delivered)
        XCTAssertEqual(items.first, .card(.init(text: "Test a restore.", state: .sent)))
        XCTAssertEqual(told, ["[Claude has the message now.]"])

        chat.refuses = true
        call(.showMessage("And another."))
        talk.sendCard()
        XCTAssertEqual(told.last, "[The message couldn’t be sent to Claude.] Genie is offline.")
        XCTAssertEqual(items.last, .trouble("Genie is offline."))
        XCTAssertEqual(talk.openCard?.text, "And another.", "it can be sent again")
        XCTAssertEqual(call(.askAgent("Why?")), .error("Genie is offline."))
    }

    func testASlowHostDoesNotHoldTheCall() {
        call(.askAgent("Is it tested?"))
        now += 9
        talk.tick()
        XCTAssertNil(result(of: 1))
        now += 1
        talk.tick()
        XCTAssertEqual(result(of: 1), .error("Claude’s host hasn’t taken it yet. You’ll get news when it has."))
        deliver(1, .delivered)
        XCTAssertEqual(told, ["[Claude has the message now.]"])
    }

    func testCancelledInTheChat() {
        call(.askAgent("Is it tested?"))
        deliver(1, .withdrawn)
        XCTAssertEqual(result(of: 1), .error("The user cancelled it."))
        XCTAssertEqual(items, [])
        XCTAssertNil(call(.askAgent("Is it tested on staging?")))
    }

    // MARK: Questions and news

    func testOneQuestionAtATime() {
        XCTAssertNil(call(.askAgent("Is it tested?")))
        XCTAssertEqual(chat.sent, ["Is it tested?"])
        XCTAssertEqual(items, [.asked("Asked Claude: “Is it tested?”")])
        deliver(1, .delivered)
        XCTAssertEqual(result(of: 1), .asked)
        XCTAssertEqual(call(.askAgent("And the phones?")), .error("still waiting for the first answer"))

        chat.context.messages.append(.init(fromAgent: true, at: now, text: "Not yet.\nI can test it."))
        deliver(1, .done("Not yet.\nI can test it."))
        XCTAssertEqual(items.last, .news("Claude answered: Not yet."))
        XCTAssertEqual(link.sent.suffix(2), [.context(about: chat.context.about()), .tell("[Claude answered] Not yet.\nI can test it.")],
            "it knows the chat before it hears the news")
        XCTAssertEqual(talk.knownUpTo, now)
        XCTAssertNil(call(.askAgent("And the phones?")))
    }

    func testTheTurnsEndIsToldOnce() {
        call(.showMessage("Test a restore."))
        user(1, "Yes")
        call(.sendMessage)
        // Taken and done between two looks.
        deliver(1, .done(String(repeating: "x", count: 5_000)))
        XCTAssertEqual(result(of: calls), .sent)
        XCTAssertEqual(told, ["[Claude finished] " + String(repeating: "x", count: 4_000)])
        XCTAssertEqual(items.last, .news("Claude finished"))
        talk.refresh()
        XCTAssertEqual(told.count, 1)
    }

    func testAnApprovalIsNews() {
        // One from before the talk stands in the context.
        chat.approvals = ["approval-0"]
        talk = RemoteTalk(chat: chat, voice: voice, link: link)
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        talk.refresh()
        XCTAssertEqual(told, [])
        chat.approvals = ["approval-0", "approval-1"]
        talk.refresh()
        talk.refresh()
        XCTAssertEqual(told, ["[Claude waits for an approval on the card.]"])
        chat.approvals = []
        talk.refresh()
        chat.approvals = ["approval-2"]
        talk.refresh()
        XCTAssertEqual(told.count, 2)
    }

    func testNewsInTheChatIsKnownOnceNoTurnRuns() {
        chat.hasNews = false
        chat.context.messages.append(.init(fromAgent: false, at: now, text: "Typed by the user"))
        talk.tick()
        XCTAssertEqual(link.sent, [])
        chat.hasNews = true
        talk.tick()
        talk.tick()
        XCTAssertEqual(link.sent, [.context(about: chat.context.about())])
    }

    // MARK: The canvas

    private func draw(_ call: String, _ changes: RemoteTalkJSON...) { link.heard(.draw(call: call, changes: changes)) }
    private let box = RemoteTalkJSON.fields(["do": .text("add"), "x": .number(100), "bold": .flag(true)])

    func testItSeesTheCanvasOnceTheOwnerOpensItOrItAsks() {
        XCTAssertEqual(call(.seeCanvas), .canvas(["canvas": .text("It is 1000 wide."), "things": .list([.fields(["id": .text("1"), "x": .number(100.5)])])]))
        let known = RemoteTalkRequest.context(about: chat.context.about(), canvas: true)
        XCTAssertEqual(link.sent.first, known)
        talk.usesCanvas(); call(.seeCanvas)
        XCTAssertEqual(link.sent.filter { $0 == known }.count, 1, "said once")
        chat.context.messages.append(.init(fromAgent: true, at: nil, text: "New."))
        talk.tick()
        XCTAssertEqual(link.sent.last, .context(about: chat.context.about(), canvas: true))

        for isOpen in [false, true] {
            let link = MadeUpLink(), canvas = MadeUpCanvas()
            canvas.isOpen = isOpen
            let talk = RemoteTalk(chat: chat, canvas: canvas.all, voice: MadeUpVoice(), link: link)
            talk.start(language: "en-US")
            talk.usesCanvas()
            let start = RemoteTalkRequest.start(about: chat.context.about(), agent: "Claude", chat: "Portal", language: "en-US", canvas: isOpen)
            XCTAssertEqual(link.sent, [start] + (isOpen ? [] : [.context(about: chat.context.about(), canvas: true)]))
            talk.end(); talk.usesCanvas()
            XCTAssertEqual(link.sent.last, .stop)
        }
    }

    func testADrawingComesInPiecesAndHasAnEnd() {
        ai(0, "Look.")
        draw("draw-1", box)
        XCTAssertEqual(items, [.voice("Look."), .drawing(.init())])
        XCTAssertEqual(talk.activity, .drawing)
        let changes = try? JSONSerialization.jsonObject(with: Data(canvas.did[0].utf8)) as? NSArray
        XCTAssertEqual(changes, [["do": "add", "x": 100, "bold": true]])
        user(1, "Good.")
        draw("draw-1", .nothing, .list([]))
        canvas.result = (6, 1)
        link.heard(.call(id: "draw-1", .draw))
        XCTAssertEqual(link.sent, [.result(call: "draw-1", .drew(drawn: 6, leftOut: 1))])
        XCTAssertEqual(items, [.voice("Look."), .drawing(.init(isDone: true, drawn: 6, leftOut: 1)), .user("Good.")])
        XCTAssertEqual(talk.activity, .listening)
        XCTAssertEqual(canvas.did.count, 3)
        XCTAssertEqual(call(.draw), .drew(drawn: 0, leftOut: 0), "nothing was drawn for this one")

        // The next one starts before the end of the last.
        draw("draw-2", box); draw("draw-3", box)
        XCTAssertEqual(Array(items.suffix(2)), [.drawing(.init(isDone: true, drawn: 6, leftOut: 1)), .drawing(.init())])
    }

    func testAnInterruptedDrawingEndsByItself() {
        canvas.result = (2, 0)
        draw("draw-1", box)
        now += 4; talk.tick(); draw("draw-1", box)
        now += 4; talk.tick()
        XCTAssertEqual(items, [.drawing(.init())])
        now += 1; talk.tick(); talk.tick()
        XCTAssertEqual(items, [.drawing(.init(isDone: true, drawn: 2))])
        XCTAssertEqual(canvas.did.filter { $0 == "finish" }.count, 1)
        XCTAssertEqual(link.sent, [])
        // It was only slow.
        draw("draw-1", box)
        XCTAssertEqual(items, [.drawing(.init(drawn: 2))])
        link.heard(.call(id: "draw-1", .draw))
        XCTAssertEqual(link.sent, [.result(call: "draw-1", .drew(drawn: 4, leftOut: 0))])

        draw("draw-2", box)
        talk.end()
        XCTAssertEqual(items.last, .drawing(.init(isDone: true, drawn: 2)))
        let did = canvas.did.count
        draw("draw-2", box); link.heard(.call(id: "draw-2", .draw)); call(.seeCanvas)
        XCTAssertEqual(canvas.did.count, did, "it is over")
        XCTAssertEqual(link.sent.last, .stop)
    }

    func testAPhonesCanvasAnswersAMomentLater() {
        canvas.isSlow = true
        canvas.result = (3, 0)
        draw("draw-1", box)
        now += 6; talk.tick(); talk.tick()
        XCTAssertEqual(canvas.did.filter { $0 == "finish" }.count, 1)
        draw("draw-2", box)
        link.heard(.call(id: "draw-2", .draw))
        XCTAssertNil(call(.seeCanvas))
        canvas.waiting.forEach { $0() }
        XCTAssertEqual(link.sent.dropFirst(), [.result(call: "draw-2", .drew(drawn: 3, leftOut: 0)),
            .result(call: "call-1", .canvas(["canvas": .text("It is 1000 wide."), "things": .list([.fields(["id": .text("1"), "x": .number(100.5)])])]))])
        XCTAssertEqual(items, [.drawing(.init(isDone: true, drawn: 3)), .drawing(.init(isDone: true, drawn: 3))])
    }

    func testTheCardTakesTheCanvasAlong() async throws {
        call(.showMessage("Add this drawing.", canvas: true))
        XCTAssertEqual(talk.openCard?.hasCanvas, true)
        user(1, "Yes")
        call(.showMessage("Add this drawing.", canvas: true))
        XCTAssertNil(call(.sendMessage))
        XCTAssertEqual(items.first, .card(.init(text: "Add this drawing.", state: .sending, hasCanvas: true)))
        chat.deliveries["message-9"] = .delivered
        for _ in 0..<100 where result(of: 3) == nil { await Task.yield() }
        XCTAssertEqual(result(of: 3), .sent)
        XCTAssertEqual(canvas.did, ["send Add this drawing."])
        XCTAssertEqual(chat.sent, [])

        // Left out, it is an ordinary message that needs a new yes.
        call(.showMessage("Another.", canvas: true))
        user(2, "Yes")
        talk.leaveOutCanvas()
        XCTAssertEqual(call(.sendMessage), .error("not confirmed"))
        user(3, "Send it")
        call(.sendMessage)
        XCTAssertEqual(chat.sent, ["Another."])

        canvas.refuses = true
        call(.showMessage("A third.", canvas: true))
        talk.sendCard()
        XCTAssertNil(talk.openCard)
        for _ in 0..<100 where talk.openCard == nil { await Task.yield() }
        XCTAssertEqual(talk.openCard, .init(text: "A third.", state: .open, hasCanvas: true), "it can be tried again")
        XCTAssertEqual(items.last, .trouble("Genie is offline."))
        XCTAssertEqual(told.last, "[The message couldn’t be sent to Claude.] Genie is offline.")
    }

    func testAChatWithoutACanvas() {
        let link = MadeUpLink(), talk = RemoteTalk(chat: chat, voice: MadeUpVoice(), link: link)
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        link.heard(.call(id: "a", .seeCanvas)); link.heard(.draw(call: "b", changes: [box])); link.heard(.call(id: "b", .draw)); link.heard(.call(id: "c", .showMessage("Test it", canvas: true)))
        XCTAssertEqual(link.sent.dropFirst(), [.result(call: "a", .error("no canvas")), .result(call: "b", .drew(drawn: 0, leftOut: 0)), .result(call: "c", .shown)])
        XCTAssertEqual(talk.entries.map(\.item), [.card(.init(text: "Test it", state: .open))])
        talk.end()
    }

    // MARK: Earlier discussions

    func testTheUserLoadsEarlierRounds() {
        let rounds = (1...20).map { RemoteTalkRound(user: "Question \($0)", voice: "Answer \($0)") }
        link.sent = []
        talk.remember(Array(rounds.suffix(10)))
        XCTAssertEqual(talk.remembered.count, 10)
        XCTAssertEqual(talk.presentation["remembers"] as? Int, 10)
        talk.remember(rounds)
        guard link.sent.count == 2, case .context(let about, false) = link.sent[1] else { return XCTFail() }
        XCTAssertTrue(about.contains("- The user: Question 1\n  You: Answer 1\n") && about.contains("Question 20"))

        // They stay known when the chat goes on.
        chat.context.messages.append(.init(fromAgent: true, at: now, text: "New."))
        talk.tick()
        guard case .context(let later, false) = link.sent[2] else { return XCTFail() }
        XCTAssertTrue(later.contains("Question 20") && later.hasSuffix("New."))
        talk.end()
        talk.remember([])
        XCTAssertEqual(talk.remembered.count, 20)
    }

    // MARK: Another chat

    private let chats = MadeUpChats()

    private func startWithOthers() {
        talk.end()
        (link, chat) = (MadeUpLink(), MadeUpChat())
        talk = RemoteTalk(chat: chat, canvas: canvas.all, chats: chats, voice: voice, link: link, now: { [unowned self] in now })
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testItKnowsTheOtherChats() {
        startWithOthers()
        guard case .start(let about, _, _, _, let names, _, _) = link.sent[0] else { return XCTFail() }
        XCTAssertEqual(names, ["Atem", "Vox", "Vox"])
        XCTAssertTrue(about.contains("\n\nOther chats the user can switch to:\n- Atem, Codex on Truck\n- Vox, Claude on Genie\n- Vox, Claude on Genie (2)\n\n["), about)
        XCTAssertEqual(call(.switchChat("Portal")), .error("No other chat has this name. There are: Atem, Codex on Truck; Vox, Claude on Genie; Vox, Claude on Genie (2)"))
        XCTAssertEqual(call(.switchChat("vox")), .error("More than one chat has this name. Ask which one, and use its line."))
        XCTAssertEqual(chats.opened, [])
    }

    func testSwitchingByVoice() async throws {
        startWithOthers()
        call(.askAgent("Is it tested?"))
        deliver(1, .delivered)
        call(.showMessage("Run the tests."))
        draw("draw-1", box)
        link.sent = []
        XCTAssertNil(call(.switchChat(" atem ")))
        await settle()
        XCTAssertEqual(chats.opened, ["atem"])
        XCTAssertEqual((talk.agent, talk.chatName, talk.firstAgent).0, "Codex")
        XCTAssertEqual(talk.chatName, "Atem")
        XCTAssertEqual(talk.firstAgent, "Claude")
        guard case .context(let about, false) = link.sent[0], case .result(_, .switched("Atem", let context)) = link.sent[1] else { return XCTFail("\(link.sent)") }
        XCTAssertTrue(about.hasPrefix("Agent: Codex\nChat: Atem\n") && about == context)
        XCTAssertEqual(Array(items.suffix(3)), [.drawing(.init(isDone: true)), .trouble("The message for Claude wasn’t sent."),
            .switched(chat: "Atem", agent: "Codex", upTo: Date(timeIntervalSince1970: 60))])
        XCTAssertNil(talk.openCard)

        // The next one goes to Codex, and Claude's answer still comes.
        XCTAssertNil(call(.askAgent("What waits?")), "Claude's answer doesn't hold it up")
        XCTAssertEqual(chats.atem.sent, ["What waits?"])
        XCTAssertEqual(chat.sent, ["Is it tested?"])
        link.sent = []
        deliver(1, .done("Not yet."))
        XCTAssertEqual(link.sent, [.tell("[Claude in Portal answered] Not yet.")])
        XCTAssertEqual(items.last, .news("Claude in Portal answered: Not yet."))

        // What is new there is known, and what the first chat knew stays as it was.
        chats.atem.context.messages.append(.init(fromAgent: true, at: now, text: "New."))
        talk.tick()
        XCTAssertTrue(items.contains(.switched(chat: "Atem", agent: "Codex", upTo: now)))
        XCTAssertEqual(talk.knownUpTo, Date(timeIntervalSince1970: 60))
    }

    func testTheOwnerAllowsEachRepoOnce() async {
        startWithOthers()
        link.sent = []
        XCTAssertNil(call(.switchChat("Vox, Claude on Genie (2)")))
        await settle()
        XCTAssertEqual(result(of: calls), .error("The user has to press Allow for Vox first. News tells you when they did."))
        XCTAssertEqual(items, [.allow("Vox")])
        XCTAssertEqual(talk.chatName, "Portal")
        talk.allowChat(false)
        XCTAssertEqual(items, [])
        XCTAssertEqual(told, ["[The user pressed Not now. This is still about Portal.]"])
        talk.allowChat(true)
        await settle()
        XCTAssertEqual(chats.opened, [], "nothing waits for a yes")

        link.sent = []
        call(.switchChat("Vox, Claude on Genie (2)")); call(.switchChat("Vox, Claude on Genie"))
        XCTAssertEqual(link.sent.count, 1)
        XCTAssertEqual(result(of: calls - 1), .error("Another switch came after this one."))
        await settle()
        XCTAssertEqual(items, [.allow("Vox")], "only the newest")
        talk.allowChat(true)
        await settle()
        XCTAssertEqual(chats.opened, ["vox"])
        XCTAssertEqual(items, [.switched(chat: "Vox", agent: "Codex", upTo: Date(timeIntervalSince1970: 60))])
        guard case .context = link.sent[link.sent.count - 2] else { return XCTFail() }
        XCTAssertEqual(told.last, "[This is about Vox now.]", "it knows the chat before it hears the news")
    }

    func testAChatThatOpensSlowlyIsNews() async {
        startWithOthers()
        chats.isSlow = true
        link.sent = []
        call(.switchChat("Atem"))
        await settle()
        now += 9; talk.tick()
        XCTAssertEqual(link.sent, [])
        now += 1; talk.tick()
        XCTAssertEqual(result(of: calls), .error("Atem isn’t open yet. You’ll get news when it is."))
        chats.waiting?.resume()
        await settle()
        XCTAssertEqual(talk.chatName, "Atem")
        XCTAssertEqual(told, ["[This is about Atem now.]"])

        chats.isSlow = true
        chats.atem.refuses = true
        call(.switchChat("Atem"))
        await settle()
        now += 10; talk.tick()
        chats.waiting?.resume()
        await settle()
        XCTAssertEqual(told.last, "[Atem couldn’t be opened. This is still about Atem.] Genie is offline.")
    }

    func testSwitchingByHandIsSilent() async {
        startWithOthers()
        call(.showMessage("Run the tests."))
        talk.sendCard()
        deliver(1, .delivered)
        link.sent = []
        chats.canvas.isOpen = true
        talk.go(to: talk.others[0])
        await settle()
        XCTAssertEqual(link.sent.count, 1)
        guard case .context(_, true) = link.sent[0] else { return XCTFail() }
        XCTAssertEqual(items.first, .card(.init(text: "Run the tests.", state: .sent, agent: "Claude")))

        talk.go(to: talk.others[1])
        await settle()
        XCTAssertEqual(items.last, .allow("Vox"))
        talk.allowChat(false)
        XCTAssertEqual(told, [])

        chats.atem.refuses = true
        talk.go(to: talk.others[0])
        await settle()
        XCTAssertEqual(items.last, .trouble("Genie is offline."))
        talk.end()
        talk.go(to: talk.others[0])
        await settle()
        XCTAssertEqual(link.sent.last, .stop)
    }

    func testTheRestOfADrawingIsNotForTheNextChat() async {
        startWithOthers()
        canvas.result = (2, 0)
        draw("draw-1", box)
        talk.go(to: talk.others[0])
        await settle()
        draw("draw-1", box)
        XCTAssertEqual(canvas.did.count, 2, "one change and the end")
        XCTAssertEqual(chats.canvas.did, [])
        XCTAssertEqual(items.filter { $0 == .drawing(.init(isDone: true, drawn: 2)) }.count, 1)
        link.sent = []
        link.heard(.call(id: "draw-1", .draw))
        XCTAssertEqual(link.sent, [.result(call: "draw-1", .drew(drawn: 2, leftOut: 0))])

        draw("draw-2", box)
        XCTAssertEqual(chats.canvas.did.count, 1)
        XCTAssertEqual(items.last, .drawing(.init()))
    }

    func testAFailedCanvasMessageDoesNotGoToTheNextChat() async {
        startWithOthers()
        canvas.refuses = true
        call(.showMessage("Add this.", canvas: true))
        talk.sendCard()
        talk.go(to: talk.others[0])
        await settle()
        XCTAssertNil(talk.openCard)
        XCTAssertFalse(items.contains { if case .card = $0 { true } else { false } })
        XCTAssertEqual(chats.atem.sent, [])
    }

    // MARK: Hanging up

    private func speaks(_ speaking: Bool) { chunks(["object": "message.state", "state": speaking ? "speaking" : "listening"]).forEach { voice.received(2, $0) } }

    func testItHangsUpAfterTheGoodbye() {
        XCTAssertEqual(call(.hangUp), .leaving)
        XCTAssertEqual(talk.activity, .ending)
        speaks(false)
        XCTAssertFalse(talk.isOver, "the goodbye is still to come")
        now += 1; talk.tick()
        speaks(true)
        now += 6; talk.tick()
        XCTAssertFalse(talk.isOver)
        speaks(false)
        XCTAssertEqual(talk.state, .over(""), "as with End")
        XCTAssertEqual(link.sent.last, .stop)
        XCTAssertEqual(voice.did.last, "leave")
    }

    func testItHangsUpWithoutAGoodbyeAndWithOneThatNeverEnds() {
        call(.hangUp)
        now += 2; talk.tick()
        XCTAssertFalse(talk.isOver)
        now += 1; talk.tick()
        XCTAssertTrue(talk.isOver)

        startWithOthers()
        speaks(true)
        call(.hangUp)
        now += 5; talk.tick(); call(.hangUp)
        now += 4; talk.tick()
        XCTAssertFalse(talk.isOver)
        now += 1; talk.tick()
        XCTAssertTrue(talk.isOver)
    }

    // MARK: For the phones' panel

    func testWhatThePanelIsGivenOfASwitch() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "talk-switch", withExtension: "json", subdirectory: "Fixtures"))
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
        startWithOthers()
        call(.showMessage("Run the tests."))
        talk.sendCard()
        deliver(1, .delivered)
        talk.go(to: talk.others[0])
        await settle()
        call(.switchChat("Vox, Claude on Genie"))
        await settle()
        call(.hangUp)
        XCTAssertEqual(talk.presentation as NSDictionary, state)
    }

    func testWhatThePanelIsGivenOfACanvas() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "talk-canvas", withExtension: "json", subdirectory: "Fixtures"))
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
        canvas.result = (6, 1)
        draw("draw-1", box)
        link.heard(.call(id: "draw-1", .draw))
        call(.showMessage("Add this drawing.", canvas: true))
        draw("draw-2", box)
        XCTAssertEqual(talk.presentation as NSDictionary, state)
    }

    func testWhatThePanelIsGiven() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "talk-state", withExtension: "json", subdirectory: "Fixtures"))
        let states = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]]).map { $0 as NSDictionary }
        var shown: [String: Any] { talk.presentation }
        let starting = RemoteTalk(chat: chat, voice: MadeUpVoice(), link: MadeUpLink())
        starting.start(language: "en-US")
        XCTAssertEqual(starting.presentation as NSDictionary, states[0])
        starting.end()

        ai(0, "What do you want to talk about?")
        user(1, "Is it tested?")
        call(.askAgent("Is it tested?"))
        deliver(1, .done("Not yet."))
        link.heard(.error("ai_unavailable"))
        call(.showMessage("Run the tests."))
        talk.sendCard()
        call(.showMessage("Test a restore."))
        XCTAssertEqual(shown as NSDictionary, states[1])
        talk.edit("/clear")
        XCTAssertEqual(((shown["entries"] as? [[String: Any]])?.last)?["problem"] as? String, "A message can’t start with / or !")
        talk.edit("Test a restore.")
        talk.sendCard()
        deliver(2, .delivered)
        deliver(3, .failed("Another device controls this agent."))
        talk.setMuted(true)
        XCTAssertEqual(shown as NSDictionary, states[2])

        let quiet = RemoteTalk(chat: chat, voice: voice, link: link, now: { [unowned self] in now })
        quiet.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        for _ in 0..<2 { now += 60; quiet.tick() }
        XCTAssertEqual(quiet.presentation as NSDictionary, states[3])
    }
}

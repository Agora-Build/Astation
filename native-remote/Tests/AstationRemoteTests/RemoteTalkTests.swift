import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class MadeUpVoice: RemoteTalkVoice {
    var received: (Data) -> Void = { _ in }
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
    func start(about: String, agent: String, chat: String, language: String) {
        sent.append(.start(about: about, agent: agent, chat: chat, language: language))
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
final class RemoteTalkTests: XCTestCase {
    private var voice = MadeUpVoice(), link = MadeUpLink(), chat = MadeUpChat()
    private var talk: RemoteTalk!
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private var calls = 0

    override func setUp() async throws {
        (voice, link, chat, calls) = (MadeUpVoice(), MadeUpLink(), MadeUpChat(), 0)
        talk = RemoteTalk(chat: chat, voice: voice, link: link, now: { [unowned self] in now })
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        link.sent = []
    }

    override func tearDown() async throws { talk.end() }

    private func user(_ turn: Int, _ text: String) { said("user", turn, text).forEach(voice.received) }
    private func ai(_ turn: Int, _ text: String) { said("assistant", turn, text).forEach(voice.received) }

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
        chunks(["object": "message.state", "state": "speaking"]).forEach(voice.received)
        XCTAssertEqual(talk.activity, .speaking)
        talk.setMuted(true)
        XCTAssertEqual(talk.activity, .muted)
        talk.setMuted(false)
        XCTAssertEqual(talk.activity, .speaking)
        chunks(["object": "message.state", "state": "listening"]).forEach(voice.received)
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

    // MARK: For the phones' panel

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

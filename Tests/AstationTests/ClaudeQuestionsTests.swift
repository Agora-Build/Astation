import SwiftUI
import XCTest
@testable import Menubar

private let merge = AtemQuestion(header: "Pull requests", question: "Should I merge both pull requests?", multi_select: false,
    options: [.init(label: "Merge and deploy dev", description: "Squash-merge both and remove the branches."),
              .init(label: "Not yet", description: "Leave both open.")])
private let tests = AtemQuestion(header: "", question: "Which tests should I run before that?", multi_select: true,
    options: [.init(label: "Android", description: "About 4 minutes."), .init(label: "iPhone", description: ""), .init(label: "Station", description: "")])
private let plan = "## Move the sign-in code\n\n1. Take the token check out of `src/auth.ts`.\n\t- Keep its tests.\n2. Run all tests."
private let cardID = "88888888-8888-4888-8888-888888888888"

final class ClaudeQuestionWireTests: XCTestCase {
    private func request(_ questions: [AtemQuestion]? = nil, plan: String? = nil, rules: [AtemApprovalRule] = []) -> AtemApprovalRequest {
        AtemApprovalRequest(approval_id: cardID, session_id: "ses-aaaaaaaaaaaa", process_gen: "22222222-2222-4222-8222-222222222222",
            tool: "AskUserQuestion", summary: "", created_at: 1, always_rules: rules, questions: questions, plan: plan)
    }

    private func question(header: String = "", _ text: String = "Q", labels: [String] = ["A"], description: String = "") -> AtemQuestion {
        AtemQuestion(header: header, question: text, multi_select: false, options: labels.map { .init(label: $0, description: description) })
    }

    private func long(_ count: Int) -> String { String(repeating: "a", count: count) }

    func testACardHasOneToFourQuestionsOrAPlanAndNoRule() {
        XCTAssertTrue(request([merge]).valid)
        XCTAssertTrue(request([merge, tests, merge, tests]).valid)
        XCTAssertTrue(request(plan: plan).valid)
        XCTAssertTrue(request().valid, "an ordinary approval")
        XCTAssertFalse(request([]).valid)
        XCTAssertFalse(request([merge, tests, merge, tests, merge]).valid)
        XCTAssertFalse(request([merge], plan: plan).valid, "never both")
        let rule = AtemApprovalRule(rule_id: "r", label: "l", scope: "session")
        XCTAssertFalse(request([merge], rules: [rule]).valid)
        XCTAssertFalse(request(plan: plan, rules: [rule]).valid)
    }

    func testTheTextsOfACardHaveTheirBounds() {
        for good in [question(header: long(64)), question(long(2048)), question("two\nlines", description: "two\nlines"),
                     question(labels: Array(repeating: long(256), count: 8)), question(description: long(1024)), question(description: "")] {
            XCTAssertTrue(request([good]).valid)
        }
        for bad in [question(header: long(65)), question(header: "a\nb"), question(""), question(long(2049)), question("a\tb"), question("a\u{1b}b"),
                    question(labels: []), question(labels: Array(repeating: "A", count: 9)), question(labels: [""]), question(labels: [long(257)]),
                    question(labels: ["a\nb"]), question(description: long(1025)), question(description: "a\u{85}b")] {
            XCTAssertFalse(request([bad]).valid)
        }
        XCTAssertFalse(question(String(repeating: "é", count: 1025)).valid, "bytes count, not characters")
        XCTAssertTrue(request(plan: long(32_768)).valid)
        for bad in ["", long(32_769), "a\rb"] { XCTAssertFalse(request(plan: bad).valid) }
    }

    func testAnAnswerIsCheckedAgainstItsQuestion() {
        XCTAssertTrue(AtemAnswer(options: [1]).fits(merge))
        XCTAssertTrue(AtemAnswer(text: "Only the first one.\n\tThe second needs a test.").fits(merge))
        for bad in [AtemAnswer(), AtemAnswer(options: [0, 1]), AtemAnswer(options: [0], text: "and more"), AtemAnswer(options: [2]),
                    AtemAnswer(options: [-1]), AtemAnswer(text: ""), AtemAnswer(text: long(2049)), AtemAnswer(text: "a\rb")] {
            XCTAssertFalse(bad.fits(merge), "\(bad)")
        }
        for good in [AtemAnswer(options: [0]), AtemAnswer(options: [0, 2]), AtemAnswer(options: [0, 1, 2], text: long(2048)), AtemAnswer(text: "none")] {
            XCTAssertTrue(good.fits(tests), "\(good)")
        }
        for bad in [AtemAnswer(), AtemAnswer(options: [2, 0]), AtemAnswer(options: [1, 1]), AtemAnswer(options: [0, 3])] {
            XCTAssertFalse(bad.fits(tests), "\(bad)")
        }
    }

    func testEachCardTakesOnlyItsOwnDecisions() {
        func fits(_ decision: AtemApprovalAnswer.Decision, _ card: AtemApprovalRequest, answers: [AtemAnswer]? = nil) -> Bool {
            AtemApprovalAnswer(approvalID: cardID, decision: decision, answers: answers).fits(card)
        }
        let ask = request([merge, tests]), wish = request(plan: plan), tool = request()
        let answers = [AtemAnswer(options: [0]), AtemAnswer(options: [0, 2])]
        XCTAssertTrue(fits(.answer, ask, answers: answers))
        XCTAssertFalse(fits(.answer, ask, answers: answers.reversed()))
        XCTAssertFalse(fits(.answer, ask, answers: [answers[0]]), "one for each question")
        XCTAssertFalse(fits(.answer, ask))
        XCTAssertFalse(fits(.allowOnce, ask))
        XCTAssertFalse(fits(.allowAlways, ask))
        for card in [wish, tool] {
            XCTAssertTrue(fits(.allowOnce, card))
            XCTAssertFalse(fits(.answer, card, answers: answers))
        }
        for card in [ask, wish, tool] { XCTAssertTrue(fits(.deny, card)) }
    }

    func testTheAnswersPayloadIsExact() throws {
        let answer = AtemApprovalAnswer(approvalID: cardID, decision: .answer,
            answers: [AtemAnswer(options: [0]), AtemAnswer(text: "only the first one")])
        XCTAssertNoThrow(try AtemApprovalAnswer.validate(answer.payload))
        XCTAssertEqual(try answer.payload.canonical(),
            #"{"answers":[{"options":[0]},{"options":[],"text":"only the first one"}],"approval_id":"\#(cardID)","decision":"answer"}"#)
        func refused(_ json: String, _ why: String) throws {
            let payload = try AtemSessionJSON.parse(Data(#"{"approval_id":"\#(cardID)",\#(json)}"#.utf8))
            XCTAssertThrowsError(try AtemApprovalAnswer.validate(payload), why)
        }
        try refused(#""decision":"answer""#, "no answers")
        try refused(#""decision":"answer","answers":[]"#, "none")
        try refused(#""decision":"answer","answers":[{"options":[0]},{"options":[0]},{"options":[0]},{"options":[0]},{"options":[0]}]"#, "five")
        try refused(#""decision":"answer","answers":[{"text":"a"}]"#, "no options")
        try refused(#""decision":"answer","answers":[{"options":[],"text":null}]"#, "nothing")
        try refused(#""decision":"answer","answers":[{"options":["0"]}]"#, "no number")
        try refused(#""decision":"answer","answers":[{"options":[1,0]}]"#, "falling")
        try refused(#""decision":"answer","answers":[{"options":[8]}]"#, "no card has nine")
        try refused(#""decision":"answer","answers":[{"options":[0],"why":"a"}]"#, "another field")
        try refused(#""decision":"answer","answers":[{"options":[0]}],"message":"a""#, "a message")
        for decision in ["allow_once", "deny"] { try refused(#""decision":"\#(decision)","answers":[{"options":[0]}]"#, decision) }
    }

    func testAnyDenyMayHaveTwoKilobytes() {
        func deny(_ message: String) throws { try AtemApprovalAnswer.validate(AtemApprovalAnswer(approvalID: cardID, decision: .deny, message: message).payload) }
        XCTAssertNoThrow(try deny(long(2048)))
        XCTAssertNoThrow(try deny("Leave this:\n\tsrc/legacy"))
        XCTAssertThrowsError(try deny("a\rb"))
        XCTAssertThrowsError(try deny(long(2049)))
    }

    func testEveryFieldOfAQuestionIsThere() throws {
        let whole = #"{"header":"","question":"Q","multi_select":false,"options":[{"label":"A","description":""}]}"#
        XCTAssertTrue(try JSONDecoder().decode(AtemQuestion.self, from: Data(whole.utf8)).valid)
        for field in [#""header":"","#, #""question":"Q","#, #""multi_select":false,"#, #","description":"""#] {
            XCTAssertThrowsError(try JSONDecoder().decode(AtemQuestion.self, from: Data(whole.replacingOccurrences(of: field, with: "").utf8)), field)
        }
    }

    func testTheHostsRefusalsHaveOurWords() {
        func words(_ detail: String?, _ code: String = "invalid_request", from agent: String = "Claude") -> String {
            AtemApprovalAnswer.words(for: AtemSessionRefusal(code: code, detail: detail), from: agent)
        }
        XCTAssertEqual(words(nil, from: "Codex"), "Codex couldn’t take this answer. Try again.")
        XCTAssertEqual(words(nil, "stale_target", from: "Codex"), "Codex no longer waits for this answer.")
        XCTAssertEqual(words("own words need the prompt permission"), "This device can’t send your own words. Choose one of the answers.")
        XCTAssertEqual(words("the approval is gone", "stale_target"), "Claude no longer waits for this answer.")
        XCTAssertEqual(words("an answer is stuck in the terminal; finish it there", "busy"), "An answer is stuck in the terminal. Finish it there, or choose Don’t Answer.")
        for detail in ["one answer for each question", "a question has no answer", "the text is empty"] { XCTAssertEqual(words(detail), "Answer every question first.") }
        XCTAssertEqual(words("the text is over 2048 bytes"), "This text is too long. It can have up to 2 KB.")
        XCTAssertEqual(words("the text has a control character"), "This text has hidden control characters, so it can’t be sent.")
        for detail in [nil, "no such option", "/etc/host"] { XCTAssertEqual(words(detail), "Claude couldn’t take this answer. Try again.") }
    }

    private func part(_ state: String, questions: [AtemQuestion]? = [merge, tests], plan: String? = nil, answers: [AtemAnswer]? = nil) -> AgentChatPart {
        AgentChatPart(id: "p", kind: "approval", summary: "Q", approval_id: cardID, tool: "AskUserQuestion", always_rules: [], state: state,
            questions: questions, plan: plan, answers: answers)
    }

    func testTheChatsPartCarriesTheAnswersOnceItIsAnswered() {
        let answers = [AtemAnswer(options: [0]), AtemAnswer(options: [1], text: "and the Mac")]
        XCTAssertTrue(part("pending").isValid)
        XCTAssertTrue(part("answered", answers: answers).isValid)
        var sent = part("answered", answers: answers); sent.reason = "answered_remote"
        XCTAssertTrue(sent.isValid)
        var wish = part("denied", questions: nil, plan: plan); wish.note = "Leave this:\n\tsrc/legacy"
        XCTAssertTrue(wish.isValid)
        XCTAssertFalse(part("answered").isValid)
        for state in ["answered", "answered_terminal"] {
            for given in [answers, [AtemAnswer(options: [0], text: "and the Mac"), AtemAnswer()]] {
                XCTAssertTrue(part(state, answers: given).isValid, "the terminal also takes both, and nothing")
            }
            for given in [[answers[0]], [AtemAnswer(options: [2]), answers[1]], [answers[0], AtemAnswer(options: [1, 0])], [answers[0], AtemAnswer(text: "a\rb")]] {
                XCTAssertFalse(part(state, answers: given).isValid, "\(given)")
            }
            XCTAssertFalse(part(state, questions: nil, answers: []).isValid)
            XCTAssertFalse(part(state, questions: nil, plan: plan, answers: []).isValid)
        }
        XCTAssertFalse(part("pending", answers: answers).isValid)
        XCTAssertFalse(part("answered", questions: nil, plan: plan, answers: answers).isValid)
        XCTAssertFalse(part("answered", questions: nil).isValid, "an ordinary approval is allowed or denied")
        XCTAssertFalse(part("pending", plan: plan).isValid, "never both")
        XCTAssertFalse(part("someday").isValid, "an unknown state")
        for state in ["pending", "allowed", "denied", "answered_terminal", "expired", "closed"] {
            XCTAssertTrue(part(state, questions: nil, plan: plan).isValid, state)
            XCTAssertTrue(part(state).isValid, state)
        }
    }

    func testEveryTextCountsTowardTheMessage() {
        let plain = part("pending", questions: nil)
        var words = [merge.header, merge.question, tests.question]
        for option in merge.options + tests.options { words += [option.label, option.description] }
        let texts = words.reduce(0) { $0 + $1.utf8.count }
        XCTAssertEqual(part("pending").contentBytes - plain.contentBytes, texts)
        XCTAssertEqual(part("pending").historyBytes - plain.historyBytes, texts)
        let answered = part("answered", answers: [AtemAnswer(options: [0]), AtemAnswer(options: [1], text: "né")])
        XCTAssertEqual(answered.contentBytes - plain.contentBytes, texts + 3)
        let big = part("pending", questions: nil, plan: long(32_768))
        XCTAssertEqual(big.contentBytes - plain.contentBytes, 32_768)
        XCTAssertEqual(big.historyBytes - plain.historyBytes, 32_768)
    }

    func testAMessageHoldsNoMoreThanItsBytesOfPlans() throws {
        for (plans, fits) in [(3, true), (4, false)] {
            let f = SessionFixture(); try f.ready(); try f.chat("opened", sequence: 0)
            let opened = try XCTUnwrap(f.chats.last { $0.op == "open" })
            var event = AgentChatWire(op: "message", conversationId: opened.conversationId, agentId: opened.agentId,
                generation: f.target.process_gen, sequence: 1)
            event.messageId = "plans"; event.role = "assistant"; event.turnId = "turn-1"; event.createdAt = .milliseconds(1)
            event.parts = (0..<plans).map { var part = part("closed", questions: nil, plan: long(32_768)); part.id = "p\($0)"; return part }
            f.client.receiveChat(event, from: f.route)
            XCTAssertEqual(f.client.activitySnapshot(f.target)?.closed, !fits, "\(plans) plans")
        }
    }
}

final class ClaudeQuestionClientTests: XCTestCase {
    private let answers = [AtemAnswer(options: [0]), AtemAnswer(options: [0, 2], text: "and the Mac")]

    func testAnAnswerGoesOutOnceWithoutALeaseAndIsNowhereInTheJournal() throws {
        let f = SessionFixture(); try f.ready()
        let card = try f.approval(questions: [merge, tests])
        XCTAssertEqual(f.client.approvals[cardID]?.questions, [merge, tests])
        XCTAssertNil(f.client.answerApproval(card, decision: .allowOnce), "an allow answers no question")
        XCTAssertNil(f.client.answerApproval(card, decision: .answer, answers: [answers[0]]))
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
        XCTAssertNotNil(f.client.answerApproval(card, decision: .answer, answers: answers))
        let wire = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(wire.payload, AtemApprovalAnswer(approvalID: cardID, decision: .answer, answers: answers).payload)
        XCTAssertNil(wire.binding?.lease_epoch)
        XCTAssertNil(f.client.answerApproval(card, decision: .deny))
        let saved = String(decoding: try JSONEncoder().encode(f.disk.state), as: UTF8.self)
        for words in ["and the Mac", "Merge", "Which tests"] { XCTAssertFalse(saved.contains(words)) }
    }

    func testAPlanTakesAYesOrWhatToChange() throws {
        for change in [nil, "Leave src/legacy as it is."] {
            let f = SessionFixture(); try f.ready()
            let card = try f.approval(plan: plan)
            XCTAssertNil(f.client.answerApproval(card, decision: .answer, answers: answers))
            XCTAssertNotNil(f.client.answerApproval(card, decision: change == nil ? .allowOnce : .deny, message: change))
            XCTAssertEqual(f.sent.last?.payload?["message"], change.map { .string($0) })
        }
    }

    func testOwnWordsNeedWhatAMessageNeeds() throws {
        let f = SessionFixture(); try f.ready()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SessionFixture.descriptor())) as? [String: Any])
        object["capabilities"] = ["terminal-v1"]
        try f.snapshot(sequence: 2, descriptors: [JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: object))])
        let card = try f.approval(questions: [merge])
        XCTAssertFalse(f.client.canSendWords(to: f.target.session_id))
        XCTAssertNil(f.client.answerApproval(card, decision: .answer, answers: [AtemAnswer(text: "Only the first one")]))
        XCTAssertNotNil(f.client.answerApproval(card, decision: .answer, answers: [AtemAnswer(options: [1])]))
    }

    func testARefusedAnswerCanBeGivenAgainButAnOrdinaryApprovalStaysAsItWas() throws {
        let f = SessionFixture(); try f.ready()
        let card = try f.approval(questions: [merge, tests])
        XCTAssertNotNil(f.client.answerApproval(card, decision: .answer, answers: answers))
        XCTAssertFalse(f.client.canAnswer(card))
        try f.refuse("invalid_request")
        XCTAssertTrue(f.client.canAnswer(card))
        let again = try XCTUnwrap(f.client.answerApproval(card, decision: .answer, answers: answers))
        try f.answerReceipt(again, state: .accepted)
        XCTAssertFalse(f.client.canAnswer(card))
        try f.answerReceipt(again, state: .rejected, time: 101)
        XCTAssertTrue(f.client.canAnswer(card))

        let other = SessionFixture(); try other.ready()
        let command = try other.approval()
        XCTAssertNotNil(other.client.answerApproval(command, decision: .allowOnce))
        try other.refuse("invalid_request")
        XCTAssertFalse(other.client.canAnswer(command))
    }

    func testAnAnswerWithoutItsReceiptIsAskedForAndNotSentAgain() throws {
        let first = SessionFixture(); try first.ready()
        let card = try first.approval(questions: [merge])
        first.canSend = false
        XCTAssertNotNil(first.client.answerApproval(card, decision: .answer, answers: [AtemAnswer(options: [0])]))
        let second = SessionFixture(disk: first.disk); try second.ready()
        _ = try second.approval(questions: [merge])
        XCTAssertTrue(second.sent.contains { $0.op == "receipt_query" })
        XCTAssertFalse(second.sent.contains { $0.op == "submit" })
        XCTAssertFalse(second.client.canAnswer(card))

        // The host never got it.
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = second.sent.last { $0.op == "receipt_query" }?.id; reply.receipts = []
        try second.receive(reply)
        XCTAssertTrue(second.client.canAnswer(card))
        XCTAssertNotNil(second.client.answerApproval(card, decision: .answer, answers: [AtemAnswer(options: [1])]))
    }

    func testAMalformedQuestionNeverMakesACard() throws {
        let f = SessionFixture(); try f.ready()
        XCTAssertThrowsError(try { var message = AtemSessionMessage(op: "approval_request")
            message.approval_id = cardID; message.session_id = f.target.session_id; message.process_gen = f.target.process_gen
            message.tool = "AskUserQuestion"; message.summary = ""; message.created_at = 1; message.always_rules = []
            message.questions = [merge]; message.plan = plan
            try message.validate() }(), "both")
        _ = try? f.approval(questions: [merge], plan: plan)
        XCTAssertTrue(f.client.approvals.isEmpty)
    }
}

/// The card on the Mac: what is chosen, how long it stays, and what the lists show.
@MainActor
final class ClaudeQuestionCardTests: XCTestCase {
    private func live(_ f: SessionFixture = SessionFixture()) throws -> (f: SessionFixture, inbox: ApprovalInbox) {
        let inbox = ApprovalInbox()
        f.client.onChange = { inbox.sync(sourceID: "host", client: f.client, host: "Genie") }
        try f.ready()
        return (f, inbox)
    }

    private func answer(_ entry: ApprovalInboxEntry, _ inbox: ApprovalInbox) throws -> String {
        let answers = try XCTUnwrap(inbox.drafts[entry].answers(to: try XCTUnwrap(entry.request.questions)))
        return try XCTUnwrap(inbox.answer(entry, decision: .answer, answers: answers))
    }

    func testSendWaitsUntilEveryQuestionHasAnAnswer() {
        var draft = AskDraft([merge, tests])
        XCTAssertNil(draft.answers(to: [merge, tests]))
        draft.choose(0, of: 0, several: false)
        XCTAssertNil(draft.answers(to: [merge, tests]), "the second has none")
        draft.choose(2, of: 1, several: true); draft.choose(0, of: 1, several: true)
        XCTAssertEqual(draft.answers(to: [merge, tests]), [AtemAnswer(options: [0]), AtemAnswer(options: [0, 2])])
        draft.choose(1, of: 0, several: false)
        XCTAssertEqual(draft.answers(to: [merge, tests])?.first, AtemAnswer(options: [1]), "one of them, not both")
        draft.choose(2, of: 1, several: true); draft.choose(0, of: 1, several: true)
        XCTAssertNil(draft.answers(to: [merge, tests]), "a second tap takes a choice away")
    }

    func testOnesOwnWordsStandAloneOrBesideSeveralChoices() {
        var one = AskDraft([merge])
        one.choose(0, of: 0, several: false)
        one.toggleWords(of: 0, several: false)
        XCTAssertNil(one.answers(to: [merge]), "nothing is written yet")
        one.answers[0].words = " \n\t"
        XCTAssertNil(one.answers(to: [merge]))
        one.answers[0].words = "  Only the first one.\r\n\tIt has a test.\u{1b}\u{0}\r"
        XCTAssertEqual(one.answers(to: [merge]), [AtemAnswer(options: [], text: "Only the first one.\n\tIt has a test.")])
        one.choose(1, of: 0, several: false)
        XCTAssertEqual(one.answers(to: [merge]), [AtemAnswer(options: [1])], "a choice takes the place of the words")

        var several = AskDraft([tests])
        several.choose(0, of: 0, several: true)
        several.toggleWords(of: 0, several: true)
        XCTAssertEqual(several.answers(to: [tests]), [AtemAnswer(options: [0])], "an open box may stay empty beside a choice")
        several.answers[0].words = "and the Mac"
        XCTAssertEqual(several.answers(to: [tests]), [AtemAnswer(options: [0], text: "and the Mac")])
        several.answers[0].words = String(repeating: "é", count: 1024)
        XCTAssertNotNil(several.answers(to: [tests]))
        several.answers[0].words? += "."
        XCTAssertNil(several.answers(to: [tests]), "more than 2 KiB")
        several.toggleWords(of: 0, several: true)
        XCTAssertEqual(several.answers(to: [tests]), [AtemAnswer(options: [0])])
    }

    func testWhatAPlanShouldChangeCantBeEmptyOrTooLong() {
        var draft = AskDraft(nil)
        XCTAssertNil(draft.wish)
        draft.change = "  \n"
        XCTAssertNil(draft.wish)
        draft.change = "Leave src/legacy.\r\n\tIt is still used. "
        XCTAssertEqual(draft.wish, "Leave src/legacy.\n\tIt is still used.")
        draft.change = String(repeating: "a", count: 2049)
        XCTAssertNil(draft.wish)
    }

    func testTheChoicesStayWhileTheCardIsOpenAndGoWithIt() throws {
        let (f, inbox) = try live(), other = "99999999-9999-4999-8999-999999999998"
        _ = try f.approval(questions: [merge, tests])
        _ = try f.approval(id: other, questions: [merge])
        let entry = try XCTUnwrap(inbox.entries.first { $0.request.approval_id == cardID }), second = try XCTUnwrap(inbox.entries.first { $0.request.approval_id == other })
        inbox.drafts[entry].choose(0, of: 0, several: false)
        inbox.drafts[second].choose(1, of: 0, several: false)
        let draft = inbox.drafts[entry]
        XCTAssertNotEqual(draft, AskDraft([merge, tests]))

        // Atem sends its cards again, and the connection goes and comes back.
        _ = try f.approval(questions: [merge, tests])
        XCTAssertEqual(inbox.drafts[entry], draft)
        let source = f.source
        f.source = nil; f.client.tick()
        XCTAssertEqual(inbox.entries.first { $0.id == entry.id }?.available, false)
        XCTAssertEqual(inbox.drafts[entry], draft)
        f.source = source.map { AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"), account: $0.account,
            device: $0.device, pairingSession: $0.pairingSession) }
        f.client.connectionChanged()
        try f.handshake(); try f.snapshot()
        _ = try f.approval(questions: [merge, tests]); _ = try f.approval(id: other, questions: [merge])
        XCTAssertEqual(inbox.drafts[entry], draft)

        // The terminal was first, with half of it chosen here.
        try f.closeApproval(cardID, reason: "answered_terminal")
        XCTAssertEqual(inbox.drafts[entry], AskDraft([merge, tests]))
        XCTAssertNil(inbox.answer(entry, decision: .answer, answers: [AtemAnswer(options: [0]), AtemAnswer(options: [0])]))
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
        XCTAssertNotEqual(inbox.drafts[second], AskDraft([merge]), "the other card is still open")
        try f.closeApproval(other, reason: "answered_remote")
        XCTAssertEqual(inbox.drafts[second], AskDraft([merge]), "another device answered it")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(f.disk.state), as: UTF8.self).contains("Merge"))
    }

    func testARefusalSaysWhyAndLeavesTheChoicesForAnotherTry() throws {
        let (f, inbox) = try live()
        _ = try f.approval(questions: [merge])
        var entry: ApprovalInboxEntry { inbox.entries[0] }
        inbox.drafts[entry].toggleWords(of: 0, several: false)
        inbox.drafts[entry].answers[0].words = "only the first one"
        let draft = inbox.drafts[entry]
        for (code, detail, words) in [
            ("invalid_request", "own words need the prompt permission", "This device can’t send your own words. Choose one of the answers."),
            ("busy", nil, "Claude couldn’t take this answer. Try again."),
            ("busy", "an answer is stuck in the terminal; finish it there", "An answer is stuck in the terminal. Finish it there, or choose Don’t Answer."),
        ] as [(String, String?, String)] {
            _ = try answer(entry, inbox)
            XCTAssertFalse(entry.canAnswer)
            XCTAssertNil(entry.refusal, "the earlier one is over")
            try f.refuse(code, detail: detail)
            XCTAssertTrue(entry.canAnswer)
            XCTAssertEqual(entry.refusal, words)
            XCTAssertEqual(inbox.drafts[entry], draft)
        }
        for (detail, words) in [("gone", "Claude couldn’t take this answer. Try again."), ("an answer is stuck in the terminal; finish it there", "An answer is stuck in the terminal. Finish it there, or choose Don’t Answer.")] {
            try f.answerReceipt(try answer(entry, inbox), state: .rejected, detail: detail)
            XCTAssertTrue(entry.canAnswer)
            XCTAssertEqual(entry.refusal, words)
        }
        try f.answerReceipt(try XCTUnwrap(inbox.answer(entry, decision: .deny)), state: .accepted)
        XCTAssertNil(entry.refusal)
        XCTAssertEqual(entry.status, "Accepted by Atem; waiting for the agent.")
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 6)
    }

    func testAnAnswerWhoseReceiptIsLostIsNotOfferedAgain() throws {
        let (f, inbox) = try live()
        _ = try f.approval(questions: [merge])
        let entry = inbox.entries[0]
        inbox.drafts[entry].choose(0, of: 0, several: false)
        f.canSend = false
        _ = try answer(entry, inbox)
        XCTAssertFalse(inbox.entries[0].canAnswer)
        XCTAssertNil(inbox.entries[0].refusal)
        XCTAssertEqual(inbox.entries[0].status, "Checking the decision receipt; it will not be sent again.")
    }

    func testDontAnswerAndAPlansTwoAnswers() throws {
        let (f, inbox) = try live(), ids = [cardID, "99999999-9999-4999-8999-999999999991", "99999999-9999-4999-8999-999999999992"]
        _ = try f.approval(questions: [merge]); _ = try f.approval(id: ids[1], plan: plan); _ = try f.approval(id: ids[2], plan: plan)
        func entry(_ id: String) throws -> ApprovalInboxEntry { try XCTUnwrap(inbox.entries.first { $0.request.approval_id == id }) }
        XCTAssertNil(inbox.answer(try entry(ids[0]), decision: .allowOnce), "a yes doesn't answer a question")
        XCTAssertNotNil(inbox.answer(try entry(ids[0]), decision: .deny))
        XCTAssertEqual(f.sent.last?.payload, .object(["approval_id": .string(ids[0]), "decision": .string("deny")]))
        XCTAssertNotNil(inbox.answer(try entry(ids[1]), decision: .allowOnce))
        XCTAssertEqual(f.sent.last?.payload, .object(["approval_id": .string(ids[1]), "decision": .string("allow_once")]))
        inbox.drafts[try entry(ids[2])].change = "Leave src/legacy as it is."
        XCTAssertNotNil(inbox.answer(try entry(ids[2]), decision: .deny, message: inbox.drafts[try entry(ids[2])].wish))
        XCTAssertEqual(f.sent.last?.payload,
            .object(["approval_id": .string(ids[2]), "decision": .string("deny"), "message": .string("Leave src/legacy as it is.")]))
    }

    func testEveryOpenCardOfSeveralHostsStaysInTheList() throws {
        let inbox = ApprovalInbox()
        for host in 0..<3 {
            let f = SessionFixture(); try f.ready()
            for card in 0..<50 { _ = try f.approval(id: String(format: "88888888-8888-4888-8888-%06d%06d", host, card), questions: [merge]) }
            inbox.sync(sourceID: "host-\(host)", client: f.client, host: "Host \(host)")
            withExtendedLifetime(f) {}
        }
        XCTAssertEqual(inbox.entries.count, 150)
    }

    // MARK: Afterwards

    private func part(_ state: String, questions: [AtemQuestion]? = nil, plan: String? = nil, answers: [AtemAnswer]? = nil, note: String? = nil) -> AgentChatPart {
        AgentChatPart(id: "p1", kind: "approval", summary: "Q", approval_id: cardID, tool: "AskUserQuestion", always_rules: [], state: state, note: note,
            questions: questions, plan: plan, answers: answers)
    }

    func testTheSmallCardSaysWhatWasAnswered() throws {
        func shown(_ part: AgentChatPart) throws -> [String?] {
            let outcome = try XCTUnwrap(AskOutcome(part, agent: "Claude"))
            return [outcome.heading] + outcome.rows.flatMap { [$0.question, $0.answer] }
        }
        XCTAssertEqual(try shown(part("answered", questions: [merge, tests], answers: [AtemAnswer(options: [1]), AtemAnswer(options: [0, 2], text: "and the Mac")])),
            ["You answered", merge.question, merge.options[1].label, tests.question, [tests.options[0].label, tests.options[2].label, "and the Mac"].joined(separator: ", ")])
        XCTAssertEqual(try shown(part("denied", questions: [merge, tests])), ["You didn’t answer", merge.question, "No answer"])
        XCTAssertEqual(try shown(part("denied", questions: [merge, tests], note: "Later")), ["You answered", merge.question, "Later", tests.question, "Later"])
        XCTAssertEqual(try shown(part("answered_terminal", questions: [merge])), ["Answered in the terminal", merge.question, nil])
        XCTAssertEqual(try shown(part("answered_terminal", questions: [merge, tests], answers: [AtemAnswer(options: [1], text: "tomorrow"), AtemAnswer()])),
            ["Answered in the terminal", merge.question, "Not yet, tomorrow", tests.question, "No answer"])
        XCTAssertEqual(try shown(part("allowed", plan: plan)), ["You answered", "Move the sign-in code", "Go ahead"])
        XCTAssertEqual(try shown(part("denied", plan: plan)), ["You answered", "Move the sign-in code", "Change it"])
        XCTAssertEqual(try shown(part("denied", plan: plan, note: "Leave it.")), ["You answered", "Move the sign-in code", "Change it: Leave it."])
        XCTAssertEqual(try shown(part("expired", plan: plan)).first, "This request expired")
        XCTAssertEqual(try shown(part("closed", questions: [merge])).first, "This request is closed")
        XCTAssertEqual(try shown(part("pending", questions: [merge, tests])).first, "Claude asks two things")
        XCTAssertNil(AskOutcome(part("allowed"), agent: "Claude"), "an ordinary approval looks as before")
    }

    func testAPlanReadsAsMarkdownWithoutLoadingAPicture() {
        let text = ChatText.plan("## Move the code\n\n1. Out of `src/auth.ts`.\n\t- Keep **all** tests.\n\n```\n# not a heading\n\t- not a list\n```\n![A picture](https://example.org/a.png) and [the ticket](https://example.org/1)")
        XCTAssertEqual(String(text.characters), "Move the code\n1. Out of src/auth.ts.\n    •  Keep all tests.\n\n# not a heading\n    - not a list\nA picture and the ticket")
        XCTAssertEqual(text.runs.compactMap(\.link), [URL(string: "https://example.org/1")!])
        XCTAssertEqual(String(ChatText.plan("").characters), "")
        XCTAssertEqual(AskText.title(nil, plan: "\n  \n### Use `b.md`\nmore"), "Use b.md")
        XCTAssertEqual(AskText.title([merge, tests], plan: nil), merge.question)
    }
}

/// The cards as the owner, VoiceOver and the keyboard meet them.
@MainActor
final class ClaudeQuestionViewTests: XCTestCase {
    private struct Cards: View {
        @ObservedObject var inbox: ApprovalInbox
        var body: some View {
            VStack {
                ForEach(inbox.entries.filter { $0.resolution == nil }) { AskCard(entry: $0, inbox: inbox, drafts: inbox.drafts) { _ in } }
            }
            .frame(width: 600)
        }
    }

    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    private var f: SessionFixture!
    private var inbox: ApprovalInbox!
    private var window: KeyWindow!

    override func setUp() async throws {
        _ = NSApplication.shared
        // Only then a view tells what it shows.
        NSApp.accessibilitySetValue(true, forAttribute: Self.enhanced)
        let f = SessionFixture(), inbox = ApprovalInbox()
        f.client.onChange = { inbox.sync(sourceID: "host", client: f.client, host: "Genie") }
        try f.ready()
        (self.f, self.inbox) = (f, inbox)
        window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: Cards(inbox: inbox))
        window.orderBack(nil)
    }

    override func tearDown() async throws {
        window.close()
        NSApp.accessibilitySetValue(false, forAttribute: Self.enhanced)
        f.client.onChange = nil
    }

    private func settle() { for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }

    private struct Element { let label: String; let value: String?; let isOn: Bool; let node: NSObject }

    /// SwiftUI's elements have the methods without the protocol.
    private func elements(_ window: NSWindow) -> [Element] {
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func read(_ object: NSObject) -> [Element] {
            let label = ask(object, "accessibilityLabel") as? String ?? "", value = ask(object, "accessibilityValue") as? String
            let enabled = object.value(forKey: "accessibilityEnabled") as? Bool ?? true
            return (label.isEmpty && value?.isEmpty != false ? [] : [Element(label: label, value: value, isOn: enabled, node: object)])
                + (ask(object, "accessibilityChildren") as? [NSObject] ?? []).flatMap(read)
        }
        return window.contentView.map(read) ?? []
    }
    private func element(_ label: String) throws -> Element { try XCTUnwrap(elements(window).first { $0.label == label }, label) }

    private func press(_ label: String) throws {
        _ = try element(label).node.perform(NSSelectorFromString("accessibilityPerformPress"))
        settle()
    }

    private func type(_ characters: String, _ code: UInt16) throws {
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        settle()
    }

    private func views<T: NSView>(_ type: T.Type) -> [T] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return window.contentView.map(all)?.compactMap { $0 as? T } ?? []
    }

    func testAQuestionIsReadChosenAndSent() throws {
        _ = try f.approval(questions: [merge, tests]); settle()
        let first = "Merge and deploy dev, Squash-merge both and remove the branches."
        XCTAssertEqual(try element(first).value, "Not chosen")
        XCTAssertFalse(try element("Send").isOn)
        try press(first)
        XCTAssertEqual(try element(first).value, "Chosen")
        XCTAssertFalse(try element("Send").isOn, "the second question has no answer yet")
        try press("iPhone"); try press("Station")
        XCTAssertTrue(try element("Send").isOn)
        try press("Send")
        XCTAssertEqual(f.sent.last?.payload, AtemApprovalAnswer(approvalID: cardID, decision: .answer,
            answers: [AtemAnswer(options: [0]), AtemAnswer(options: [1, 2])]).payload)
        XCTAssertFalse(try element("Send").isOn, "it waits for the host")
        XCTAssertFalse(try element("Don’t Answer").isOn)
        XCTAssertEqual(try element(first).value, "Chosen")
        try f.refuse("busy"); settle()
        XCTAssertTrue(elements(window).contains { ($0.value ?? $0.label).hasPrefix("Claude couldn’t take this answer.") })
        try press("Don’t Answer")
        XCTAssertEqual(f.sent.last?.payload, AtemApprovalAnswer(approvalID: cardID, decision: .deny).payload)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 2)
    }

    /// With this Mac's keyboard navigation off, Tab stops only at text boxes and at what asks for the keyboard.
    func testTabAndSpaceReachEveryChoice() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("selectNextKeyView stays on the first choice before macOS 26") }
        _ = try f.approval(questions: [tests]); settle()
        var chosen: [Set<Int>] = []
        for _ in 0..<12 where chosen.last != [0, 1, 2] {
            window.selectNextKeyView(nil); settle()
            guard !(window.firstResponder is NSTextView) else { continue }
            try type(" ", 49)
            chosen.append(inbox.drafts[inbox.entries[0]].answers[0].options)
        }
        XCTAssertEqual(chosen.last, [0, 1, 2], "\(chosen)")
    }

    func testOnesOwnWordsTakeTheKeyboardAndReturnSends() throws {
        _ = try f.approval(questions: [merge]); settle()
        XCTAssertTrue(views(MessageTextView.self).isEmpty)
        try press("Something else…")
        let box = try XCTUnwrap(views(MessageTextView.self).first)
        XCTAssertTrue(window.firstResponder === box)
        try type("\r", 36)
        XCTAssertFalse(f.sent.contains { $0.op == "submit" }, "nothing to send yet")
        box.insertText("only the first one", replacementRange: box.selectedRange()); settle()
        try type("\r", 36)
        XCTAssertEqual(f.sent.last?.payload, AtemApprovalAnswer(approvalID: cardID, decision: .answer,
            answers: [AtemAnswer(options: [], text: "only the first one")]).payload)
    }

    func testAPlanTakesGoAheadOrWhatToChange() throws {
        _ = try f.approval(plan: plan); settle()
        XCTAssertFalse(elements(window).contains { $0.label == "Show all" }, "a short plan is all there")
        try press("Change It…")
        XCTAssertFalse(try element("Send").isOn)
        let box = try XCTUnwrap(views(MessageTextView.self).first)
        box.insertText("Leave src/legacy.", replacementRange: box.selectedRange()); settle()
        try press("Cancel")
        XCTAssertNoThrow(try element("Go Ahead"))
        try press("Change It…")
        XCTAssertEqual(views(MessageTextView.self).first?.string, "")
        inbox.drafts[inbox.entries[0]].change = "Leave src/legacy."; settle()
        try press("Send")
        XCTAssertEqual(f.sent.last?.payload, AtemApprovalAnswer(approvalID: cardID, decision: .deny, message: "Leave src/legacy.").payload)
        try f.answerReceipt(try XCTUnwrap(f.sent.last?.request_id), state: .completed); try f.closeApproval(cardID, reason: "answered_remote")

        let id = "99999999-9999-4999-8999-999999999991"
        _ = try f.approval(id: id, plan: String(repeating: plan + "\n", count: 20)); settle()
        try press("Show all")
        XCTAssertNoThrow(try element("Show less"))
        try press("Go Ahead")
        XCTAssertEqual(f.sent.last?.payload, AtemApprovalAnswer(approvalID: id, decision: .allowOnce).payload)
    }

    func testWithoutTheRightToSendMessagesTheresNoBoxForOnesOwnWords() throws {
        var descriptor = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SessionFixture.descriptor())) as! [String: Any]
        descriptor["capabilities"] = ["terminal-v1"]
        try f.snapshot(sequence: 2, descriptors: [JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: descriptor))])
        _ = try f.approval(questions: [merge]); settle()
        XCTAssertNoThrow(try element("Not yet, Leave both open."))
        XCTAssertFalse(elements(window).contains { $0.label.hasPrefix("Something else") })
    }

    func testTheListsShowWhatIsAskedAndOpenTheChat() throws {
        let ids = ["99999999-9999-4999-8999-999999999991", "99999999-9999-4999-8999-999999999992"]
        _ = try f.approval(); _ = try f.approval(id: ids[0], questions: [merge]); _ = try f.approval(id: ids[1], plan: plan)
        let suite = "questions-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = ApprovalNotifications(inbox: inbox, defaults: defaults, platform: nil, register: { _ in }, unregister: { _ in }, open: { _ in })
        inbox.onNew = nil
        var opened: [String] = []
        notifications.openChat = { opened.append($0.request.approval_id) }
        window.contentView = NSHostingView(rootView: ApprovalNotificationsView(notifications: notifications, inbox: inbox)); settle()
        var texts: [String] { elements(window).map { $0.value.flatMap { $0.isEmpty ? nil : $0 } ?? $0.label } }
        XCTAssertTrue(texts.contains(merge.question))
        XCTAssertTrue(texts.contains("Move the sign-in code"))
        XCTAssertFalse(texts.contains { $0.contains(merge.options[0].label) }, "no choices here")
        XCTAssertEqual(texts.filter { $0 == "Allow Once" }.count, 1, "the ordinary approval keeps its buttons")
        for element in elements(window) where element.label == "Open Chat" { _ = element.node.perform(NSSelectorFromString("accessibilityPerformPress")) }
        XCTAssertEqual(Set(opened), Set(ids))

        func banner(_ id: String) throws -> [String] {
            let entry = try XCTUnwrap(inbox.entries.first { $0.request.approval_id == id })
            window.contentView = NSHostingView(rootView: ApprovalBannerView(entry: entry, review: {}, dismiss: {})); settle()
            return texts
        }
        let question = try banner(ids[0]), ordinary = try banner(cardID)
        for text in ["Claude asks", merge.question, "Open Chat"] { XCTAssertTrue(question.contains(text), "\(question)") }
        for text in ["Approval requested", "npm test", "Review request"] { XCTAssertTrue(ordinary.contains(text), "\(ordinary)") }
    }
}

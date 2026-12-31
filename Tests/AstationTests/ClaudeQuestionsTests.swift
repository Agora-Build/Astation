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
        func words(_ detail: String?, _ code: String = "invalid_request") -> String {
            AtemApprovalAnswer.words(for: AtemSessionRefusal(code: code, detail: detail))
        }
        XCTAssertEqual(words("own words need the prompt permission"), "This device can’t send your own words. Choose one of the answers.")
        XCTAssertEqual(words("the approval is gone", "stale_target"), "Claude no longer waits for this answer.")
        for detail in ["one answer for each question", "a question has no answer"] { XCTAssertEqual(words(detail), "Answer every question first.") }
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
        XCTAssertFalse(part("answered", answers: answers.reversed()).isValid)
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
        let texts = [merge.header, merge.question, tests.question].map(\.utf8.count).reduce(0, +)
            + (merge.options + tests.options).reduce(0) { $0 + $1.label.utf8.count + $1.description.utf8.count }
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

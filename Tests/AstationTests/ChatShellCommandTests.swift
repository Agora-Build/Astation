import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

/// A `!` command of a chat, from the owner's yes to what the host says of it.
@MainActor
final class ChatShellCommandTests: XCTestCase {
    private let f = SessionFixture()
    private let link = FakeCommandLink()
    private lazy var sender = ChatFileSender(now: { [f] in f.time })
    private var asked: [(request: SignRequest, shown: String?)] = []
    private var answer: Result<Data, Error> = .success(Data("signature".utf8))
    private var outcomes: [AtemSessionCommands.ChatOutcome] = []
    private var sequence: UInt64 = 0
    private let secondAttachment = "33333333-3333-4333-8333-333333333334"

    override func setUp() async throws { f.files = sender }

    private func commands(on: Bool? = true, manages: Bool = true, offered: Bool = true) throws -> AtemSessionCommands {
        if f.opens.isEmpty { try f.handshake(remaining: 3_600_000); try f.snapshot() }
        let commands = AtemSessionCommands(now: { [f] in f.time }) { [unowned self] request, question in
            asked.append((request, question.run?.text))
            return try answer.get()
        }
        commands.connected(link, runtime: "runtime-1", offered: offered, manages: manages)
        if let on { commands.receive(.commands(re: nil, on: on)) }
        sender.askAgain = { [unowned self, weak commands] message, client in
            commands?.askInChat(message.text, in: chat(client), again: message.id) { self.outcomes.append($0) }
        }
        return commands
    }

    private func chat(_ client: AtemSessionClient?, hasTask: Bool = false) -> AtemSessionCommands.Chat {
        .init(target: f.target, client: client, sender: sender, host: "Genie", hasTask: hasTask)
    }

    private func ask(_ text: String, _ commands: AtemSessionCommands, hasFiles: Bool = false, hasTask: Bool = false) {
        commands.askInChat(text, hasFiles: hasFiles, in: chat(f.client, hasTask: hasTask)) { [unowned self] in outcomes.append($0) }
    }

    /// Asks for it, and the owner says yes.
    @discardableResult
    private func run(_ text: String, _ commands: AtemSessionCommands) async throws -> AtemSessionMessage {
        ask(text, commands)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(outcomes.last, .sent)
        return try XCTUnwrap(prompts.last)
    }

    private var prompts: [AtemSessionMessage] { f.sent.filter { $0.op == "submit" && $0.kind == "prompt" } }
    private var state: ChatFileSender.Message.State? { sender.messages.last?.state }

    private func refuse(_ prompt: AtemSessionMessage, _ code: String, _ detail: String?, holder: AtemSessionController? = nil) throws {
        var refusal = AtemSessionMessage(op: "error")
        (refusal.re, refusal.code, refusal.detail, refusal.controller) = (prompt.id, code, detail, holder)
        try f.receive(refusal); f.client.tick()
    }

    /// Answers the last question for what became of the requests with none of them.
    private func knowsNothing(_ attachment: String? = nil) throws {
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = try XCTUnwrap(f.sent.last { $0.op == "receipt_query" }).id
        reply.receipts = []
        try f.receive(reply); f.client.tick()
    }

    private func reconnect() throws {
        let source = try XCTUnwrap(f.source)
        f.source = nil
        f.client.connectionChanged()
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
            account: source.account, device: source.device, pairingSession: source.pairingSession)
        f.client.connectionChanged()
        try f.handshake(attachment: secondAttachment)
        try f.snapshot(sequence: 2)
        f.client.tick()
    }

    private func event(_ op: String, _ fields: [String: Any]) throws {
        if f.client.chatSnapshot(f.target) == nil {
            _ = f.client.readChat(f.target)
            sequence = 0
        }
        let data: [String: Any] = ["v": 1, "op": op, "conversationId": try XCTUnwrap(f.client.chatSnapshot(f.target)?.chat_id),
            "agentId": f.target.session_id, "generation": f.target.process_gen, "sequence": sequence]
        sequence += 1
        guard case .agentChat(let chat) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat",
            "data": data.merging(fields) { $1 }])) else { return XCTFail("chat") }
        f.client.receiveChat(chat, from: f.route)
    }

    // MARK: What counts

    func testABangWithoutTheBlanksAroundItIsACommand() {
        for (typed, command) in [("!ls", "!ls"), (" \n!ls -la \n", "!ls -la"), ("!", "!"), ("! ls", "! ls"), ("//ls", nil), ("/compact", nil),
                                 ("Look at !ls", nil), ("Stop!", nil), ("", nil), (" \n", nil), ("\u{200B}!ls", "!ls")] as [(String, String?)] {
            XCTAssertEqual(AtemSessionCommands.chatCommand(typed), command, typed)
        }
    }

    // MARK: Before anything is asked

    func testWhatIsInTheWayIsSaidAtOnce() throws {
        let commands = try commands(on: nil)
        func why(_ text: String = "!ls", hasFiles: Bool = false, hasTask: Bool = false) -> String? {
            outcomes = []
            ask(text, commands, hasFiles: hasFiles, hasTask: hasTask)
            defer { commands.cancelQuestion() }
            guard case .refused(let why)? = outcomes.first else { return nil }
            XCTAssertNil(commands.question)
            return why
        }
        XCTAssertEqual(why(), "Not connected to Genie.")
        commands.receive(.commands(re: nil, on: false))
        XCTAssertEqual(why(), "Commands are off on Genie. Switch them on, on the host’s page.")
        commands.connected(link, runtime: "runtime-1", offered: true, manages: false)
        commands.receive(.commands(re: nil, on: false))
        XCTAssertEqual(why("!"), "Commands are off on Genie. A manager can switch them on, on the host’s page.")
        commands.receive(.commands(re: nil, on: true))
        XCTAssertNil(why())
        for text in ["!", "!  ", "!\t"] { XCTAssertEqual(why(text), "Write a command after the !.") }
        XCTAssertEqual(why("!ls\npwd"), "A ! command is one line.")
        XCTAssertEqual(why(hasFiles: true), "A ! command can’t have files.")
        XCTAssertEqual(why("!ls \u{7}"), "This text has hidden control characters, so it can’t run.")
        XCTAssertEqual(why("!ls \u{202E}x"), "This text has hidden characters, so it can’t run.")
        XCTAssertEqual(why("!ls\u{200B}x"), "This text has hidden characters, so it can’t run.")
        XCTAssertEqual(why("!" + String(repeating: "a", count: 16_384)), "This command is too long. It can have up to 16 KB.")
        XCTAssertEqual(why(hasTask: true), "A ! command runs only while Claude is ready.")

        commands.connected(link, runtime: "runtime-1", offered: false, manages: true)
        XCTAssertEqual(why(), "This host can’t run commands.")
        commands.disconnected()
        XCTAssertEqual(why(), "Not connected to Genie.")
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(sender.messages.isEmpty)
        XCTAssertTrue(asked.isEmpty)
    }

    func testADeviceThatMayOnlyLookSaysSo() throws {
        try f.handshake(permissions: ["view"]); try f.snapshot()
        ask("!ls", try commands())
        XCTAssertEqual(outcomes, [.refused("This device can’t control this host.")])
    }

    func testOnlyAReadyAgentRunsOne() throws {
        let commands = try commands(), busy = "A ! command runs only while Codex is ready."
        var at: UInt64 = 1
        func why() -> AtemSessionCommands.ChatOutcome? {
            outcomes = []
            ask("!ls", commands)
            defer { commands.cancelQuestion() }
            return outcomes.first
        }
        for (activity, outcome) in [("working", busy), ("waiting", busy), ("unknown", busy), ("ready", nil)] as [(String, String?)] {
            at += 1
            try f.snapshot(sequence: at, descriptors: [SessionFixture.descriptor(provider: "codex", activity: activity)])
            XCTAssertEqual(why(), outcome.map { .refused($0) }, activity)
        }
        let approval = try f.approval()
        XCTAssertEqual(why(), .refused(busy))
        try f.closeApproval(approval.approval_id)
        let option = AtemQuestion.Option(label: "A", description: "")
        _ = try f.approval(questions: [AtemQuestion(header: "", question: "Q", multi_select: false, options: [option])])
        XCTAssertNil(why(), "Codex goes on without the answer")

        try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]])
        for status in [["menu": true], ["waiting": ["n": 1, "reason": "typing"]]] as [[String: Any]] {
            try event("status", ["state": "ready", "since": 1_760_500_000_000].merging(status) { $1 })
            XCTAssertEqual(why(), .refused(busy))
        }
        try event("status", ["state": "ready", "since": 1_760_500_000_000])
        XCTAssertNil(why())
        sender.send("Go on", files: [], to: f.target, through: f.client)
        XCTAssertEqual(why(), .refused(busy), "a message is on its way")
        try f.snapshot(sequence: at + 1, descriptors: [SessionFixture.descriptor(state: "exited")])
        XCTAssertEqual(why(), .refused("This agent has stopped."))
    }

    // MARK: The confirmation and the prompt

    func testWhatIsShownIsWhatIsSignedAndSent() async throws {
        let commands = try commands(), text = "!echo “caf\u{E9}”  && ls"
        ask(text, commands)
        let question = try XCTUnwrap(commands.question)
        XCTAssertEqual(question.run?.text, text)
        XCTAssertTrue(question.isInChat)
        XCTAssertEqual(question.agentsPart, "Claude runs it and reads the output.")
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(outcomes.isEmpty)
        await commands.confirm(question)

        XCTAssertEqual(asked.map(\.shown), [text])
        XCTAssertEqual(asked.first?.request.freshConfirmation, true)
        let prompt = try XCTUnwrap(prompts.first)
        XCTAssertEqual(prompt.payload, .object(["text": .string(text),
            "command": .object(["statement": .string(Data(("statement:" + text).utf8).base64EncodedString()), "signature": .string("c2lnbmF0dXJl")])]))
        XCTAssertEqual(prompt.request_id, link.requests.last, "the statement's run")
        XCTAssertEqual(link.requests.count, 2, "a fresh one is signed")
        XCTAssertNil(prompt.deliver)
        XCTAssertEqual(prompt.acquire, true)
        XCTAssertEqual(prompt.binding?.target, f.target)
        XCTAssertNil(commands.question)
        XCTAssertEqual(outcomes, [.sent])
        XCTAssertEqual(sender.messages.map(\.text), [text])
        XCTAssertEqual(state, .sending)
        XCTAssertEqual(sender.messages.first?.canCancel, false)
        XCTAssertEqual(sender.messages.first?.requestID, prompt.request_id)
        XCTAssertNil(commands.page(f.target.session_id).sent, "the CMD tab has no part in it")
        XCTAssertTrue(commands.page(f.target.session_id).runs.isEmpty)

        try f.receipt(try XCTUnwrap(prompt.request_id), state: .accepted); f.client.tick()
        XCTAssertEqual(state, .sent)
        try f.receipt(try XCTUnwrap(prompt.request_id), state: .completed, detail: "sent as a command", time: 101); f.client.tick()
        XCTAssertTrue(sender.messages.isEmpty)
    }

    func testOtherSpacesBecomeOrdinaryOnes() async throws {
        let prompt = try await run("!ls\u{A0}-l", commands())
        XCTAssertEqual(asked.map(\.shown), ["!ls -l"])
        XCTAssertEqual(prompt.payload?["text"], .string("!ls -l"))
        XCTAssertEqual(sender.messages.map(\.text), ["!ls -l"])
    }

    func testANoSendsNothing() async throws {
        let commands = try commands()
        ask("!rm -rf build", commands)
        commands.cancelQuestion()
        XCTAssertNil(commands.question)
        ask("!rm -rf build", commands)
        answer = .failure(CancellationError())
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(outcomes, [.cancelled, .cancelled])
        ask("!rm -rf build", commands)
        answer = .success(Data("signature".utf8))
        link.refusesSignature = true
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(outcomes.last, .refused("This didn’t work. Try again."))
        link.refusesSignature = false
        link.refusal = AtemError.Request(detail: "host feature not available")
        ask("!rm -rf build", commands)
        XCTAssertEqual(outcomes.last, .refused("This host can’t run commands."), "as with the client that doesn't have it yet")
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(sender.messages.isEmpty)
        XCTAssertTrue(f.disk.state.requests.isEmpty)
    }

    func testAQuestionEndsWithTheConnectionOrTheSwitch() async throws {
        let commands = try commands()
        ask("!ls", commands)
        let old = try XCTUnwrap(commands.question)
        commands.disconnected()
        XCTAssertEqual(outcomes, [.refused("The connection was lost before this ran.")])
        await commands.confirm(old)
        commands.connected(link, runtime: "runtime-1", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        ask("!ls", commands)
        commands.receive(.commands(re: nil, on: false))
        XCTAssertNil(commands.question)
        XCTAssertEqual(outcomes.last, .refused("Commands are off on this host."))
        XCTAssertNil(commands.page(f.target.session_id).note, "the CMD tab says nothing of it")
        XCTAssertTrue(asked.isEmpty)
        XCTAssertTrue(prompts.isEmpty)
    }

    func testAnotherStatementThanTheOneReadIsNotSigned() async throws {
        let commands = try commands()
        for change in [{ $0.process = "another" }, { $0.text = "!cafe\u{301}" }, { $0.channel = "another" }] as [(FakeCommandLink) -> Void] {
            (link.process, link.text, link.channel) = ("process", nil, "channel")
            ask("!caf\u{E9}", commands)
            change(link)
            await commands.confirm(try XCTUnwrap(commands.question))
            XCTAssertEqual(outcomes.last, .refused("The agent was started again. Try again."))
        }
        XCTAssertTrue(asked.isEmpty)
        XCTAssertTrue(prompts.isEmpty)
    }

    // MARK: What becomes of it

    func testTheHostsRefusalsInOurWords() async throws {
        let commands = try commands()
        for (code, detail, words) in [
            ("forbidden", "commands are off on this host", "Commands are off on this host."),
            ("forbidden", "a ! command needs all five permissions", "This needs all five permissions."),
            ("invalid_request", "a ! command needs its confirmation", "This needs your confirmation. Try again."),
            ("invalid_request", "a ! command starts with the !", "A ! command starts with the !."),
            ("invalid_request", "a ! command is empty", "Write a command after the !."),
            ("invalid_request", "a command is one line", "A ! command is one line."),
            ("invalid_request", "a ! command takes no files", "A ! command can’t have files."),
            ("invalid_request", "a ! command never waits", "A ! command never waits. Try again."),
            ("busy", "the agent is busy; wait for the current turn to finish", "The agent is working. Try again when it is ready."),
            ("busy", "a task is running; send when it ends", "A task is running. Try again when it ends."),
            ("busy", "an approval is waiting; answer it, then send", "An approval comes first. Answer it, then try again."),
            ("busy", "the agent is asking a question in the terminal; answer it there, then send",
             "A question in the terminal comes first. Answer it there, then try again."),
            ("busy", "a menu is open in the agent; close it, then send", "The agent has a menu open. Close it, then try again."),
            ("busy", "the terminal has unsent input; finish or clear it there", "Text is typed in the terminal. Send or clear it there, then try again."),
            ("busy", "other messages wait", "Other messages wait. Try again when the agent has them."),
            ("busy", nil, "A ! command runs only while the agent is ready."),
            ("forbidden", "the signature doesn't fit", "The signature didn’t fit. Try again."),
            ("stale_target", "confirmed too long ago", "That took too long. Run it again."),
            ("invalid_request", nil, "This didn’t work. Try again."),
        ] as [(String, String?, String)] {
            XCTAssertEqual(AtemSessionCommands.chatReason(code, detail), words)
            // A stale target makes the client ask for the host's list again.
            guard code != "stale_target" else { continue }
            let prompt = try await run("!ls", commands), count = prompts.count
            try refuse(prompt, code, detail)
            XCTAssertEqual(state, .failed(words))
            f.time += 30; f.client.tick()
            XCTAssertEqual(prompts.count, count, "nothing goes twice")
            XCTAssertEqual(sender.cancel(try XCTUnwrap(sender.messages.last).id, through: f.client)?.text, "!ls")
        }
    }

    func testTryAgainAsksAgainWithANewID() async throws {
        let commands = try commands(), first = try await run("!ls", commands)
        try refuse(first, "busy", "the agent is busy; wait for the current turn to finish")
        let id = try XCTUnwrap(sender.messages.first?.id)

        sender.retry(id, through: f.client)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(commands.question?.run?.text, "!ls")
        commands.cancelQuestion()
        XCTAssertEqual(state, .failed("The agent is working. Try again when it is ready."), "it stays as it was")

        sender.retry(id, through: nil)
        XCTAssertNil(commands.question)
        XCTAssertEqual(state, .failed("Not connected to Genie."))

        sender.retry(id, through: f.client)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(prompts.count, 2)
        XCTAssertNotEqual(prompts[1].request_id, first.request_id)
        XCTAssertEqual(prompts[1].request_id, link.requests.last)
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(sender.messages.map(\.id), [id], "one message still")
        XCTAssertEqual(state, .sending)
    }

    func testAnotherDevicesControlIsTakenWithANewConfirmation() async throws {
        let commands = try commands(), holder = AtemSessionController(controller_session: "77777777-7777-4777-8777-777777777777", lease_epoch: 4)
        let first = try await run("!ls", commands)
        try refuse(first, "lease_held", nil, holder: holder)
        XCTAssertEqual(state, .held(holder))
        f.time += 30; f.client.tick()
        XCTAssertEqual(prompts.count, 1)
        sender.retry(try XCTUnwrap(sender.messages.first?.id), takeover: true, through: f.client)
        XCTAssertEqual(prompts.count, 1)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(prompts.last?.takeover, true)
        XCTAssertEqual(prompts.last?.expected_controller, holder)
        XCTAssertNotEqual(prompts.last?.request_id, first.request_id)
        XCTAssertEqual(prompts.last?.payload?["command"]?["statement"], .string("c3RhdGVtZW50OiFscw=="))
        XCTAssertEqual(state, .sending)
    }

    func testTakingOverComesBeforeTheConfirmation() async throws {
        let commands = try commands(), id = "77777777-7777-4777-8777-777777777777", holder = AtemSessionController(controller_session: id, lease_epoch: 4)
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(controller: holder)])
        ask("!ls", commands)
        XCTAssertNil(commands.question, "the owner isn't asked twice")
        XCTAssertEqual(outcomes, [.sent], "it left the box")
        XCTAssertEqual(state, .held(holder))
        XCTAssertEqual(sender.messages.first?.canCancel, true)
        for _ in 0..<5 { f.time += 10; f.client.tick() }
        XCTAssertTrue(prompts.isEmpty)
        let message = try XCTUnwrap(sender.messages.first).id
        sender.retry(message, takeover: true, through: f.client)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(prompts.map(\.expected_controller), [holder])
        XCTAssertEqual(prompts.map(\.takeover), [true])
        XCTAssertEqual(sender.messages.map(\.id), [message])
        XCTAssertEqual(state, .sending)

        // One that failed for another reason waits as well.
        try refuse(try XCTUnwrap(prompts.last), "busy", nil)
        sender.retry(message, through: f.client)
        XCTAssertNil(commands.question)
        XCTAssertEqual(state, .held(holder))
        XCTAssertEqual(sender.cancel(message, through: f.client)?.text, "!ls")
    }

    func testADiscussionsCommandGoesOnlyWithItsOwnersYes() async throws {
        let commands = try commands(), id = sender.send(" !ls", files: [], to: f.target, through: f.client, discussed: true)
        XCTAssertEqual(state, .failed("This needs your confirmation. Try again."))
        XCTAssertTrue(prompts.isEmpty)
        sender.retry(id, through: f.client)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(prompts.map { $0.payload?["text"] }, [.string("!ls")])
        XCTAssertEqual(state, .sending)
    }

    func testADiscussionsCommandDoesntLoseItsFiles() throws {
        let commands = try commands(), file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("things".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let id = sender.send("!ls", files: [try ChatFileDraft(file)], to: f.target, through: f.client, discussed: true)
        XCTAssertEqual(state, .failed("This needs your confirmation. Try again."))
        sender.retry(id, through: f.client)
        XCTAssertNil(commands.question)
        XCTAssertEqual(state, .failed("A ! command can’t have files."))
        XCTAssertEqual(sender.cancel(id, through: f.client)?.files.count, 1)
        XCTAssertTrue(prompts.isEmpty)
    }

    func testOneThatWasLostWithTheConnectionNeverGoesAgainByItself() async throws {
        let commands = try commands()
        try await run("!ls", commands)
        try reconnect()
        f.time += 6; f.client.tick()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(state, .sending, "until the host has said it")
        try knowsNothing()
        XCTAssertEqual(state, .failed("The connection was lost before this ran."))
        let queries = f.sent.filter { $0.op == "receipt_query" }.count
        for _ in 0..<5 { f.time += 6; f.client.tick() }
        XCTAssertEqual(prompts.count, 1)
        XCTAssertGreaterThanOrEqual(f.sent.filter { $0.op == "receipt_query" }.count, queries)
        XCTAssertEqual(sender.messages.first?.canCancel, true)
    }

    func testOneTheHostHasIsFoundOverTheNewConnection() async throws {
        let prompt = try await run("!ls", commands()), request = try XCTUnwrap(prompt.request_id)
        try reconnect()
        f.time += 6; f.client.tick()
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = f.sent.last { $0.op == "receipt_query" }?.id
        reply.receipts = [AtemSessionReceipt(request_id: request, target: f.target, kind: "prompt", state: .completed,
            detail: "sent as a command", updated_at: 101)]
        try f.receive(reply); f.client.tick()
        XCTAssertTrue(sender.messages.isEmpty)
        XCTAssertEqual(prompts.count, 1)
    }

    func testOnTheSameConnectionAnAnswerMayTakeAWhile() async throws {
        let commands = try commands()
        try await run("!ls", commands)
        f.time += 6; f.client.tick()
        try knowsNothing()
        XCTAssertEqual(state, .sending, "the host may still be at it")
        f.time += 6; f.client.tick()
        f.time += 9; f.client.tick()
        try knowsNothing()
        XCTAssertEqual(state, .failed("The connection was lost before this ran."))
        XCTAssertEqual(prompts.count, 1)
    }

    func testNothingOfTheStatementIsSaved() async throws {
        let prompt = try await run("!ls", commands()), request = try XCTUnwrap(prompt.request_id)
        let saved = String(decoding: try JSONEncoder().encode(f.disk.state), as: UTF8.self)
        XCTAssertTrue(saved.contains(request))
        for part in ["statement", "signature", "c3RhdGVtZW50OiFscw==", "c2lnbmF0dXJl"] { XCTAssertFalse(saved.contains(part), part) }
        XCTAssertEqual(f.disk.state.requests.last?.digest, try AtemSessionJSON.object(["text": .string("!ls")]).digest())
    }

    func testAPromptsCommandHasItsTwoStringsAndNothingElse() throws {
        try f.ready()
        let signed = AtemSessionJSON.object(["statement": .string("a"), "signature": .string("b")])
        func isValid(_ text: String, _ fields: AtemSessionJSON.Object, deliver: String? = nil) -> Bool {
            var message = AtemSessionMessage(op: "submit"), payload = fields
            payload["text"] = .string(text)
            message.binding = f.client.binding(for: f.target, mutation: false)
            (message.request_id, message.kind, message.acquire, message.deliver) = (UUID().uuidString.lowercased(), "prompt", true, deliver)
            message.payload = .object(payload)
            return (try? message.validate()) != nil
        }
        XCTAssertTrue(isValid("!ls", ["command": signed]))
        XCTAssertFalse(isValid("!ls", ["command": signed], deliver: "queue"))
        XCTAssertFalse(isValid("ls", ["command": signed]))
        XCTAssertFalse(isValid("!ls", ["command": .object(["statement": .string("a")])]))
        XCTAssertFalse(isValid("!ls", ["command": .object(["statement": .string("a"), "signature": .string("")])]))
        XCTAssertFalse(isValid("!ls", ["command": signed, "files": .array([.string(UUID().uuidString.lowercased())])]))
        XCTAssertFalse(isValid("!ls", ["command": .string("a")]))
    }

    // MARK: What it printed

    private func part(_ text: Any? = "ok", code: Any? = nil, id: String = "output") -> [String: Any] {
        var part: [String: Any] = ["kind": "output", "id": id]
        part["text"] = text
        part["exit_code"] = code
        return part
    }

    private func message(_ parts: [[String: Any]], role: String = "user", command: Bool? = true, text: String = "!cargo test") -> [String: Any] {
        var fields: [String: Any] = ["messageId": "m1", "role": role, "turnId": "turn-1", "createdAt": 1_760_500_000_000,
            "parts": [["id": "p1", "kind": "text", "markdown": text]] + parts]
        fields["command"] = command
        return fields
    }

    func testTheOutputIsAPartOfItsMessage() throws {
        for (parts, output, code) in [([], nil, nil), ([part()], "ok", nil), ([part("")], "", nil), ([part("a\n\tb", code: 0)], "a\n\tb", 0),
                                      ([part("no", code: 101)], "no", 101), ([part(String(repeating: "é", count: 8192))], String(repeating: "é", count: 8192), nil)]
            as [([[String: Any]], String?, Int?)] {
            let f = try opened()
            try receive(message(parts), f, 1)
            let snapshot = try XCTUnwrap(f.client.chatSnapshot(f.target)), ran = try XCTUnwrap(snapshot.messages.first?.ran)
            XCTAssertNil(snapshot.error)
            XCTAssertEqual(ran.command, "cargo test")
            XCTAssertEqual(ran.output?.text, output)
            XCTAssertEqual(ran.output?.exit_code, code)
            XCTAssertEqual(snapshot.messages.first?.written, "", "it isn't offered as an earlier message")
            XCTAssertEqual(snapshot.messages.first?.shown.parts, [])
        }
    }

    func testEveryOtherOutputIsRefused() throws {
        let filled = String(repeating: "a", count: 120_000)
        for (fields, why) in [
            (message([part(String(repeating: "a", count: 16_385))]), "too long"), (message([part(id: "out")]), "another id"),
            (message([part(), part()]), "twice"), (message([part()], role: "assistant"), "an agent's message"),
            (message([part()], command: nil), "no command"), (message([part()], command: false), "no command"),
            (message([part(nil)]), "no text"), (message([part("a\u{1B}[1m")]), "an escape code"), (message([part("a\rb")]), "a carriage return"),
            (message([part(String(repeating: "a", count: 12_000))], text: "!" + filled), "more than a message may have"),
        ] {
            let f = try opened()
            try receive(fields, f, 1)
            XCTAssertEqual(f.client.chatSnapshot(f.target)?.error, "invalid_chat_message", why)
        }
        let f = try opened()
        XCTAssertThrowsError(try receive(message([part(code: 1.5)]), f, 1), "a whole number")
        XCTAssertEqual(AgentChatPart(id: "output", kind: "output", text: "four").historyBytes, 6 + 64 + 4)
    }

    func testTheMessageComesFirstAndItsOutputLater() throws {
        let f = try opened()
        try receive(message([]), f, 1)
        XCTAssertNil(try XCTUnwrap(f.client.chatSnapshot(f.target)?.messages.first?.ran).output)
        try receive(message([part("done", code: 0)]), f, 2)
        let messages = try XCTUnwrap(f.client.chatSnapshot(f.target)?.messages)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.ran?.output?.text, "done")
    }

    func testAnEarlierPageHasItsOutputToo() throws {
        let f = try opened(), page: [String: Any] = ["selector": "newest", "count": 0, "content_bytes": 0, "wire_bytes": 0, "end": false, "next": "older",
            "coverage": "complete", "truncated": false, "holes": [], "oldest_retained": NSNull()]
        try receive(["page": page], f, 1, op: "history_end")
        let id = try XCTUnwrap(f.client.chatHistory(f.target, next: "older"))
        try receive(message([part("old", code: 1)]).merging(["page_id": id, "history": true]) { $1 }, f, 2)
        try receive(["page_id": id, "page": page.merging(["count": 1, "end": true, "next": NSNull()]) { $1 }], f, 3, op: "history_end")
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.first?.ran?.output?.exit_code, 1)
    }

    func testOnlyACommandWithABangIsOne() throws {
        for (text, command) in [("/compact", true), ("Look out!", true), ("!ls", false), ("!ls", nil)] as [(String, Bool?)] {
            let f = try opened()
            try receive(message([], command: command, text: text), f, 1)
            let message = try XCTUnwrap(f.client.chatSnapshot(f.target)?.messages.first)
            XCTAssertNil(message.ran, text)
            XCTAssertEqual(message.written, text)
        }
        let tags = "<bash-input>ls</bash-input>", f = try opened()
        try receive(message([], command: nil, text: tags), f, 1)
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.first?.written, tags, "the host sends no tags any more")
    }

    private func opened() throws -> SessionFixture {
        let f = SessionFixture()
        try f.ready()
        _ = f.client.readChat(f.target)
        try receive(["status": ["state": "ready", "since": 1_760_500_000_000]], f, 0, op: "opened")
        return f
    }

    private func receive(_ fields: [String: Any], _ f: SessionFixture, _ sequence: Int, op: String = "message") throws {
        let data: [String: Any] = ["v": 1, "op": op, "conversationId": try XCTUnwrap(f.client.chatSnapshot(f.target)?.chat_id),
            "agentId": f.target.session_id, "generation": f.target.process_gen, "sequence": sequence]
        guard case .agentChat(let chat) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat",
            "data": data.merging(fields) { $1 }])) else { return XCTFail("chat") }
        f.client.receiveChat(chat, from: f.route)
    }
}

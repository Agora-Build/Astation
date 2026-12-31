import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

final class FakeCommandRequest: CommandRequestProtocol {
    let run: CommandRunStatement?
    let keyID: String
    let channel: String
    let id: String
    let refusesSignature: Bool
    init(_ run: CommandRunStatement?, id: String, keyID: String = "mac", channel: String = "channel", refusesSignature: Bool = false) {
        (self.run, self.id, self.keyID, self.channel, self.refusesSignature) = (run, id, keyID, channel, refusesSignature)
    }
    func statement() -> CommandStatement {
        CommandStatement(account: "account", signer: "mac", hostId: "genie", channelId: channel, ageMs: UInt64(id.unicodeScalars.last!.value), runId: id, run: run)
    }
    func statementBytes() -> Data { Data("statement:\(run?.text ?? "on")".utf8) }
    func signRequest() -> SignRequest {
        SignRequest(keyId: keyID, purpose: .command, freshConfirmation: true, label: "atem-command-v1", input: statementBytes(), bodyJson: nil)
    }
    func finish(signature: Data) throws -> CredSigned {
        if refusesSignature { throw AtemError.Invalid(code: "bad_signature", detail: "") }
        return CredSigned(statement: statementBytes(), signature: signature)
    }
}

/// A made-up client: it builds the statements and keeps what is sent.
@MainActor
final class FakeCommandLink: AtemSessionCommandLink {
    private(set) var sent: [RemoteAgentOperation] = []
    /// The first request, which ends the older connections, came. It isn't in `sent`.
    private(set) var isOpened = false
    var refusal: Error?
    var refusesSignature = false
    var keyID = "mac"
    var channel = "channel"
    var process = "process"
    /// Another text than the one asked for.
    var text: String?
    /// How many statements were built.
    private(set) var built = 0
    private let name: String
    init(_ name: String = "a") { self.name = name }

    func commandsOnRequest() throws -> any CommandRequestProtocol {
        if let refusal { throw refusal }
        built += 1
        return FakeCommandRequest(nil, id: id, keyID: keyID, channel: channel)
    }
    func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        if let refusal { throw refusal }
        built += 1
        return FakeCommandRequest(CommandRunStatement(sessionId: session, processGen: process, text: self.text ?? text, inChat: false),
                                  id: id, keyID: keyID, channel: channel, refusesSignature: refusesSignature)
    }
    /// The IDs of a chat's `!` commands, each the request ID of its message.
    private(set) var requests: [String] = []
    func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        if let refusal { throw refusal }
        built += 1
        requests.append(UUID().uuidString.lowercased())
        return FakeCommandRequest(CommandRunStatement(sessionId: session, processGen: process, text: self.text ?? text, inChat: true), id: requests.last!,
                                  keyID: keyID, channel: channel, refusesSignature: refusesSignature)
    }
    func perform(_ operation: RemoteAgentOperation) throws -> String {
        if let refusal { throw refusal }
        if sent.isEmpty, !isOpened, operation == .commandOpen(session: nil) { isOpened = true; return "\(name)-opening" }
        sent.append(operation)
        return last
    }
    /// The ID of the run that was built last.
    var id: String { "run-\(name)\(built)" }
    /// The ID of the last request.
    var last: String { "\(name)-\(sent.count)" }
    var signed: [String] { sent.compactMap { if case .commandRun(let signed) = $0 { return String(decoding: signed.statement, as: UTF8.self) } else { return nil } } }
    var reads: [UInt64] { sent.compactMap { if case .commandRead(_, _, let from) = $0 { return from } else { return nil } } }
    var opens: [String?] { sent.compactMap { if case .commandOpen(let session) = $0 { return .some(session) } else { return nil } } }
}

@MainActor
final class AtemSessionCommandsTests: XCTestCase {
    private var time: TimeInterval = 1000
    private var asked: [(request: SignRequest, shown: String?)] = []
    private var answer: Result<Data, Error> = .success(Data("signature".utf8))
    private var beforeAnswer: () -> Void = {}
    private let link = FakeCommandLink()
    private let s = "ses-1"

    private func commands(on: Bool? = true, manages: Bool = true, listed: [CommandRun]? = []) -> AtemSessionCommands {
        let commands = AtemSessionCommands(now: { [unowned self] in time }) { [unowned self] request, question in
            asked.append((request, question.run?.text))
            beforeAnswer()
            return try answer.get()
        }
        commands.connected(link, runtime: "runtime-1", offered: true, manages: manages)
        if let on { commands.receive(.commands(re: nil, on: on)) }
        commands.show(s)
        if let listed, on == true { commands.receive(.commandRuns(re: link.last, sessionId: s, runs: listed)) }
        return commands
    }

    private func run(_ id: String, _ text: String = "ls", _ state: CommandRunState = .running, code: UInt8? = nil, took: UInt64 = 0,
                     size: UInt64 = 0, device: String = "mac") -> CommandRun {
        CommandRun(runId: id, deviceId: device, text: text, startedAt: 1, endedAt: state == .running ? nil : 2, elapsedMs: took, state: state,
                   exitCode: code, size: size)
    }

    /// Types and confirms it, and the host answers with the run.
    private func start(_ text: String, _ commands: AtemSessionCommands, size: UInt64 = 0) async -> String {
        commands.type(text, s)
        commands.askToRun(s)
        guard let question = commands.question else { XCTFail("no question"); return "" }
        await commands.confirm(question)
        commands.receive(.command(re: link.last, sessionId: s, run: run(link.id, text, size: size)))
        return link.id
    }

    // MARK: The switch

    func testWithoutTheHostsWordThereIsNoTabAndNoSwitch() {
        let commands = commands(on: nil)
        XCTAssertNil(commands.on)
        XCTAssertFalse(commands.isReady)
        XCTAssertTrue(link.sent.isEmpty, "nothing is asked for")
        commands.askToTurnOn()
        XCTAssertNil(commands.question)
        XCTAssertFalse(commands.canRun(s))
    }

    func testTurnedOnWithOneConfirmationAndOffWithNone() async throws {
        let commands = commands(on: false)
        XCTAssertEqual(commands.on, false)
        XCTAssertTrue(link.sent.isEmpty)
        commands.askToTurnOn()
        let question = try XCTUnwrap(commands.question)
        XCTAssertNil(question.run)
        XCTAssertTrue(link.sent.isEmpty, "not before the owner's yes")
        await commands.confirm(question)
        XCTAssertEqual(link.sent, [.commandsSet(on: CredSigned(statement: Data("statement:on".utf8), signature: Data("signature".utf8)))])
        XCTAssertEqual(commands.on, false, "it moves when the host has answered")
        XCTAssertTrue(commands.isChanging)
        XCTAssertNil(commands.question)
        commands.receive(.commands(re: link.last, on: true))
        XCTAssertEqual(commands.on, true)
        XCTAssertFalse(commands.isChanging)
        XCTAssertEqual(link.opens, [s], "the open tab gets its list")

        commands.turnOff()
        XCTAssertEqual(link.sent.last, .commandsSet(on: nil))
        XCTAssertEqual(asked.count, 1, "off asks for nothing")
        XCTAssertEqual(commands.on, true)
        commands.receive(.commands(re: link.last, on: false))
        XCTAssertEqual(commands.on, false)
        XCTAssertFalse(commands.canRun(s))
        // Another manager turns it on again.
        commands.receive(.commands(re: nil, on: true))
        XCTAssertEqual(commands.on, true)
        XCTAssertEqual(link.opens, [s, s])
    }

    func testOnlyAManagerTurnsIt() {
        let off = commands(on: false, manages: false)
        off.askToTurnOn()
        XCTAssertNil(off.question)
        off.receive(.commands(re: nil, on: true))
        XCTAssertEqual(off.on, true, "it runs commands all the same")
        let count = link.sent.count
        off.turnOff()
        XCTAssertEqual(link.sent.count, count)
    }

    func testARefusedSwitchStaysAndSaysWhy() async throws {
        let commands = commands(on: false)
        commands.askToTurnOn()
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertTrue(commands.refused(re: link.last, code: "forbidden", detail: "needs manage"))
        XCTAssertEqual(commands.on, false)
        XCTAssertFalse(commands.isChanging)
        XCTAssertEqual(commands.switchNote, "Only a manager can turn this on.")
        commands.askToTurnOn()
        XCTAssertNil(commands.switchNote)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertTrue(commands.refused(re: link.last, code: "stale_target", detail: nil))
        XCTAssertEqual(commands.switchNote, "The connection was lost. Try again.", "the switch has no agent")
        commands.askToTurnOn()
        await commands.confirm(try XCTUnwrap(commands.question))
        commands.disconnected()
        XCTAssertFalse(commands.isChanging)
        XCTAssertEqual(commands.switchNote, "The connection was lost. Try again.")
    }

    func testAHostThatNoLongerOffersCommandsLosesItsTab() {
        let commands = commands()
        commands.disconnected()
        XCTAssertEqual(commands.on, true, "the tab stays while it connects again")
        XCTAssertFalse(commands.isReady)
        commands.connected(FakeCommandLink("b"), runtime: "runtime-1", offered: false, manages: true)
        XCTAssertNil(commands.on)
    }

    // MARK: Running

    func testWhatIsShownIsWhatIsSignedAndSent() async throws {
        let commands = commands(), text = "echo “a”  \n\tls -la\n"
        commands.type(text, s)
        XCTAssertTrue(commands.canRun(s))
        commands.askToRun(s)
        let question = try XCTUnwrap(commands.question)
        XCTAssertEqual(question.run?.text, text)
        await commands.confirm(question)
        XCTAssertEqual(asked.map(\.shown), [text])
        XCTAssertEqual(asked.first?.request.input, Data("statement:\(text)".utf8))
        XCTAssertEqual(asked.first?.request.freshConfirmation, true)
        XCTAssertEqual(link.signed, ["statement:\(text)"])
        XCTAssertNil(commands.question)
        XCTAssertEqual(commands.page(s).draft, text, "until the host has it")
        XCTAssertNotNil(commands.page(s).sent)
        XCTAssertFalse(commands.canRun(s))
        commands.type("other", s)
        XCTAssertEqual(commands.page(s).draft, text)
        commands.receive(.command(re: link.last, sessionId: s, run: run(link.id, text)))
        XCTAssertEqual(commands.page(s).draft, "")
        XCTAssertNil(commands.page(s).sent)
        XCTAssertEqual(commands.page(s).runs.map(\.id), [link.id])

        commands.receive(.command(re: nil, sessionId: s, run: run(link.id, text, .exited, code: 0)))
        commands.type("ls", s)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(asked.count, 2, "each one is confirmed")
    }

    func testAnEventBeforeTheAnswerIsTheSameRun() async throws {
        let commands = commands()
        commands.type("ls", s)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        let answer = link.last
        commands.receive(.command(re: nil, sessionId: s, run: run(link.id)))
        XCTAssertEqual(commands.page(s).draft, "")
        commands.type("next", s)
        commands.receive(.command(re: answer, sessionId: s, run: run(link.id)))
        XCTAssertEqual(commands.page(s).runs.count, 1)
        XCTAssertEqual(commands.page(s).draft, "next", "what was typed since stays")
    }

    func testAStatementIsMadeAgainRightBeforeTheConfirmation() async throws {
        let commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        let question = try XCTUnwrap(commands.question), read = link.id
        time += 360
        await commands.confirm(question)
        XCTAssertEqual(link.built, 2, "the host takes one for five minutes")
        XCTAssertEqual(link.signed, ["statement:make"])
        XCTAssertNotEqual(link.id, read)
        XCTAssertEqual(commands.page(s).sent?.id, link.id, "the new one counts")
        XCTAssertTrue(commands.refused(re: link.last, code: "stale_target", detail: "confirmed too long ago"))
        XCTAssertEqual(commands.hint(s, host: "Genie"), "That took too long. Run it again.")
        XCTAssertEqual(commands.page(s).draft, "make")
    }

    func testNothingIsSignedWhenTheStatementSaysSomethingElse() async throws {
        let commands = commands(), count = link.sent.count, changes: [(FakeCommandLink) -> Void] =
            [{ $0.process = "another" }, { $0.text = "cafe\u{301}" }, { $0.channel = "another" }]
        for change in changes {
            (link.process, link.text, link.channel) = ("process", nil, "channel")
            commands.type("caf\u{E9}", s)
            commands.askToRun(s)
            change(link)
            await commands.confirm(try XCTUnwrap(commands.question))
            XCTAssertNil(commands.question)
            XCTAssertFalse(commands.isConfirming)
            XCTAssertEqual(commands.hint(s, host: "Genie"), "The agent was started again. Try again.")
            XCTAssertEqual(commands.page(s).draft, "caf\u{E9}")
            XCTAssertNil(commands.page(s).sent)
        }
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(link.sent.count, count)

        link.channel = "channel"
        commands.receive(.commands(re: nil, on: false))
        commands.askToTurnOn()
        link.channel = "another"
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(commands.switchNote, "The connection was lost. Try again.")
    }

    func testOtherSpacesBecomeOrdinaryOnes() async throws {
        let commands = commands()
        commands.type("ls\u{A0}-l\u{3000}src", s)
        XCTAssertTrue(commands.canRun(s))
        XCTAssertNil(commands.hint(s, host: "Genie"))
        XCTAssertEqual(commands.page(s).draft, "ls\u{A0}-l\u{3000}src", "not while it is typed")
        commands.askToRun(s)
        XCTAssertEqual(commands.page(s).draft, "ls -l src")
        XCTAssertEqual(commands.question?.run?.text, "ls -l src")
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(link.signed, ["statement:ls -l src"])
    }

    func testTheLengthCountsTheCommandsOwnLines() {
        let commands = commands()
        for (text, length) in [(String(repeating: "a", count: 3000), "1 line. Scroll to read all of it."), ("a\nb\n", "2 lines. Scroll to read all of it."),
                               ((1...40).map { "echo \($0)" }.joined(separator: "\n"), "40 lines. Scroll to read all of it.")] {
            commands.type(text, s)
            commands.askToRun(s)
            XCTAssertEqual(commands.question?.length, length)
            commands.cancelQuestion()
        }
    }

    func testARefusedOrCancelledConfirmationSendsNothing() async throws {
        let commands = commands()
        commands.type("rm -rf build", s)
        let count = link.sent.count
        commands.askToRun(s)
        commands.cancelQuestion()
        XCTAssertNil(commands.question)
        XCTAssertTrue(asked.isEmpty)

        answer = .failure(CancellationError())
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertNil(commands.question)
        XCTAssertNil(commands.hint(s, host: "Genie"))

        answer = .failure(ProviderError.OpenFailed)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(commands.hint(s, host: "Genie"), "This didn’t work. Try again.")

        answer = .success(Data("signature".utf8))
        link.refusesSignature = true
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(link.sent.count, count)
        XCTAssertEqual(commands.page(s).draft, "rm -rf build")
        XCTAssertNil(commands.page(s).sent)
        XCTAssertFalse(commands.isConfirming)
    }

    func testATextThatCantRunSaysWhy() {
        let commands = commands()
        for (text, why) in [("a\u{1B}b", "This text has hidden control characters, so it can’t run."),
                            ("a\u{202E}b", "This text has hidden characters, so it can’t run."), ("a #\u{200B}; b", "This text has hidden characters, so it can’t run."),
                            (String(repeating: "a", count: 16_385), "This command is too long. It can have up to 16 KB.")] {
            commands.type(text, s)
            XCTAssertFalse(commands.canRun(s))
            XCTAssertEqual(commands.hint(s, host: "Genie"), why)
        }
        let blank = "There is a space after the \\ at the end of a line. Take it out."
        commands.type("make \\ \n all", s)
        XCTAssertFalse(commands.canRun(s))
        XCTAssertEqual(commands.hint(s, host: "Genie"), blank)
        commands.type("make \\\u{A0}\n all", s)
        XCTAssertTrue(commands.canRun(s))
        commands.askToRun(s)
        XCTAssertNil(commands.question)
        XCTAssertEqual(commands.hint(s, host: "Genie"), blank, "the other space became an ordinary one")
        for text in ["", " \n"] {
            commands.type(text, s)
            XCTAssertFalse(commands.canRun(s))
            XCTAssertNil(commands.hint(s, host: "Genie"))
        }
        commands.type("ls", s)
        link.refusal = AtemError.Request(detail: "needs control")
        commands.askToRun(s)
        XCTAssertNil(commands.question)
        XCTAssertEqual(commands.hint(s, host: "Genie"), "This device can’t control this host.")
        commands.type("ls -l", s)
        XCTAssertNil(commands.hint(s, host: "Genie"), "typing takes it away")
        for error: Error in [AtemError.Request(detail: "not attached"), RemoteChannelError.staleLink] {
            link.refusal = error
            commands.askToRun(s)
            XCTAssertNil(commands.question)
            XCTAssertEqual(commands.hint(s, host: "Genie"), "The connection was lost. Try again.")
        }
    }

    func testRefusalsPutTheTextBackAndSayWhy() async throws {
        let commands = commands()
        for (code, detail, why) in [("forbidden", "commands are off on this host", "Commands are off on this host."),
                                    ("forbidden", "the signature doesn't fit", "The signature didn’t fit. Try again."),
                                    ("forbidden", "needs control", "This device can’t control this host."),
                                    ("busy", "a command runs already", "One command runs already."),
                                    ("stale_target", nil, "The agent was started again. Try again."),
                                    ("stale_target", "its time doesn't fit", "This didn’t work. Try again."),
                                    ("session_closed", nil, "This agent has stopped."),
                                    ("invalid_request", "text", "This didn’t work. Try again.")] {
            commands.type("ls", s)
            commands.askToRun(s)
            await commands.confirm(try XCTUnwrap(commands.question))
            XCTAssertTrue(commands.refused(re: link.last, code: code, detail: detail))
            XCTAssertEqual(commands.hint(s, host: "Genie"), why)
            XCTAssertEqual(commands.page(s).draft, "ls")
            XCTAssertTrue(commands.canRun(s))
        }
        XCTAssertFalse(commands.refused(re: "another", code: "busy", detail: nil), "somebody else's request")
    }

    func testOneCommandAtATimeAlsoFromAnotherDevice() async {
        let commands = commands(listed: [run("theirs", "cargo test", took: 41_000, device: "phone")])
        commands.type("ls", s)
        XCTAssertFalse(commands.canRun(s))
        XCTAssertEqual(commands.hint(s, host: "Genie"), "One command runs at a time.")
        XCTAssertEqual(commands.page(s).runs.first?.info.deviceId, "phone")
        XCTAssertEqual(commands.page(s).runs.first?.state(at: 1000), "Running · 0:41")
        XCTAssertEqual(commands.page(s).runs.first?.state(at: 1020.5), "Running · 1:01", "it counts on by this device's clock")
        commands.receive(.command(re: nil, sessionId: s, run: run("theirs", "cargo test", .exited, code: 0, took: 62_000)))
        XCTAssertTrue(commands.canRun(s))
        XCTAssertNil(commands.hint(s, host: "Genie"))
        let another = self.commands(listed: [])
        another.type("ls", "ses-2")
        XCTAssertFalse(another.canRun("ses-2"), "its list isn't here")
    }

    func testHowARunEnds() {
        let commands = commands(listed: [run("1", "a", .exited, code: 0, took: 5_400), run("2", "b", .exited, code: 101, took: 5_000),
            run("3", "c", .stopped, took: 12_000), run("4", "d", .timedOut, took: 1_800_000), run("5", "e", .failed)])
        XCTAssertEqual(commands.page(s).runs.map { $0.state(at: 5000) },
                       ["Done · 0:05", "Exit 101 · 0:05", "Stopped · 0:12", "Stopped after 30 minutes", "Couldn’t start"])
        XCTAssertEqual(commands.page(s).runs.map(\.isFailed), [false, true, false, false, false])
    }

    func testStopOnceAndWhyNot() async {
        let commands = commands(), id = await start("sleep 100", commands)
        commands.stop(id, s)
        XCTAssertEqual(link.sent.last, .commandStop(session: s, run: id))
        XCTAssertEqual(commands.page(s).runs.first?.isStopping, true)
        let count = link.sent.count
        commands.stop(id, s)
        XCTAssertEqual(link.sent.count, count)
        XCTAssertTrue(commands.refused(re: link.last, code: "stale_target", detail: nil))
        XCTAssertEqual(commands.page(s).runs.first?.isStopping, false)
        commands.stop(id, s)
        commands.receive(.command(re: link.last, sessionId: s, run: run(id, "sleep 100", .stopped, took: 12_000)))
        XCTAssertEqual(commands.page(s).runs.first?.isStopping, false)
        XCTAssertEqual(commands.page(s).runs.first?.state(at: 0), "Stopped · 0:12")
        let after = link.sent.count
        commands.stop(id, s)
        XCTAssertEqual(link.sent.count, after)
    }

    func testTheLastTwentyRunsStay() {
        let commands = commands(listed: (1...20).map { run("\($0)", "ls", .exited, code: 0) })
        commands.receive(.command(re: nil, sessionId: s, run: run("21")))
        XCTAssertEqual(commands.page(s).runs.map(\.id), (2...21).map(String.init))
    }

    // MARK: Output

    func testOutputComesInPartsOnlyForCardsThatWereOnTheScreen() async {
        let commands = commands(listed: [run("old", "ls", .exited, code: 0, size: 4)]), id = await start("cargo test", commands, size: 10)
        XCTAssertEqual(link.reads, [])
        commands.appeared(id, s)
        XCTAssertEqual(link.sent.last, .commandRead(session: s, run: id, from: 0))
        let first = link.last
        commands.appeared(id, s)
        commands.receive(.command(re: nil, sessionId: s, run: run(id, "cargo test", size: 20)))
        XCTAssertEqual(link.reads, [0], "one request at a time")
        commands.receive(.commandText(re: first, runId: id, from: 0, text: "é漢\n1", next: 7))
        XCTAssertEqual(link.reads, [0, 7])
        XCTAssertEqual(commands.page(s).runs.last?.isRead, false)
        commands.receive(.commandText(re: link.last, runId: id, from: 7, text: "🦀 5\n", next: 20))
        XCTAssertEqual(link.reads, [0, 7], "all of it is here")
        XCTAssertEqual(commands.page(s).runs.last?.output.text, "é漢\n1🦀 5\n")
        XCTAssertEqual(commands.page(s).runs.last?.isRead, true)
        commands.receive(.commandText(re: first, runId: id, from: 0, text: "again", next: 5))
        XCTAssertEqual(commands.page(s).runs.last?.output.text, "é漢\n1🦀 5\n", "an answer counts once")
        commands.receive(.command(re: nil, sessionId: s, run: run(id, "cargo test", .exited, code: 0, size: 24)))
        XCTAssertEqual(link.reads, [0, 7, 20])
        XCTAssertEqual(commands.page(s).runs.first?.output.text, "", "nobody looked at the other one")
    }

    func testAPartLeftOutSaysSoInItsPlace() {
        let commands = commands(listed: [run("1", "ls", .exited, code: 0, size: 12_308)])
        commands.appeared("1", s)
        commands.receive(.commandText(re: link.last, runId: "1", from: 0, text: "first line\n", next: 11))
        commands.receive(.commandText(re: link.last, runId: "1", from: 12_299, text: "last line", next: 12_308))
        XCTAssertEqual(commands.page(s).runs[0].output.text, "first line\n… 12 KB left out …\nlast line")
        XCTAssertEqual(commands.page(s).runs[0].isRead, true)
    }

    func testAReadThatBringsNothingIsntAskedAgain() {
        let commands = commands(listed: [run("1", size: 5)])
        commands.appeared("1", s)
        commands.receive(.commandText(re: link.last, runId: "1", from: 0, text: "", next: 0))
        XCTAssertEqual(link.reads, [0])
        XCTAssertEqual(commands.page(s).runs[0].isRead, true)
        commands.receive(.command(re: nil, sessionId: s, run: run("1", size: 5)))
        XCTAssertEqual(link.reads, [0, 0], "its next event, also of the same size")
        commands.receive(.commandText(re: link.last, runId: "1", from: 3, text: "", next: 3))
        XCTAssertEqual(link.reads, [0, 0], "an empty text ends it, wherever it stands")
        XCTAssertEqual(commands.page(s).runs[0].output.next, 3)
        commands.receive(.command(re: nil, sessionId: s, run: run("1", size: 6)))
        XCTAssertEqual(link.reads, [0, 0, 3])
        XCTAssertTrue(commands.refused(re: link.last, code: "stale_target", detail: nil))
        XCTAssertEqual(link.reads, [0, 0, 3])
        XCTAssertEqual(commands.hint(s, host: "Genie"), "One command runs at a time.", "a read that fails says nothing under the box")
    }

    func testALongOutputKeepsItsTwoEnds() {
        var output = AtemCommandOutput(), at: UInt64 = 0
        let line = "漢字🦀 a line of the output that goes on and on\n", part = String(repeating: line, count: 1000), size = UInt64(part.utf8.count)
        for _ in 0..<40 { output.add(part, from: at, next: at + size); at += size }
        XCTAssertEqual(output.next, at)
        XCTAssertLessThanOrEqual(output.head.utf8.count, AtemCommandOutput.part)
        XCTAssertGreaterThanOrEqual(output.tail.utf8.count, AtemCommandOutput.part)
        XCTAssertLessThanOrEqual(output.tail.utf8.count, AtemCommandOutput.part * 2)
        XCTAssertEqual(UInt64(output.head.utf8.count + output.tail.utf8.count) + output.leftOut, at, "each byte is here or counted")
        XCTAssertTrue(output.head.hasPrefix(line) && output.tail.hasSuffix(line))
        XCTAssertFalse(output.text.contains("\u{FFFD}"), "no character is cut")
        XCTAssertNotNil(output.gap)

        var whole = AtemCommandOutput()
        let quarter = String(repeating: "a", count: 65_536)
        for index in 0..<4 { whole.add(quarter, from: UInt64(index) * 65_536, next: UInt64(index + 1) * 65_536) }
        XCTAssertEqual(whole.text.utf8.count, 262_144, "what the host keeps fits")
        XCTAssertNil(whole.gap)

        var almost = AtemCommandOutput()
        for (text, from) in [(String(repeating: "a", count: 131_070), 0), ("bcd", 131_070), ("e", 131_073)] {
            almost.add(text, from: UInt64(from), next: UInt64(from + text.utf8.count))
        }
        XCTAssertTrue(almost.text.hasSuffix("aabcde"), "in its order, also where the first part is almost full")
    }

    // MARK: The connection

    /// The host ends the older ones when it reads this. Only then "no receipt" means that a command never ran.
    func testANewConnectionEndsTheOlderOnesFirst() {
        let commands = commands(on: nil), next = FakeCommandLink("b"), without = FakeCommandLink("c")
        XCTAssertTrue(link.isOpened)
        commands.connected(next, runtime: "runtime-1", offered: true, manages: true)
        XCTAssertTrue(next.isOpened)
        XCTAssertTrue(commands.refused(re: "b-opening", code: "forbidden", detail: "commands are off on this host"), "they may be off there")
        commands.connected(without, runtime: "runtime-1", offered: false, manages: true)
        XCTAssertFalse(without.isOpened)
    }

    func testALostCommandIsFoundAgain() async throws {
        let commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        commands.disconnected()
        XCTAssertEqual(commands.hint(s, host: "Genie"), "Not connected to Genie.")
        XCTAssertEqual(commands.page(s).draft, "make")
        let next = FakeCommandLink("b")
        commands.connected(next, runtime: "runtime-1", offered: true, manages: true)
        XCTAssertTrue(next.sent.isEmpty, "the host speaks first")
        commands.receive(.commands(re: nil, on: true))
        commands.disconnected(link)
        XCTAssertTrue(commands.isReady, "the old connection ends late")
        XCTAssertEqual(next.sent, [.commandOpen(session: s)])
        commands.receive(.commandRuns(re: next.last, sessionId: s, runs: [run(link.id, "make", took: 3000, size: 9)]))
        XCTAssertEqual(commands.page(s).draft, "")
        XCTAssertNil(commands.page(s).sent)
        XCTAssertEqual(commands.page(s).runs.map(\.id), [link.id])
        XCTAssertTrue(next.signed.isEmpty, "nothing is sent twice")
    }

    func testACommandThatIsntInTheListNeverRan() async throws {
        for (runtime, why) in [("runtime-1", "The connection was lost before this ran."),
                               ("runtime-2", "Atem was restarted, so it isn’t known whether this ran.")] {
            let commands = commands(), next = FakeCommandLink("b")
            commands.type("make", s)
            commands.askToRun(s)
            await commands.confirm(try XCTUnwrap(commands.question))
            commands.disconnected()
            commands.connected(next, runtime: runtime, offered: true, manages: true)
            commands.receive(.commands(re: nil, on: true))
            XCTAssertFalse(commands.canRun(s), "not before the list")
            commands.receive(.commandRuns(re: next.last, sessionId: s, runs: []))
            XCTAssertEqual(commands.page(s).draft, "make")
            XCTAssertEqual(commands.hint(s, host: "Genie"), why)
            XCTAssertTrue(commands.canRun(s))
            XCTAssertTrue(next.signed.isEmpty, "it never waits and runs later")
        }
    }

    func testAListOnTheSameConnectionDoesntTakeACommandBack() async throws {
        let commands = commands()
        commands.type("make", s)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        commands.hide(s)
        XCTAssertEqual(link.sent.last, .commandOpen(session: nil))
        commands.show(s)
        commands.receive(.commandRuns(re: link.last, sessionId: s, runs: []))
        XCTAssertNotNil(commands.page(s).sent)
    }

    func testAConnectionLostWhileTheOwnerReadsSendsNothing() async throws {
        let commands = commands(), next = FakeCommandLink("b")
        commands.type("make", s)
        commands.askToRun(s)
        let question = try XCTUnwrap(commands.question)
        beforeAnswer = {
            commands.disconnected()
            commands.connected(next, runtime: "runtime-1", offered: true, manages: true)
            commands.receive(.commands(re: nil, on: true))
            commands.receive(.commandRuns(re: next.last, sessionId: self.s, runs: []))
        }
        await commands.confirm(question)
        XCTAssertNil(commands.question)
        XCTAssertFalse(commands.isConfirming)
        XCTAssertTrue(link.signed.isEmpty && next.signed.isEmpty)
        XCTAssertEqual(commands.page(s).draft, "make")
        XCTAssertEqual(commands.hint(s, host: "Genie"), "The connection was lost before this ran.")
        XCTAssertTrue(commands.canRun(s))
    }

    func testTheOutputGoesOnAfterANewConnection() {
        let commands = commands(listed: [run("1", size: 8)]), next = FakeCommandLink("b")
        commands.appeared("1", s)
        commands.receive(.commandText(re: link.last, runId: "1", from: 0, text: "1234", next: 4))
        commands.disconnected()
        commands.connected(next, runtime: "runtime-1", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        commands.receive(.commandRuns(re: next.last, sessionId: s, runs: [run("1", "ls", .exited, code: 0, size: 8)]))
        XCTAssertEqual(next.reads, [4])
        commands.receive(.commandText(re: next.last, runId: "1", from: 4, text: "5678", next: 8))
        XCTAssertEqual(commands.page(s).runs[0].output.text, "12345678")
    }

    func testAClosedSessionSaysSoAndKeepsTheText() async throws {
        let commands = commands(), next = FakeCommandLink("b")
        commands.type("make", s)
        commands.askToRun(s)
        await commands.confirm(try XCTUnwrap(commands.question))
        commands.disconnected()
        commands.connected(next, runtime: "runtime-1", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        XCTAssertTrue(commands.refused(re: next.last, code: "unknown_session", detail: nil))
        XCTAssertNil(commands.page(s).sent)
        XCTAssertEqual(commands.page(s).draft, "make")
        commands.type("make all", s)
        XCTAssertEqual(commands.hint(s, host: "Genie"), "This agent has stopped.")
        XCTAssertFalse(commands.canRun(s))
    }

    func testEachSessionKeepsItsOwnText() {
        let commands = commands()
        commands.type("one", s)
        commands.hide(s)
        commands.show("ses-2")
        XCTAssertEqual(link.opens, [s, nil, "ses-2"])
        XCTAssertEqual(commands.page("ses-2").draft, "")
        commands.type("two", "ses-2")
        commands.receive(.commandRuns(re: link.last, sessionId: "ses-2", runs: []))
        XCTAssertTrue(commands.canRun("ses-2"))
        XCTAssertFalse(commands.canRun(s))
        XCTAssertEqual(commands.page(s).draft, "one")
    }

    func testAfterSigningOutNothingIsLeft() async {
        let commands = commands()
        _ = await start("secret", commands)
        commands.type("more", s)
        commands.forget()
        XCTAssertNil(commands.on)
        XCTAssertTrue(commands.page(s).runs.isEmpty)
        XCTAssertEqual(commands.page(s).draft, "")
        commands.receive(.command(re: nil, sessionId: s, run: run(link.id, "secret")))
        XCTAssertTrue(commands.page(s).runs.isEmpty)
    }

    // MARK: Words

    func testTheSystemsWindowGetsTheStart() throws {
        let commands = commands()
        func start(_ text: String) throws -> String {
            commands.type(text, s)
            commands.askToRun(s)
            defer { commands.cancelQuestion() }
            return try XCTUnwrap(commands.question).start
        }
        XCTAssertEqual(try start("npm run build"), "npm run build")
        XCTAssertEqual(try start("cd web &&\n\tnpm test\n"), "cd web && npm test")
        XCTAssertEqual(try start(String(repeating: "a", count: 60)), String(repeating: "a", count: 60))
        XCTAssertEqual(try start(String(repeating: "a", count: 61)), String(repeating: "a", count: 60) + "…")
    }

    func testWhatGoesToTheAgent() {
        let commands = commands(listed: [run("1", "git status --short", .exited, code: 0, size: 21), run("2", "true", .exited, code: 0), run("3", "yes", .stopped, size: 32_768)])
        for id in ["1", "2", "3"] { commands.appeared(id, s) }
        // The three reads go out one after the other.
        let first = link.sent.count
        commands.receive(.commandText(re: "a-\(first - 1)", runId: "1", from: 0, text: " M src/sign-in.ts\n?? \n", next: 21))
        commands.receive(.commandText(re: "a-\(first)", runId: "3", from: 0, text: String(repeating: "y\n", count: 16_384), next: 32_768))
        let runs = commands.page(s).runs
        XCTAssertEqual(AtemSessionCommands.message(runs[0], before: "Why?").text, "$ git status --short\n M src/sign-in.ts\n?? \n\nWhy?")
        XCTAssertNil(AtemSessionCommands.message(runs[0], before: "").file)
        XCTAssertEqual(AtemSessionCommands.message(runs[1], before: "").text, "$ true\n\n")
        let long = AtemSessionCommands.message(runs[2], before: "Why?")
        XCTAssertEqual(long.text, "$ yes\n\nWhy?")
        XCTAssertEqual(long.file?.utf8.count, 32_768)
        XCTAssertEqual(AtemSessionCommands.message(runs[0], before: String(repeating: "a", count: 32_768 - 45)).file, nil)
        XCTAssertNotNil(AtemSessionCommands.message(runs[0], before: String(repeating: "a", count: 32_768)).file, "together with what is typed")
    }
}

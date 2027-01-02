import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class FakeCore: RemoteChannelCore {
    var acceptDeadline: UInt64? = 5_000
    var isClosed = false
    var welcomeFeatures: [String]?
    var disconnects = 0
    var finishCalls = 0
    var received = 0
    var operations: [RemoteAgentOperation] = []
    var events: [ClientEvent] = []
    var operationError: Error?
    var closeOnOperationError = false
    var receiveError: Error?
    var authorization: UInt64 = 1_000
    var welcomeInfo: WelcomeInfo?

    func start(now: UInt64) throws -> Data { Data("init".utf8) }
    func accept(_ frame: Data, now: UInt64) throws -> SignRequest {
        SignRequest(keyId: "device-key", purpose: .channel, freshConfirmation: false, label: "atem-ch1-client", input: Data("proof".utf8), bodyJson: nil)
    }
    func finish(_ signature: Data, now: UInt64) throws -> Data {
        finishCalls += 1
        return Data("finish".utf8)
    }
    func welcome(_ frame: Data, now: UInt64) throws -> WelcomeInfo {
        welcomeInfo ?? WelcomeInfo(principal: "device-a", clientKind: "native", permissions: ["view", "control"], revision: 9,
                    features: welcomeFeatures ?? [], accountId: "account-a", atemDeviceId: "host-a", hostTrustGen: 3,
                    attachmentGen: "attachment-a", controllerSession: "controller-a", runtimeGen: "runtime-a",
                    authorizationMsLeft: authorization, serverTime: 0, head: LogHead(seq: 1, hash: "head"),
            pendingRecovery: [], channelId: "channel-a", scopeJson: nil, verifier: nil, displayName: nil, cred: nil, json: "{}")
    }
    func receive(_ frame: Data, now: UInt64) throws -> [ClientEvent] {
        received += 1
        if let receiveError { throw receiveError }
        return events
    }
    func perform(_ operation: RemoteAgentOperation, now: UInt64) throws -> Outgoing {
        operations.append(operation)
        if let operationError { isClosed = closeOnOperationError; throw operationError }
        return Outgoing(id: "request-\(operations.count)", frame: Data("operation".utf8))
    }
    private(set) var commandTimes: [UInt64] = []
    func commandsOnRequest(now: UInt64) throws -> any CommandRequestProtocol {
        commandTimes.append(now)
        return FakeCommandRequest(nil)
    }
    func commandRunRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol {
        commandTimes.append(now)
        return FakeCommandRequest(CommandRunStatement(sessionId: session, processGen: "process", text: text, inChat: false))
    }
    func chatCommandRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol {
        commandTimes.append(now)
        return FakeCommandRequest(CommandRunStatement(sessionId: session, processGen: "process", text: text, inChat: true))
    }
    func disconnect() { disconnects += 1; isClosed = true }
}

private final class FakeCommandRequest: CommandRequestProtocol {
    let run: CommandRunStatement?
    init(_ run: CommandRunStatement?) { self.run = run }
    func statement() -> CommandStatement { CommandStatement(account: "account-a", signer: "device-a", hostId: "host-a", channelId: "channel-a", ageMs: 0, runId: "run", run: run) }
    func statementBytes() -> Data { Data((run?.text ?? "").utf8) }
    func signRequest() -> SignRequest {
        SignRequest(keyId: "device-a", purpose: .command, freshConfirmation: true, label: "atem-command-v1", input: statementBytes(), bodyJson: nil)
    }
    func finish(signature: Data) throws -> CredSigned { CredSigned(statement: statementBytes(), signature: signature) }
}

@MainActor
private final class Harness {
    let route = try! RemoteChannelRoute(linkGeneration: UUID(), handle: "channel_1")
    let core = FakeCore()
    var now: UInt64 = 100
    var sent: [Data] = []
    var closed: [RemoteChannelRoute] = []
    var updates: [ClientEvent] = []
    var readyCount = 0
    var sendError: Error?
    var onPhase: ((RemoteAgentChannel.Phase) -> Void)?
    var signing: ((SignRequest) async throws -> Data)?
    var welcomed: ((WelcomeInfo) -> Void)?
    var unlockOnly = false
    lazy var channel = RemoteAgentChannel(route: route, core: core, unlockOnly: unlockOnly, clock: { [unowned self] in now },
        automaticTimer: false, welcomed: { [unowned self] in welcomed?($0) }, sign: { [unowned self] request in
            if let signing { return try await signing(request) }
            return Data("signature".utf8)
        }, send: { [unowned self] target, frame in
            XCTAssertEqual(target, route)
            if let sendError { throw sendError }
            sent.append(frame)
        }, close: { [unowned self] in closed.append($0) }, observe: { [unowned self] in
            switch $0 {
            case .phase(let phase): onPhase?(phase)
            case .update(let event): updates.append(event)
            case .ready: readyCount += 1
            default: break
            }
        })

    func welcome() async throws {
        try channel.start()
        channel.receive(Data(), from: route)
        await drainSigner()
        XCTAssertEqual(channel.phase, .awaitingWelcome)
        channel.receive(Data(), from: route)
        XCTAssertEqual(channel.phase, .ready)
    }

    func drainSigner() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

final class RemoteAgentChannelTests: XCTestCase {
    @MainActor
    func testHandshakeGatesOperationsAndForwardsTypedRequestsWithoutRetry() async throws {
        let h = Harness()
        XCTAssertThrowsError(try h.channel.perform(.list))
        try h.channel.start()
        XCTAssertThrowsError(try h.channel.start())
        XCTAssertThrowsError(try h.channel.perform(.list))
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.channel.phase, .signing)
        XCTAssertThrowsError(try h.channel.perform(.list))
        await h.drainSigner()
        XCTAssertEqual(h.channel.phase, .awaitingWelcome)
        XCTAssertThrowsError(try h.channel.perform(.list))
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.readyCount, 1)
        let operations: [RemoteAgentOperation] = [
            .prompt(session: "session", request: "durable-id", text: "test"),
            .model(session: "session", request: "model-id", model: "opus[1m]"),
            .approval(session: "session", request: "answer", approval: "approval", decision: .deny, rule: nil, message: "no"),
            .receipts(session: "session", requests: ["durable-id"], process: "process"),
            .activityList(group: "group", after: 41),
            .workResume(task: "task", request: "decision"),
            .workDone(task: "task", request: "decision"),
            .workCancel(item: "item"),
            .workQuery(task: "task")
        ]
        for (index, operation) in operations.enumerated() {
            XCTAssertEqual(try h.channel.perform(operation), "request-\(index + 1)")
        }
        XCTAssertEqual(h.core.operations, operations)
        h.channel.disconnect()
        XCTAssertThrowsError(try h.channel.perform(.list))
        XCTAssertThrowsError(try h.channel.start())
        XCTAssertEqual(h.core.operations, operations)
    }

    /// The statement comes from the open connection, which also says when it was made.
    @MainActor
    func testACommandsStatementComesFromTheReadyChannel() async throws {
        let h = Harness()
        XCTAssertThrowsError(try h.channel.commandRunRequest(session: "s", text: "ls")) { XCTAssertEqual($0 as? RemoteChannelError, .notReady) }
        try await h.welcome()
        let request = try h.channel.commandRunRequest(session: "s", text: "ls\n-la")
        XCTAssertEqual(request.statement().run?.text, "ls\n-la")
        h.now = 900
        XCTAssertNil(try h.channel.commandsOnRequest().statement().run)
        let chat = try h.channel.chatCommandRequest(session: "s", text: "!ls").statement().run
        XCTAssertEqual(chat, CommandRunStatement(sessionId: "s", processGen: "process", text: "!ls", inChat: true))
        XCTAssertEqual(h.core.commandTimes, [100, 900, 900], "by the clock the welcome was heard with")
        let signed = try request.finish(signature: Data("signature".utf8))
        XCTAssertEqual(try h.channel.perform(.commandRun(signed)), "request-1")
        XCTAssertEqual(h.core.operations, [.commandRun(CredSigned(statement: Data("ls\n-la".utf8), signature: Data("signature".utf8)))])
        h.channel.disconnect()
        XCTAssertThrowsError(try h.channel.commandsOnRequest())
        XCTAssertThrowsError(try h.channel.chatCommandRequest(session: "s", text: "!ls"))
    }

    /// The channel opened with nobody asked: it reads and answers an unlock, and nothing else goes out or comes in.
    @MainActor
    func testAChannelForAnUnlockCarriesOnlyTheUnlock() async throws {
        let h = Harness(), f = try ControlPublicationFixture()
        try f.addHost()
        h.core.welcomeInfo = DeviceCheckTestSupport.welcome("host", in: f.log)
        h.unlockOnly = true
        var welcomes = 0
        h.welcomed = { _ in welcomes += 1 }
        try await h.welcome()
        XCTAssertEqual(h.readyCount, 1)
        XCTAssertEqual(welcomes, 0, "what the host reads isn't learned from it")
        XCTAssertNil(h.channel.authenticatedWelcome(hostID: "host", member: "manager", log: f.log))

        let denied = UnlockAnswerBody.denied(denied: UnlockDenied(code: .ownerDenied, reason: "", revoked: nil, held: nil))
        let refused: [RemoteAgentOperation] = [
            .message("{}"), .membership([]), .list, .chatOpen(session: "s", conversation: "c"), .terminalSubscribe(session: "s"),
            .acquire(session: "s", takeover: true), .renew(session: "s"), .release(session: "s"),
            .prompt(session: "s", request: "r", text: "t"), .model(session: "s", request: "r", model: "m"),
            .interrupt(session: "s", request: "r"), .stop(session: "s", request: "r"),
            .approval(session: "s", request: "r", approval: "a", decision: .deny, rule: nil, message: nil),
            .revokeRule(session: "s", request: "r", rule: "u"), .approvalSeen(session: "s", approval: "a"),
            .receipts(session: "s", requests: ["r"]), .unlockBegin, .hostLock(.init(statement: Data(), signature: Data())),
            .credRequests, .credAnswer(request: "r", answer: .global), .keyGet, .keyPut(state: nil, grants: []),
            .activityList(group: nil, after: 0), .workResume(task: "t", request: "r"), .workDone(task: "t", request: "r"),
            .workCancel(item: "i"), .workQuery(task: "t"), .messageQuery(id: "m"), .commandsSet(on: nil), .commandOpen(session: "s"),
            .commandRun(CredSigned(statement: Data(), signature: Data())), .commandStop(session: "s", run: "r"),
            .commandRead(session: "s", run: "r", from: 0), .scheduleList, .scheduleGet(id: "i"),
            .schedulePut(id: "i", request: "r", rev: 1, text: "t", run: 1, timing: nil, session: nil), .scheduleAct(id: "i", request: "r", rev: 1, act: .end)]
        for operation in refused {
            XCTAssertThrowsError(try h.channel.perform(operation), "\(operation)") {
                XCTAssertEqual($0 as? RemoteChannelError, .unlockOnly)
            }
        }
        XCTAssertThrowsError(try h.channel.commandsOnRequest()) { XCTAssertEqual($0 as? RemoteChannelError, .unlockOnly) }
        XCTAssertThrowsError(try h.channel.commandRunRequest(session: "s", text: "ls")) { XCTAssertEqual($0 as? RemoteChannelError, .unlockOnly) }
        XCTAssertThrowsError(try h.channel.chatCommandRequest(session: "s", text: "!ls")) { XCTAssertEqual($0 as? RemoteChannelError, .unlockOnly) }
        XCTAssertTrue(h.core.operations.isEmpty)
        XCTAssertEqual(h.channel.phase, .ready)
        let sent = h.sent.count
        XCTAssertEqual(try h.channel.perform(.unlockGet(unlockID: "u", hinted: UnlockPlain(requestHash: "hash"))), "request-1")
        XCTAssertEqual(try h.channel.perform(.unlockAnswer(unlockID: "u", body: denied)), "request-2")
        XCTAssertEqual(h.sent.count, sent + 2)

        let taken: [ClientEvent] = [.family(family: "session", op: "unlock_pending", json: "{}"),
            .family(family: "session", op: "unlock_result", json: "{}"),
            .error(code: "busy", re: "request-1", detail: nil, json: "{}")]
        h.core.events = [.registry(outcome: "changed"), .session(op: "event", id: "i", re: nil, json: "{}"), .outgoing(frame: Data("out".utf8)),
            .family(family: "session", op: "activity_changed", json: "{}"), .family(family: "cred", op: "unlock_pending", json: "{}"),
            .family(family: "session", op: nil, json: "{}"), .error(code: "busy", re: nil, detail: nil, json: "{}")] + taken
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.updates, taken)
        XCTAssertEqual(h.sent.count, sent + 2, "nothing the host starts is answered")
        XCTAssertTrue(h.channel.sessions.isEmpty)

        h.core.events = [.fenced(code: "revoked", detail: nil, json: "{}")]
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.channel.phase, .closed)
    }

    @MainActor
    func testHostMessagingAdvertisementIsScopedToTheAuthenticatedSession() async throws {
        let capable = Harness()
        capable.core.welcomeFeatures = ["host.senders"]
        XCTAssertNil(capable.channel.advertises("host.senders"))
        try await capable.welcome()
        XCTAssertEqual(capable.channel.advertises("host.senders"), true)
        capable.now += capable.core.authorization
        XCTAssertNil(capable.channel.advertises("host.senders"), "Authorization has expired before the timer tick")
        let replacement = Harness()
        replacement.core.welcomeFeatures = []
        try await replacement.welcome()
        XCTAssertEqual(replacement.channel.advertises("host.senders"), false)
        replacement.channel.disconnect()
        XCTAssertNil(replacement.channel.advertises("host.senders"))
    }

    @MainActor
    func testAVerifiedWelcomeIsRememberedBeforeTheChannelIsReadyAndStandsAtItsHeadOnly() async throws {
        let f = try ControlPublicationFixture(), h = Harness()
        try f.addHost()
        h.core.welcomeInfo = DeviceCheckTestSupport.welcome("host", in: f.log)
        var stored: Data?
        let check = RemoteDeviceCheck(account: f.log.accountId(), genesis: f.log.genesisHash(), read: { stored }, write: { stored = $0 })
        h.welcomed = {
            XCTAssertEqual(h.readyCount, 0)
            check.remember($0, in: f.log)
        }
        XCTAssertEqual(try check.blockers(DeviceCheckTestSupport.groupChange, in: f.log, device: "manager"), [.hostSilent("host")])
        try await h.welcome()
        XCTAssertEqual(h.readyCount, 1)
        XCTAssertEqual(try check.blockers(DeviceCheckTestSupport.groupChange, in: f.log, device: "manager"), [])

        func stands(_ member: String = "manager", host: String = "host") -> Bool {
            h.channel.authenticatedWelcome(hostID: host, member: member, log: f.log) != nil
        }
        XCTAssertTrue(stands())
        XCTAssertFalse(stands("tablet"))
        XCTAssertFalse(stands(host: "peer"))
        h.now += 100_000
        XCTAssertFalse(stands(), "its authorization ran out")
        h.now -= 1
        XCTAssertTrue(stands())
        try f.append(["action": "add_host", "host": ["host_id": "peer", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Data(repeating: 9, count: 32))]]])
        XCTAssertFalse(stands(), "the list moved on")
        XCTAssertEqual(try check.blockers(DeviceCheckTestSupport.groupChange, in: f.log, device: "manager"), [.hostSilent("peer")],
            "the answer stays")
    }

    @MainActor
    func testDelayedSignatureCannotFinishAfterDisconnectOrMatchingLinkLoss() async throws {
        for linkLoss in [false, true] {
            let h = Harness()
            var pending: CheckedContinuation<Data, Error>?
            h.signing = { _ in try await withCheckedThrowingContinuation { pending = $0 } }
            try h.channel.start()
            h.channel.receive(Data(), from: h.route)
            await h.drainSigner()
            XCTAssertNotNil(pending)
            if linkLoss { h.channel.linkLost(generation: h.route.linkGeneration) }
            else { h.channel.disconnect() }
            pending?.resume(returning: Data("late signature".utf8))
            await h.drainSigner()
            XCTAssertEqual(h.core.finishCalls, 0)
            XCTAssertEqual(h.sent, [Data("init".utf8)])
            XCTAssertEqual(h.closed, [h.route])
            h.channel.disconnect()
            XCTAssertEqual(h.core.disconnects, 1)
        }
    }

    @MainActor
    func testOldRoutesCannotAdvanceOrCloseReplacementChannel() async throws {
        let h = Harness()
        try h.channel.start()
        let oldRoute = try RemoteChannelRoute(linkGeneration: UUID(), handle: h.route.handle)
        let otherChannel = try RemoteChannelRoute(linkGeneration: h.route.linkGeneration, handle: "other")
        h.channel.receive(Data(), from: oldRoute)
        h.channel.receive(Data(), from: otherChannel)
        h.channel.linkLost(generation: oldRoute.linkGeneration)
        XCTAssertEqual(h.channel.phase, .awaitingAccept)
        XCTAssertTrue(h.closed.isEmpty)
        h.channel.disconnect()
        XCTAssertEqual(h.closed, [h.route])
    }

    @MainActor
    func testDeadlinesIncludeSigningWelcomeAndAuthorizationAndExpireAtEquality() async throws {
        for phase in [RemoteAgentChannel.Phase.awaitingAccept, .signing, .awaitingWelcome, .ready] {
            let h = Harness()
            var pending: CheckedContinuation<Data, Error>?
            if phase == .signing { h.signing = { _ in try await withCheckedThrowingContinuation { pending = $0 } } }
            try h.channel.start()
            if phase != .awaitingAccept { h.channel.receive(Data(), from: h.route); await h.drainSigner() }
            if phase == .ready { h.channel.receive(Data(), from: h.route) }
            XCTAssertEqual(h.channel.phase, phase)
            let deadline: UInt64 = phase == .awaitingAccept ? 5_000 : (phase == .ready ? 1_100 : 10_100)
            h.now = deadline - 1
            h.channel.checkDeadline()
            XCTAssertEqual(h.channel.phase, phase)
            h.now = deadline
            h.channel.checkDeadline()
            XCTAssertEqual(h.channel.phase, .closed)
            pending?.resume(returning: Data())
            await h.drainSigner()
            XCTAssertEqual(h.core.finishCalls, phase == .awaitingWelcome || phase == .ready ? 1 : 0)
            XCTAssertEqual(h.closed.count, 1)
        }
    }

    @MainActor
    func testOutgoingFramesAndFencesAffectOnlyTheirChannel() async throws {
        let h = Harness()
        let other = Harness()
        try await h.welcome()
        try await other.welcome()
        let update = ClientEvent.registry(outcome: "applied")
        let fence = ClientEvent.fenced(code: "unauthorized", detail: nil, json: "{}")
        h.core.events = [update, .outgoing(frame: Data("resync".utf8)), fence, update]
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.updates, [update, fence])
        XCTAssertEqual(h.sent.last, Data("resync".utf8))
        XCTAssertEqual(h.channel.phase, .closed)
        XCTAssertEqual(other.channel.phase, .ready)
        XCTAssertTrue(other.closed.isEmpty)
        other.channel.disconnect()
    }

    @MainActor
    func testOperationRefusalKeepsChannelButTransportAndCoreFailuresCloseIt() async throws {
        let h = Harness()
        try await h.welcome()
        h.core.operationError = RemoteChannelError.invalidInput
        XCTAssertThrowsError(try h.channel.perform(.list))
        XCTAssertEqual(h.channel.phase, .ready)
        h.core.operationError = nil
        h.sendError = RemoteChannelError.staleLink
        XCTAssertThrowsError(try h.channel.perform(.list))
        XCTAssertEqual(h.channel.phase, .closed)
        XCTAssertEqual(h.core.operations.count, 2)

        let broken = Harness()
        try await broken.welcome()
        broken.core.operationError = RemoteChannelError.invalidInput
        broken.core.closeOnOperationError = true
        XCTAssertThrowsError(try broken.channel.perform(.list))
        XCTAssertEqual(broken.channel.phase, .closed)

        let malformed = Harness()
        try await malformed.welcome()
        malformed.core.receiveError = RemoteChannelError.invalidInput
        malformed.channel.receive(Data(), from: malformed.route)
        XCTAssertEqual(malformed.channel.phase, .closed)
    }

    @MainActor
    func testObserverCanDisconnectDuringPhaseChangeWithoutSendingFinish() async throws {
        let h = Harness()
        h.onPhase = { [unowned h] phase in if phase == .awaitingWelcome { h.channel.disconnect() } }
        try h.channel.start()
        h.channel.receive(Data(), from: h.route)
        await h.drainSigner()
        XCTAssertEqual(h.channel.phase, .closed)
        XCTAssertEqual(h.sent, [Data("init".utf8)])
        XCTAssertEqual(h.closed.count, 1)
    }

    @MainActor
    func testCancelledOwnerConfirmationAndExpiredWelcomeCannotAuthorize() async throws {
        let denied = Harness()
        denied.signing = { _ in throw CancellationError() }
        try denied.channel.start()
        denied.channel.receive(Data(), from: denied.route)
        await denied.drainSigner()
        XCTAssertEqual(denied.channel.phase, .closed)
        XCTAssertEqual(denied.core.finishCalls, 0)
        XCTAssertEqual(denied.readyCount, 0)

        let expired = Harness()
        expired.core.authorization = 0
        try expired.channel.start()
        expired.channel.receive(Data(), from: expired.route)
        await expired.drainSigner()
        expired.channel.receive(Data(), from: expired.route)
        XCTAssertEqual(expired.channel.phase, .closed)
        XCTAssertEqual(expired.readyCount, 0)
    }

    @MainActor
    func testDeadlineOverflowClosesBeforeSigning() throws {
        let h = Harness()
        h.now = UInt64.max - 100
        h.core.acceptDeadline = UInt64.max
        try h.channel.start()
        h.channel.receive(Data(), from: h.route)
        XCTAssertEqual(h.channel.phase, .closed)
        XCTAssertEqual(h.core.finishCalls, 0)
        XCTAssertEqual(h.sent.count, 1)
    }

    func testRouteHandleValidation() throws {
        for handle in ["", "has space", "a/b", "ä", String(repeating: "x", count: 65)] {
            XCTAssertThrowsError(try RemoteChannelRoute(linkGeneration: UUID(), handle: handle))
        }
        XCTAssertNoThrow(try RemoteChannelRoute(linkGeneration: UUID(), handle: "A-1_z"))
    }
}

final class RemoteHostRecoveryWaitTests: XCTestCase {
    /// Atem's r9-vectors-held-tail `hello_refusals`, read through `refusedNextStep` as the channel reads them.
    func testOnlyABusyNamingTheRecoveryAndItsTimeReadsAsAWaitingHost() throws {
        let hash = "5766081f65a59528ab914a1d7f9a49bb3e23c2e86f3694b1e77a0325d0ccf1a9"
        func refusal(_ code: String, _ fields: String) throws -> AtemError {
            let json = #"{"type":"session","data":{"v":1,"op":"error","id":"22222222-2222-4222-8222-222222222222","#
                + #""re":"11111111-1111-4111-8111-111111111111","code":"\#(code)"\#(fields)}}"#
            return .Refused(code: code, detail: nil, errorJson: json, next: try refusedNextStep(errorJson: json))
        }
        let waiting = try refusal("busy", #","entry_hash":"\#(hash)","effective_at":1793350600000"#)
        guard case .Refused(_, _, _, let next) = waiting else { return XCTFail() }
        XCTAssertEqual(next, .hostWaitsForRecovery(entryHash: hash, effectiveAt: 1_793_350_600_000))
        XCTAssertEqual(RemoteHostRecoveryWait.message(for: waiting), RemoteHostRecoveryWait.message(effectiveAt: 1_793_350_600_000))
        for other in [try refusal("busy", ""), try refusal("busy", #","entry_hash":"\#(hash)""#),
                      try refusal("busy", #","effective_at":1793350600000"#),
                      try refusal("recovery_pending", #","entry_hash":"\#(hash)","effective_at":1793350600000"#)] {
            XCTAssertNil(RemoteHostRecoveryWait.message(for: other))
        }
        XCTAssertNil(RemoteHostRecoveryWait.message(for: nil))
        XCTAssertNil(RemoteHostRecoveryWait.message(for: RemoteChannelError.staleLink))
    }

    /// A held host refuses `busy` with the entry it is held at; the same error reaches a channel that was open.
    func testAHostHeldAtAChangeItsAtemDoesntKnowAsksForAnAtemUpdateByName() throws {
        func error(_ code: String, _ fields: String) -> String {
            #"{"type":"session","data":{"v":1,"op":"error","id":"22222222-2222-4222-8222-222222222222","#
                + #""re":"11111111-1111-4111-8111-111111111111","code":"\#(code)"\#(fields)}}"#
        }
        let held = error("busy", #","unknown_action":{"seq":7,"action":"group_archive"}"#)
        let next = try refusedNextStep(errorJson: held)
        XCTAssertEqual(next, .hostNeedsUpdate(seq: 7, action: "group_archive"))
        let sentence = "truck-1 can't read the latest change on your device list. Update Atem on it, then reconnect."
        XCTAssertEqual(RemoteHostNeedsUpdate.message(for: AtemError.Refused(code: "busy", detail: nil, errorJson: held, next: next),
            host: "truck-1"), sentence)
        XCTAssertEqual(RemoteHostNeedsUpdate.message(errorJSON: held, host: "truck-1"), sentence)
        XCTAssertNil(RemoteHostRecoveryWait.message(for: AtemError.Refused(code: "busy", detail: nil, errorJson: held, next: next)))
        let busy = error("busy", "")
        XCTAssertNil(RemoteHostNeedsUpdate.message(errorJSON: busy, host: "truck-1"))
        XCTAssertNil(RemoteHostNeedsUpdate.message(errorJSON: "{}", host: "truck-1"))
        XCTAssertNil(RemoteHostNeedsUpdate.message(for: AtemError.Refused(code: "busy", detail: nil, errorJson: busy,
            next: try refusedNextStep(errorJson: busy)), host: "truck-1"))
        XCTAssertNil(RemoteHostNeedsUpdate.message(for: nil, host: "truck-1"))
        XCTAssertNil(RemoteHostNeedsUpdate.message(for: RemoteChannelError.staleLink, host: "truck-1"))
    }

    func testOnlyABusyWithNothingToWaitForIsTriedAgain() {
        func refused(_ code: String, _ next: NextStep) -> Bool {
            RemoteHostBusy.refused(AtemError.Refused(code: code, detail: nil, errorJson: "{}", next: next))
        }
        XCTAssertTrue(RemoteHostBusy.refused(AtemError.Channel(code: "busy", detail: "the peer said busy (advisory)")))
        XCTAssertTrue(refused("busy", .retryLater))
        XCTAssertFalse(refused("busy", .hostWaitsForRecovery(entryHash: "ab", effectiveAt: 1)))
        XCTAssertFalse(refused("busy", .hostNeedsUpdate(seq: 7, action: "group_archive")))
        XCTAssertFalse(refused("unauthorized", .stop))
        XCTAssertFalse(RemoteHostBusy.refused(AtemError.Channel(code: "stale_target", detail: "")))
        XCTAssertFalse(RemoteHostBusy.refused(RemoteChannelError.deadlineExceeded))
        XCTAssertFalse(RemoteHostBusy.refused(nil))
        for _ in 0..<100 { XCTAssertTrue((1...3).contains(RemoteHostBusy.pause())) }
    }

    func testTheWaitShowsWhenTheHostBecomesUsableInLocalTime() {
        let local = Date(timeIntervalSince1970: 1_793_350_600).formatted(date: .abbreviated, time: .shortened)
        XCTAssertEqual(RemoteHostRecoveryWait.message(effectiveAt: 1_793_350_600_000),
            "This host is waiting for the account's recovery. It can be used from \(local), or sooner once a trusted manager approves the recovery.")
    }
}

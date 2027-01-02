import XCTest
import NIOHTTP1
import CryptoKit
import AstationRemote
import AtemClient
import SwiftUI
@testable import Menubar

private let sessionID = "ses-aaaaaaaaaaaa"
private let processID = "22222222-2222-4222-8222-222222222222"
private let attachmentID = "33333333-3333-4333-8333-333333333333"
private let runtimeID = "55555555-5555-4555-8555-555555555555"
private let controllerID = "66666666-6666-4666-8666-666666666666"

final class SessionDisk {
    var state = AtemSessionJournal.Snapshot()
    var fail = false
    func journal() -> AtemSessionJournal {
        AtemSessionJournal(load: { self.state }, save: { state in
            if self.fail { throw CocoaError(.fileWriteUnknown) }
            self.state = state
        })
    }
}

private let noHelp = ChatHelp(prompt: .constant("")) { _ in "" }

final class SessionFixture {
    var time: TimeInterval = 0
    var source: AtemSessionContext? = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-1"),
        account: "account-a", device: "host-a", pairingSession: "pairing-1")
    var sent: [AtemSessionMessage] = []
    var chats: [AgentChatWire] = []
    var reconnects: [AtemSessionContext] = []
    var opens: [AtemSessionContext] = []
    var closes: [AtemSessionContext] = []
    var nextID: String?
    var canSend = true
    var files: ChatFileSender?
    let disk: SessionDisk
    lazy var client = makeClient()
    /// False on a phone.
    var observeAllChats = true
    func makeClient() -> AtemSessionClient { AtemSessionClient(context: { self.source }, send: { message, _ in
        self.sent.append(message)
        return self.canSend
    }, journal: disk.journal(), makeID: {
        defer { self.nextID = nil }
        return self.nextID ?? UUID().uuidString.lowercased()
    }, now: { self.time }, observeAllChats: observeAllChats, files: files, reconnect: { context in
        self.reconnects.append(context)
        return true
    }, sendChat: { message, _ in
        self.chats.append(message)
        return self.canSend
    }, openChannel: { self.opens.append($0) }, closeChannel: { self.closes.append($0) }) }

    init(disk: SessionDisk = SessionDisk()) { self.disk = disk }
    var route: RemoteTerminalConnection { source!.route }
    var target: AtemSessionTarget { AtemSessionTarget(account_id: "account-a", atem_device_id: "host-a", host_trust_gen: 1, session_id: sessionID, process_gen: processID) }

    func handshake(trust: UInt64 = 1, runtime: String = runtimeID, attachment: String = attachmentID,
                   permissions: [String] = ["view", "control"], helloID: String? = nil,
                   controller: String = controllerID, remaining: UInt64 = 60_000,
                   features: [String] = AtemSessionWire.features.sorted(),
                   mutate: (inout AtemSessionMessage) -> Void = { _ in }) throws {
        if opens.isEmpty { client.start() }
        var reply = AtemSessionMessage(op: "welcome")
        reply.re = helloID
        reply.revision = 9
        reply.features = features
        reply.account_id = "account-a"
        reply.atem_device_id = "host-a"
        reply.host_trust_gen = trust
        reply.runtime_gen = runtime
        reply.controller_session = controller
        reply.attachment_gen = attachment
        reply.client_kind = "native"
        reply.permissions = permissions
        reply.authorization_ms_left = remaining
        reply.server_time = 1_760_500_000_000
        mutate(&reply)
        try receive(reply)
    }

    func ready() throws {
        try handshake()
        try snapshot()
    }

    func snapshot(epoch: UInt64 = 7, sequence: UInt64 = 1, runtime: String = runtimeID,
                  descriptors: [AtemSessionDescriptor]? = nil) throws {
        var reply = AtemSessionMessage(op: "sessions")
        reply.runtime_gen = runtime
        reply.runtime_epoch = epoch
        reply.seq = sequence
        reply.sessions = try descriptors ?? [Self.descriptor()]
        try receive(reply)
    }

    static func descriptor(session: String = sessionID, state: String = "running", process: String = processID, provider: String = "claude", activity: String = "ready", controller: AtemSessionController? = nil) throws -> AtemSessionDescriptor {
        let json: [String: Any] = ["session_id": session, "process_gen": process, "provider": provider, "cwd_label": "Atem",
            "state": state, "activity": activity, "activity_since": 1_760_500_000_000,
            "controller": controller.map { ["controller_session": $0.controller_session, "lease_epoch": $0.lease_epoch] } as Any? ?? NSNull(), "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1_760_490_000_000]
        return try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func takeControl(epoch: UInt64 = 1) throws {
        client.acquire(target)
        try lease(replyTo: XCTUnwrap(sent.last(where: { $0.op == "acquire" })).id, epoch: epoch)
    }

    func lease(replyTo: String, epoch: UInt64 = 1, remaining: UInt64 = 15_000) throws {
        var reply = AtemSessionMessage(op: "lease")
        reply.re = replyTo
        reply.binding = AtemSessionBinding(target: target, attachment_gen: attachmentID, lease_epoch: epoch)
        reply.ms_left = remaining
        try receive(reply)
    }

    func receive(_ message: AtemSessionMessage, route: RemoteTerminalConnection? = nil) throws {
        let bytes = try JSONEncoder().encode(AstationMessage.session(message))
        guard case .session(let decoded) = try AstationMessage.decodePacket(bytes) else { throw AtemSessionJSON.Invalid.json }
        if decoded.op == "welcome" { client.channelWelcomed(decoded, from: route ?? self.route) }
        else { client.receive(decoded, from: route ?? self.route) }
    }

    func receipt(_ request: String, state: AtemReceiptState, detail: String? = nil, time: UInt64 = 100) throws {
        var reply = AtemSessionMessage(op: "receipt")
        reply.request_id = request
        reply.target = target
        reply.kind = "prompt"
        reply.state = state
        reply.detail = detail
        reply.updated_at = time
        try receive(reply)
    }
}

extension SessionFixture {
    func approval(id: String = "88888888-8888-4888-8888-888888888888", process: String = processID,
                  rules: [AtemApprovalRule] = [], questions: [AtemQuestion]? = nil, plan: String? = nil,
                  createdAt: UInt64 = 1_760_500_000_000) throws -> AtemApprovalRequest {
        var message = AtemSessionMessage(op: "approval_request")
        message.approval_id = id; message.session_id = sessionID; message.process_gen = process
        message.tool = questions != nil ? "AskUserQuestion" : plan != nil ? "ExitPlanMode" : "Bash"
        message.summary = questions?.first?.question ?? plan?.split(separator: "\n").first.map(String.init) ?? "npm test"
        message.created_at = createdAt
        message.always_rules = rules; message.questions = questions; message.plan = plan
        try receive(message)
        return try XCTUnwrap(message.approval)
    }

    func closeApproval(_ id: String, reason: String = "answered_terminal") throws {
        var message = AtemSessionMessage(op: "approval_closed")
        message.approval_id = id; message.reason = reason
        try receive(message)
    }

    func answerReceipt(_ request: String, state: AtemReceiptState, detail: String? = nil, time: UInt64 = 100) throws {
        var reply = AtemSessionMessage(op: "receipt")
        reply.request_id = request; reply.target = target; reply.kind = "approval"
        reply.state = state; reply.detail = detail; reply.updated_at = time
        try receive(reply)
    }

    /// The host refuses the last submission.
    func refuse(_ code: String, detail: String? = nil) throws {
        var error = AtemSessionMessage(op: "error")
        error.re = sent.last { $0.op == "submit" }?.id; error.code = code; error.detail = detail
        try receive(error)
    }

    func rules(_ rules: [AtemApprovalRule], process: String = processID, route: RemoteTerminalConnection? = nil) throws {
        var message = AtemSessionMessage(op: "approval_rules")
        message.session_id = sessionID; message.process_gen = process; message.rules = rules
        try receive(message, route: route)
    }

    func chat(_ op: String, sequence: UInt64, part: AgentChatPart? = nil,
              conversation: String? = nil, process: String = processID, route: RemoteTerminalConnection? = nil) throws {
        let opened = try XCTUnwrap(chats.last(where: { $0.op == "open" }))
        var event = AgentChatWire(op: op, conversationId: conversation ?? opened.conversationId,
            agentId: sessionID, generation: process, sequence: sequence)
        if op == "opened" { event.status = AgentChatStatus(state: "ready", since: .milliseconds(1_760_500_000_000)) }
        if let part {
            event.messageId = "approval-88888888-8888-4888-8888-888888888888"
            event.role = "assistant"; event.turnId = "turn-1"; event.createdAt = .milliseconds(1_760_500_000_000)
            event.parts = [part]
        }
        let bytes = try JSONEncoder().encode(AstationMessage.agentChat(event))
        guard case .agentChat(let decoded) = try AstationMessage.decodePacket(bytes) else { throw AtemSessionJSON.Invalid.json }
        client.receiveChat(decoded, from: route ?? self.route)
    }
}

@MainActor
final class LocalControlAPISessionTests: XCTestCase {
    private func api(_ f: SessionFixture) throws -> LocalControlAPI {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(String(repeating: "ab", count: 32).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let inbox = ApprovalInbox()
        f.client.onChange = { inbox.sync(sourceID: "host", client: f.client, host: "Test host") }
        inbox.sync(sourceID: "host", client: f.client, host: "Test host")
        return LocalControlAPI(key: try LocalAPIKey(file: file.path), clients: { ["host": f.client] },
            inbox: inbox, records: { f.disk.state.requests })
    }

    private func post(_ api: LocalControlAPI, _ path: String, _ object: [String: Any]) throws -> LocalAPIResponse {
        api.handle(method: .POST, path: "/api/v1/" + path, body: try JSONSerialization.data(withJSONObject: object))
    }

    private func object<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }

    func testPromptSubmissionsAcquireAtomicallyAndIdenticalRetriesNeverReplay() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        var input: [String: Any] = ["client_id": "host", "target": try object(f.target),
            "request_id": UUID().uuidString.lowercased(), "kind": "prompt", "text": "one test prompt"]
        XCTAssertEqual(try post(api, "sessions/submit", input).status, .accepted)
        XCTAssertEqual(f.sent.last?.acquire, true)
        XCTAssertEqual(f.sent.last?.deliver, "queue", "the host keeps it while the agent can't take it")
        XCTAssertNil(f.sent.last?.binding?.lease_epoch)
        XCTAssertEqual(try post(api, "sessions/submit", input).status, .accepted)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        input["text"] = "different prompt"
        XCTAssertEqual(try post(api, "sessions/submit", input).status, .conflict)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        f.source = nil
        XCTAssertEqual(try post(api, "sessions/submit", input).status, .conflict)
    }

    func testApprovalAnswersRequireExactSnapshotAndClaudeRuleWithIdempotentRetries() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        let rule = AtemApprovalRule(rule_id: "npm-test", label: "Bash(npm test:*)", scope: "this group")
        let approval = try f.approval(rules: [rule])
        var input: [String: Any] = ["client_id": "host", "target": try object(f.target),
            "request_id": UUID().uuidString.lowercased(), "approval": try object(approval), "decision": "allow_always",
            "rule": try object(rule)]
        input["rule"] = ["rule_id": rule.rule_id, "label": "Bash(*)", "scope": rule.scope]
        XCTAssertEqual(try post(api, "approvals/answer", input).status, .badRequest)
        input["rule"] = try object(rule)
        XCTAssertEqual(try post(api, "approvals/answer", input).status, .accepted)
        try f.closeApproval(approval.approval_id, reason: "answered_remote")
        XCTAssertEqual(try post(api, "approvals/answer", input).status, .accepted)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        let list = api.handle(method: .GET, path: "/api/v1/approvals", body: Data())
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        XCTAssertEqual(entries.first?["can_answer"] as? Bool, false)
        input["request_id"] = UUID().uuidString.lowercased()
        XCTAssertEqual(try post(api, "approvals/answer", input).status, .conflict)
    }

    func testTerminalAnswerExpiryAndUnknownReceiptCannotBeOverriddenThroughAPI() throws {
        for reason in ["answered_terminal", "timed_out", "process_ended"] {
            let f = SessionFixture(); try f.ready()
            let api = try api(f)
            let approval = try f.approval()
            try f.closeApproval(approval.approval_id, reason: reason)
            let input: [String: Any] = ["client_id": "host", "target": try object(f.target),
                "request_id": UUID().uuidString.lowercased(), "approval": try object(approval),
                "decision": "deny", "message": "Test denial"]
            XCTAssertEqual(try post(api, "approvals/answer", input).status, .conflict)
            XCTAssertFalse(f.sent.contains { $0.op == "submit" })
        }
    }

    func testAQuestionCanOnlyBeDeniedThroughAPIAndAPlanTakesAYes() throws {
        let question = AtemQuestion(header: "", question: "Merge?", multi_select: false, options: [.init(label: "Yes", description: "")])
        for (questions, plan, decision, status) in [([question], nil, "answer", .conflict), ([question], nil, "allow_once", .conflict),
            ([question], nil, "deny", .accepted), (nil, "1. Merge", "allow_once", .accepted), (nil, "1. Merge", "deny", .accepted),
            (nil, "1. Merge", "answer", .badRequest), (nil, nil, "answer", .badRequest)] as [([AtemQuestion]?, String?, String, HTTPResponseStatus)] {
            let f = SessionFixture(); try f.ready()
            let api = try api(f)
            let input: [String: Any] = ["client_id": "host", "target": try object(f.target), "request_id": UUID().uuidString.lowercased(),
                "approval": try object(f.approval(questions: questions, plan: plan)), "decision": decision]
            let reply = try post(api, "approvals/answer", input), why = "\(decision) \(questions != nil) \(plan ?? "-")"
            XCTAssertEqual(reply.status, status, why)
            XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, status == .accepted ? 1 : 0, why)
            if questions != nil, decision != "deny" { XCTAssertTrue(String(decoding: reply.body, as: UTF8.self).contains("answer_in_astation")) }
        }
    }

    func testReceiptQueriesRequireFullTargetAndMalformedBodiesNeverAct() throws {
        let f = SessionFixture(); try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "one prompt"))
        let api = try api(f)
        let query: [String: Any] = ["target": try object(f.target), "request_id": request]
        XCTAssertEqual(try post(api, "receipts/query", query).status, .ok)
        XCTAssertEqual(try post(api, "receipts/query", ["request_id": request]).status, .badRequest)
        let duplicate = Data(#"{"client_id":"host","client_id":"other"}"#.utf8)
        XCTAssertEqual(api.handle(method: .POST, path: "/api/v1/sessions/submit", body: duplicate).status, .badRequest)
        XCTAssertEqual(api.handle(method: .GET, path: "/api/v1/trust/enroll", body: Data()).status, .notFound)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
    }

    func testCodexSessionRulesCanBeGrantedThroughAPI() throws {
        let f = SessionFixture(); try f.ready()
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(provider: "codex")])
        let api = try api(f)
        let rule = AtemApprovalRule(rule_id: "s-0123456789abcdef", label: "npm test in /group", scope: "session")
        let request = try f.approval(rules: [rule])
        let input: [String: Any] = ["client_id": "host", "target": try object(f.target),
            "request_id": UUID().uuidString.lowercased(), "approval": try object(request),
            "decision": "allow_always", "rule": try object(rule)]
        XCTAssertEqual(try post(api, "approvals/answer", input).status, .accepted)
        XCTAssertEqual(f.sent.last?.payload?["rule_id"], .string(rule.rule_id))
        XCTAssertEqual(f.sent.last?.payload?["acquire"], nil)
    }

    func testRulesAPIRevokesWithoutLeaseAndNeverRedispatchesUUIDEvenAfterRemoval() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        let rule = AtemApprovalRule(rule_id: "s-0123456789abcdef", label: "npm test in /group", scope: "session")
        try f.rules([rule])
        let list = api.handle(method: .GET, path: "/api/v1/approval-rules", body: Data())
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?["can_revoke"] as? Bool, true)
        XCTAssertEqual(entries.first?["controls"] as? Bool, false)
        var input: [String: Any] = ["client_id": "host", "target": try object(f.target),
            "request_id": UUID().uuidString.lowercased(), "rule_id": rule.rule_id]
        XCTAssertEqual(try post(api, "approval-rules/revoke", input).status, .accepted)
        XCTAssertNil(f.sent.last?.binding?.lease_epoch)
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" || $0.op == "release" })
        try f.rules([])
        XCTAssertEqual(try post(api, "approval-rules/revoke", input).status, .accepted)
        input["rule_id"] = "s-other"
        XCTAssertEqual(try post(api, "approval-rules/revoke", input).status, .conflict)
        XCTAssertEqual(f.sent.filter { $0.kind == "approval_rule_revoke" }.count, 1)
        f.source = nil
        XCTAssertEqual(api.handle(method: .GET, path: "/api/v1/approval-rules", body: Data()).body, Data("[]".utf8))
    }
}

final class AtemSessionRuleTests: XCTestCase {
    private let rule = AtemApprovalRule(rule_id: "s-0123456789abcdef", label: "Always allow npm test in /group", scope: "session")

    func testRuleCardCanRevokeBeforeAndAfterControlIsGrantedAndReleased() throws {
        let f = SessionFixture(); let inbox = ApprovalInbox()
        f.client.onChange = { inbox.sync(sourceID: "host", client: f.client, host: "Genie") }
        try f.ready(); try f.rules([rule])
        let viewing = try XCTUnwrap(inbox.rules.first)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertTrue(viewing.canRevoke)
        f.client.acquire(f.target)
        XCTAssertTrue(try XCTUnwrap(inbox.rules.first).canRevoke)
        try f.lease(replyTo: XCTUnwrap(f.sent.last(where: { $0.op == "acquire" })).id)
        let controlling = try XCTUnwrap(inbox.rules.first)
        XCTAssertEqual(viewing.id, controlling.id)
        XCTAssertTrue(f.client.controls(f.target))
        XCTAssertTrue(controlling.canRevoke)
        f.client.release(f.target)
        let released = try XCTUnwrap(inbox.rules.first)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertTrue(released.canRevoke)
        XCTAssertFalse(f.sent.contains { $0.kind == "approval_rule_revoke" }, "Taking control never revokes a rule implicitly")
        try f.rules([])
        XCTAssertTrue(released.canRevoke, "Presentation snapshots remain immutable")
        XCTAssertNil(released.client.revokeRule(released.rule, target: released.target), "A stale enabled button cannot bypass the live rule check")
    }

    func testRuleCardSnapshotUpdatesRevocationStatusWithoutMutatingEarlierRows() throws {
        let f = SessionFixture(); let inbox = ApprovalInbox()
        f.client.onChange = { inbox.sync(sourceID: "host", client: f.client, host: "Genie") }
        try f.ready(); try f.rules([rule])
        let before = try XCTUnwrap(inbox.rules.first)
        XCTAssertTrue(before.canRevoke)
        XCTAssertFalse(f.client.controls(f.target))
        let requestID = try XCTUnwrap(f.client.revokeRule(rule, target: f.target))
        let pending = try XCTUnwrap(inbox.rules.first)
        XCTAssertFalse(pending.canRevoke)
        XCTAssertTrue(pending.status.contains("Revocation pending"))
        XCTAssertFalse(before.status.contains("Revocation pending"))
        var receipt = AtemSessionMessage(op: "receipt")
        receipt.request_id = requestID; receipt.target = f.target; receipt.kind = "approval_rule_revoke"
        receipt.state = .completed; receipt.updated_at = 1
        try f.receive(receipt)
        XCTAssertTrue(try XCTUnwrap(inbox.rules.first).status.contains("Revoked."))
        XCTAssertTrue(pending.status.contains("Revocation pending"))
    }

    private var automatic: AgentChatPart {
        AgentChatPart(id: "approval", kind: "approval", summary: "npm test",
            approval_id: "88888888-8888-4888-8888-888888888888", tool: "Bash", always_rules: [],
            state: "auto_allowed", rule_id: rule.rule_id)
    }

    func testRulesRequireCurrentControlPermissionProcessAndRoute() throws {
        let f = SessionFixture(); try f.ready()
        try f.rules([rule], process: "99999999-9999-4999-8999-999999999999")
        try f.rules([rule], route: RemoteTerminalConnection(clientId: "host", connectionId: "old-socket"))
        XCTAssertTrue(f.client.approvalRules.isEmpty)
        try f.rules([rule])
        XCTAssertTrue(f.client.hasRule(rule, target: f.target))
        let viewer = SessionFixture(); try viewer.handshake(permissions: ["view"]); try viewer.snapshot()
        try viewer.rules([rule])
        XCTAssertTrue(viewer.client.approvalRules.isEmpty)
        XCTAssertTrue(viewer.chats.allSatisfy { $0.op == "open" && $0.binding?.lease_epoch == nil })
        XCTAssertNil(viewer.client.revokeRule(rule, target: viewer.target))
        f.source = nil
        XCTAssertFalse(f.client.hasRule(rule, target: f.target))
        f.client.tick()
        XCTAssertTrue(f.client.approvalRules.isEmpty)
    }

    func testFreshSnapshotRefreshProcessEndAndReplacementClearRules() throws {
        let f = SessionFixture(); try f.ready(); try f.rules([rule])
        try f.snapshot(sequence: 2)
        XCTAssertTrue(f.client.approvalRules.isEmpty)
        try f.rules([rule]); f.client.refresh()
        XCTAssertFalse(f.client.hasRule(rule, target: f.target))
        try f.snapshot(sequence: 3); try f.rules([rule])
        try f.snapshot(sequence: 4, descriptors: [SessionFixture.descriptor(state: "exited")])
        XCTAssertTrue(f.client.approvalRules.isEmpty)
        try f.snapshot(sequence: 5, descriptors: [SessionFixture.descriptor(process: "99999999-9999-4999-8999-999999999999")])
        try f.rules([rule])
        XCTAssertTrue(f.client.approvalRules.isEmpty)
    }

    func testRevokeWithoutLeasePersistsBeforeSendingAndQueriesAfterReconnect() throws {
        let disk = SessionDisk()
        let f = SessionFixture(disk: disk); try f.ready(); try f.rules([rule])
        f.canSend = false
        let requestID = try XCTUnwrap(f.client.revokeRule(rule, target: f.target))
        let message = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(message.kind, "approval_rule_revoke")
        XCTAssertNil(message.binding?.lease_epoch)
        XCTAssertEqual(message.payload, .object(["rule_id": .string(rule.rule_id)]))
        XCTAssertEqual(disk.state.requests.last?.requestId, requestID)
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" || $0.op == "release" })
        XCTAssertNil(f.client.revokeRule(rule, target: f.target))
        let recovered = SessionFixture(disk: disk); try recovered.ready(); try recovered.rules([rule])
        XCTAssertFalse(recovered.client.journal.loadFailed)
        XCTAssertTrue(recovered.sent.contains { $0.op == "receipt_query" && $0.request_ids?.contains(requestID) == true })
        XCTAssertFalse(recovered.sent.contains { $0.op == "submit" || $0.op == "acquire" })
        XCTAssertNil(recovered.client.revokeRule(rule, target: recovered.target))
    }

    func testRevokePersistenceFailureSendsNeitherMutationNorAcquire() throws {
        let f = SessionFixture(); try f.ready(); try f.rules([rule])
        f.disk.fail = true
        XCTAssertNil(f.client.revokeRule(rule, target: f.target))
        XCTAssertFalse(f.sent.contains { $0.op == "submit" || $0.op == "acquire" })
    }

    func testRevokePreservesOwnLeaseAndDoesNotAcquireAnotherControllersLease() throws {
        for ownsLease in [false, true] {
            let f = SessionFixture(); try f.ready(); try f.rules([rule])
            if ownsLease { try f.takeControl(epoch: 3) }
            else {
                var other = AtemSessionMessage(op: "lease_changed")
                other.session_id = sessionID; other.process_gen = processID; other.lease_epoch = 3
                other.reason = "granted"
                other.controller = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 3)
                try f.receive(other)
            }
            let binding = f.client.binding(for: f.target, mutation: true)
            let deadline = f.client.controlDeadline(for: f.target)
            let before = f.sent.count
            XCTAssertNotNil(f.client.revokeRule(rule, target: f.target))
            XCTAssertEqual(f.client.controls(f.target), ownsLease)
            XCTAssertEqual(f.client.binding(for: f.target, mutation: true), binding)
            XCTAssertEqual(f.client.controlDeadline(for: f.target), deadline)
            XCTAssertEqual(f.sent.count, before + 1)
            XCTAssertEqual(f.sent.last?.kind, "approval_rule_revoke")
            XCTAssertNil(f.sent.last?.binding?.lease_epoch)
        }
    }

    func testRevokeAfterLeaseExpiryStillRequiresFreshDeviceAndProcessAuthority() throws {
        let f = SessionFixture(); try f.ready(); try f.rules([rule]); try f.takeControl()
        f.time = 15; f.client.tick()
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNotNil(f.client.revokeRule(rule, target: f.target))
        XCTAssertNil(f.sent.last?.binding?.lease_epoch)
        for invalidation in ["offline", "socket", "process", "authorization", "permission"] {
            let g = SessionFixture(); try g.ready(); try g.rules([rule])
            switch invalidation {
            case "offline": g.source = nil
            case "socket":
                g.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
                    account: "account-a", device: "host-a", pairingSession: "pairing-1")
            case "process":
                try g.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(process: "99999999-9999-4999-8999-999999999999")])
            case "authorization": g.time = 60
            default:
                g.source = nil; g.client.connectionChanged()
                g.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
                    account: "account-a", device: "host-a", pairingSession: "pairing-1")
                g.client.connectionChanged(); try g.handshake(permissions: ["view"]); try g.snapshot()
            }
            XCTAssertNil(g.client.revokeRule(rule, target: g.target), invalidation)
            XCTAssertFalse(g.sent.contains { $0.kind == "approval_rule_revoke" || $0.op == "acquire" }, invalidation)
        }
    }

    func testRevokeReceiptsAndRegrantOfSameRuleRemainUsable() throws {
        let f = SessionFixture(); try f.ready(); try f.rules([rule]); try f.takeControl()
        let requestID = try XCTUnwrap(f.client.revokeRule(rule, target: f.target))
        for (index, state) in [AtemReceiptState.accepted, .executing, .completed].enumerated() {
            var message = AtemSessionMessage(op: "receipt")
            message.request_id = requestID; message.target = f.target; message.kind = "approval_rule_revoke"
            message.state = state; message.updated_at = UInt64(index + 1)
            try f.receive(message)
        }
        XCTAssertFalse(f.client.canRevoke(rule, target: f.target))
        try f.rules([])
        XCTAssertFalse(f.client.hasRule(rule, target: f.target))
        try f.rules([rule])
        XCTAssertTrue(f.client.canRevoke(rule, target: f.target))
        XCTAssertNotNil(f.client.revokeRule(rule, target: f.target))
        XCTAssertEqual(f.sent.filter { $0.kind == "approval_rule_revoke" }.count, 2)
    }

    func testRuleWireBoundsAndStrictRevokePayload() throws {
        let f = SessionFixture(); try f.ready()
        var list = AtemSessionMessage(op: "approval_rules")
        list.session_id = sessionID; list.process_gen = processID
        list.rules = [rule, rule]
        XCTAssertThrowsError(try list.validate())
        list.rules = (0..<33).map { AtemApprovalRule(rule_id: "s-\($0)", label: "command", scope: "session") }
        XCTAssertThrowsError(try list.validate())
        list.rules = [AtemApprovalRule(rule_id: "r", label: "bad\u{1b}", scope: "session")]
        XCTAssertThrowsError(try list.validate())
        list.rules = [AtemApprovalRule(rule_id: "r", label: "all groups", scope: "account")]
        XCTAssertThrowsError(try list.validate())
        var revoke = AtemSessionMessage(op: "submit")
        revoke.binding = AtemSessionBinding(target: f.target, attachment_gen: attachmentID, lease_epoch: 1)
        revoke.request_id = UUID().uuidString.lowercased(); revoke.kind = "approval_rule_revoke"
        revoke.payload = .object(["rule_id": .string(rule.rule_id)])
        XCTAssertNoThrow(try revoke.validate())
        revoke.payload = .object(["rule_id": .string(rule.rule_id), "acquire": .bool(true)])
        XCTAssertThrowsError(try revoke.validate())
        revoke.payload = .object(["rule_id": .string(rule.rule_id)]); revoke.binding?.lease_epoch = nil
        XCTAssertNoThrow(try revoke.validate())
        revoke.kind = "prompt"; revoke.payload = .object(["text": .string("test")])
        XCTAssertThrowsError(try revoke.validate(), "Only rule revocation gains the lease-free exception")
    }

    func testAutomaticCardsAreClosedInformationalAndNeverAlert() throws {
        let f = SessionFixture(); try f.ready()
        let inbox = ApprovalInbox(); var alerts = 0
        inbox.onNew = { _ in alerts += 1 }
        XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 1)
        try f.chat("opened", sequence: 0)
        try f.chat("message", sequence: 1, part: automatic)
        try f.chat("message", sequence: 1, part: automatic)
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertEqual(inbox.activities.count, 1)
        XCTAssertEqual(inbox.pendingCount, 0)
        XCTAssertTrue(inbox.entries.isEmpty)
        XCTAssertTrue(f.client.approvals.isEmpty)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertEqual(alerts, 0)
        var replacement = automatic; replacement.state = "closed"; replacement.rule_id = nil
        try f.chat("message", sequence: 2, part: replacement)
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertTrue(inbox.activities.isEmpty)
        XCTAssertEqual(alerts, 0)
    }

    func testChatFencesRouteGenerationConversationSequenceAndRefresh() throws {
        let f = SessionFixture(); try f.ready()
        try f.chat("opened", sequence: 0)
        try f.chat("message", sequence: 1, part: automatic, conversation: "stale-conversation")
        try f.chat("message", sequence: 1, part: automatic, process: "99999999-9999-4999-8999-999999999999")
        try f.chat("message", sequence: 1, part: automatic, route: RemoteTerminalConnection(clientId: "host", connectionId: "old-socket"))
        XCTAssertTrue(f.client.approvalActivities.isEmpty)
        try f.chat("message", sequence: 2, part: automatic)
        try f.chat("message", sequence: 1, part: automatic)
        XCTAssertTrue(f.client.approvalActivities.isEmpty)
        let old = try XCTUnwrap(f.chats.last(where: { $0.op == "open" })?.conversationId)
        f.client.refresh(); try f.snapshot(sequence: 2)
        XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 2)
        try f.chat("opened", sequence: 0)
        try f.chat("message", sequence: 1, part: automatic, conversation: old)
        XCTAssertTrue(f.client.approvalActivities.isEmpty)
        try f.chat("message", sequence: 1, part: automatic)
        XCTAssertEqual(f.client.approvalActivities.count, 1)
        f.source = nil
        XCTAssertTrue(f.client.approvalActivities.isEmpty)
        f.client.tick()
        XCTAssertTrue(f.client.approvalRules.isEmpty)
    }

    func testMalformedAutoAllowedPartNeverAppears() throws {
        var part = automatic
        XCTAssertTrue(part.isValid)
        part.rule_id = nil
        XCTAssertFalse(part.isValid)
        let f = SessionFixture(); try f.ready(); try f.chat("opened", sequence: 0)
        try f.chat("message", sequence: 1, part: part)
        XCTAssertTrue(f.client.approvalActivities.isEmpty)
    }

    func testMultipleSessionsKeepRulesAndMutationsSeparateAndObservationNeverTakesControl() throws {
        let f = SessionFixture(); try f.ready()
        let secondID = "ses-bbbbbbbbbbbb"
        let secondProcess = "99999999-9999-4999-8999-999999999999"
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(provider: "codex"),
            SessionFixture.descriptor(session: secondID, process: secondProcess)])
        let otherTarget = AtemSessionTarget(account_id: f.target.account_id, atem_device_id: f.target.atem_device_id,
            host_trust_gen: f.target.host_trust_gen, session_id: secondID, process_gen: secondProcess)
        XCTAssertNotNil(f.client.readChat(otherTarget))
        let opens = f.chats.filter { $0.op == "open" }
        XCTAssertEqual(opens.count, 2)
        XCTAssertEqual(Set(opens.map(\.agentId)), [sessionID, secondID])
        XCTAssertTrue(opens.allSatisfy { $0.binding?.lease_epoch == nil })
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" || $0.op == "submit" })
        try f.rules([rule])
        let request = try f.approval(rules: [rule])
        XCTAssertNotNil(f.client.answerApproval(request, decision: .allowAlways, ruleID: rule.rule_id))
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.map { $0.binding?.target.session_id }, [sessionID])
        XCTAssertNil(f.client.approvalRules[secondID])
        XCTAssertNil(f.client.revokeRule(rule, target: otherTarget))
        XCTAssertFalse(f.client.controls(otherTarget))
    }
}

final class AtemApprovalTests: XCTestCase {
    private let id = "88888888-8888-4888-8888-888888888888"
    private let rule = AtemApprovalRule(rule_id: "r-npm-test", label: "Bash(npm test:*)", scope: "this group")

    func testInAppPreferenceWorksWithoutAPNsAndPreservesExistingPushOptIn() throws {
        let suite = "ApprovalNotificationsTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "agentApprovalNotificationsEnabled")
        var registrations = 0
        let notifications = ApprovalNotifications(defaults: defaults, platform: nil,
            register: { _ in registrations += 1 }, unregister: { _ in }, open: { _ in })
        XCTAssertTrue(notifications.inAppEnabled)
        XCTAssertFalse(notifications.supportsPush)
        XCTAssertFalse(notifications.pushEnabled)
        notifications.setPushEnabled(true)
        notifications.setInAppEnabled(false)
        XCTAssertTrue(defaults.bool(forKey: "agentApprovalNotificationsEnabled"))
        notifications.setInAppEnabled(true)
        XCTAssertTrue(notifications.inAppEnabled)
        XCTAssertEqual(registrations, 0)
        let reloaded = ApprovalNotifications(defaults: defaults, platform: .apnsSandbox,
            register: { _ in }, unregister: { _ in }, open: { _ in })
        XCTAssertTrue(reloaded.pushEnabled)
        XCTAssertTrue(reloaded.inAppEnabled)
    }

    func testApprovalArrivesAndCanBeAnsweredWithoutAnyLease() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval()
        XCTAssertTrue(f.client.canAnswer(request))
        XCTAssertFalse(f.client.controls(f.target))
        let answer = try XCTUnwrap(f.client.answerApproval(request, decision: .allowOnce))
        let wire = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(wire.kind, "approval")
        XCTAssertEqual(wire.binding?.target, f.target)
        XCTAssertNil(wire.binding?.lease_epoch)
        XCTAssertEqual(wire.payload?["acquire"], nil)
        XCTAssertEqual(f.disk.state.requests.last?.requestId, answer)
        XCTAssertEqual(f.disk.state.requests.last?.approvalID, id)
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" })
        XCTAssertNil(f.client.answerApproval(request, decision: .deny))
        let saved = String(decoding: try JSONEncoder().encode(f.disk.state), as: UTF8.self)
        XCTAssertFalse(saved.contains("npm test"))
        XCTAssertFalse(saved.contains("allow_once"))
    }

    func testDuplicateCatchupUpdatesOneCardAndNeverRepeatsAnAlert() throws {
        let f = SessionFixture(); try f.ready()
        let inbox = ApprovalInbox()
        var alerts = 0; inbox.onNew = { _ in alerts += 1 }
        let request = try f.approval()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        _ = try f.approval()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertEqual(inbox.entries.count, 1)
        XCTAssertEqual(inbox.pendingCount, 1)
        XCTAssertEqual(alerts, 1)
        try f.closeApproval(request.approval_id)
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        _ = try f.approval()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertEqual(inbox.pendingCount, 0)
        XCTAssertEqual(inbox.entries.first?.resolution, "answered_terminal")
        XCTAssertFalse(inbox.entries.first?.canAnswer ?? true)
        XCTAssertEqual(alerts, 1)
    }

    func testAnAgentsChatListsOnlyItsOwnWaitingRequests() throws {
        let f = SessionFixture(); try f.ready()
        let inbox = ApprovalInbox()
        let request = try f.approval()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertEqual(inbox.pending(sourceID: "host", target: f.target).map(\.request), [request])
        XCTAssertEqual(inbox.waitingAgents(sourceID: "host"), [sessionID])
        XCTAssertTrue(inbox.pending(sourceID: "other", target: f.target).isEmpty, "another host's agent")
        XCTAssertTrue(inbox.waitingAgents(sourceID: "other").isEmpty)
        let restarted = AtemSessionTarget(account_id: f.target.account_id, atem_device_id: f.target.atem_device_id,
            host_trust_gen: f.target.host_trust_gen, session_id: sessionID, process_gen: "99999999-9999-4999-8999-999999999999")
        XCTAssertTrue(inbox.pending(sourceID: "host", target: restarted).isEmpty, "the same agent's next process")

        try f.closeApproval(request.approval_id)
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertTrue(inbox.pending(sourceID: "host", target: f.target).isEmpty, "an answered request leaves the chat")
        XCTAssertTrue(inbox.waitingAgents(sourceID: "host").isEmpty)
    }

    func testAlwaysAllowIsCalledThisAgentsOnlyForARuleThatEndsWithIt() {
        let rule = AtemApprovalRule(rule_id: "rule-1", label: "npm test", scope: "session")
        XCTAssertEqual(ApprovalRequestCard.alwaysTitle([rule]), "Always Allow for This Agent")
        XCTAssertEqual(ApprovalRequestCard.alwaysTitle([rule, AtemApprovalRule(rule_id: "rule-2", label: "npm", scope: "group")]),
            "Always Allow…")
    }

    func testResolvedBeforeOpenAndViewOnlyAndWrongProcessNeverCreateActionableRequests() throws {
        let closed = SessionFixture(); try closed.ready()
        try closed.closeApproval(id)
        _ = try closed.approval()
        XCTAssertTrue(closed.client.approvals.isEmpty)
        let viewer = SessionFixture(); try viewer.handshake(permissions: ["view"]); try viewer.snapshot()
        _ = try viewer.approval()
        XCTAssertTrue(viewer.client.approvals.isEmpty)
        let stale = SessionFixture(); try stale.ready()
        _ = try stale.approval(process: "99999999-9999-4999-8999-999999999999")
        XCTAssertTrue(stale.client.approvals.isEmpty)
    }

    func testDisconnectImmediatelyFencesAnswersAndReconnectNeedsFreshCatchup() throws {
        let f = SessionFixture(); try f.ready()
        _ = try f.approval()
        let inbox = ApprovalInbox(); var alerts = 0
        inbox.onNew = { _ in alerts += 1 }
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        let entry = try XCTUnwrap(inbox.entries.first)
        f.source = nil
        XCTAssertNil(inbox.answer(entry, decision: .allowOnce))
        f.client.tick()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertFalse(try XCTUnwrap(inbox.entries.first).available)
        XCTAssertNil(inbox.entries.first?.resolution)
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
            account: "account-a", device: "host-a", pairingSession: "pairing-1")
        f.client.connectionChanged()
        try f.handshake(); try f.snapshot()
        XCTAssertNil(inbox.answer(entry, decision: .allowOnce))
        _ = try f.approval()
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertTrue(try XCTUnwrap(inbox.entries.first).canAnswer)
        XCTAssertEqual(alerts, 1)
    }

    func testApprovalDeliveryUncertaintyOnlyQueriesReceiptsAfterReconnect() throws {
        let disk = SessionDisk()
        let first = SessionFixture(disk: disk); try first.ready()
        let request = try first.approval()
        first.canSend = false
        XCTAssertNotNil(first.client.answerApproval(request, decision: .deny, message: "Please use a different command"))
        XCTAssertFalse(first.client.canAnswer(request))
        let second = SessionFixture(disk: disk); try second.ready()
        _ = try second.approval()
        XCTAssertTrue(second.sent.contains { $0.op == "receipt_query" })
        XCTAssertFalse(second.sent.contains { $0.op == "submit" || $0.op == "acquire" })
        XCTAssertFalse(second.client.canAnswer(request))
    }

    func testAlwaysAllowMustUseTheExactOfferedRuleForClaudeAndCodex() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval(rules: [rule])
        XCTAssertNil(f.client.answerApproval(request, decision: .allowAlways, ruleID: "other-rule"))
        XCTAssertNotNil(f.client.answerApproval(request, decision: .allowAlways, ruleID: rule.rule_id))
        XCTAssertEqual(f.sent.last?.payload?["rule_id"], .string(rule.rule_id))
        let codex = SessionFixture(); try codex.ready()
        try codex.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(provider: "codex")])
        let sessionRule = AtemApprovalRule(rule_id: "s-0123456789abcdef", label: "Always allow npm test in /group", scope: "session")
        let codexRequest = try codex.approval(rules: [sessionRule])
        XCTAssertNil(codex.client.answerApproval(codexRequest, decision: .allowAlways, ruleID: rule.rule_id))
        XCTAssertNotNil(codex.client.answerApproval(codexRequest, decision: .allowAlways, ruleID: sessionRule.rule_id))
        XCTAssertEqual(codex.sent.last?.payload, AtemApprovalAnswer(approvalID: codexRequest.approval_id,
            decision: .allowAlways, ruleID: sessionRule.rule_id).payload)
        XCTAssertNil(codex.sent.last?.binding?.lease_epoch)
        XCTAssertFalse(codex.sent.contains { $0.op == "acquire" })
    }

    func testApprovalSubmissionFailsClosedWhenJournalCannotCommit() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval()
        let count = f.sent.count
        f.disk.fail = true
        XCTAssertNil(f.client.answerApproval(request, decision: .allowOnce))
        XCTAssertEqual(f.sent.count, count)
    }

    func testLeaseFreeAnswerNeverAdoptsAnUnsolicitedGrant() throws {
        let f = SessionFixture(); try f.ready()
        var grant = AtemSessionMessage(op: "lease_changed")
        grant.session_id = sessionID; grant.process_gen = processID; grant.lease_epoch = 1
        grant.reason = "granted"; grant.controller = AtemSessionController(controller_session: controllerID, lease_epoch: 1)
        try f.receive(grant)
        XCTAssertFalse(f.client.controls(f.target))
        let request = try f.approval()
        XCTAssertNotNil(f.client.answerApproval(request, decision: .allowOnce))
        try f.receive(grant)
        XCTAssertFalse(f.client.controls(f.target))
        f.time = 5; f.client.tick()
        XCTAssertFalse(f.sent.contains { $0.op == "renew" })
        grant.controller = nil; grant.reason = "local_input"
        try f.receive(grant)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertEqual(f.client.approvals[id], request)
    }

    func testWireRejectsUnknownDecisionFieldsUnsafeTextAndInvalidAcquireBinding() throws {
        var message = AtemSessionMessage(op: "submit")
        let f = SessionFixture()
        message.binding = AtemSessionBinding(target: f.target, attachment_gen: attachmentID)
        message.request_id = UUID().uuidString.lowercased(); message.kind = "approval"
        message.payload = AtemApprovalAnswer(approvalID: id, decision: .allowOnce).payload
        XCTAssertNoThrow(try message.validate())
        message.binding?.lease_epoch = 1
        XCTAssertNoThrow(try message.validate(), "Approval answers ignore lease epochs")
        message.binding?.lease_epoch = nil
        message.payload = .object(["approval_id": .string(id), "decision": .string("allow_once"), "acquire": .bool(true), "rule": .string("anything")])
        XCTAssertThrowsError(try message.validate())
        XCTAssertThrowsError(try AtemApprovalAnswer.validate(AtemApprovalAnswer(approvalID: id, decision: .deny, message: "hidden\u{1b}command").payload))
        XCTAssertFalse(AtemApprovalRequest.text("line\nsecond", minimum: 0, maximum: 512))
        XCTAssertFalse(AtemApprovalRequest.text("hidden\u{85}command", minimum: 0, maximum: 512))
        XCTAssertFalse(AtemApprovalRequest.text(String(repeating: "a", count: 513), minimum: 0, maximum: 512))
    }

    func testUnknownOutcomeCannotEnableAnotherAnswerOrReplay() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval()
        let requestID = try XCTUnwrap(f.client.answerApproval(request, decision: .allowOnce))
        for (index, state) in [AtemReceiptState.accepted, .executing, .outcome_unknown].enumerated() {
            var receipt = AtemSessionMessage(op: "receipt")
            receipt.request_id = requestID; receipt.target = f.target; receipt.kind = "approval"
            receipt.state = state; receipt.updated_at = UInt64(index + 1)
            try f.receive(receipt)
        }
        XCTAssertFalse(f.client.canAnswer(request))
        XCTAssertNil(f.client.answerApproval(request, decision: .deny))
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        let loaded = AtemSessionJournal(load: { f.disk.state })
        XCTAssertFalse(loaded.loadFailed)
        XCTAssertEqual(loaded.snapshot.requests.first?.receipt?.state, .outcome_unknown)
    }

    func testLocalInputAndExpiredApprovalGrantCannotRestoreControl() throws {
        for expired in [false, true] {
            let f = SessionFixture(); try f.ready()
            let request = try f.approval()
            XCTAssertNotNil(f.client.answerApproval(request, decision: .allowOnce))
            var grant = AtemSessionMessage(op: "lease_changed")
            grant.session_id = sessionID; grant.process_gen = processID; grant.lease_epoch = 1
            grant.reason = "granted"; grant.controller = AtemSessionController(controller_session: controllerID, lease_epoch: 1)
            if expired { f.time = 15 }
            else {
                var local = grant; local.controller = nil; local.reason = "local_input"
                try f.receive(local)
            }
            try f.receive(grant)
            XCTAssertFalse(f.client.controls(f.target))
            XCTAssertEqual(f.client.approvals[id], request)
        }
    }

    func testPendingProcessEndsAndAuthoritativeResolutionUpdatesTheInbox() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval()
        let inbox = ApprovalInbox(); inbox.onNew = { _ in }
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        try f.closeApproval(id, reason: "process_ended")
        inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        XCTAssertEqual(inbox.entries.first?.status, "The agent session ended.")
        XCTAssertFalse(f.client.canAnswer(request))
        XCTAssertEqual(inbox.pendingCount, 0)
    }

    func testApprovalCreationTimeRejectsNonIntegerAndUnsafeWireRepresentations() throws {
        let f = SessionFixture(); try f.ready()
        let request = try f.approval()
        var message = AtemSessionMessage(op: "approval_request")
        message.approval_id = request.approval_id; message.session_id = request.session_id; message.process_gen = request.process_gen
        message.tool = request.tool; message.summary = request.summary; message.created_at = request.created_at; message.always_rules = []
        let wire = String(decoding: try JSONEncoder().encode(AstationMessage.session(message)), as: UTF8.self)
        for number in ["1.0", "1e0", "-1", "9007199254740992"] {
            let malformed = wire.replacingOccurrences(of: "\"created_at\":1760500000000", with: "\"created_at\":\(number)")
            XCTAssertNotEqual(wire, malformed)
            XCTAssertThrowsError(try AstationMessage.decodePacket(Data(malformed.utf8)))
        }
    }
}

final class AtemApprovalAttendanceTests: XCTestCase {
    func testAttendanceNeedsVisibleFocusedCardAndRecentPhysicalInput() {
        for idle in [0.0, 30, 60] {
            XCTAssertTrue(ApprovalAttendance.eligible(appActive: true, keyWindow: true, visible: true, idleSeconds: idle))
        }
        for idle in [-1.0, 60.001, .infinity, .nan] {
            XCTAssertFalse(ApprovalAttendance.eligible(appActive: true, keyWindow: true, visible: true, idleSeconds: idle))
        }
        XCTAssertFalse(ApprovalAttendance.eligible(appActive: false, keyWindow: true, visible: true, idleSeconds: 0))
        XCTAssertFalse(ApprovalAttendance.eligible(appActive: true, keyWindow: false, visible: true, idleSeconds: 0))
        XCTAssertFalse(ApprovalAttendance.eligible(appActive: true, keyWindow: true, visible: false, idleSeconds: 0))
    }

    func testSeenUsesReadBindingAndCorrelatedAcknowledgmentWithoutChangingControl() throws {
        let f = SessionFixture(); try f.ready()
        let approval = try f.approval()
        XCTAssertTrue(f.client.markApprovalSeen(approval))
        let seen = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(seen.op, "approval_seen")
        XCTAssertEqual(seen.binding?.target, f.target)
        XCTAssertEqual(seen.approval_id, approval.approval_id)
        XCTAssertNil(seen.binding?.lease_epoch)
        XCTAssertNil(seen.acquire)
        XCTAssertFalse(f.client.markApprovalSeen(approval), "Only one report may be in flight")
        var ack = AtemSessionMessage(op: "seen"); ack.re = UUID().uuidString.lowercased()
        try f.receive(ack)
        XCTAssertFalse(f.client.markApprovalSeen(approval), "Uncorrelated ACK cannot suppress reporting")
        ack.re = seen.id; try f.receive(ack)
        XCTAssertTrue(f.client.markApprovalSeen(approval))
        XCTAssertEqual(f.sent.filter { $0.op == "approval_seen" }.count, 1)
        XCTAssertTrue(f.client.canAnswer(approval), "Seen is neither an answer nor a lease operation")
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertFalse(f.sent.contains { ["acquire", "renew", "submit"].contains($0.op) })
    }

    func testSeenAcknowledgmentCannotConsumeAnotherOperation() throws {
        let f = SessionFixture(); try f.ready()
        XCTAssertTrue(f.client.acquire(f.target))
        let acquire = try XCTUnwrap(f.sent.last)
        var ack = AtemSessionMessage(op: "seen"); ack.re = acquire.id
        try f.receive(ack)
        try f.lease(replyTo: acquire.id)
        XCTAssertTrue(f.client.controls(f.target))
    }

    func testSeenRetriesAfterTimeoutButNeverReportsClosedStaleOrUnauthorizedCards() throws {
        let f = SessionFixture(); try f.ready()
        let approval = try f.approval()
        XCTAssertTrue(f.client.markApprovalSeen(approval))
        f.time = 16; f.client.tick()
        XCTAssertTrue(f.client.markApprovalSeen(approval))
        try f.closeApproval(approval.approval_id)
        XCTAssertFalse(f.client.markApprovalSeen(approval))

        let stale = SessionFixture(); try stale.ready()
        let old = try stale.approval()
        try stale.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(process: UUID().uuidString.lowercased())])
        XCTAssertFalse(stale.client.markApprovalSeen(old))
        let viewer = SessionFixture(); try viewer.handshake(permissions: ["view"]); try viewer.snapshot()
        XCTAssertFalse(viewer.client.markApprovalSeen(try viewer.approval()))
        let noFeature = SessionFixture()
        try noFeature.handshake(features: AtemSessionWire.features.subtracting(["approval.seen"]).sorted()); try noFeature.snapshot()
        XCTAssertFalse(noFeature.client.markApprovalSeen(try noFeature.approval()))
    }

    func testReconnectNeedsFreshCatchupAndCanReportTheSameApprovalAgain() throws {
        let f = SessionFixture(); try f.ready()
        let approval = try f.approval()
        XCTAssertTrue(f.client.markApprovalSeen(approval))
        var ack = AtemSessionMessage(op: "seen"); ack.re = f.sent.last?.id; try f.receive(ack)
        f.source = nil
        XCTAssertFalse(f.client.markApprovalSeen(approval))
        f.client.tick()
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
            account: "account-a", device: "host-a", pairingSession: "pairing-1")
        f.client.connectionChanged()
        try f.handshake(attachment: UUID().uuidString.lowercased()); try f.snapshot()
        XCTAssertFalse(f.client.markApprovalSeen(approval))
        XCTAssertTrue(f.client.markApprovalSeen(try f.approval()))
        XCTAssertEqual(f.sent.filter { $0.op == "approval_seen" }.count, 2)
    }
}

final class AtemSessionWireTests: XCTestCase {
    private func fixture(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "session-" + name, withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testSharedDigestAndRawRejectionVectorsUseActualParser() throws {
        let file = try fixture("digest-vectors")
        for vector in try XCTUnwrap(file["vectors"] as? [[String: Any]]) {
            let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(vector["payload"]))
            let payload = try AtemSessionJSON.parse(data)
            XCTAssertEqual(try payload.canonical(), vector["canonical"] as? String, vector["name"] as? String ?? "")
            XCTAssertEqual(try payload.digest(), vector["sha256"] as? String)
        }
        for vector in try XCTUnwrap(file["must_reject"] as? [[String: Any]]) {
            let data: Data
            if let raw = vector["payload_json"] as? String { data = Data(raw.utf8) }
            else {
                let hex = try XCTUnwrap(vector["payload_hex"] as? String)
                data = Data(stride(from: 0, to: hex.count, by: 2).map {
                    let start = hex.index(hex.startIndex, offsetBy: $0)
                    return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
                })
            }
            XCTAssertThrowsError(try AtemSessionJSON.parse(data), vector["name"] as? String ?? "")
        }
    }

    func testCanonicalizationPreservesDistinctUnicodeKeySpellings() throws {
        let payload = try AtemSessionJSON.parse(Data(#"{"\u00e9":1,"e\u0301":2}"#.utf8))
        XCTAssertEqual(try payload.canonical(), "{\"e\u{301}\":2,\"\u{e9}\":1}")
        let packet = Data(#"{"type":"session","data":{"v":1,"op":"list","revision":9,"id":"11111111-1111-4111-8111-000000000001","payload":{"\u00e9":1,"e\u0301":2}}}"#.utf8)
        guard case .session(let decoded) = try AstationMessage.decodePacket(packet) else { return XCTFail("session") }
        XCTAssertEqual(try decoded.payload?.canonical(), try payload.canonical())
        XCTAssertThrowsError(try AtemSessionJSON.parse(Data(#"{"a":1,"\u0061":2}"#.utf8)))
    }

    func testDuplicateEnvelopeFieldsAndUnsafeKnownCountersAreRejectedBeforeRoundTrip() throws {
        for raw in [
            #"{"type":"session","data":{"v":1,"op":"list","id":"11111111-1111-4111-8111-000000000001","v":1}}"#,
            #"{"atem_id":"host-a","payload":{"type":"session","data":{"v":1e0,"op":"list","id":"11111111-1111-4111-8111-000000000001"}}}"#,
            #"{"type":"session","data":{"v":1,"op":"list","id":"11111111-1111-4111-8111-000000000001","seq":9007199254740992}}"#,
            #"{"payload":{"type":"session","data":{"v":1,"op":"list","id":"11111111-1111-4111-8111-000000000001"}},"payload":{}}"#
        ] { XCTAssertThrowsError(try AtemSessionJSON.validatePacket(Data(raw.utf8))) }
        let unknown = Data(#"{"type":"session","data":{"v":1,"op":"list","id":"11111111-1111-4111-8111-000000000001","future":{"fraction":1.5}}}"#.utf8)
        XCTAssertNoThrow(try AstationMessage.decodePacket(unknown), "Unknown fields remain ignorable")
    }

    func testDescriptorRequiresEveryFieldIncludingExplicitNullController() throws {
        let valid = try SessionFixture.descriptor()
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        var complete = raw
        complete["controller"] = NSNull()
        for key in complete.keys {
            var missing = complete
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: missing)), key)
        }
    }

    func testSessionAndNestedRelayPromptsAreRedacted() {
        for raw in [
            #"{"type":"session","data":{"op":"submit","payload":{"text":"private-prompt"}}}"#,
            #"{"payload":{"type":"session","data":{"op":"submit","payload":{"text":"private-prompt"}}}}"#,
            #"{"type":"session","data":{"payload":{"text":"private-truncated"#
        ] {
            let text = NetworkDebugLogger.sanitizedPayload(raw)
            XCTAssertFalse(text.contains("private"))
            XCTAssertTrue(text.contains("redacted"))
        }
    }

    func testBoundTerminalMutationsOmitLegacyLeaseAndKeepExactTarget() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let binding = try XCTUnwrap(f.client.binding(for: f.target, mutation: true))
        let stream = RemoteTerminalStream(terminalId: sessionID, generation: processID, streamId: "stream")
        let message = RemoteTerminalMessage.bound(.input(stream, leaseId: "", sequence: 0, bytes: "aGkN"), binding)
        let bytes = try JSONEncoder().encode(AstationMessage.terminal(message))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let data = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertNil(data["lease_id"])
        XCTAssertEqual((data["binding"] as? [String: Any])?["lease_epoch"] as? Int, 1)
        guard case .terminal(let decoded) = try AstationMessage.decodePacket(bytes) else { return XCTFail("terminal") }
        XCTAssertEqual(decoded, message)
        let wrong = RemoteTerminalStream(terminalId: "ses-bbbbbbbbbbbb", generation: processID, streamId: "stream")
        XCTAssertThrowsError(try JSONEncoder().encode(AstationMessage.terminal(.bound(.input(wrong, leaseId: "", sequence: 0, bytes: "YQ=="), binding))))
        XCTAssertThrowsError(try JSONEncoder().encode(AstationMessage.terminal(.bound(.input(stream, leaseId: "", sequence: AtemSessionWire.maximumCounter + 1, bytes: "YQ=="), binding))))
    }

    func testR62ErrorsKeepFamilyCodesAndAllowUncorrelatedSessionRefusals() throws {
        let raw = #"{"type":"session","data":{"v":1,"op":"error","id":"11111111-1111-4111-8111-000000000001","code":"unsupported_version"}}"#
        guard case .session(let refusal) = try AstationMessage.decodePacket(Data(raw.utf8)) else { return XCTFail("session") }
        XCTAssertNil(refusal.re)
        XCTAssertEqual(refusal.code, "unsupported_version")
        let f = SessionFixture()
        f.client.start()
        try f.receive(refusal)
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertTrue(f.client.status.contains("Upgrade Atem"))

        let terminal = #"{"type":"terminal","data":{"v":1,"op":"error","terminal_id":"ses-aaaaaaaaaaaa","stream_id":"old-stream","code":"stale_lease","message":"Control lease is stale"}}"#
        guard case .terminal(.error(let id, let stream, let code, let message)) = try AstationMessage.decodePacket(Data(terminal.utf8)) else { return XCTFail("terminal error") }
        XCTAssertEqual(id, sessionID); XCTAssertEqual(stream, "old-stream")
        XCTAssertEqual(code, "stale_lease"); XCTAssertEqual(message, "Control lease is stale")
        let chat = #"{"type":"agentChat","data":{"v":1,"op":"error","conversationId":"conv-1","agentId":"ses-aaaaaaaaaaaa","requestId":"44444444-4444-4444-8444-000000000001","code":"outcome_unknown","text":"Write interrupted"}}"#
        guard case .agentChat(let event) = try AstationMessage.decodePacket(Data(chat.utf8)) else { return XCTFail("chat error") }
        XCTAssertEqual(event.code, "outcome_unknown")
        XCTAssertEqual(event.requestId, "44444444-4444-4444-8444-000000000001")
        XCTAssertEqual(event.text, "Write interrupted")
        for packet in [terminal] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(packet.utf8)) as? [String: Any])
            var data = try XCTUnwrap(object["data"] as? [String: Any]); data.removeValue(forKey: "code"); object["data"] = data
            XCTAssertThrowsError(try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: object)))
        }
        let notice = AgentChatWire(op: "error", conversationId: "conv-1", agentId: sessionID, text: "the conversation was switched; reopen the chat")
        XCTAssertNoThrow(try AstationMessage.decodePacket(JSONEncoder().encode(AstationMessage.agentChat(notice))))
    }

}

final class AtemSessionClientTests: XCTestCase {
    func testAPhoneFollowsTheDiscussedChatWhileAnotherIsOpen() throws {
        let f = SessionFixture(), other = ("ses-bbbbbbbbbbbb", "99999999-9999-4999-8999-999999999999")
        f.observeAllChats = false
        func agents(_ sequence: UInt64) throws {
            try f.snapshot(sequence: sequence, descriptors: [SessionFixture.descriptor(), SessionFixture.descriptor(session: other.0, process: other.1)])
        }
        try f.handshake(); try agents(1)
        let otherTarget = AtemSessionTarget(account_id: f.target.account_id, atem_device_id: f.target.atem_device_id,
            host_trust_gen: f.target.host_trust_gen, session_id: other.0, process_gen: other.1)
        func closed() -> [String] { f.chats.filter { $0.op == "close" }.map(\.agentId) }
        XCTAssertNotNil(f.client.readChat(f.target))
        f.client.isDiscussed = { $0 == f.target }
        XCTAssertNotNil(f.client.readChat(otherTarget))
        XCTAssertNotNil(f.client.chatSnapshot(f.target))
        XCTAssertEqual(closed(), [])
        try agents(2)
        XCTAssertNotNil(f.client.chatSnapshot(f.target))
        // Back in its own chat, and out of every chat.
        XCTAssertNotNil(f.client.readChat(f.target))
        XCTAssertEqual(closed(), [other.0])
        XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 2, "it was never opened again")
        f.client.leaveChat(f.target)
        XCTAssertNotNil(f.client.chatSnapshot(f.target))
        f.client.isDiscussed = { _ in false }
        f.client.syncChats()
        XCTAssertNil(f.client.chatSnapshot(f.target))
        XCTAssertEqual(closed(), [other.0, sessionID])
        // Without one, only the open chat is followed.
        XCTAssertNotNil(f.client.readChat(f.target))
        XCTAssertNotNil(f.client.readChat(otherTarget))
        XCTAssertNil(f.client.chatSnapshot(f.target))
    }

    func testTheDiscussedChatIsReadAgainAfterALostConnection() throws {
        let f = SessionFixture()
        f.observeAllChats = false
        f.client.isDiscussed = { $0 == f.target }
        try f.ready()
        XCTAssertNotNil(f.client.chatSnapshot(f.target), "no chat is open")
        XCTAssertEqual(f.chats.map(\.op), ["open"])
    }

    @MainActor func testServiceHostApprovalDistinguishesReconnectFromMissingFeatures() throws {
        func validate(_ clients: [AtemSessionClient], trust: UInt64 = 1) throws {
            try AstationHubManager.requireServiceHost("host-a", account: "account-a", trust: trust,
                features: ["host.work"], clients: clients)
        }
        func needsSession(_ clients: [AtemSessionClient], trust: UInt64 = 1) {
            XCTAssertThrowsError(try validate(clients, trust: trust)) { error in
                guard case StationIntegrationError.hostSessionRequired("host-a") = error else {
                    return XCTFail("Expected the host to need a live control session, got \(error)")
                }
            }
        }
        let current = SessionFixture(), older = SessionFixture()
        needsSession([])
        try current.handshake(features: ["host.work"])
        needsSession([current.client])
        try current.snapshot()
        needsSession([current.client], trust: 2)
        try older.handshake(features: [])
        try older.snapshot()
        XCTAssertThrowsError(try validate([older.client])) { error in
            guard case StationIntegrationError.hostUpgradeRequired = error else {
                return XCTFail("Expected missing host features, got \(error)")
            }
        }
        try validate([older.client, current.client])
        current.source = nil
        needsSession([current.client])
    }

    func testHostWorkFeaturesAreAvailableOnlyWhenAdvertisedByTheAuthenticatedWelcome() throws {
        let f = SessionFixture()
        let supported = ["host.launch", "host.work", "host.messages", "host.attachments", "host.task_hints"]
        try f.handshake(features: supported + ["host.alerts", "future.feature"])
        XCTAssertEqual(f.client.features, Set(supported))
        let old = SessionFixture()
        try old.handshake(features: [])
        XCTAssertTrue(old.client.features.isEmpty)
    }
    func testOwnerConfirmationDoesNotConsumeTheNetworkTimeout() throws {
        let f = SessionFixture()
        f.client.start()
        let context = try XCTUnwrap(f.source)
        f.client.channelAuthorizationStarted(context: context)
        f.time = 120; f.client.tick()
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertTrue(f.closes.isEmpty)
        XCTAssertTrue(f.sent.isEmpty)
        f.client.channelHandshakeStarted(context: context)
        f.time = 144; f.client.tick()
        XCTAssertEqual(f.client.phase, .connecting)
        try f.ready()
        XCTAssertEqual(f.client.phase, .ready)
        XCTAssertNotNil(f.client.target(sessionId: sessionID, process: processID))
    }

    func testBackgroundSessionWaitsForForegroundThenStartsWithoutTransportRetry() throws {
        let f = SessionFixture()
        f.client.start()
        let context = try XCTUnwrap(f.source)
        f.client.channelAuthorizationStarted(context: context, waitingForForeground: true)
        f.time = 3_600; f.client.tick()
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertFalse(f.client.connectionStatus.canReconnect)
        XCTAssertTrue(f.client.status.contains("automatically"))
        XCTAssertEqual(f.opens, [context])
        XCTAssertTrue(f.closes.isEmpty)
        XCTAssertTrue(f.sent.isEmpty)
        f.client.channelAuthorizationStarted(context: context)
        XCTAssertTrue(f.client.status.contains("Touch ID"))
        f.client.channelHandshakeStarted(context: context)
        try f.ready()
        XCTAssertEqual(f.client.phase, .ready)
        XCTAssertEqual(f.opens, [context])
        XCTAssertTrue(f.closes.isEmpty)
    }

    func testNetworkTimeoutStillAppliesAfterDelayedOwnerConfirmation() throws {
        let f = SessionFixture()
        f.client.start()
        let context = try XCTUnwrap(f.source)
        f.client.channelAuthorizationStarted(context: context)
        f.time = 120; f.client.tick()
        f.client.channelHandshakeStarted(context: context)
        f.time = 145; f.client.tick()
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertEqual(f.closes, [context])
        f.client.channelHandshakeStarted(context: context)
        XCTAssertEqual(f.client.phase, .failed, "Delayed callbacks cannot revive a failed channel")
    }

    func testDisconnectedOwnerConfirmationCannotPauseTheNextConnectionsTimeout() throws {
        let f = SessionFixture()
        f.client.start()
        let old = try XCTUnwrap(f.source)
        f.client.channelAuthorizationStarted(context: old)
        f.source = nil; f.client.connectionChanged()
        f.client.channelHandshakeStarted(context: old)
        XCTAssertEqual(f.client.phase, .offline)
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
            account: old.account, device: old.device, pairingSession: old.pairingSession)
        f.client.connectionChanged()
        f.client.channelAuthorizationStarted(context: old)
        f.client.channelHandshakeStarted(context: old)
        f.time = 25; f.client.tick()
        XCTAssertEqual(f.client.phase, .failed, "Stale authorization cannot delay the replacement's timeout")
    }

    func testOpeningR9NeverEmitsPlaintextAndRepeatedVerificationDoesNotCancelSigning() throws {
        let f = SessionFixture()
        f.client.start()
        XCTAssertEqual(f.opens.count, 1)
        XCTAssertTrue(f.sent.isEmpty)
        let context = try XCTUnwrap(f.source)
        f.client.verificationDidComplete(context: context)
        f.client.verificationDidComplete(context: context)
        XCTAssertEqual(f.opens.count, 2)
        XCTAssertEqual(f.closes.count, 1)
        XCTAssertTrue(f.sent.isEmpty)
        f.time = 25
        f.client.tick()
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertEqual(f.opens.count, 2, "A timeout cannot negotiate or retry an older protocol")
        XCTAssertFalse(f.client.unsupportedVersion, "Silence is not an authenticated version refusal")
        XCTAssertTrue(f.sent.isEmpty)
        XCTAssertEqual(f.closes.count, 2)
    }

    func testPlaintextWelcomeCannotEstablishAnR9PresentationSession() throws {
        let f = SessionFixture()
        f.client.start()
        var welcome = AtemSessionMessage(op: "welcome")
        welcome.revision = 9; welcome.features = AtemSessionWire.features.sorted()
        welcome.account_id = "account-a"; welcome.atem_device_id = "host-a"
        welcome.host_trust_gen = 1; welcome.runtime_gen = runtimeID
        welcome.controller_session = controllerID; welcome.attachment_gen = attachmentID
        welcome.client_kind = "native"; welcome.permissions = ["view", "control"]
        welcome.authorization_ms_left = 60_000; welcome.server_time = 1_760_500_000_000
        f.client.receive(welcome, from: f.route)
        XCTAssertNil(f.client.welcome)
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertTrue(f.sent.isEmpty)
    }

    func testR9ChannelReplacementOnSameTransportFencesAuthorityAndQueriesDurableReceipt() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run the tests",
            requestID: "44444444-4444-4444-8444-444444444444"))
        try f.receipt(request, state: .accepted)
        try f.receipt(request, state: .executing, time: 101)
        f.client.renew(f.target)
        let oldRenewal = try XCTUnwrap(f.sent.last)
        let source = try XCTUnwrap(f.source)
        let oldClient = f.client
        f.source = nil; oldClient.connectionChanged()
        XCTAssertFalse(oldClient.controls(f.target))
        f.source = source
        f.time = 2
        // A recreated client has lost attachment state but retains the protected
        // journal. A new r9 channel gets a fresh attachment on the authenticated link.
        f.client = f.makeClient()
        f.client.start()
        XCTAssertEqual(f.opens.count, 2)
        XCTAssertFalse(f.sent.contains { $0.op == "hello" })
        let replacement = "77777777-7777-4777-8777-777777777777"
        try f.handshake(attachment: replacement, controller: "99999999-9999-4999-8999-999999999999", remaining: 58_000)
        let query = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" }))
        XCTAssertEqual(query.request_ids, [request])
        XCTAssertEqual(query.binding?.attachment_gen, replacement)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNil(f.client.submit(f.target, kind: "interrupt"))
        XCTAssertNil(f.client.sequence)
        XCTAssertTrue(f.client.registry.isEmpty)
        try f.snapshot()
        var stale = AtemSessionMessage(op: "error")
        stale.re = oldRenewal.id; stale.code = "stale_target"
        try f.receive(stale)
        try f.lease(replyTo: oldRenewal.id, epoch: 1)
        XCTAssertFalse(f.client.controls(f.target), "Neither an old refusal nor a delayed old grant restores authority")
        var result = AtemSessionMessage(op: "receipts")
        result.re = query.id
        result.receipts = [AtemSessionReceipt(request_id: request, target: f.target, kind: "prompt", state: .completed, detail: nil, updated_at: 102)]
        try f.receive(result)
        XCTAssertEqual(f.disk.state.requests.first?.receipt?.state, .completed)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        f.client.acquire(f.target, takeover: false)
        let acquire = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(acquire.binding?.attachment_gen, replacement)
        XCTAssertNil(acquire.binding?.lease_epoch)
        var lease = AtemSessionMessage(op: "lease")
        lease.re = acquire.id; lease.binding = AtemSessionBinding(target: f.target, attachment_gen: replacement, lease_epoch: 3)
        lease.ms_left = 15_000
        try f.receive(lease)
        XCTAssertTrue(f.client.controls(f.target))
        XCTAssertEqual(f.client.binding(for: f.target, mutation: true)?.lease_epoch, 3)
        XCTAssertTrue(f.reconnects.isEmpty)
        XCTAssertEqual(f.source, source, "The replacement r9 channel uses the same authenticated transport")
        f.time = 60; f.client.tick()
        XCTAssertEqual(f.client.phase, .failed, "Replacement preserves the host's original authorization deadline")
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testCommittedMembershipReopensExistingChannelAndQueriesReceiptsWithoutRestoringControl() throws {
        let f = SessionFixture(); try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run once"))
        let context = try XCTUnwrap(f.source)
        // Reopening a window keeps this context and therefore keeps the old channel.
        f.client.connectionChanged()
        XCTAssertEqual(f.opens.count, 1)
        f.client.channelMembershipRefreshed(context: context)
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertEqual(f.closes, [context])
        XCTAssertEqual(f.opens, [context, context])
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNil(f.client.welcome)
        XCTAssertTrue(f.client.registry.isEmpty)
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "must wait"))
        try f.handshake(attachment: "77777777-7777-4777-8777-777777777777")
        try f.snapshot()
        XCTAssertEqual(f.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        XCTAssertEqual(f.sent.filter { $0.op == "acquire" }.count, 1)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertTrue(f.reconnects.isEmpty, "Only the encrypted channel is replaced")
    }

    func testMembershipRefreshFromAnOldContextCannotReplaceTheCurrentChannel() throws {
        let f = SessionFixture(); try f.ready()
        let old = try XCTUnwrap(f.source)
        f.source = AtemSessionContext(route: old.route, account: old.account, device: old.device,
            pairingSession: old.pairingSession, transportGeneration: "replacement-socket")
        f.client.connectionChanged()
        let opens = f.opens, closes = f.closes
        f.client.channelMembershipRefreshed(context: old)
        XCTAssertEqual(f.opens, opens)
        XCTAssertEqual(f.closes, closes)
    }

    func testLateLeaseReplyCannotRestoreControlAfterMembershipRefresh() throws {
        let f = SessionFixture(); try f.ready()
        f.client.acquire(f.target)
        let request = try XCTUnwrap(f.sent.last(where: { $0.op == "acquire" })).id
        f.client.channelMembershipRefreshed(context: try XCTUnwrap(f.source))
        try f.handshake(attachment: "77777777-7777-4777-8777-777777777777")
        try f.snapshot()
        try f.lease(replyTo: request)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertEqual(f.client.welcome?.attachment_gen, "77777777-7777-4777-8777-777777777777")
    }

    func testRetryFailedChannelOnlyReopensTheCurrentHostChannel() throws {
        let f = SessionFixture()
        try f.ready()
        let opens = f.opens
        f.client.retryFailedChannel()
        XCTAssertEqual(f.opens, opens)
        f.client.channelFailed("Connection timed out.")
        f.client.retryFailedChannel()
        XCTAssertEqual(f.opens, opens + [try XCTUnwrap(f.source)])
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertTrue(f.reconnects.isEmpty)
        f.client.retryFailedChannel()
        XCTAssertEqual(f.opens.count, opens.count + 1)
        f.client.channelFailed("Unsupported version.", kind: .unsupported)
        f.client.retryFailedChannel()
        XCTAssertEqual(f.opens.count, opens.count + 1)
    }

    /// What the first `count` tries of a busy host do: each is refused, and tried again 1 to 3 seconds later.
    private func refuse(_ f: SessionFixture, _ count: Int) {
        for _ in 0..<count {
            let opens = f.opens.count, refusedAt = f.time
            f.client.channelFailed("The encrypted r9 channel closed.", kind: .busy)
            XCTAssertEqual(f.client.phase, .connecting)
            f.time = refusedAt + 0.99; f.client.tick()
            XCTAssertEqual(f.opens.count, opens)
            f.time = refusedAt + 3; f.client.tick(); f.client.tick()
            XCTAssertEqual(f.opens.count, opens + 1)
            XCTAssertTrue(f.client.retriesBusyHost)
        }
    }

    func testABusyHostIsTriedAgainAndAWelcomeStartsTheCountAnew() throws {
        let f = SessionFixture()
        f.client.start()
        XCTAssertFalse(f.client.retriesBusyHost)
        let status = f.client.status
        refuse(f, 1)
        XCTAssertEqual(f.client.status, status)
        try f.ready()
        XCTAssertEqual(f.client.phase, .ready)

        let opens = f.opens.count
        f.client.channelFailed("The encrypted r9 channel closed.", kind: .busy)
        XCTAssertEqual(f.client.phase, .failed, "only in place of a welcome")
        f.time += 10; f.client.tick()
        XCTAssertEqual(f.opens.count, opens)
        f.client.retryFailedChannel()
        XCTAssertFalse(f.client.retriesBusyHost)
        refuse(f, RemoteHostBusy.limit - 1)
        f.time += 24.9; f.client.tick()
        XCTAssertEqual(f.client.phase, .connecting, "the last try has its own time to answer")
        f.time += 0.1; f.client.tick()
        XCTAssertEqual(f.client.phase, .failed)
    }

    func testFiveBusyAnswersInARowAreAFailure() throws {
        let f = SessionFixture()
        f.client.start()
        refuse(f, 4)
        f.client.channelFailed("The encrypted r9 channel closed.", kind: .busy)
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertEqual(f.client.status, "The encrypted r9 channel closed.")
        XCTAssertTrue(f.client.connectionStatus.canReconnect)
        f.time += 10; f.client.tick()
        XCTAssertEqual(f.opens.count, 5)
    }

    func testSigningOutOrAnotherHostEndsTheWaitForABusyOne() throws {
        let f = SessionFixture()
        f.client.start()
        let first = try XCTUnwrap(f.source)
        f.client.channelFailed("The encrypted r9 channel closed.", kind: .busy)
        f.source = nil
        f.time = 10; f.client.tick()
        XCTAssertEqual(f.client.phase, .offline)
        XCTAssertEqual(f.opens, [first])

        f.source = first; f.client.tick()
        f.client.channelFailed("The encrypted r9 channel closed.", kind: .busy)
        let other = AtemSessionContext(route: RemoteTerminalConnection(clientId: "other", connectionId: "socket-2"), account: "account-a",
            device: "host-b", pairingSession: "pairing-2")
        f.source = other
        f.time = 20; f.client.tick(); f.client.tick()
        XCTAssertEqual(f.opens, [first, first, other])
        XCTAssertFalse(f.client.retriesBusyHost)
    }

    func testAFailedConfirmationLeavesTheSessionClientAvailableAndAnyOtherFailureDoesNot() throws {
        let f = SessionFixture()
        try f.ready()
        f.client.channelFailed("Touch ID or password confirmation was not completed.", kind: .confirmation)
        XCTAssertTrue(f.client.connectionStatus.confirmationIncomplete)
        f.client.retryFailedChannel()
        XCTAssertFalse(f.client.connectionStatus.confirmationIncomplete, "A new attempt is no longer failed")
        f.client.channelFailed("The encrypted r9 channel closed.")
        XCTAssertFalse(f.client.connectionStatus.confirmationIncomplete)
    }

    func testVerificationAfterAWelcomeNeverReplacesTheAttachmentOrAcquiresControl() throws {
        let f = SessionFixture(); try f.ready(); try f.takeControl()
        let originalCount = f.sent.count
        f.client.verificationDidComplete(context: try XCTUnwrap(f.source))
        XCTAssertEqual(f.sent.count, originalCount)
        XCTAssertTrue(f.client.controls(f.target))
        var refusal = AtemSessionMessage(op: "error"); refusal.code = "unauthorized"
        try f.receive(refusal)
        f.client.verificationDidComplete(context: try XCTUnwrap(f.source))
        XCTAssertEqual(f.sent.count, originalCount)
        XCTAssertEqual(f.client.phase, .reconnecting)
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testContextRestorationOnSameSocketReconnectsWithoutReplayingRequestsOrControl() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run once"))
        let original = try XCTUnwrap(f.source)
        f.source = nil; f.client.connectionChanged()
        XCTAssertFalse(f.client.controls(f.target))
        f.source = original; f.client.connectionChanged()
        XCTAssertEqual(f.client.phase, .connecting)
        XCTAssertTrue(f.reconnects.isEmpty)
        XCTAssertEqual(f.opens.count, 2)
        XCTAssertNil(f.client.welcome)
        f.source = AtemSessionContext(route: original.route, account: original.account, device: original.device,
            pairingSession: original.pairingSession, transportGeneration: "socket-2")
        f.client.connectionChanged()
        try f.handshake(attachment: "99999999-9999-4999-8999-999999999999"); try f.snapshot()
        XCTAssertEqual(f.opens.count, 3)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        XCTAssertEqual(f.sent.filter { $0.op == "acquire" }.count, 1)
        XCTAssertEqual(f.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testPostWelcomeUnauthorizedReplyReconnectsAndDropsControl() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        f.client.refresh()
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = try XCTUnwrap(f.sent.last?.id); refusal.code = "unauthorized"
        try f.receive(refusal)
        XCTAssertEqual(f.client.phase, .reconnecting)
        XCTAssertEqual(f.reconnects.count, 1)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertTrue(f.client.registry.isEmpty)
        XCTAssertFalse(f.sent.contains { $0.op == "hello" })
        try f.receive(refusal)
        XCTAssertEqual(f.reconnects.count, 1)
    }

    func testViewOnlyAndTerminalOnlyCapabilitiesDoNotOfferUnsupportedSubmissions() throws {
        let viewer = SessionFixture()
        try viewer.handshake(permissions: ["view"]); try viewer.snapshot()
        viewer.client.acquire(viewer.target)
        XCTAssertFalse(viewer.sent.contains { $0.op == "acquire" })
        XCTAssertNil(viewer.client.submit(viewer.target, kind: "prompt", text: "never send"))
        let terminal = SessionFixture()
        try terminal.ready(); try terminal.takeControl()
        var descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SessionFixture.descriptor())) as? [String: Any])
        descriptor["capabilities"] = ["terminal-v1"]
        descriptor["controller"] = ["controller_session": controllerID, "lease_epoch": 1]
        let codex = try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: descriptor))
        try terminal.snapshot(sequence: 2, descriptors: [codex])
        XCTAssertNil(terminal.client.submit(terminal.target, kind: "prompt", text: "use terminal"))
        XCTAssertTrue(terminal.client.controls(terminal.target))
        XCTAssertFalse(terminal.sent.contains { $0.op == "submit" })
        XCTAssertTrue(terminal.client.status.contains("terminal input only"))
    }

    func testATaskNeedsControlHostWorkAndTheAgentRunningButNoLease() throws {
        let f = SessionFixture()
        XCTAssertFalse(f.client.canSendTask(f.target))
        try f.handshake(features: ["host.work"]); try f.snapshot()
        XCTAssertTrue(f.client.canSendTask(f.target))
        XCTAssertFalse(f.client.controls(f.target))
        let earlier = AtemSessionTarget(account_id: "account-a", atem_device_id: "host-a", host_trust_gen: 1,
            session_id: sessionID, process_gen: "99999999-9999-4999-8999-999999999999")
        XCTAssertFalse(f.client.canSendTask(earlier), "an earlier process of the agent")
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(state: "exited")])
        XCTAssertFalse(f.client.canSendTask(f.target))

        let viewer = SessionFixture()
        try viewer.handshake(permissions: ["view"], features: ["host.work"]); try viewer.snapshot()
        XCTAssertFalse(viewer.client.canSendTask(viewer.target))
        let noWork = SessionFixture()
        try noWork.handshake(features: []); try noWork.snapshot()
        XCTAssertFalse(noWork.client.canSendTask(noWork.target))
    }

    func testAdmissionRefusalsFenceControlWithoutReplay() throws {
        for code in ["forbidden", "session_closed", "stale_lease", "stale_target", "unknown_session"] {
            let f = SessionFixture()
            try f.ready(); try f.takeControl(epoch: 1025)
            let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "one prompt"))
            var error = AtemSessionMessage(op: "error")
            error.re = try XCTUnwrap(f.sent.last(where: { $0.op == "submit" })).id
            error.code = code
            try f.receive(error)
            XCTAssertFalse(f.client.controls(f.target), code)
            XCTAssertNil(f.client.submit(f.target, kind: "stop"), code)
            XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1, code)
            XCTAssertEqual(f.disk.state.requests.first?.requestId, request)
        }
    }

    func testBusySubmitQueriesOriginalReceiptWithoutAssumingNoEffectOrResending() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "one prompt"))
        var error = AtemSessionMessage(op: "error")
        error.re = try XCTUnwrap(f.sent.last(where: { $0.op == "submit" })).id; error.code = "busy"
        try f.receive(error)
        f.time = 5; f.client.tick()
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        XCTAssertEqual(f.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        XCTAssertNil(f.disk.state.requests.first?.receipt)
        try f.receipt(request, state: .accepted)
        XCTAssertEqual(f.disk.state.requests.first?.receipt?.state, .accepted)
    }

    func testFreshWelcomeClearsSequenceAndTombstonesButKeepsRuntimeFloor() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        try f.snapshot(sequence: 100, descriptors: [SessionFixture.descriptor(state: "removed")])
        XCTAssertTrue(f.client.registry.isEmpty)
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "new-socket"),
            account: "account-a", device: "host-a", pairingSession: "pairing-1")
        f.client.connectionChanged()
        try f.handshake(attachment: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        XCTAssertTrue(f.client.registry.isEmpty)
        XCTAssertEqual(f.client.runtimeEpoch, 7)
        XCTAssertNil(f.client.sequence)
        try f.snapshot(sequence: 1)
        XCTAssertNotNil(f.client.registry[sessionID])
        XCTAssertEqual(f.client.sequence, 1)
        XCTAssertFalse(f.client.controls(f.target))
        try f.snapshot(epoch: 6, sequence: 999)
        XCTAssertEqual(f.client.sequence, 1)
    }

    func testRevocationBeforeGrantCannotRestoreControlAndExplicitAcquireCanRecover() throws {
        let f = SessionFixture()
        try f.ready()
        f.client.acquire(f.target)
        let acquire = try XCTUnwrap(f.sent.last)
        var revoked = AtemSessionMessage(op: "lease_changed")
        revoked.session_id = sessionID; revoked.process_gen = processID
        revoked.lease_epoch = 2; revoked.reason = "local_input"
        try f.receive(revoked)
        try f.lease(replyTo: acquire.id, epoch: 2)
        XCTAssertFalse(f.client.controls(f.target))
        f.client.acquire(f.target)
        try f.lease(replyTo: XCTUnwrap(f.sent.last).id, epoch: 3)
        XCTAssertTrue(f.client.controls(f.target))
    }

    func testRenewalCannotChangeEpochOrRestoreControlAtExactDeadline() throws {
        for (time, epoch) in [(6.0, UInt64(2)), (15.0, UInt64(1))] {
            let f = SessionFixture()
            try f.ready(); try f.takeControl()
            f.time = 5; f.client.tick()
            let renewal = try XCTUnwrap(f.sent.last(where: { $0.op == "renew" }))
            f.time = time
            try f.lease(replyTo: renewal.id, epoch: epoch)
            XCTAssertEqual(f.client.controlDeadline(for: f.target), time == 15 ? nil : 15)
            if time == 15 { XCTAssertFalse(f.client.controls(f.target)) }
        }
    }

    func testMismatchedReceiptReplyDoesNotConsumeControlRequest() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "inspect logs"))
        f.time = 5; f.client.tick()
        let renewal = try XCTUnwrap(f.sent.last(where: { $0.op == "renew" }))
        var unrelated = AtemSessionMessage(op: "receipt")
        unrelated.re = renewal.id; unrelated.request_id = request; unrelated.target = f.target
        unrelated.kind = "prompt"; unrelated.state = .accepted; unrelated.updated_at = 100
        try f.receive(unrelated)
        XCTAssertNil(f.client.latestReceipt)
        try f.lease(replyTo: renewal.id)
        XCTAssertEqual(f.client.controlDeadline(for: f.target), 20)
    }

    func testFreshAttachmentNeverRestoresControlOrReplaysPrompt() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "inspect logs"))
        try f.receipt(request, state: .accepted)
        let oldRoute = f.route
        f.source = nil; f.client.connectionChanged()
        XCTAssertFalse(f.client.controls(f.target))
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"), account: "account-a", device: "host-a", pairingSession: "pairing-1")
        f.client.connectionChanged()
        try f.handshake(attachment: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        try f.snapshot()
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        XCTAssertEqual(f.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        var late = AtemSessionMessage(op: "lease")
        late.re = f.sent.first(where: { $0.op == "acquire" })!.id
        late.binding = AtemSessionBinding(target: f.target, attachment_gen: attachmentID, lease_epoch: 1)
        late.ms_left = 15_000
        try f.receive(late, route: oldRoute)
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testRevocationOrPairingChangeImmediatelyFencesInputBeforeTimer() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        f.source = AtemSessionContext(route: f.route, account: "account-a", device: "host-a", pairingSession: "pairing-2")
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "must not send"))
        f.source = nil
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testPersistenceFailurePreventsAnySubmit() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        f.disk.fail = true
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "never written"))
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
    }

    func testRecoveryMetadataContainsNoPromptAndSurvivesClientRestart() throws {
        let disk = SessionDisk()
        let f = SessionFixture(disk: disk)
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "secret prompt contents"))
        let raw = String(decoding: try JSONEncoder().encode(disk.state), as: UTF8.self)
        XCTAssertFalse(raw.contains("secret prompt contents"))
        XCTAssertFalse(raw.contains("payload"))
        let recovered = SessionFixture(disk: disk)
        try recovered.ready()
        XCTAssertEqual(recovered.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        XCTAssertFalse(recovered.sent.contains { $0.op == "submit" })
    }

    func testTerminalReceiptIsImmutableAcrossDuplicatesAndLateCompletion() throws {
        for final in [AtemReceiptState.rejected, .outcome_unknown] {
            let f = SessionFixture()
            try f.ready(); try f.takeControl()
            let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run tests"))
            try f.receipt(request, state: .accepted, time: 1)
            try f.receipt(request, state: .executing, time: 2)
            try f.receipt(request, state: final, time: 3)
            try f.receipt(request, state: final, time: 3)
            XCTAssertEqual(f.client.latestReceipt?.state, final)
            try f.receipt(request, state: .completed, time: 4)
            XCTAssertEqual(f.client.phase, .failed)
            XCTAssertEqual(f.disk.state.requests.first?.receipt?.state, final)
        }
    }

    func testTrustGenerationCannotRollbackAndNewTrustDoesNotQueryOldReceipts() throws {
        let disk = SessionDisk()
        let f = SessionFixture(disk: disk)
        try f.ready(); try f.takeControl()
        _ = f.client.submit(f.target, kind: "prompt", text: "old trust")
        let next = SessionFixture(disk: disk)
        try next.handshake(trust: 2)
        XCTAssertFalse(next.sent.contains { $0.op == "receipt_query" })
        let stale = SessionFixture(disk: disk)
        try stale.handshake(trust: 1)
        XCTAssertEqual(stale.client.phase, .failed)
    }

    func testWelcomeReportsTrustRollbackWithoutReplacingTheSavedRuntimeFloor() throws {
        let disk = SessionDisk()
        let original = SessionFixture(disk: disk)
        try original.handshake(trust: 5)
        try original.snapshot(epoch: 10)
        let saved = disk.state

        let stale = SessionFixture(disk: disk)
        try stale.handshake(trust: 3)
        XCTAssertEqual(stale.client.phase, .failed)
        XCTAssertTrue(stale.client.status.contains("older trust generation (3; previously accepted 5)"))
        XCTAssertEqual(disk.state, saved)
        XCTAssertFalse(stale.client.journal.loadFailed, "A rejected rollback is not a storage fault")
        XCTAssertFalse(stale.sent.contains { ["list", "receipt_query", "acquire", "submit"].contains($0.op) })

        let newer = SessionFixture(disk: disk)
        try newer.handshake(trust: 6)
        try newer.snapshot(epoch: 1)
        XCTAssertTrue(newer.client.hasRegistrySnapshot)
        XCTAssertEqual(disk.state.hosts.first?.trust, 6)
        XCTAssertEqual(disk.state.hosts.first?.runtimeEpoch, 1)
    }

    func testWelcomeDiagnosticsNameTheFailedCheckWithoutExposingPayloads() throws {
        let cases: [(String, (inout AtemSessionMessage) -> Void)] = [
            ("account_id", { $0.account_id = "private-other-account" }),
            ("atem_device_id", { $0.atem_device_id = "private-other-device" }),
            ("client_kind", { $0.client_kind = "browser" }),
            ("permissions", { $0.permissions = ["control"] }),
            ("authorization_ms_left", { $0.authorization_ms_left = 0 }),
            ("authorization_ms_left", { $0.authorization_ms_left = 86_400_001 }),
            ("host_error", { $0.host_error = "private-host-error" }),
        ]
        for (field, mutate) in cases {
            let f = SessionFixture()
            try f.handshake(mutate: mutate)
            XCTAssertEqual(f.client.phase, .failed, field)
            XCTAssertTrue(f.client.status.contains("(\(field))"), f.client.status)
            XCTAssertFalse(f.client.status.contains("private-"))
            XCTAssertTrue(f.disk.state.hosts.isEmpty)
            XCTAssertFalse(f.sent.contains { $0.op == "list" })
        }
    }

    func testWelcomeJournalFailureIsDistinctFromTrustRollbackAndKeepsTheFence() throws {
        let disk = SessionDisk()
        disk.state.hosts = [AtemSessionHostFence(account: "account-a", device: "host-a", trust: 5,
            runtimeEpoch: 10, runtimeGeneration: runtimeID)]
        let f = SessionFixture(disk: disk)
        let saved = disk.state
        disk.fail = true
        try f.handshake(trust: 6)
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertEqual(f.client.status, "Could not save the session's verification state. Check this Mac's local storage before reconnecting.")
        XCTAssertTrue(f.client.journal.loadFailed)
        XCTAssertFalse(f.client.connectionStatus.canReconnect)
        XCTAssertEqual(disk.state, saved)
        XCTAssertFalse(f.sent.contains { $0.op == "list" })
    }

    func testLocalTakeoverFencesOutstandingRenewalAndQueuedControlReply() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        f.time = 5; f.client.tick()
        let renew = try XCTUnwrap(f.sent.last(where: { $0.op == "renew" }))
        var changed = AtemSessionMessage(op: "lease_changed")
        changed.session_id = sessionID; changed.process_gen = processID
        changed.lease_epoch = 2; changed.reason = "local_input"
        try f.receive(changed)
        try f.lease(replyTo: renew.id)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNil(f.client.submit(f.target, kind: "stop"))
    }

    func testRuntimeRestartRequiresFreshWelcomeAndNeverRestoresLease() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        try f.snapshot(sequence: 100)
        let newRuntime = "99999999-9999-4999-8999-999999999999"
        try f.snapshot(epoch: 8, runtime: newRuntime)
        XCTAssertEqual(f.client.phase, .failed)
        XCTAssertFalse(f.client.controls(f.target))
        let helloCount = f.sent.filter { $0.op == "hello" }.count
        f.client.refresh()
        XCTAssertEqual(f.sent.filter { $0.op == "hello" }.count, helloCount, "No second hello on a welcomed attachment")
        XCTAssertEqual(f.disk.state.hosts.first?.runtimeEpoch, 8)
        f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "restarted"),
            account: "account-a", device: "host-a", pairingSession: "pairing-1")
        f.client.connectionChanged()
        try f.handshake(runtime: newRuntime, attachment: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        try f.snapshot(epoch: 8, runtime: newRuntime)
        XCTAssertEqual(f.client.phase, .ready)
        XCTAssertNotNil(f.client.target(sessionId: sessionID, process: processID), "The new runtime starts a fresh sequence domain")
        XCTAssertFalse(f.client.controls(f.target))
    }

    func testMultipleRemovedGenerationsCannotResurrectAnEarlierProcess() throws {
        let f = SessionFixture()
        try f.ready()
        let second = "77777777-7777-4777-8777-777777777777"
        for (sequence, state, process) in [(UInt64(2), "removed", processID), (3, "running", second), (4, "removed", second), (5, "running", processID)] {
            var change = AtemSessionMessage(op: "session_changed")
            change.runtime_gen = runtimeID; change.runtime_epoch = 7; change.seq = sequence
            change.descriptor = try SessionFixture.descriptor(state: state, process: process)
            try f.receive(change)
        }
        XCTAssertTrue(f.client.registry.isEmpty)
        XCTAssertNil(f.client.target(sessionId: sessionID, process: processID))
    }

    func testHistoricalReceiptRefusalDoesNotReloadLiveSessionsAndRecoveryResumesWhenVisible() throws {
        let original = SessionFixture()
        try original.ready(); try original.takeControl()
        let request = try XCTUnwrap(original.client.submit(original.target, kind: "prompt", text: "run once"))
        try original.receipt(request, state: .executing)

        let f = SessionFixture(disk: original.disk)
        try f.handshake()
        let query = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" }))

        let live = try SessionFixture.descriptor(session: "ses-bbbbbbbbbbbb")
        try f.snapshot(sequence: 2, descriptors: [live])
        let liveStatus = f.client.connectionStatus
        let listCount = f.sent.filter { $0.op == "list" }.count
        var error = AtemSessionMessage(op: "error")
        error.re = query.id; error.code = "unknown_session"
        try f.receive(error)
        for time in [5, 10, 15, 20] {
            f.time = Double(time); f.client.tick()
            XCTAssertEqual(f.client.connectionStatus, liveStatus)
            XCTAssertNotNil(f.client.target(sessionId: live.session_id, process: live.process_gen))
        }
        XCTAssertEqual(f.sent.filter { $0.op == "list" }.count, listCount)
        XCTAssertEqual(f.sent.filter { $0.op == "receipt_query" }.count, 1)
        XCTAssertEqual(f.disk.state.requests.first?.receipt?.state, .executing)

        let replacement = try SessionFixture.descriptor(process: "77777777-7777-4777-8777-777777777777")
        try f.snapshot(sequence: 3, descriptors: [live, replacement])
        f.time = 25; f.client.tick()
        let retry = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" }))
        XCTAssertNotEqual(retry.id, query.id)
        XCTAssertEqual(retry.binding?.target, f.target)
        XCTAssertEqual(retry.request_ids, [request])
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = retry.id
        reply.receipts = [AtemSessionReceipt(request_id: request, target: f.target, kind: "prompt",
            state: .completed, detail: nil, updated_at: 101)]
        try f.receive(reply)
        XCTAssertEqual(f.disk.state.requests.first?.receipt?.state, .completed)
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
    }

    func testLateReceiptQueryRefusalPreservesControlOfReplacementProcess() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        _ = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run once"))
        f.time = 5; f.client.tick()
        let query = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" }))
        let replacement = try SessionFixture.descriptor(process: "77777777-7777-4777-8777-777777777777")
        try f.snapshot(sequence: 2, descriptors: [replacement])
        let current = try XCTUnwrap(f.client.target(sessionId: sessionID, process: replacement.process_gen))
        XCTAssertTrue(f.client.acquire(current))
        var lease = AtemSessionMessage(op: "lease")
        lease.re = try XCTUnwrap(f.sent.last?.id)
        lease.binding = AtemSessionBinding(target: current, attachment_gen: attachmentID, lease_epoch: 2)
        lease.ms_left = 15_000
        try f.receive(lease)

        var error = AtemSessionMessage(op: "error")
        error.re = query.id; error.code = "stale_target"
        try f.receive(error)
        XCTAssertTrue(f.client.hasRegistrySnapshot)
        XCTAssertTrue(f.client.controls(current))

        f.time = 10; f.client.tick()
        error.re = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" })).id
        error.code = "unauthorized"
        try f.receive(error)
        XCTAssertEqual(f.client.phase, .reconnecting)
        XCTAssertFalse(f.client.controls(current))
    }

    func testMissingReceiptsAreQueriedAgainWithoutResubmission() throws {
        let f = SessionFixture()
        try f.ready(); try f.takeControl()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "run tests"))
        f.time = 5; f.client.tick()
        let query = try XCTUnwrap(f.sent.last(where: { $0.op == "receipt_query" }))
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = query.id; reply.receipts = []
        try f.receive(reply)
        f.time = 10; f.client.tick()
        XCTAssertEqual(f.sent.filter { $0.op == "receipt_query" }.count, 2)
        XCTAssertEqual(f.sent.last(where: { $0.op == "receipt_query" })?.request_ids, [request])
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
    }
}

final class AtemSessionJournalTests: XCTestCase {
    private func record(_ target: AtemSessionTarget, state: AtemReceiptState? = nil, refused: Bool = false) -> AtemSessionRequestRecord {
        let id = UUID().uuidString.lowercased()
        return AtemSessionRequestRecord(requestId: id, target: target, kind: "prompt", digest: String(repeating: "a", count: 64),
            receipt: state.map { AtemSessionReceipt(request_id: id, target: target, kind: "prompt", state: $0,
                detail: $0 == .completed ? "done" : nil, updated_at: 1) },
            refusal: refused ? AtemSessionRefusal(code: "lease_held",
                controller: AtemSessionController(controller_session: controllerID, lease_epoch: 7)) : nil)
    }

    func testDefinitiveRefusalsAgeOutAtCountLimitWithoutEvictingUnresolvedWork() throws {
        let f = SessionFixture()
        let protected = [record(f.target), record(f.target, state: .accepted), record(f.target, state: .executing)]
        let refused = (0..<4093).map { _ in record(f.target, refused: true) }
        f.disk.state.requests = protected + refused
        let journal = f.disk.journal()
        let next = record(f.target)
        try journal.update { $0.requests.append(next) }
        XCTAssertEqual(journal.snapshot.requests.count, 4096)
        XCTAssertEqual(Array(journal.snapshot.requests.prefix(3)), protected)
        XCTAssertFalse(journal.snapshot.requests.contains { $0.requestId == refused[0].requestId })
        XCTAssertEqual(journal.snapshot.requests.last, next)
        let reloaded = f.disk.journal()
        XCTAssertFalse(reloaded.loadFailed)
        XCTAssertEqual(reloaded.snapshot, journal.snapshot)
    }

    func testRefusalFullJournalCanSubmitAfterRestartWithoutReplayingOldPrompts() throws {
        let f = SessionFixture()
        let uncertain = record(f.target)
        let refused = (0..<4095).map { _ in record(f.target, refused: true) }
        f.disk.state.requests = [uncertain] + refused
        try f.ready()
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
        XCTAssertEqual(f.sent.filter { $0.op == "receipt_query" }.flatMap { $0.request_ids ?? [] }, [uncertain.requestId])
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "new explicit prompt"))
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.map(\.request_id), [request])
        XCTAssertEqual(f.disk.state.requests.count, 4096)
        XCTAssertTrue(f.disk.state.requests.contains { $0.requestId == uncertain.requestId })
        XCTAssertFalse(f.disk.state.requests.contains { $0.requestId == refused[0].requestId })
        let restarted = SessionFixture(disk: f.disk)
        try restarted.ready()
        XCTAssertFalse(restarted.sent.contains { $0.op == "submit" })
        XCTAssertEqual(Set(restarted.sent.filter { $0.op == "receipt_query" }.flatMap { $0.request_ids ?? [] }), [uncertain.requestId, request])
    }

    func testCapacityFailurePreservesUncertainAcceptedAndExecutingRequests() throws {
        let f = SessionFixture()
        f.disk.state.requests = (0..<4096).map { record(f.target, state: [nil, .accepted, .executing][$0 % 3]) }
        let journal = f.disk.journal(), original = journal.snapshot
        XCTAssertThrowsError(try journal.update { $0.requests.append(record(f.target)) })
        XCTAssertEqual(journal.snapshot, original)
        XCTAssertFalse(journal.loadFailed)
        XCTAssertEqual(f.disk.state, original)
    }

    func testByteEvictionIncludesRefusalsAndKeepsUnresolvedWork() throws {
        let f = SessionFixture()
        let refusal = record(f.target, refused: true), uncertain = record(f.target)
        let result = AtemSessionResult(turn_id: "turn-1", user_message_id: "user-1", outcome: "done",
            reply_message_ids: (0..<32).map { "reply-\($0)-" + String(repeating: "a", count: 116) }, more: false, replies: "complete")
        var finals = (0..<1100).map { _ in record(f.target, state: .completed) }
        for index in finals.indices { finals[index].receipt?.result = result }
        let journal = f.disk.journal()
        try journal.update { $0.requests = [refusal, uncertain] + finals }
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(journal.snapshot).count, 4_194_304)
        XCTAssertFalse(journal.snapshot.requests.contains { $0.requestId == refusal.requestId })
        XCTAssertTrue(journal.snapshot.requests.contains { $0.requestId == uncertain.requestId })
        XCTAssertFalse(f.disk.journal().loadFailed)
    }

    func testRealFileReloadRestrictsPermissionsAndPreservesOnlyRecoveryMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("receipts.json")
        let journal = AtemSessionJournal.persistent(at: file)
        let f = SessionFixture()
        let record = AtemSessionRequestRecord(requestId: UUID().uuidString.lowercased(), target: f.target,
            kind: "prompt", digest: try AtemSessionJSON.object(["text": .string("private prompt")]).digest())
        try journal.update {
            $0.requests.append(record)
            $0.hosts.append(AtemSessionHostFence(account: "account-a", device: "host-a", trust: 2,
                runtimeEpoch: 7, runtimeGeneration: runtimeID))
        }
        let reloaded = AtemSessionJournal.persistent(at: file)
        XCTAssertFalse(reloaded.loadFailed)
        XCTAssertEqual(reloaded.snapshot, journal.snapshot)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o777, 0o600)
        let bytes = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(bytes.contains("private prompt"))
        XCTAssertFalse(bytes.contains("payload"))
        XCTAssertFalse(bytes.contains("token"))
    }

    func testCorruptAndCrossTargetJournalsFailClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("receipts.json")
        try Data(#"{"version":1,"version":1,"requests":[],"hosts":[]}"#.utf8).write(to: file)
        let corrupted = AtemSessionJournal.persistent(at: file)
        XCTAssertTrue(corrupted.loadFailed)
        XCTAssertThrowsError(try corrupted.update { $0.hosts = [] })
        let target = SessionFixture().target
        var invalid = AtemSessionJournal.Snapshot()
        let request = UUID().uuidString.lowercased()
        invalid.requests = [AtemSessionRequestRecord(requestId: request, target: target, kind: "prompt", digest: String(repeating: "a", count: 64),
            receipt: AtemSessionReceipt(request_id: UUID().uuidString.lowercased(), target: target, kind: "prompt", state: .accepted, detail: nil, updated_at: 1))]
        XCTAssertTrue(AtemSessionJournal(load: { invalid }).loadFailed)
    }

    func testUncertainPersistenceFailurePreventsLaterFenceOverwrite() throws {
        let disk = SessionDisk()
        let journal = disk.journal()
        disk.fail = true
        XCTAssertThrowsError(try journal.update { $0.hosts.append(AtemSessionHostFence(account: "a", device: "d", trust: 2)) })
        disk.fail = false
        XCTAssertThrowsError(try journal.update { $0.hosts.append(AtemSessionHostFence(account: "a", device: "d", trust: 1)) })
        XCTAssertTrue(disk.state.hosts.isEmpty)
    }
}

private final class SessionTerminalFixture {
    let protocolFixture = SessionFixture()
    var sent: [RemoteTerminalMessage] = []
    var rendered: [(RemoteTerminalFrame, String)] = []
    lazy var terminal = RemoteTerminalController(currentConnection: { self.protocolFixture.source?.route },
        send: { message, _ in self.sent.append(message); return true }, now: { self.protocolFixture.time })
    var session: RemoteTerminalSession {
        RemoteTerminalSession(terminalId: sessionID, generation: processID, provider: "claude", rows: 40, cols: 120,
            exitStatus: nil, rendering: "vt100-screen-diff", widthProfile: "atem-unicode-width-0.1.14", capabilities: ["terminal-v1"], agentId: sessionID)
    }
    var stream: RemoteTerminalStream { RemoteTerminalStream(terminalId: sessionID, generation: processID, streamId: "stream") }
    init() {
        terminal.sessionClient = protocolFixture.client
        protocolFixture.client.onChange = { [weak self] in self?.terminal.sessionStateChanged() }
        terminal.render = { self.rendered.append(($0, $1)) }
    }
    func receive(_ message: RemoteTerminalMessage, bound: Bool = false) throws {
        let envelope: RemoteTerminalMessage
        if bound {
            envelope = .bound(message, try XCTUnwrap(protocolFixture.client.binding(for: protocolFixture.target, mutation: false)))
        } else { envelope = message }
        let bytes = try JSONEncoder().encode(AstationMessage.terminal(envelope))
        guard case .terminal(let decoded) = try AstationMessage.decodePacket(bytes) else { return XCTFail("terminal") }
        terminal.receive(decoded, from: protocolFixture.route)
    }
    func viewing() throws {
        try protocolFixture.ready()
        terminal.open(preferredTerminalId: sessionID)
        try receive(.attached(session, streamId: "stream"))
        try receive(.frame(RemoteTerminalFrame(stream: stream, offset: 0, bytes: Data("screen".utf8).base64EncodedString(),
            reset: true, complete: true, rows: 40, cols: 120)))
        terminal.consumed(try XCTUnwrap(rendered.last).1)
        XCTAssertEqual(terminal.phase, .viewing)
    }
    func control(epoch: UInt64 = 1) throws {
        terminal.takeControl()
        try protocolFixture.lease(replyTo: XCTUnwrap(protocolFixture.sent.last(where: { $0.op == "acquire" })).id, epoch: epoch)
        XCTAssertTrue(terminal.canInput)
    }
}

final class AtemSessionTerminalTests: XCTestCase {
    func testViewOnlyRestoreWaitsThroughHoldAndResumesWithoutTakingControl() throws {
        let f = SessionTerminalFixture()
        try f.protocolFixture.handshake(permissions: ["view"], remaining: 240_000)
        try f.protocolFixture.snapshot()
        f.terminal.open(preferredTerminalId: sessionID)
        try f.receive(.attached(f.session, streamId: "stream"))
        f.protocolFixture.time = 120
        f.terminal.checkTimeouts()
        XCTAssertEqual(f.terminal.phase, .restoring)
        XCTAssertEqual(f.terminal.stream, f.stream)
        XCTAssertTrue(f.terminal.status.contains("Waiting for Atem"))
        try f.receive(.frame(RemoteTerminalFrame(stream: f.stream, offset: 0,
            bytes: Data("resumed screen".utf8).base64EncodedString(), reset: true, complete: true, rows: 40, cols: 120)))
        f.terminal.consumed(try XCTUnwrap(f.rendered.last).1)
        XCTAssertEqual(f.terminal.phase, .viewing)
        XCTAssertEqual(f.terminal.acknowledgedOffset, 14)
        XCTAssertTrue(f.terminal.status.contains("view-only"))
        XCTAssertFalse(f.terminal.canInput)
        XCTAssertFalse(f.protocolFixture.sent.contains { $0.op == "acquire" })
        XCTAssertEqual(f.sent.filter { if case .bound(.subscribe, _) = $0 { return true }; return false }.count, 1)
        f.protocolFixture.source = nil
        f.terminal.connectionChanged()
        XCTAssertEqual(f.terminal.phase, .offline)
    }

    func testViewOnlyStillTimesOutMissingAttachAndControlCapableRestore() throws {
        for permissions in [["view"], ["view", "control"]] {
            let f = SessionTerminalFixture()
            try f.protocolFixture.handshake(permissions: permissions)
            try f.protocolFixture.snapshot()
            f.terminal.open(preferredTerminalId: sessionID)
            if permissions.contains("control") { try f.receive(.attached(f.session, streamId: "stream")) }
            f.protocolFixture.time = 16
            f.terminal.checkTimeouts()
            XCTAssertEqual(f.terminal.phase, .failed)
            XCTAssertTrue(f.terminal.status.contains("timed out"))
        }
    }

    func testDisconnectDuringViewOnlyHoldClosesTheSubscription() throws {
        let f = SessionTerminalFixture()
        try f.protocolFixture.handshake(permissions: ["view"])
        try f.protocolFixture.snapshot()
        f.terminal.open(preferredTerminalId: sessionID)
        try f.receive(.attached(f.session, streamId: "stream"))
        f.protocolFixture.time = 20
        f.terminal.checkTimeouts()
        f.protocolFixture.source = nil
        f.terminal.connectionChanged()
        XCTAssertEqual(f.terminal.phase, .offline)
        XCTAssertNil(f.terminal.stream)
        XCTAssertFalse(f.terminal.canInput)
    }

    func testSelectingAnotherSessionAutomaticallyViewsItAndReleasesPreviousControl() throws {
        let f = SessionTerminalFixture()
        try f.viewing(); try f.control()
        let descriptor = try SessionFixture.descriptor(session: "ses-bbbbbbbbbbbb",
            process: "77777777-7777-4777-8777-777777777777", provider: "codex")
        try f.protocolFixture.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(controller: AtemSessionController(controller_session: controllerID, lease_epoch: 1)), descriptor])
        let selected = try XCTUnwrap(f.terminal.sessions.first { $0.terminalId == descriptor.session_id })
        let target = try XCTUnwrap(f.protocolFixture.client.target(sessionId: selected.terminalId, process: selected.generation))
        let binding = try XCTUnwrap(f.protocolFixture.client.binding(for: target, mutation: false))

        f.terminal.select(selected)

        XCTAssertEqual(f.terminal.phase, .attaching)
        XCTAssertEqual(f.terminal.session?.id, selected.id)
        XCTAssertFalse(f.terminal.canInput)
        XCTAssertFalse(f.protocolFixture.client.controls(f.protocolFixture.target))
        XCTAssertEqual(f.protocolFixture.sent.last(where: { $0.op == "release" })?.binding?.target, f.protocolFixture.target)
        XCTAssertEqual(f.sent.last, .bound(.subscribe(terminalId: selected.terminalId, generation: selected.generation), binding))
        let writes = f.sent.count
        f.terminal.input(Data("must not reach either session".utf8))
        XCTAssertEqual(f.sent.count, writes)

        try f.receive(.attached(selected, streamId: "second-stream"))
        let stream = RemoteTerminalStream(terminalId: selected.terminalId, generation: selected.generation, streamId: "second-stream")
        try f.receive(.frame(RemoteTerminalFrame(stream: stream, offset: 0, bytes: Data("Codex screen".utf8).base64EncodedString(),
            reset: true, complete: true, rows: 24, cols: 80)))
        f.terminal.consumed(try XCTUnwrap(f.rendered.last).1)
        XCTAssertEqual(f.terminal.phase, .viewing)
        XCTAssertEqual(f.rendered.last?.0.stream, stream)
        XCTAssertTrue(f.terminal.canTakeControl)
        XCTAssertFalse(f.terminal.canInput)
        XCTAssertEqual(f.protocolFixture.sent.filter { $0.op == "acquire" }.count, 1, "Switching must not take control")
        let messages = f.sent.count
        f.terminal.select(selected)
        XCTAssertEqual(f.sent.count, messages, "Selecting the current session must not reattach")
    }

    func testSwitchingBeforeFirstAttachmentIgnoresItsLateScreenAndKeepsSelectedSession() throws {
        let f = SessionTerminalFixture()
        try f.protocolFixture.ready()
        f.terminal.open(preferredTerminalId: sessionID)
        let descriptor = try SessionFixture.descriptor(session: "ses-bbbbbbbbbbbb",
            process: "77777777-7777-4777-8777-777777777777")
        try f.protocolFixture.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(controller: AtemSessionController(controller_session: controllerID, lease_epoch: 1)), descriptor])
        let selected = try XCTUnwrap(f.terminal.sessions.first { $0.terminalId == descriptor.session_id })
        f.terminal.select(selected)
        try f.receive(.attached(f.session, streamId: "stream"))
        try f.receive(.frame(RemoteTerminalFrame(stream: f.stream, offset: 0, bytes: Data("old screen".utf8).base64EncodedString(),
            reset: true, complete: true, rows: 40, cols: 120)))
        XCTAssertEqual(f.terminal.phase, .attaching)
        XCTAssertEqual(f.terminal.session?.id, selected.id)
        XCTAssertNil(f.terminal.stream)
        XCTAssertTrue(f.rendered.isEmpty)
        XCTAssertTrue(f.sent.contains { if case .bound(.unsubscribe(f.stream), _) = $0 { return true }; return false })

        try f.receive(.attached(selected, streamId: "selected-stream"))
        XCTAssertEqual(f.terminal.stream?.terminalId, selected.terminalId)
        XCTAssertEqual(f.terminal.stream?.streamId, "selected-stream")
        XCTAssertFalse(f.terminal.canInput)
        XCTAssertFalse(f.protocolFixture.sent.contains { $0.op == "acquire" })
    }

    func testOldStreamErrorCannotCloseNewViewAndCurrentRefusalDropsControl() throws {
        let f = SessionTerminalFixture()
        try f.viewing(); try f.control()
        try f.receive(.error(terminalId: sessionID, streamId: "old-stream", code: "stale_target", message: "Old stream"))
        XCTAssertTrue(f.terminal.canInput)
        XCTAssertEqual(f.terminal.stream, f.stream)
        f.protocolFixture.client.refresh()
        try f.receive(.error(terminalId: sessionID, streamId: "stream", code: "session_closed", message: "Session closed"))
        XCTAssertFalse(f.terminal.canInput)
        XCTAssertFalse(f.protocolFixture.client.controls(f.protocolFixture.target))
        XCTAssertNil(f.terminal.stream)
        try f.protocolFixture.snapshot(sequence: 2)
        XCTAssertFalse(f.protocolFixture.client.controls(f.protocolFixture.target), "A snapshot cannot restore a lease refused during resync")
    }

    func testActualTerminalUsesBindingForInputResizeAndReceiptSubmissions() throws {
        let f = SessionTerminalFixture()
        try f.viewing(); try f.control()
        f.terminal.input(Data("hi".utf8))
        f.terminal.resize(rows: 50, cols: 100)
        for message in f.sent.dropFirst() {
            guard case .bound(_, let binding) = message else { return XCTFail("Unbound terminal request") }
            XCTAssertEqual(binding.target, f.protocolFixture.target)
        }
        f.terminal.stop()
        XCTAssertEqual(f.protocolFixture.sent.filter { $0.op == "submit" }.map(\.kind), ["stop"])
        XCTAssertEqual(f.protocolFixture.disk.state.requests.count, 1)
        XCTAssertFalse(f.sent.contains { if case .control = $0 { return true }; if case .stop = $0 { return true }; return false })
    }

    func testOnlyATerminalInSightSizesTheAgents() throws {
        let f = SessionTerminalFixture()
        var sizes: [Int] { f.sent.compactMap { if case .bound(.resize(_, _, let rows, _), _) = $0 { return rows }; return nil } }
        f.terminal.isShown = false
        try f.viewing(); f.terminal.resize(rows: 50, cols: 100); try f.control()
        XCTAssertTrue(f.terminal.canInput)
        XCTAssertEqual(sizes, [], "a message from Chat takes control, and the agent keeps its host's size")
        f.terminal.isShown = true
        XCTAssertEqual(sizes, [50])
        f.terminal.isShown = false; f.terminal.isShown = true
        XCTAssertEqual(sizes, [50])
        f.terminal.release()
        XCTAssertFalse(f.terminal.canInput)
        try f.control(epoch: 2)
        XCTAssertEqual(sizes, [50, 50], "the host had its own size back meanwhile")
    }

    func testRegistryDrivesDiscoveryAndOnlyAnOutstandingSubscriptionCanAttach() throws {
        let f = SessionTerminalFixture()
        try f.protocolFixture.handshake()
        f.terminal.open(preferredTerminalId: sessionID)
        try f.receive(.sessions([f.session]))
        try f.receive(.attached(f.session, streamId: "unsolicited"))
        XCTAssertEqual(f.terminal.phase, .listing)
        XCTAssertTrue(f.sent.isEmpty, "No removed terminal list op")
        XCTAssertNil(f.terminal.stream)
        try f.protocolFixture.snapshot()
        XCTAssertEqual(f.terminal.phase, .attaching)
        XCTAssertEqual(f.sent.count, 1)
        try f.receive(.attached(f.session, streamId: "stream"))
        XCTAssertEqual(f.terminal.stream, f.stream)
    }

    func testReleaseRevocationAndExactExpiryFenceTerminalAndRendererCallbacks() throws {
        for action in ["release", "revoke", "expiry"] {
            let f = SessionTerminalFixture()
            try f.viewing(); try f.control()
            if action == "release" { f.terminal.release() }
            else if action == "revoke" {
                var revoked = AtemSessionMessage(op: "lease_changed")
                revoked.session_id = sessionID; revoked.process_gen = processID
                revoked.lease_epoch = 2; revoked.reason = "local_input"
                try f.protocolFixture.receive(revoked)
            } else { f.protocolFixture.time = 15 }
            let count = f.sent.count
            f.terminal.input(Data("late queued key".utf8))
            XCTAssertFalse(f.terminal.canInput)
            XCTAssertEqual(f.sent.count, count)
        }
    }
}

final class AtemR9PresentationTests: XCTestCase {
    private func admit(_ f: SessionFixture, _ request: String, epoch: UInt64 = 1) throws {
        let submit = try XCTUnwrap(f.sent.last { $0.op == "submit" && $0.request_id == request })
        var reply = AtemSessionMessage(op: "receipt")
        reply.re = submit.id; reply.target = f.target; reply.request_id = request
        reply.kind = "prompt"; reply.state = .accepted; reply.updated_at = 100
        reply.lease = AtemSessionSendLease(lease_epoch: epoch, ms_left: 15_000)
        try f.receive(reply)
    }

    private func event(_ f: SessionFixture, _ op: String, _ sequence: UInt64, fields: [String: Any] = [:]) throws {
        var data: [String: Any] = ["v": 1, "op": op, "conversationId": try XCTUnwrap(f.client.chatSnapshot(f.target)?.chat_id),
            "agentId": sessionID, "generation": processID, "sequence": sequence]
        fields.forEach { data[$0.key] = $0.value }
        let raw = try JSONSerialization.data(withJSONObject: ["type": "agentChat", "data": data])
        guard case .agentChat(let chat) = try AstationMessage.decodePacket(raw) else { return XCTFail("chat") }
        f.client.receiveChat(chat, from: f.route)
    }

    private func message(_ id: String, text: String, history: Bool = false) -> [String: Any] {
        ["messageId": id, "role": "assistant", "turnId": "turn-1", "createdAt": 1_760_500_000_000,
         "parts": [["id": "p1", "kind": "text", "markdown": text]], "history": history]
    }

    private func page(_ count: Int, selector: String = "newest", partial: Bool = false) -> [String: Any] {
        ["selector": selector, "count": count, "content_bytes": 100, "wire_bytes": 1000,
         "end": true, "coverage": partial ? "partial" : "complete", "truncated": partial,
         "holes": [], "oldest_retained": "m0"]
    }

    func testTheOpenedChatLoadsBeforeTheOthers() throws {
        let f = SessionFixture()
        try f.handshake()
        let others = ["ses-bbbbbbbbbbbb", "ses-cccccccccccc"]
        try f.snapshot(descriptors: [SessionFixture.descriptor()] + others.map { try SessionFixture.descriptor(session: $0) })
        var opened: [String] { f.chats.filter { $0.op == "open" }.map(\.agentId) }
        func load(_ session: String) throws {
            let chat = try XCTUnwrap(f.chats.last { $0.op == "open" && $0.agentId == session })
            for (op, fields) in [("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]]), ("history_end", ["page": page(0)])] {
                var data: [String: Any] = ["v": 1, "op": op, "conversationId": chat.conversationId, "agentId": session,
                    "generation": processID, "sequence": op == "opened" ? 0 : 1]
                data.merge(fields) { _, new in new }
                let event = try JSONDecoder().decode(AgentChatWire.self, from: JSONSerialization.data(withJSONObject: data))
                f.client.receiveChat(event, from: f.route)
            }
        }
        f.client.tick()
        XCTAssertEqual(opened, [], "the owner may still open one")
        let last = AtemSessionTarget(account_id: f.target.account_id, atem_device_id: f.target.atem_device_id,
            host_trust_gen: f.target.host_trust_gen, session_id: others[1], process_gen: processID)
        XCTAssertNotNil(f.client.readChat(last))
        f.client.tick()
        XCTAssertEqual(opened, [others[1]], "nothing else loads until it is there")
        try load(others[1])
        f.client.tick(); f.client.tick()
        XCTAssertEqual(opened.count, 2, "one at a time")
        try load(opened[1]); f.client.tick()
        XCTAssertEqual(Set(opened), Set(others + [sessionID]))

        f.client.refresh()
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor()] + others.map { try SessionFixture.descriptor(session: $0) })
        XCTAssertEqual(opened.dropFirst(3), [others[1]], "a new list of agents starts with the opened chat again")

        let idle = SessionFixture()
        try idle.handshake()
        try idle.snapshot(descriptors: [SessionFixture.descriptor(), SessionFixture.descriptor(session: others[0])])
        idle.time += 9; idle.client.tick()
        XCTAssertEqual(idle.chats.count, 0)
        idle.time += 1; idle.client.tick()
        XCTAssertEqual(idle.chats.map(\.op), ["open"], "with none opened, they start after 10 seconds")
    }

    func testSendAcquiresOnceAndReleasedViewNeverAdoptsItsLateReceipt() throws {
        let f = SessionFixture(); try f.ready()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "inspect safely"))
        XCTAssertEqual(f.sent.last?.acquire, true)
        XCTAssertNil(f.sent.last?.binding?.lease_epoch)
        f.client.releaseAll()
        f.time = 1
        try admit(f, request)
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertEqual(f.disk.state.requests.last?.receipt?.state, .accepted)
        XCTAssertEqual(f.client.submit(f.target, kind: "prompt", text: "inspect safely", requestID: request), request)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        f.time = 6; f.client.tick()
        XCTAssertFalse(f.sent.contains { $0.op == "renew" })
    }

    func testTimelySendLeaseRenewsButApprovalAnswerKeepsItsHolderAndDeadline() throws {
        let f = SessionFixture(); try f.ready()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "inspect safely"))
        f.time = 1; try admit(f, request)
        XCTAssertTrue(f.client.controls(f.target))
        XCTAssertEqual(f.client.controlDeadline(for: f.target), 15)
        let approval = try f.approval()
        f.time = 3
        XCTAssertNotNil(f.client.answerApproval(approval, decision: .deny, message: "Please explain first"))
        let answer = try XCTUnwrap(f.sent.last)
        XCTAssertNil(answer.acquire); XCTAssertNil(answer.payload?["acquire"])
        XCTAssertNil(answer.binding?.lease_epoch)
        var closed = AtemSessionMessage(op: "error")
        closed.re = answer.id; closed.code = "stale_target"
        try f.receive(closed)
        XCTAssertTrue(f.client.controls(f.target), "Another answer winning cannot revoke unrelated terminal control")
        XCTAssertEqual(f.client.controlDeadline(for: f.target), 15)
        XCTAssertFalse(f.client.canAnswer(approval))
        f.time = 5; f.client.tick()
        XCTAssertEqual(f.sent.last(where: { $0.op == "renew" })?.binding?.lease_epoch, 1)
    }

    func testAPIAndNativeDoNotShareControlAndAbandonedAPICallerExpires() throws {
        let f = SessionFixture(); try f.ready()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "API prompt", owner: "api:test"))
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "native race"))
        XCTAssertFalse(f.client.acquire(f.target))
        try admit(f, request)
        XCTAssertEqual(f.client.controlOwner(for: f.target), "api:test")
        XCTAssertFalse(f.client.controls(f.target))
        XCTAssertNil(f.client.submit(f.target, kind: "interrupt"))
        f.time = 5; f.client.tick()
        XCTAssertFalse(f.sent.contains { $0.op == "renew" })
        XCTAssertTrue(f.client.renew(f.target, owner: "api:test"))
        let renewal = try XCTUnwrap(f.sent.last)
        try f.lease(replyTo: renewal.id)
        XCTAssertEqual(f.client.controlDeadline(for: f.target), 20)
        f.client.releaseAll()
        XCTAssertEqual(f.client.controlOwner(for: f.target), "api:test", "Closing native UI cannot steal API control")
        f.time = 20; f.client.tick()
        XCTAssertNil(f.client.controlOwner(for: f.target))
        XCTAssertFalse(f.client.renew(f.target, owner: "api:test"))
    }

    func testReleaseOnlyCancelsTheReleasingOwnersPendingControl() throws {
        for owner in ["native", "api:operator-a"] {
            let f = SessionFixture(); try f.ready()
            XCTAssertTrue(f.client.acquire(f.target, owner: owner))
            let acquire = try XCTUnwrap(f.sent.last)
            f.client.release(f.target, owner: "api:operator-b")
            try f.lease(replyTo: acquire.id)
            XCTAssertEqual(f.client.controlOwner(for: f.target), owner)
            XCTAssertTrue(f.client.renew(f.target, owner: owner))
            let renew = try XCTUnwrap(f.sent.last)
            f.client.release(f.target, owner: "api:operator-b")
            f.time = 1
            try f.lease(replyTo: renew.id)
            XCTAssertEqual(f.client.controlOwner(for: f.target), owner)
            XCTAssertEqual(f.client.controlDeadline(for: f.target), 15)
            f.client.release(f.target, owner: owner)
            XCTAssertNil(f.client.controlOwner(for: f.target))
        }
    }

    func testOwnerReleaseFencesItsOwnLateAcquireAndRenew() throws {
        for operation in ["acquire", "renew"] {
            let f = SessionFixture(); try f.ready()
            XCTAssertTrue(f.client.acquire(f.target, owner: "api:operator-a"))
            if operation == "renew" {
                try f.lease(replyTo: XCTUnwrap(f.sent.last).id)
                XCTAssertTrue(f.client.renew(f.target, owner: "api:operator-a"))
            }
            let request = try XCTUnwrap(f.sent.last)
            f.client.release(f.target, owner: "api:operator-a")
            try f.lease(replyTo: request.id)
            XCTAssertNil(f.client.controlOwner(for: f.target))
            XCTAssertFalse(f.client.renew(f.target, owner: "api:operator-a"))
        }
    }

    func testTakeoverRequiresTheRefusedHolderAndKeepsSameRequestIdentity() throws {
        let f = SessionFixture(); try f.ready()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "review"))
        let holder = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 7)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = f.sent.last?.id; refusal.code = "lease_held"; refusal.controller = holder
        try f.receive(refusal)
        XCTAssertEqual(f.client.submit(f.target, kind: "prompt", text: "review", requestID: request), request)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        XCTAssertEqual(f.client.submit(f.target, kind: "prompt", text: "review", requestID: request, takeover: holder), request)
        XCTAssertEqual(f.sent.last?.expected_controller, holder)
        XCTAssertEqual(f.sent.last?.takeover, true)
        XCTAssertEqual(f.sent.last?.request_id, request)
        try admit(f, request, epoch: 8)
        XCTAssertTrue(f.client.controls(f.target))
        XCTAssertEqual(f.client.submit(f.target, kind: "prompt", text: "review", requestID: request), request)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 2, "Accepted work never runs again")
    }

    func testWholeMessagesHistoryCoverageAndRecoveredNullPredecessorUseOneOrderedView() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "working", "since": 1_760_500_000_000]])
        try event(f, "message", 1, fields: message("m1", text: "first", history: true))
        XCTAssertFalse(try XCTUnwrap(f.client.chatSnapshot(f.target)).loaded)
        try event(f, "history_end", 2, fields: ["page": page(1)])
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m1"))
        var older = message("m0", text: "older", history: true); older["page_id"] = pageID
        try event(f, "message", 3, fields: older)
        try event(f, "message", 4, fields: message("m2", text: "live"))
        try event(f, "history_end", 5, fields: ["page_id": pageID, "page": page(1, selector: "before", partial: true)])
        XCTAssertEqual(f.client.chatPage(f.target, pageID: pageID)?.pending, false)
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.compactMap(\.messageId), ["m0", "m1", "m2"])
        try event(f, "message", 6, fields: message("m1", text: "whole replacement"))
        try event(f, "complete", 7, fields: ["outcome": "done", "turnId": "turn-1"])
        try event(f, "message", 8, fields: message("m2", text: "late after complete"))
        var recovered = message("recovered", text: "backfilled", history: true)
        recovered["after_message_id"] = NSNull()
        try event(f, "message", 9, fields: recovered)
        try event(f, "coverage", 10, fields: ["truncated": true, "oldest_retained": "m0",
            "holes": [["after_message_id": "m0", "before_message_id": "m1"]]])
        let view = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertEqual(view.messages.compactMap(\.messageId), ["recovered", "m0", "m1", "m2"])
        XCTAssertEqual(view.messages.first { $0.messageId == "m1" }?.parts?.first?.markdown, "whole replacement")
        XCTAssertEqual(view.messages.last?.parts?.first?.markdown, "late after complete")
        XCTAssertTrue(view.truncated); XCTAssertEqual(view.holes.count, 1)
        XCTAssertEqual(view.reopens, 0); XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 1)
        let lookup = try XCTUnwrap(f.client.chatHistory(f.target, request: UUID().uuidString.lowercased()))
        try event(f, "error", 11, fields: ["page_id": lookup, "code": "stale_target"])
        XCTAssertEqual(f.client.chatPage(f.target, pageID: lookup)?.error, "stale_target")
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.closed, false)
    }

    /// The chat opens at its newest message, loads older ones as the reader nears the top without moving what
    /// they read, and follows new ones only from the bottom.
    @MainActor
    func testTheChatOpensAtTheNewestMessageAndLoadsOlderOnesInPlace() throws {
        final class Hub: ObservableObject {}
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, help = noHelp
            var body: some View { AgentChatTimeline(client: client, target: target, help: help) }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub()
        // All that the hub tells its views when a message arrives.
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ done: () -> Bool = { false }) {
            for _ in 0..<20 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        var sequence: UInt64 = 1
        func add(_ ids: ClosedRange<Int>, page pageID: String? = nil, history: Bool = true) throws {
            for index in ids {
                var fields = message("m\(index)", text: "Message \(index) " + String(repeating: "with more to read ", count: index * 7 % 11), history: history)
                fields["page_id"] = pageID
                try event(f, "message", sequence, fields: fields); sequence += 1
            }
        }
        func end(_ count: Int, page pageID: String? = nil, more: Bool) throws {
            var page = page(count, selector: pageID == nil ? "newest" : "before")
            page["end"] = !more; page["next"] = more ? "cursor-\(sequence)" : nil
            var fields: [String: Any] = ["page": page]; fields["page_id"] = pageID
            try event(f, "history_end", sequence, fields: fields); sequence += 1
        }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func scroll() throws -> NSScrollView { try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.first) }
        func below() throws -> CGFloat { let scroll = try scroll(); return (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY }
        func turn(_ lines: Int32, until done: () throws -> Bool) throws {
            for _ in 0..<200 where try !done() {
                let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
                try scroll().scrollWheel(with: XCTUnwrap(NSEvent(cgEvent: wheel)))
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        var asked: [AgentChatWire] { f.chats.filter { $0.op == "history" } }

        settle { !f.chats.isEmpty }
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        settle()
        let waiting = f.client.changes, empty = try scroll().documentView?.frame.height
        try add(101...150); settle()
        XCTAssertEqual(f.client.changes, waiting, "nothing is drawn again for each message of a page")
        XCTAssertEqual(try scroll().documentView?.frame.height, empty, "the first page shows as a whole")
        try end(50, more: true)
        settle()
        XCTAssertEqual(try below(), 0, accuracy: 2, "opens at the newest message")
        XCTAssertGreaterThan(try scroll().contentView.bounds.minY, 400)
        XCTAssertEqual(asked.count, 0, "older messages wait until the reader nears them")

        try add(151...151, history: false); settle()
        XCTAssertEqual(try below(), 0, accuracy: 2, "follows a new message from the bottom")

        var nearest = CGFloat.infinity, highest: CGFloat = 0
        try turn(40) {
            highest = max(highest, try below()); nearest = min(nearest, try below() - highest)
            return !asked.isEmpty
        }
        XCTAssertGreaterThan(nearest, -100, "nothing pulls a reader back down")
        XCTAssertGreaterThan(highest, 1000)
        XCTAssertEqual(asked.map(\.before), ["m101"])
        settle()
        XCTAssertEqual(asked.count, 1, "one page at a time")
        let gap = try below()
        try add(152...152, history: false); settle()
        XCTAssertGreaterThan(try below(), gap, "a new message doesn't move a reader further up")

        // They arrive while the reader still scrolls.
        try turn(40) { try scroll().contentView.bounds.minY < 1 }
        let pageID = try XCTUnwrap(asked.last?.page_id), distance = try below()
        try add(51...100, page: pageID); try end(50, page: pageID, more: true)
        var steps = 0
        try turn(1) { steps += 1; return steps > 10 }
        XCTAssertGreaterThan(try scroll().contentView.bounds.minY, 1000, "older messages load above")
        XCTAssertEqual(try below(), distance, accuracy: 120, "and what they read stays in place, but for a line or two")
        settle()
        XCTAssertEqual(asked.count, 1, "the next page waits until the reader nears it")

        try turn(400) { asked.count > 1 }
        XCTAssertNotNil(asked.last?.next)
        let failed = try XCTUnwrap(asked.last?.page_id)
        try event(f, "error", sequence, fields: ["page_id": failed, "code": "busy"]); sequence += 1
        settle()
        XCTAssertEqual(asked.count, 2, "a failed page waits for Retry")

        try turn(-600) { try below() < 1 }
        settle()
        try add(153...153, history: false); settle()
        XCTAssertEqual(try below(), 0, accuracy: 2, "back at the bottom, it follows again")
    }

    @MainActor
    func testTheChatSaysThatTheAgentWorks() throws {
        final class Hub: ObservableObject {}
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, help = noHelp
            var body: some View { AgentChatTimeline(client: client, target: target, help: help) }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub()
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func height() throws -> CGFloat {
            for _ in 0..<15 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return try XCTUnwrap(views(hosting).compactMap { ($0 as? NSScrollView)?.documentView }.first).frame.height
        }
        _ = try height()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        for index in 1...20 { try event(f, "message", UInt64(index), fields: message("m\(index)", text: "Message \(index)", history: true)) }
        try event(f, "history_end", 21, fields: ["page": page(20)])
        let ready = try height()
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(activity: "working")])
        XCTAssertEqual(try height(), ready + 9 + 24, accuracy: 1)
        try f.snapshot(sequence: 3, descriptors: [SessionFixture.descriptor()])
        XCTAssertEqual(try height(), ready, accuracy: 1)
    }

    /// New messages leave whoever reads further up where they are, and a button leads to them.
    @MainActor
    func testTheChatStaysWhereOneReadsAndSaysWhatIsNew() throws {
        final class Hub: ObservableObject { @Published var isListed = true }
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, place: ChatPlace, help = noHelp
            var body: some View { AgentChatTimeline(client: hub.isListed ? client : nil, target: target, help: help, place: place) }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub(), place = ChatPlace()
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target, place: place))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ done: () -> Bool = { false }) {
            for _ in 0..<15 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        var sequence: UInt64 = 0
        func open(_ ids: ClosedRange<Int>) throws {
            settle { f.client.chatSnapshot(f.target) != nil }
            try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
            sequence = 1
            for index in ids { try add(index, history: true) }
            try event(f, "history_end", sequence, fields: ["page": page(ids.count)]); sequence += 1
            settle()
        }
        func add(_ index: Int, history: Bool = false) throws {
            let text = "Message \(index). " + String(repeating: "with more to read ", count: index * 7 % 11)
            try event(f, "message", sequence, fields: message("m\(index)", text: text, history: history)); sequence += 1
        }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func scroll() throws -> NSScrollView { try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.first) }
        func below() throws -> CGFloat { try XCTUnwrap(scroll().documentView).frame.height - scroll().contentView.bounds.maxY }
        /// Where the text of a message ends, below the top of the window's content.
        func end(_ index: Int) -> CGFloat? {
            views(hosting).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Message \(index). ") }.map { $0.convert($0.bounds, to: hosting).maxY }
        }
        func read(_ index: Int) throws {
            let clip = try scroll().contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + (try XCTUnwrap(end(index))) - 200)); settle()
        }
        func click() throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(.mouseEvent(with: type, location: NSPoint(x: 372, y: 26), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            // On macOS 15 a button may wait for the next event itself.
            let up = try event(.leftMouseUp)
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil { window.sendEvent(up) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        func goes(_ why: String, line: UInt = #line) throws {
            try click(); XCTAssertNotNil(place.news, "it stays for a second click", line: line); try click()
            for _ in 0..<100 where place.news != nil || place.isAway { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            settle()
            XCTAssertEqual(try below(), 0, accuracy: 2, why, line: line)
            XCTAssertNil(place.news, why, line: line); XCTAssertFalse(place.isAway, why, line: line)
        }

        try open(1...50)
        XCTAssertEqual(try below(), 0, accuracy: 2)
        try add(51); settle()
        XCTAssertEqual(try below(), 0, accuracy: 2, "follows at the newest message"); XCTAssertNil(place.news)

        try read(30)
        XCTAssertNil(place.news, "nothing is new yet")
        try add(52); settle()
        XCTAssertEqual(try XCTUnwrap(end(30)), 200, accuracy: 1)
        XCTAssertEqual(place.news, "1 new message")
        try add(53); settle()
        XCTAssertEqual(try XCTUnwrap(end(30)), 200, accuracy: 1)
        XCTAssertEqual(place.news, "2 new messages")
        try goes("one click")
        try add(54); settle()
        XCTAssertEqual(try below(), 0, accuracy: 2, "and follows from there")

        // By hand.
        try read(40); try add(55); settle()
        XCTAssertEqual(place.news, "1 new message")
        let content = try XCTUnwrap(scroll().documentView)
        try scroll().contentView.scroll(to: NSPoint(x: 0, y: content.frame.height - scroll().contentView.bounds.height)); settle()
        XCTAssertNil(place.news)

        // The host is away, and then only the newest messages are here again.
        func drop() { f.source = nil; f.client.connectionChanged(); hub.isListed = false; settle() }
        func away(_ ids: ClosedRange<Int>) throws {
            drop()
            XCTAssertEqual(try XCTUnwrap(end(20)), 200, accuracy: 1, "while the host is away")
            f.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: UUID().uuidString),
                account: "account-a", device: "host-a", pairingSession: "pairing-1")
            f.client.connectionChanged()
            try f.handshake(attachment: UUID().uuidString.lowercased()); try f.snapshot(); hub.isListed = true; settle()
            XCTAssertEqual(try XCTUnwrap(end(20)), 200, accuracy: 1, "while it loads")
            try open(ids)
            XCTAssertEqual(try XCTUnwrap(end(20)), 200, accuracy: 1, "after it")
        }
        try read(20)
        try away(50...58)
        XCTAssertEqual(place.news, "3 new messages")
        XCTAssertNotNil(end(1)); XCTAssertNotNil(end(58))
        try away(90...110)
        XCTAssertEqual(place.news, "New messages", "nobody knows how many")
        XCTAssertNil(end(110))
        try goes("what is here by now")
        XCTAssertNil(end(58)); XCTAssertNotNil(end(110))
        // At the newest message the chat stays too.
        drop()
        XCTAssertNotNil(end(110)); XCTAssertEqual(try below(), 0, accuracy: 2)
        XCTAssertFalse(views(hosting).contains { ($0 as? NSTextField)?.stringValue.contains("no longer available") == true })
    }

    /// A chat keeps 500 messages. Whoever reads its oldest keeps them in sight.
    @MainActor
    func testTheOldestMessagesStayWhileOneReadsThem() throws {
        let f = SessionFixture(); try f.ready()
        _ = f.client.readChat(f.target)
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "history_end", 1, fields: ["page": page(0)])
        for index in 2...501 { try event(f, "message", UInt64(index), fields: message("m\(index)", text: "Message \(index)")) }
        let place = ChatPlace()
        func shown() -> [String?] { place.follow(f.client.activitySnapshot(f.target)?.messages ?? []).map(\.messageId) }
        XCTAssertEqual([shown().first, shown().last], ["m2", "m501"])
        place.stands(0); place.stands(5000)
        for index in 502...510 { try event(f, "message", UInt64(index), fields: message("m\(index)", text: "Message \(index)")) }
        XCTAssertEqual(f.client.activitySnapshot(f.target)?.messages.first?.messageId, "m11")
        XCTAssertEqual(shown(), (2...510).map { "m\($0)" })
        XCTAssertEqual(place.news, "9 new messages")
        place.stands(10)
        XCTAssertEqual(shown().first, "m11"); XCTAssertNil(place.news)
    }

    /// The chat gives its messages to the lists as it shows them. A list loads older ones when its end is in sight,
    /// also while the chat stays at its newest.
    @MainActor
    func testTheListsFillFromTheChatAndLoadOlderMessages() throws {
        final class Hub: ObservableObject {}
        struct Page: View {
            @ObservedObject var hub: Hub
            @ObservedObject var recall: ChatRecall
            let client: AtemSessionClient, target: AtemSessionTarget, help = noHelp
            var body: some View {
                HStack(spacing: 0) {
                    AgentChatTimeline(client: client, target: target, help: help, recall: recall)
                    if let list = recall.list { EarlierPanel(recall, list: list, agent: "Codex", client: client, target: target).id(list) }
                }
            }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub(), store = EarlierMessages(), recall = ChatRecall(prompt: .constant(""), store: store)
        store.use(account: "account-a"); recall.show(f.target); recall.name = "Setup"
        let chat = EarlierMessages.ChatID(f.target)
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, recall: recall, client: f.client, target: f.target))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ done: () -> Bool = { false }) {
            for _ in 0..<20 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        var sequence: UInt64 = 1
        func add(_ ids: ClosedRange<Int>, page pageID: String? = nil, more: Bool) throws {
            for index in ids {
                var fields = message("m\(index)", text: "Message \(index), https://a.com/\(index)", history: true)
                fields["createdAt"] = 1_760_500_000_000 + index * 1000
                fields["role"] = index % 2 == 0 ? "user" : "assistant"
                fields["page_id"] = pageID
                try event(f, "message", sequence, fields: fields); sequence += 1
            }
            var page = page(ids.count, selector: pageID == nil ? "newest" : "before")
            page["end"] = !more; page["next"] = more ? "cursor-\(sequence)" : nil
            var fields: [String: Any] = ["page": page]; fields["page_id"] = pageID
            try event(f, "history_end", sequence, fields: fields); sequence += 1
        }
        var asked: [AgentChatWire] { f.chats.filter { $0.op == "history" } }

        settle { !f.chats.isEmpty }
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try add(101...140, more: true)
        settle { store.chat(chat).messages.count == 20 }
        XCTAssertEqual(store.chat(chat).messages.first?.text, "Message 140, https://a.com/140")
        XCTAssertEqual(store.chat(chat).links.map(\.from).prefix(2), [.you, .agent])
        settle()
        XCTAssertEqual(asked.count, 0)

        recall.open(.links); settle()
        XCTAssertEqual(asked.count, 0, "its end isn't in sight")
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func turnToTheEnd() throws {
            for _ in 0..<4 {
                let list = try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.last)
                list.contentView.scroll(to: NSPoint(x: 0, y: (list.documentView?.frame.height ?? 0) - list.contentView.bounds.height)); settle()
            }
        }
        try turnToTheEnd()
        XCTAssertEqual(asked.map(\.before), ["m101"])
        try add(61...100, page: try XCTUnwrap(asked.last?.page_id), more: true); settle()
        XCTAssertEqual(store.chat(chat).links.count, 80)
        XCTAssertEqual(asked.count, 1, "the older ones pushed the end out of sight")

        recall.open(.history); settle()
        XCTAssertEqual(asked.count, 1)
        try turnToTheEnd()
        XCTAssertEqual(asked.count, 2)
        try add(41...60, page: try XCTUnwrap(asked.last?.page_id), more: false); settle()
        try turnToTheEnd()
        XCTAssertEqual(asked.count, 2, "there are no more")
        XCTAssertEqual(store.chat(chat).links.count, 100)
    }

    /// The list becomes shorter as the message box grows. One answer can be a hundred times as long as the next.
    @MainActor
    func testTheChatStaysInSightWhileTheMessageBoxGrows() throws {
        final class Hub: ObservableObject { @Published var box: CGFloat = 24 }
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, help = noHelp
            var body: some View {
                VStack(spacing: 0) {
                    AgentChatTimeline(client: client, target: target, help: help)
                    Color.clear.frame(height: hub.box)
                }
            }
        }
        _ = NSApplication.shared
        let lengths = [0, 7, 10, 6, 2, 300, 900, 5, 1, 8, 400]
        // Four messages fit the window until a question's card takes most of it. Before macOS 26 they then stand at the top.
        var counts = [12, 50]
        if #available(macOS 26, *) { counts.insert(4, at: 0) }
        for count in counts {
            let f = SessionFixture(); try f.ready()
            let hub = Hub()
            f.client.onChange = { hub.objectWillChange.send() }
            let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            func settle(_ done: () -> Bool = { false }) {
                for _ in 0..<15 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            }
            settle { !f.chats.isEmpty }
            try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
            for index in 1...count {
                try event(f, "message", UInt64(index), fields: message("m\(index)",
                    text: "Message \(index) " + String(repeating: "with more to read ", count: lengths[index % lengths.count]), history: true))
            }
            try event(f, "history_end", UInt64(count + 1), fields: ["page": page(count)])
            settle()

            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            let scroll = try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.first)
            let content = try XCTUnwrap(scroll.documentView), height = content.frame.height
            XCTAssertEqual(height < 500, count == 4); XCTAssertGreaterThan(height, 140)
            for box in [40, 56, 72, 88, 104, 120, 136, 24, 40, 56, 430, 40, 450] as [CGFloat] {
                hub.box = box; settle()
                XCTAssertEqual(content.frame.height, height, "\(count) messages, box \(box)")
                XCTAssertEqual(content.frame.height - scroll.contentView.bounds.maxY, 0, accuracy: 2, "the newest message shows with a box of \(box)")
            }
        }
    }

    /// The card has its size from the start, so nothing moves while the agent's things appear on it.
    @MainActor
    func testTheCanvasStandsInTheChatWhichKeepsItsPlace() throws {
        final class Hub: ObservableObject {}
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, canvas: OpenCanvas, help = noHelp
            var body: some View { AgentChatTimeline(client: client, target: target, help: help, canvas: canvas) }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub(), store = EarlierMessages(), canvas = OpenCanvas(store: store)
        store.use(account: "account-a"); canvas.show(.init(f.target)); canvas.isStill = { false }
        canvas.press(.box)
        canvas.sent("message", as: "r1")
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target, canvas: canvas))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ done: () -> Bool = { false }) {
            for _ in 0..<15 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func scroll() throws -> NSScrollView { try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.first) }
        func height() throws -> CGFloat { try XCTUnwrap(scroll().documentView).frame.height }
        func below() throws -> CGFloat { try height() - scroll().contentView.bounds.maxY }
        var sequence: UInt64 = 1
        func add(_ id: String, _ text: String, history: Bool = false, asked: String? = nil) throws {
            var fields = message(id, text: text, history: history)
            if let asked { (fields["role"], fields["requestId"], fields["origin"]) = ("user", asked, "astation") }
            try event(f, "message", sequence, fields: fields); sequence += 1
            if let messages = f.client.activitySnapshot(f.target)?.messages { canvas.read(messages, writing: false) }
        }
        func box(_ id: String, _ x: Int) -> String { #"{"do":"add","kind":"box","id":"\#(id)","x":\#(x),"y":100,"w":100,"h":80}"# }

        settle { !f.chats.isEmpty }
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "history_end", sequence, fields: ["page": page(0)]); sequence += 1
        settle()
        for index in 1...40 { try add("m\(index)", "Message \(index) " + String(repeating: "with more to read ", count: index * 7 % 11)) }
        try add("ask", "Draw it", asked: "r1"); settle()
        let before = try height()
        try add("a1", "Here it is.\n```canvas\n" + (1...6).map { box("c\($0)", $0 * 120) }.joined(separator: "\n") + "\n```")
        XCTAssertTrue(canvas.isAgentDrawing)
        settle()
        let with = try height()
        XCTAssertGreaterThan(with - before, 280)
        while canvas.isAgentDrawing {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertEqual(try height(), with)
            XCTAssertEqual(try below(), 0, accuracy: 2)
        }

        func press(_ up: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 200, y: up), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                // The menu over the chat asks the app for its current event.
                NSApp.postEvent(event, atStart: true)
                _ = NSApp.nextEvent(matching: .init(type: type), until: .distantPast, inMode: .default, dequeue: true)
                window.sendEvent(event)
            }
            settle()
        }
        XCTAssertFalse(canvas.isOpen)
        try press(180)
        XCTAssertTrue(canvas.isOpen, "the whole card is a button")
        canvas.close()

        // Read further up, below the card.
        for index in 41...70 { try add("m\(index)", "Message \(index) " + String(repeating: "with more to read ", count: 30)) }
        settle()
        func y(_ start: String) throws -> CGFloat {
            let words = try XCTUnwrap(views(hosting).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix(start) })
            return words.convert(NSPoint.zero, to: nil).y
        }
        try scroll().contentView.scroll(to: NSPoint(x: 0, y: height() - 560 - 900)); settle()
        let place = try y("Message 60"), old = try height()
        try add("a2", "Again.\n```canvas\n" + box("c9", 300) + "\n```"); settle()
        XCTAssertLessThan(try height() - old, 200, "the first card is a line now")
        XCTAssertEqual(try y("Message 60"), place, accuracy: 1, "and what one reads below it stays")
        try scroll().contentView.scroll(to: NSPoint(x: 0, y: height() - 560)); settle()
        for index in 71...80 { try add("m\(index)", "Message \(index) " + String(repeating: "with more to read ", count: 30)) }
        try add("a3", "Again.\n```canvas\n" + box("c10", 300) + "\n```"); settle()
        XCTAssertEqual(try below(), 0, accuracy: 2)
    }

    /// Astation's menu opens in place of the system's, and every other click still reaches the messages.
    @MainActor
    func testARightClickOpensAstationsMenuForWhatIsUnderIt() throws {
        let help = ChatHelp(prompt: .constant("")) { _ in throw CancellationError() }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        _ = f.client.readChat(f.target)
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        var own = message("m1", text: "Is it done?", history: true); own["role"] = "user"
        try event(f, "message", 1, fields: own)
        try event(f, "message", 2, fields: message("m2", text: "https://example.org/run passed with pgbackrest", history: true))
        try event(f, "history_end", 3, fields: ["page": page(2)])
        let hosting = NSHostingView(rootView: AgentChatTimeline(client: f.client, target: f.target, help: help))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let fields = views(hosting).compactMap { $0 as? NSTextField }
        let question = try XCTUnwrap(fields.first { $0.stringValue.hasPrefix("Is it") }), answer = try XCTUnwrap(fields.first { $0.stringValue.hasSuffix("pgbackrest") })

        func click(_ type: NSEvent.EventType, _ field: NSView, x: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws -> (view: NSView?, event: NSEvent) {
            let point = field.convert(NSPoint(x: x, y: 8), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            // Taken from the queue, so it is the app's current event.
            NSApp.postEvent(event, atStart: true)
            _ = NSApp.nextEvent(matching: .init(type: type), until: .distantPast, inMode: .default, dequeue: true)
            return (hosting.hitTest(point), event)
        }
        func menu(_ field: NSView, x: CGFloat, _ type: NSEvent.EventType = .rightMouseDown, _ flags: NSEvent.ModifierFlags = []) throws -> [String] {
            let (view, event) = try click(type, field, x: x, flags)
            return try XCTUnwrap(view as? ChatMenuView).menu(for: event)?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
        }
        let whole = ["Copy Message", "Share…", "-", "Listen", "-", "Reply with AI", "Explain with AI"]
        XCTAssertEqual(try menu(answer, x: 200), whole)
        XCTAssertEqual(try menu(answer, x: 200, .leftMouseDown, .control), whole)
        XCTAssertEqual(try menu(answer, x: 20), ["Open Link", "Copy Link", "-", "Copy Message", "Share…", "-", "Reply with AI", "Explain with AI"])
        XCTAssertEqual(try menu(question, x: 20), ["Copy Message", "Share…", "-", "Listen", "-", "Explain with AI"])
        XCTAssertTrue(try click(.leftMouseDown, answer, x: 200).view === answer, "selecting works as before")

        answer.selectText(nil)
        let editor = try XCTUnwrap(answer.currentEditor())
        editor.selectedRange = (editor.string as NSString).range(of: "pgbackrest")
        XCTAssertEqual(try menu(answer, x: 200), ["Copy", "Copy Message", "Share…", "-", "Listen to “pgbackrest”", "-", "Reply with AI",
            "Explain “pgbackrest” with AI", "-", "Look Up “pgbackrest”"])
        XCTAssertEqual(try menu(question, x: 20).first, "Copy Message", "the words belong to the other message")

        let (view, event) = try click(.rightMouseDown, answer, x: 200)
        let chosen = try XCTUnwrap((view as? ChatMenuView)?.menu(for: event)), explain = try XCTUnwrap(chosen.items.first { $0.title.hasPrefix("Explain") })
        _ = explain.target?.perform(explain.action, with: explain)
        XCTAssertEqual(help.explanation?.words, "pgbackrest")
        XCTAssertEqual(help.explanation?.message, ChatWords(id: "m2", text: "https://example.org/run passed with pgbackrest"))
        XCTAssertEqual(help.explanation?.before, [.init(.person, "Is it done?")])
    }

    /// The explanation takes its room from the chat, whose messages get longer. The one it is about stays in place.
    @MainActor
    func testAClosedChatIsLetGo() throws {
        _ = NSApplication.shared
        weak var help: ChatHelp?
        try autoreleasepool {
            let f = SessionFixture(); try f.ready()
            _ = f.client.readChat(f.target)
            try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
            try event(f, "message", 1, fields: message("m1", text: "Done", history: true))
            try event(f, "history_end", 2, fields: ["page": page(1)])
            let theirs = ChatHelp(prompt: .constant("")) { _ in throw CancellationError() }
            help = theirs
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0
            window.contentView = NSHostingView(rootView: AgentChatTimeline(client: f.client, target: f.target, help: theirs))
            window.orderBack(nil)
            for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            window.contentView = nil
            window.close()
        }
        let end = Date().addingTimeInterval(3)
        while help != nil, Date() < end { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) } }
        XCTAssertNil(help)
    }

    func testTheChatKeepsItsPlaceWhenTheExplanationOpens() throws {
        final class Hub: ObservableObject { @Published var narrow = false }
        let help = ChatHelp(prompt: .constant("")) { _ in throw CancellationError() }
        struct Page: View {
            @ObservedObject var hub: Hub
            let client: AtemSessionClient, target: AtemSessionTarget, help: ChatHelp
            var body: some View {
                AgentChatTimeline(client: client, target: target, help: help, narrow: hub.narrow).padding(.trailing, hub.narrow ? 352 : 0)
            }
        }
        _ = NSApplication.shared
        let f = SessionFixture(); try f.ready()
        let hub = Hub()
        f.client.onChange = { hub.objectWillChange.send() }
        let hosting = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target, help: help))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ done: () -> Bool = { false }) {
            for _ in 0..<15 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        settle { !f.chats.isEmpty }
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        let lengths = [0, 7, 40, 10, 6, 2, 90, 5, 1, 8, 20]
        for index in 1...50 {
            try event(f, "message", UInt64(index), fields: message("m\(index)",
                text: "Message \(index). " + String(repeating: "with more to read ", count: lengths[index % lengths.count]), history: true))
        }
        try event(f, "history_end", 51, fields: ["page": page(50)])
        settle()

        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let scroll = try XCTUnwrap(views(hosting).compactMap { $0 as? NSScrollView }.first), content = try XCTUnwrap(scroll.documentView)
        /// Where the text of message `index` ends, below the top of the window's content.
        func end(_ index: Int) throws -> CGFloat {
            let field = try XCTUnwrap(views(content).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Message \(index). ") })
            return field.convert(field.bounds, to: hosting).maxY
        }
        for (index, place) in [(50, nil), (49, nil), (30, 300), (20, 500), (6, 100)] as [(Int, CGFloat?)] {
            if let place {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + (try end(index)) - place)); settle()
            }
            let before = try end(index), height = content.frame.height
            help.explain(ChatWords(id: "m\(index)", text: "x"), words: nil, before: [])
            hub.narrow = true; settle()
            XCTAssertGreaterThan(content.frame.height, height * 1.3)
            XCTAssertEqual(try end(index), before, accuracy: 2, "message \(index), opened")
            help.closeExplanation()
            hub.narrow = false; settle()
            XCTAssertEqual(try end(index), before, accuracy: 2, "message \(index), closed")
            XCTAssertEqual(content.frame.height, height)
        }
    }

    func testChatTextOpensWebAddressesOnly() throws {
        let text = ChatText.styled("See https://example.org/a_b, `http://10.0.0.5:8080/x?y=1` and [the page](https://example.org/p). README.md isn't one.")
        XCTAssertEqual(text.runs.compactMap(\.link).map(\.absoluteString),
            ["https://example.org/a_b", "http://10.0.0.5:8080/x?y=1", "https://example.org/p"])
        XCTAssertTrue(ChatText.opens(try XCTUnwrap(URL(string: "http://10.0.0.5:8080/x"))))
        for other in ["file:///etc/passwd", "ssh://host", "mailto:a@example.org", "https:///x"] {
            XCTAssertFalse(ChatText.opens(try XCTUnwrap(URL(string: other))), other)
        }
    }

    func testANoteFromClaudeCodeIsNotTheOwnersMessage() throws {
        func sent(_ parts: [String], role: String = "user") throws -> (parts: [String?], notes: [String]) {
            let data: [String: Any] = ["v": 1, "op": "message", "conversationId": "c", "agentId": "a", "messageId": "m", "role": role,
                "parts": parts.enumerated().map { ["id": "p\($0.offset)", "kind": "text", "markdown": $0.element] }]
            let shown = try JSONDecoder().decode(AgentChatWire.self, from: JSONSerialization.data(withJSONObject: data)).shown
            return (shown.parts.map(\.markdown), shown.notes.map(\.summary))
        }
        let note = "<task-notification>\n<status>completed</status>\n<summary>CI is done</summary>\n</task-notification>"
        XCTAssertEqual(try sent([note]).parts, [])
        XCTAssertEqual(try sent([note]).notes, ["CI is done"])
        XCTAssertEqual(try sent([note + "\nMerge it", "please"]).parts, ["Merge it", "please"])
        XCTAssertEqual(try sent(["<system-reminder>\nfor the agent\n</system-reminder>"]).parts, [])
        XCTAssertEqual(try sent([note], role: "assistant").parts, [note])
    }

    func testOverlappingAndRepeatedMiddleHistoryPreservesTheNewestSnapshot() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        var sequence: UInt64 = 1
        for index in 1...100 {
            try event(f, "message", sequence, fields: message("m\(index)", text: "message \(index)", history: index <= 50))
            sequence += 1
            if index == 50 {
                try event(f, "history_end", sequence, fields: ["page": page(50)])
                sequence += 1
            }
        }
        for boundary in [100, 75, 100] {
            let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m\(boundary)"))
            for index in (boundary - 25)..<boundary {
                var older = message("m\(index)", text: "page \(index)", history: true)
                older["page_id"] = pageID
                try event(f, "message", sequence, fields: older); sequence += 1
            }
            try event(f, "history_end", sequence, fields: ["page_id": pageID, "page": page(25, selector: "before")])
            sequence += 1
            XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.compactMap(\.messageId), (51...100).map { "m\($0)" })
        }
    }

    func testHistoryFillsItsRequestedBoundaryWithoutMovingRecoveredMessagesOrNewerVersions() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "message", 1, fields: message("m1", text: "first", history: true))
        try event(f, "message", 2, fields: message("m5", text: "last", history: true))
        try event(f, "history_end", 3, fields: ["page": page(2)])
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m5"))
        for (offset, id) in ["m2", "m3", "m4"].enumerated() {
            var older = message(id, text: "page version", history: true); older["page_id"] = pageID
            try event(f, "message", UInt64(4 + offset), fields: older)
        }
        try event(f, "message", 7, fields: message("m3", text: "new whole message"))
        var recovered = message("recovered", text: "recovered", history: true)
        recovered["after_message_id"] = "m1"
        try event(f, "message", 8, fields: recovered)
        try event(f, "history_end", 9, fields: ["page_id": pageID, "page": page(3, selector: "before")])
        let view = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertEqual(view.messages.compactMap(\.messageId), ["m1", "recovered", "m2", "m3", "m4", "m5"])
        XCTAssertEqual(view.messages.first { $0.messageId == "m3" }?.parts?.first?.markdown, "new whole message")
        XCTAssertEqual(view.reopens, 0)
    }

    func testDisjointHistoryContinuationKeepsTheOriginalBeforeBoundary() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "message", 1, fields: message("m1", text: "first", history: true))
        try event(f, "message", 2, fields: message("m5", text: "last", history: true))
        try event(f, "history_end", 3, fields: ["page": page(2)])
        let first = try XCTUnwrap(f.client.chatHistory(f.target, before: "m5"))
        var older = message("m4", text: "fourth", history: true); older["page_id"] = first
        try event(f, "message", 4, fields: older)
        var more = page(1, selector: "before"); more["end"] = false; more["next"] = "continuation"
        try event(f, "history_end", 5, fields: ["page_id": first, "page": more])
        let second = try XCTUnwrap(f.client.chatHistory(f.target, next: "continuation"))
        for (offset, id) in ["m2", "m3"].enumerated() {
            var message = message(id, text: id, history: true); message["page_id"] = second
            try event(f, "message", UInt64(6 + offset), fields: message)
        }
        try event(f, "history_end", 8, fields: ["page_id": second, "page": page(2, selector: "before")])
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.compactMap(\.messageId), ["m1", "m2", "m3", "m4", "m5"])
    }

    func testRecoveredPredecessorArrivingOnOlderPageReordersItsWholeChain() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "message", 1, fields: message("m5", text: "last", history: true))
        try event(f, "history_end", 2, fields: ["page": page(1)])
        var first = message("r1", text: "recovered", history: true)
        first["after_message_id"] = "m2"
        try event(f, "message", 3, fields: first)
        var second = message("r2", text: "chained", history: true)
        second["after_message_id"] = "r1"
        try event(f, "message", 4, fields: second)
        try event(f, "message", 5, fields: message("r1", text: "new whole message"))
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.compactMap(\.messageId), ["r1", "r2", "m5"])
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m5"))
        for (offset, id) in ["m2", "m3", "m4"].enumerated() {
            var older = message(id, text: "older", history: true); older["page_id"] = pageID
            try event(f, "message", UInt64(6 + offset), fields: older)
        }
        try event(f, "history_end", 9, fields: ["page_id": pageID, "page": page(3, selector: "before")])
        let view = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertEqual(view.messages.compactMap(\.messageId), ["m2", "r1", "r2", "m3", "m4", "m5"])
        XCTAssertEqual(view.messages.first { $0.messageId == "r1" }?.parts?.first?.markdown, "new whole message")
        XCTAssertEqual(view.reopens, 0)
    }

    func testRecoveredChainsResolveWhenTheirAnchorArrivesLiveAndCyclesStayBounded() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "history_end", 1, fields: ["page": page(0)])
        for (offset, pair) in [("r2", "r1"), ("r1", "m1"), ("cycle1", "cycle2"), ("cycle2", "cycle1")].enumerated() {
            var recovered = message(pair.0, text: pair.0, history: true)
            recovered["after_message_id"] = pair.1
            try event(f, "message", UInt64(2 + offset), fields: recovered)
        }
        try event(f, "message", 6, fields: message("m1", text: "anchor"))
        let view = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertEqual(view.messages.compactMap(\.messageId), ["cycle1", "cycle2", "m1", "r1", "r2"])
        XCTAssertFalse(view.closed)
        XCTAssertEqual(view.reopens, 0)
    }

    func testRecoveredOlderAnchorNeverMovesTheNewestFiftyMessagesBackInTime() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "message", 1, fields: message("m5", text: "initial", history: true))
        try event(f, "history_end", 2, fields: ["page": page(1)])
        var recovered = message("r", text: "recovered", history: true)
        recovered["after_message_id"] = "m2"
        try event(f, "message", 3, fields: recovered)
        for index in 6...65 { try event(f, "message", UInt64(index - 2), fields: message("m\(index)", text: "live")) }
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m5"))
        for (offset, id) in ["m2", "m3", "m4"].enumerated() {
            var older = message(id, text: "older", history: true); older["page_id"] = pageID
            try event(f, "message", UInt64(64 + offset), fields: older)
        }
        try event(f, "history_end", 67, fields: ["page_id": pageID, "page": page(3, selector: "before")])
        let snapshot = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertEqual(snapshot.messages.compactMap(\.messageId), (16...65).map { "m\($0)" })
        XCTAssertTrue(snapshot.locally_truncated)
        XCTAssertEqual(snapshot.reopens, 0)
    }

    func testOverlappingHistoryUsesExistingAnchorsToFillMultipleGaps() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        for (offset, index) in [1, 4, 7, 10].enumerated() {
            try event(f, "message", UInt64(offset + 1), fields: message("m\(index)", text: "existing", history: true))
        }
        try event(f, "history_end", 5, fields: ["page": page(4)])
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m10"))
        for index in 2...9 {
            var older = message("m\(index)", text: "page", history: true); older["page_id"] = pageID
            try event(f, "message", UInt64(index + 4), fields: older)
        }
        try event(f, "history_end", 14, fields: ["page_id": pageID, "page": page(8, selector: "before")])
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.compactMap(\.messageId), (1...10).map { "m\($0)" })
    }

    func testMissingHistoryBoundaryIsUnconfirmedAndNeverAnEmptyCompletedHistory() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        f.time = 10; f.client.tick()
        let snapshot = try XCTUnwrap(f.client.chatSnapshot(f.target))
        XCTAssertFalse(snapshot.loaded)
        XCTAssertTrue(snapshot.closed)
        XCTAssertEqual(snapshot.error, "history_unconfirmed")
        _ = f.client.readChat(f.target)
        XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 1, "Polling cannot create an endless reconnect loop")
    }

    func testAWelcomeMayListAsManyFeaturesAsTheCoreAllows() throws {
        let known = AtemSessionWire.features.sorted()
        let extra = (0..<64).map { "host.extra\($0)" }
        let f = SessionFixture()
        try f.handshake(features: known + extra.prefix(64 - known.count)); try f.snapshot()
        XCTAssertEqual(f.client.phase, .ready)
        XCTAssertEqual(f.client.features, AtemSessionWire.features)
        XCTAssertThrowsError(try SessionFixture().handshake(features: known + extra.prefix(65 - known.count)))
    }

    func testUnadvertisedFeaturesDoNotSendMutationsOrLookups() throws {
        let f = SessionFixture()
        try f.handshake(features: ["chat.history_end", "chat.history", "chat.future"]); try f.snapshot()
        XCTAssertEqual(f.client.features, ["chat.history_end", "chat.history"])
        let approval = try f.approval()
        XCTAssertFalse(f.client.canAnswer(approval))
        XCTAssertNil(f.client.answerApproval(approval, decision: .allowOnce))
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "requires atomic send"))
        XCTAssertNil(f.client.chatHistory(f.target, turn: "turn-1"))
        XCTAssertFalse(f.sent.contains { $0.op == "submit" })
    }

    func testCompletedReceiptGroupsUpdatedReplyCoverageWithoutReexecuting() throws {
        let f = SessionFixture(); try f.ready()
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "prompt", text: "inspect"))
        var receipt = AtemSessionMessage(op: "receipt")
        receipt.target = f.target; receipt.request_id = request; receipt.kind = "prompt"
        receipt.state = .completed; receipt.detail = "done"; receipt.updated_at = 101
        receipt.result = AtemSessionResult(turn_id: "turn-1", user_message_id: "user-1", outcome: "done",
            reply_message_ids: [], more: false, replies: "unavailable")
        try f.receive(receipt)
        receipt.result = AtemSessionResult(turn_id: "turn-1", user_message_id: "user-1", outcome: "done",
            reply_message_ids: ["reply-1"], more: true, replies: "partial")
        try f.receive(receipt)
        XCTAssertEqual(f.client.latestReceipt?.result?.reply_message_ids, ["reply-1"])
        XCTAssertEqual(f.client.phase, .ready)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        let saved = String(decoding: try JSONEncoder().encode(f.disk.state), as: UTF8.self)
        XCTAssertFalse(saved.contains("inspect"))
        receipt.result = AtemSessionResult(turn_id: "different-turn", user_message_id: "user-1", outcome: "done",
            reply_message_ids: [], more: false, replies: "unavailable")
        try f.receive(receipt)
        XCTAssertEqual(f.client.phase, .failed, "A final outcome cannot change identity")
    }

    func testFreshRegistrySnapshotCannotRestoreAFormerControllersLease() throws {
        let f = SessionFixture(); try f.ready(); try f.takeControl()
        f.client.refresh()
        try f.snapshot(sequence: 3)
        XCTAssertFalse(f.client.controls(f.target), "A fresh snapshot says there is no holder")
    }

    func testR9CountersRefuseFractionalSpellingsBeforeFoundationCoercion() throws {
        for (field, value) in [("revision", "9.0"), ("revision", "9e0")] {
            let raw = "{\"type\":\"session\",\"data\":{\"v\":1,\"op\":\"hello\",\"id\":\"11111111-1111-4111-8111-000000000001\",\"\(field)\":\(value)}}"
            XCTAssertThrowsError(try AstationMessage.decodePacket(Data(raw.utf8)))
        }
    }
}

extension AtemR9PresentationTests {
    private func api(_ f: SessionFixture) throws -> LocalControlAPI {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(String(repeating: "ab", count: 32).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let inbox = ApprovalInbox(); inbox.sync(sourceID: "host", client: f.client, host: "Genie")
        return LocalControlAPI(key: try LocalAPIKey(file: file.path), clients: { ["host": f.client] },
            inbox: inbox, records: { f.disk.state.requests })
    }

    private func post(_ api: LocalControlAPI, _ f: SessionFixture, _ path: String,
                      _ fields: [String: Any] = [:]) throws -> LocalAPIResponse {
        var input = fields
        input["client_id"] = "host"
        input["target"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.target))
        return api.handle(method: .POST, path: "/api/v1/" + path, body: try JSONSerialization.data(withJSONObject: input))
    }

    func testAPISendRenewReleaseAndOwnershipUseTheR9SessionService() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        let status = api.handle(method: .GET, path: "/api/v1/status", body: Data())
        XCTAssertEqual((try JSONSerialization.jsonObject(with: status.body) as? [String: String])?["session_contract"], "r9")
        let request = UUID().uuidString.lowercased()
        XCTAssertEqual(try post(api, f, "sessions/submit", ["request_id": request, "kind": "prompt", "text": "inspect"]).status, .accepted)
        XCTAssertEqual(f.sent.last?.acquire, true)
        try admit(f, request)
        XCTAssertEqual(f.client.controlOwner(for: f.target), "api:local-api")
        XCTAssertEqual(try post(api, f, "sessions/renew", ["operator_id": "another-script"]).status, .conflict)
        f.time = 5
        XCTAssertEqual(try post(api, f, "sessions/renew").status, .accepted)
        try f.lease(replyTo: XCTUnwrap(f.sent.last).id)
        XCTAssertEqual(f.client.controlDeadline(for: f.target), 20)
        XCTAssertEqual(try post(api, f, "sessions/release").status, .ok)
        XCTAssertNil(f.client.controlOwner(for: f.target))
        XCTAssertEqual(f.sent.last?.op, "release")
    }

    func testAPITakeoverRejectsStaleConfirmationBeforeResending() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        let request = UUID().uuidString.lowercased()
        let fields: [String: Any] = ["request_id": request, "kind": "prompt", "text": "review"]
        XCTAssertEqual(try post(api, f, "sessions/submit", fields).status, .accepted)
        let holder = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 7)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = f.sent.last?.id; refusal.code = "lease_held"; refusal.controller = holder
        try f.receive(refusal)
        var retry = fields; retry["takeover"] = true
        retry["expected_controller"] = ["controller_session": holder.controller_session, "lease_epoch": 6]
        XCTAssertEqual(try post(api, f, "sessions/submit", retry).status, .conflict)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 1)
        retry["expected_controller"] = ["controller_session": holder.controller_session, "lease_epoch": 7]
        XCTAssertEqual(try post(api, f, "sessions/submit", retry).status, .accepted)
        XCTAssertEqual(f.sent.last?.expected_controller, holder)
        try admit(f, request, epoch: 8)
        XCTAssertEqual(try post(api, f, "sessions/submit", retry).status, .accepted)
        XCTAssertEqual(f.sent.filter { $0.op == "submit" }.count, 2)
    }

    func testAPIReadsOrderedHistoryWithExplicitPendingAndCompletedPages() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        let opening = try post(api, f, "chat/read")
        XCTAssertEqual(opening.status, .ok)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: opening.body) as? [String: Any])?["loaded"] as? Bool, false)
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try event(f, "history_end", 1, fields: ["page": page(0)])
        let response = try post(api, f, "chat/history", ["before": "m1"])
        XCTAssertEqual(response.status, .accepted)
        let pageID = try XCTUnwrap((JSONSerialization.jsonObject(with: response.body) as? [String: String])?["page_id"])
        let pending = try post(api, f, "chat/page", ["page_id": pageID])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: pending.body) as? [String: Any])?["pending"] as? Bool, true)
        var earlier = message("m0", text: "earlier", history: true); earlier["page_id"] = pageID
        try event(f, "message", 2, fields: earlier)
        try event(f, "history_end", 3, fields: ["page_id": pageID, "page": page(1, selector: "before")])
        let complete = try post(api, f, "chat/page", ["page_id": pageID])
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: complete.body) as? [String: Any])
        XCTAssertEqual(decoded["pending"] as? Bool, false)
        XCTAssertEqual((decoded["messages"] as? [[String: Any]])?.first?["messageId"] as? String, "m0")
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" || $0.op == "submit" })
        XCTAssertEqual(try post(api, f, "chat/history", ["before": "m0", "turn_id": "turn-1"]).status, .conflict)
    }

    func testUnsupportedAtemIsHiddenAndNeverFallsBackOrRetriesOnATimer() throws {
        let f = SessionFixture(); try f.ready()
        let api = try api(f)
        var error = AtemSessionMessage(op: "error"); error.code = "unsupported_version"
        try f.receive(error)
        XCTAssertTrue(f.client.unsupportedVersion)
        XCTAssertTrue(f.client.status.contains("Upgrade Atem"))
        let list = api.handle(method: .GET, path: "/api/v1/sessions", body: Data())
        XCTAssertEqual((try JSONSerialization.jsonObject(with: list.body) as? [Any])?.count, 0)
        let count = f.sent.count
        f.time = 30; f.client.tick()
        XCTAssertEqual(f.sent.count, count)
        XCTAssertNil(f.client.submit(f.target, kind: "prompt", text: "never send"))
    }
}

extension AtemR9PresentationTests {
    func testNativeActivityReadsTheRetainedTimelineWithoutExpandingTheAPISnapshotOrTakingControl() throws {
        let f = SessionFixture()
        try f.handshake(permissions: ["view"]); try f.snapshot()
        XCTAssertNotNil(f.client.readChat(f.target))
        try event(f, "opened", 0, fields: ["status": ["state": "working", "since": 1_760_500_000_000]])
        try event(f, "history_end", 1, fields: ["page": page(0)])
        for index in 1...70 {
            try event(f, "message", UInt64(index + 1), fields: message("m\(index)", text: "**Step \(index)**\n\n[Details](https://example.com)"))
        }
        let activity = try XCTUnwrap(f.client.activitySnapshot(f.target))
        XCTAssertEqual(activity.messages.count, 70)
        XCTAssertEqual(activity.messages.first?.messageId, "m1")
        XCTAssertEqual(activity.messages.last?.messageId, "m70")
        XCTAssertFalse(activity.locally_truncated)
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.messages.count, 50)
        XCTAssertTrue(f.client.chatSnapshot(f.target)?.locally_truncated == true)
        let pageID = try XCTUnwrap(f.client.chatHistory(f.target, before: "m1"))
        var older = message("m0", text: "Earlier activity", history: true)
        older["page_id"] = pageID
        try event(f, "message", 72, fields: older)
        try event(f, "history_end", 73, fields: ["page_id": pageID, "page": page(1, selector: "before")])
        XCTAssertEqual(f.client.activitySnapshot(f.target)?.messages.first?.messageId, "m0")
        XCTAssertEqual(f.chats.filter { $0.op == "open" }.count, 1, "Activity shares the existing ordered subscription")
        XCTAssertFalse(f.sent.contains { ["acquire", "renew", "submit"].contains($0.op) })
        f.source = nil; f.client.connectionChanged()
        XCTAssertNil(f.client.activitySnapshot(f.target), "Disconnects must hide the old target's content")
    }

    func testHistoryContentLimitIsMeasuredWithoutTrustingThePageDeclaration() throws {
        let f = SessionFixture(); try f.ready()
        try event(f, "opened", 0, fields: ["status": ["state": "ready", "since": 1_760_500_000_000]])
        for sequence in UInt64(1)...3 {
            try event(f, "message", sequence, fields: message("m\(sequence)", text: String(repeating: "a", count: 100_000), history: true))
        }
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.error, "invalid_chat_message")
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.closed, true)
        XCTAssertEqual(f.chats.last?.op, "close")
        XCTAssertFalse(try XCTUnwrap(f.client.chatSnapshot(f.target)).loaded)
    }

    func testLargeFinalResultMetadataCannotBlockOrEvictUnconfirmedRequests() throws {
        let f = SessionFixture()
        let replies = (0..<32).map { "reply-\($0)-" + String(repeating: "a", count: 116) }
        let result = AtemSessionResult(turn_id: "turn-1", user_message_id: "user-1", outcome: "done",
            reply_message_ids: replies, more: false, replies: "complete")
        var records = (0..<1100).map { _ -> AtemSessionRequestRecord in
            let id = UUID().uuidString.lowercased()
            return AtemSessionRequestRecord(requestId: id, target: f.target, kind: "prompt", digest: String(repeating: "a", count: 64),
                receipt: AtemSessionReceipt(request_id: id, target: f.target, kind: "prompt", state: .completed,
                    detail: "done", updated_at: 1, result: result))
        }
        let uncertain = UUID().uuidString.lowercased()
        records.append(AtemSessionRequestRecord(requestId: uncertain, target: f.target, kind: "prompt", digest: String(repeating: "b", count: 64)))
        let journal = AtemSessionJournal(save: { state in
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(state).count, 4_194_304)
        })
        try journal.update { $0.requests = records }
        XCTAssertLessThan(journal.snapshot.requests.count, records.count)
        XCTAssertTrue(journal.snapshot.requests.contains { $0.requestId == uncertain })
        XCTAssertFalse(AtemSessionJournal(load: { journal.snapshot }).loadFailed)
    }
}

/// Session v1 `session.model` and the descriptor's optional `model`, `models` and `sign_in`
/// (Atem designs/agent-auth.md §4, §5).
final class AtemSessionModelTests: XCTestCase {
    private func descriptor(activity: String = "ready", extra: [String: Any]) throws -> AtemSessionDescriptor {
        var json: [String: Any] = ["session_id": sessionID, "process_gen": processID, "provider": "claude", "cwd_label": "Atem",
            "state": "running", "activity": activity, "activity_since": 1_760_500_000_000, "controller": NSNull(),
            "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1_760_490_000_000]
        json.merge(extra) { _, new in new }
        return try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testDescriptorCarriesModelsAndSignInOnlyWithinTheirRules() throws {
        let plain = try descriptor(extra: [:])
        XCTAssertNil(plain.model); XCTAssertNil(plain.models); XCTAssertNil(plain.sign_in)
        let plainJSON = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        XCTAssertFalse(plainJSON.contains("model") || plainJSON.contains("sign_in"))

        let full = try descriptor(extra: ["model": "opus[1m]", "models": ["sonnet", "opus[1m]"], "sign_in": "needed",
            "future_field": true])
        XCTAssertEqual(full.model, "opus[1m]")
        XCTAssertEqual(full.models, ["sonnet", "opus[1m]"])
        XCTAssertEqual(full.sign_in, "needed")
        XCTAssertEqual(try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONEncoder().encode(full)), full)

        for bad: [String: Any] in [["model": "opus 4"], ["model": ""], ["models": []], ["models": ["sonnet", "sonnet"]],
                                   ["models": (0...32).map { "m\($0)" }], ["sign_in": "required"],
                                   ["model": String(repeating: "m", count: 129)]] {
            XCTAssertThrowsError(try descriptor(extra: bad), "\(bad)")
        }
    }

    func testModelSwitchNeedsTheFeatureAnOfferedNameTheLeaseAndAnIdleAgent() throws {
        let models: [String: Any] = ["model": "sonnet", "models": ["sonnet", "opus"]]
        let old = SessionFixture()
        try old.handshake(features: AtemSessionWire.features.subtracting(["session.model"]).sorted())
        try old.snapshot(descriptors: [descriptor(extra: models)]); try old.takeControl()
        XCTAssertFalse(old.client.canSubmitModel(old.target))
        XCTAssertNil(old.client.submit(old.target, kind: "model", text: "opus"))

        let f = SessionFixture()
        try f.handshake(); try f.snapshot(descriptors: [descriptor(extra: models)])
        XCTAssertTrue(f.client.canSubmitModel(f.target, model: "opus"))
        XCTAssertNil(f.client.submit(f.target, kind: "model", text: "opus"), "No lease, and a switch never acquires one")
        try f.takeControl()
        XCTAssertNil(f.client.submit(f.target, kind: "model", text: "haiku"))
        let request = try XCTUnwrap(f.client.submit(f.target, kind: "model", text: "opus"))
        let submit = try XCTUnwrap(f.sent.last(where: { $0.op == "submit" }))
        XCTAssertEqual(submit.kind, "model")
        XCTAssertEqual(submit.payload, .object(["model": .string("opus")]))
        XCTAssertEqual(submit.binding?.lease_epoch, 1)
        XCTAssertNil(submit.acquire)
        XCTAssertNil(submit.deliver)
        XCTAssertEqual(f.client.journal.snapshot.requests.last?.kind, "model")

        var receipt = AtemSessionMessage(op: "receipt")
        receipt.request_id = request; receipt.target = f.target; receipt.kind = "model"
        receipt.state = .completed; receipt.updated_at = 100
        try f.receive(receipt)
        XCTAssertEqual(f.client.journal.snapshot.requests.last?.receipt?.state, .completed)

        let busy = SessionFixture()
        try busy.handshake(); try busy.snapshot(descriptors: [descriptor(activity: "working", extra: models)]); try busy.takeControl()
        XCTAssertFalse(busy.client.canSubmitModel(busy.target))
        XCTAssertNil(busy.client.submit(busy.target, kind: "model", text: "opus"))

        let approving = SessionFixture()
        try approving.handshake(); try approving.snapshot(descriptors: [descriptor(activity: "waiting", extra: models)])
        try approving.takeControl()
        XCTAssertFalse(approving.client.canSubmitModel(approving.target))

        let single = SessionFixture()
        try single.handshake(); try single.snapshot(descriptors: [descriptor(extra: ["model": "sonnet", "models": ["sonnet"]])])
        XCTAssertFalse(single.client.canSubmitModel(single.target))
    }

    func testModelSubmitMessagesValidateTheirPayload() throws {
        var message = AtemSessionMessage(op: "submit")
        message.binding = AtemSessionBinding(target: SessionFixture().target, attachment_gen: attachmentID, lease_epoch: 1)
        message.request_id = "99999999-9999-4999-8999-999999999999"
        message.kind = "model"
        message.payload = .object(["model": .string("opus[1m]")])
        XCTAssertNoThrow(try message.validate())
        for payload: AtemSessionJSON in [.object([:]), .object(["model": .string("opus 4")]),
                                         .object(["model": .string("opus"), "extra": .bool(true)])] {
            message.payload = payload
            XCTAssertThrowsError(try message.validate())
        }
        message.payload = .object(["model": .string("opus")])
        message.binding?.lease_epoch = nil
        XCTAssertThrowsError(try message.validate(), "A model switch needs the held lease")
        message.acquire = true
        XCTAssertThrowsError(try message.validate(), "Only a prompt may acquire with its submission")
    }
}

/// A host that takes files and gives them back: it answers the client's file operations and keeps the bytes.
private final class FileHost {
    let fixture = SessionFixture()
    let sender: ChatFileSender
    var stored: [String: Data] = [:]
    /// What it gives back.
    var kept: [String: Data] = [:]
    var announced: [String: AtemSessionFile] = [:]
    var mostWaiting = 0
    private(set) var read = 0

    init() throws {
        sender = ChatFileSender(now: { [unowned fixture] in fixture.time })
        fixture.files = sender
        try fixture.handshake(remaining: 3_600_000)
        try fixture.snapshot()
    }

    var asked: [AtemSessionMessage] { fixture.sent.filter { $0.op.hasPrefix("file_") } }
    var prompts: [AtemSessionMessage] { fixture.sent.filter { $0.op == "submit" } }
    func files(_ prompt: AtemSessionMessage) -> [String] {
        guard case .array(let ids)? = prompt.payload?["files"] else { return [] }
        return ids.compactMap(\.string)
    }

    /// Answers what was asked since the last call, one message at a time, up to `limit`.
    func answer(_ limit: Int = .max, refusing code: String? = nil) throws {
        var left = limit
        while left > 0, read < fixture.sent.count {
            let waiting = fixture.sent[read...].filter { ["file_put", "file_get"].contains($0.op) }.count
            mostWaiting = max(mostWaiting, waiting)
            let message = fixture.sent[read]
            read += 1
            guard message.op.hasPrefix("file_") else { continue }
            left -= 1
            var reply = AtemSessionMessage(op: code == nil ? "file_state" : "error")
            reply.re = message.id
            if let code { reply.code = code; try fixture.receive(reply); continue }
            if message.op == "file_get" { try fixture.receive(piece(message)); continue }
            let id = try XCTUnwrap(message.file_id ?? message.file?.file_id)
            if let file = message.file { announced[id] = file; stored[id] = stored[id] ?? Data() }
            if message.op == "file_put" {
                XCTAssertEqual(message.offset, UInt64(stored[id]?.count ?? -1))
                let piece = try XCTUnwrap(message.data.flatMap { Data(base64Encoded: $0) })
                XCTAssertLessThanOrEqual(piece.count, 98_304)
                stored[id]?.append(piece)
            }
            if message.op == "file_drop" { stored[id] = nil }
            reply.file_id = id
            reply.received = UInt64(stored[id]?.count ?? 0)
            reply.ready = stored[id] != nil && stored[id]?.count == announced[id].map { Int($0.size) }
            try fixture.receive(reply)
        }
    }

    /// The bytes that a `file_get` asked for.
    func piece(_ asked: AtemSessionMessage) throws -> AtemSessionMessage {
        let whole = try XCTUnwrap(kept[asked.file_id ?? ""]), offset = Int(try XCTUnwrap(asked.offset))
        XCTAssertLessThan(offset, whole.count)
        var reply = AtemSessionMessage(op: "file_data")
        (reply.re, reply.file_id, reply.offset) = (asked.id, asked.file_id, asked.offset)
        reply.data = whole.dropFirst(offset).prefix(98_304).base64EncodedString()
        return reply
    }

    func disconnect() {
        fixture.source = nil
        fixture.client.connectionChanged()
        read = fixture.sent.count
    }

    /// The host's connection goes and comes back.
    func reconnect() throws {
        let source = fixture.source ?? SessionFixture().source!
        disconnect()
        fixture.source = AtemSessionContext(route: RemoteTerminalConnection(clientId: "host", connectionId: "socket-2"),
            account: source.account, device: source.device, pairingSession: source.pairingSession)
        fixture.client.connectionChanged()
        try fixture.handshake(attachment: "33333333-3333-4333-8333-333333333334", remaining: 3_600_000)
        try fixture.snapshot(sequence: 2)
        fixture.client.tick()
    }
}

final class ChatFileSenderTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func file(_ name: String, _ size: Int, isCopy: Bool = false) throws -> ChatFileDraft {
        let url = folder.appendingPathComponent(name)
        try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }).write(to: url)
        return try ChatFileDraft(url, isCopy: isCopy)
    }

    func testAFileIsReadWithItsNameTypeAndDigest() throws {
        let text = try file("notes.txt", 0)
        XCTAssertEqual(text.digest, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(text.mediaType, "text/plain")
        XCTAssertTrue(try file("shot.png", 3).isPicture)
        XCTAssertEqual(try file("core.unknownkind", 3).mediaType, "application/octet-stream")
        // The Mac writes é as two characters; the host takes one.
        let accented = try file("re\u{301}sume\u{301}.pdf", 3)
        XCTAssertEqual(Array(accented.name.utf8), Array("r\u{e9}sum\u{e9}.pdf".utf8))
        XCTAssertThrowsError(try ChatFileDraft(folder)) { XCTAssertEqual($0 as? ChatFileDraft.Refusal, .folder(chatFileName(name: folder.lastPathComponent))) }
        let big = folder.appendingPathComponent("big.tar")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 52_428_801)
        XCTAssertThrowsError(try ChatFileDraft(big)) { XCTAssertEqual($0 as? ChatFileDraft.Refusal, .tooBig("big.tar")) }
        try handle.truncate(atOffset: 52_428_800)
        XCTAssertEqual(try ChatFileDraft(big).size, 52_428_800)
    }

    func testASentPictureKeepsASmallCopy() throws {
        let kept = ChatPictures.folder
        ChatPictures.folder = folder.appendingPathComponent("pictures")
        defer { ChatPictures.folder = kept }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 800, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let url = folder.appendingPathComponent("shot.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        let picture = try ChatFileDraft(url), text = try file("notes.txt", 10)
        for file in [picture, text] { ChatPictures.keep(file) }
        let small = try XCTUnwrap(ChatPictures.url(picture.id).flatMap { try? NSBitmapImageRep(data: Data(contentsOf: $0)) })
        XCTAssertEqual([small.pixelsWide, small.pixelsHigh], [760, 380])
        XCTAssertNil(ChatPictures.url(text.id))
        ChatPictures.removeOld(now: Date().addingTimeInterval(6 * 86_400))
        XCTAssertNotNil(ChatPictures.url(picture.id))
        ChatPictures.removeOld(now: Date().addingTimeInterval(8 * 86_400))
        XCTAssertNil(ChatPictures.url(picture.id))
    }

    private func keepsPicturesHere() {
        let kept = ChatPictures.folder
        ChatPictures.folder = folder.appendingPathComponent("pictures")
        addTeardownBlock { ChatPictures.folder = kept }
    }

    func testASentFileStaysToBeOpened() throws {
        keepsPicturesHere()
        let host = try FileHost(), notes = try file("notes.txt", 300_000, isCopy: true), own = try file("own.sh", 10)
        try FileManager.default.setAttributes([.posixPermissions: 0o755, .immutable: true], ofItemAtPath: own.url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: own.url.path) }
        let bytes = try Data(contentsOf: notes.url)
        for file in [notes, own] { ChatPictures.keep(file) }
        XCTAssertEqual(ChatPictures.original(notes.id)?.lastPathComponent, "notes.txt", "before it is sent")

        host.sender.send("Look at these", files: [notes, own], to: host.fixture.target, through: host.fixture.client)
        try host.answer(1, refusing: "request_id_reused")
        try host.answer()
        let sent = try XCTUnwrap(host.sender.messages.first?.files.map(\.id))
        XCTAssertNotEqual(sent[0], notes.id)
        host.sender.arrived(request: try XCTUnwrap(host.prompts.first?.request_id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: notes.url.path))
        XCTAssertNil(ChatPictures.original(notes.id))
        let opened = try XCTUnwrap(ChatPictures.original(sent[0]))
        XCTAssertEqual(opened.lastPathComponent, "notes.txt")
        XCTAssertEqual(try Data(contentsOf: opened), bytes)
        let rights = try FileManager.default.attributesOfItem(atPath: XCTUnwrap(ChatPictures.original(sent[1])).path)
        XCTAssertEqual(rights[.posixPermissions] as? Int, 0o444, "no app changes or runs it")
        XCTAssertEqual(rights[.immutable] as? Bool, false, "it can go again")

        // An old file sent today stays as long as a new one.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: opened.path)
        ChatPictures.removeOld(now: Date().addingTimeInterval(6 * 86_400))
        XCTAssertEqual(sent.compactMap(ChatPictures.original).count, 2)
        ChatPictures.removeOld(now: Date().addingTimeInterval(8 * 86_400))
        XCTAssertEqual(sent.compactMap(ChatPictures.original), [])
        XCTAssertNil(ChatPictures.original(UUID().uuidString.lowercased()), "from another device")
    }

    func testAFileThatIsNotSentLeavesNothing() throws {
        keepsPicturesHere()
        let copy = try file("a.txt", 10, isCopy: true), own = try file("b.txt", 11)
        for file in [copy, own] { ChatPictures.keep(file) }
        copy.discard()
        XCTAssertNil(ChatPictures.original(copy.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.url.path))
        XCTAssertNotNil(ChatPictures.original(own.id))
        ChatPictures.removeOriginals()
        XCTAssertNil(ChatPictures.original(own.id), "signed out")
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.url.path), "the owner's file stays")
    }

    func testANameIsNeverAPath() throws {
        keepsPicturesHere()
        let url = try file("a.txt", 10).url
        for name in ["../../up.txt", "/etc/hosts", "..", ".", "/", "", "a b.txt", ".env", ".DS_Store", String(repeating: "é", count: 200)] {
            let file = try ChatFileDraft(url, name: name)
            ChatPictures.keep(file)
            let kept = try XCTUnwrap(ChatPictures.original(file.id), name)
            XCTAssertEqual(kept.deletingLastPathComponent().lastPathComponent, file.digest, name)
            XCTAssertEqual(try Data(contentsOf: kept).count, 10, name)
            if ["a b.txt", ".env", ".DS_Store"].contains(name) { XCTAssertEqual(kept.lastPathComponent, name) }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["a.txt", "chat-originals", "chat-records"],
            "nothing beside it")
    }

    private var contents: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("chat-originals").path)) ?? []
    }

    func testTheSameFileIsHereOnce() throws {
        keepsPicturesHere()
        let notes = try file("notes.txt", 10), again = try ChatFileDraft(notes.url), other = try file("copy.log", 10)
        for file in [notes, again, other] { ChatPictures.keep(file) }
        XCTAssertEqual(contents, [notes.digest])
        let kept = try [notes, again, other].map { try XCTUnwrap(ChatPictures.original($0.id)) }
        XCTAssertEqual(kept.map(\.lastPathComponent), ["notes.txt", "notes.txt", "copy.log"])
        let onDisk = try kept.map { try $0.resourceValues(forKeys: [.fileContentIdentifierKey]).fileContentIdentifier }
        XCTAssertNotNil(onDisk[0])
        XCTAssertEqual(Set(onDisk).count, 1, "its two names share their room")
        XCTAssertNotNil(ChatPictures.content(notes.digest))
        XCTAssertNil(ChatPictures.content(try file("else.txt", 11).digest))

        notes.discard()
        ChatPictures.rename(other.id, to: "new")
        for id in [notes.id, other.id] { XCTAssertNil(ChatPictures.original(id)) }
        XCTAssertEqual(ChatPictures.original(again.id), kept[1])
        again.discard()
        XCTAssertEqual(try ChatPictures.original("new").map { try Data(contentsOf: $0) }, try Data(contentsOf: other.url))
        XCTAssertEqual(ChatPictures.content(notes.digest)?.lastPathComponent, "copy.log")
        ChatPictures.remove("new")
        XCTAssertEqual(contents, [], "with its last message")
        XCTAssertNil(ChatPictures.content(notes.digest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.url.path), "the owner's file stays")
    }

    func testAFileGoes7DaysAfterItsNewestMessage() throws {
        keepsPicturesHere()
        let old = try file("notes.txt", 10), new = try ChatFileDraft(old.url), day: TimeInterval = 86_400
        ChatPictures.keep(old)
        for kept in ["chat-originals/" + old.digest, "chat-records/" + old.id] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-5 * day)],
                ofItemAtPath: folder.appendingPathComponent(kept).path)
        }
        ChatPictures.keep(new)
        ChatPictures.removeOld(now: Date().addingTimeInterval(3 * day))
        XCTAssertNil(ChatPictures.original(old.id))
        XCTAssertNotNil(ChatPictures.original(new.id))
        ChatPictures.removeOld(now: Date().addingTimeInterval(8 * day))
        XCTAssertNil(ChatPictures.original(new.id))
        XCTAssertEqual(contents, [])
    }

    func testTheMessageGoesOnceTheHostHasEveryFile() throws {
        let host = try FileHost(), files = [try file("a.bin", 1_000_000), try file("empty.txt", 0), try file("c.png", 98_304, isCopy: true)]
        host.sender.send("Look at these", files: files, to: host.fixture.target, through: host.fixture.client)
        XCTAssertTrue(host.prompts.isEmpty)
        try host.answer()
        XCTAssertLessThanOrEqual(host.mostWaiting, 4)
        for file in files { XCTAssertEqual(host.stored[file.id], try Data(contentsOf: file.url)) }
        let prompt = try XCTUnwrap(host.prompts.first)
        XCTAssertEqual(host.prompts.count, 1)
        XCTAssertEqual(prompt.payload?["text"]?.string, "Look at these")
        XCTAssertEqual(host.files(prompt), files.map(\.id))
        XCTAssertEqual(host.sender.messages.first?.received, 1_098_304)
        XCTAssertEqual(host.sender.messages.first?.canCancel, false)

        try host.fixture.receipt(XCTUnwrap(prompt.request_id), state: .accepted)
        host.fixture.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .sent)
        host.sender.arrived(request: try XCTUnwrap(prompt.request_id))
        XCTAssertTrue(host.sender.messages.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[2].url.path), "our own copy goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].url.path), "the owner's file stays")
    }

    func testAMessageWithoutFilesDoesNotWaitForAnothersFiles() throws {
        let host = try FileHost(), file = try file("a.bin", 1_000_000)
        host.sender.send("Look at this", files: [file], to: host.fixture.target, through: host.fixture.client)
        try host.answer(4)
        host.sender.send("And stop the server", files: [], to: host.fixture.target, through: host.fixture.client)
        XCTAssertEqual(host.prompts.map { $0.payload?["text"]?.string }, ["And stop the server"])
        XCTAssertNil(host.prompts.first?.payload?["files"])
        XCTAssertEqual(host.prompts.first?.deliver, "queue")
        try host.answer()
        XCTAssertEqual(host.stored[file.id], try Data(contentsOf: file.url), "the upload went on")
        XCTAssertEqual(host.asked.filter { $0.op == "file_open" }.count, 1)
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertEqual(host.prompts.last?.deliver, "queue")
    }

    func testWhatAWorkingAgentGotWaitsUntilTheChatShowsIt() throws {
        let host = try FileHost(), f = host.fixture
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(activity: "working")])
        for text in ["Also the linter", "And the tests"] {
            host.sender.send(text, files: [], to: f.target, through: f.client)
            let request = try XCTUnwrap(host.prompts.last?.request_id)
            try f.receipt(request, state: .accepted); f.client.tick()
            XCTAssertEqual(host.sender.messages.last?.state, .sent)
            try f.receipt(request, state: .completed, detail: "delivered while busy", time: 101); f.client.tick()
        }
        XCTAssertEqual(host.sender.messages.map(\.state), [.queued, .queued])
        XCTAssertEqual(host.sender.messages.map(\.canCancel), [false, false])
        host.sender.arrived(request: try XCTUnwrap(host.prompts.first?.request_id))
        XCTAssertEqual(host.sender.messages.map(\.text), ["And the tests"])
        // The turn is over, so the agent has read it.
        try f.snapshot(sequence: 3); f.client.tick()
        XCTAssertTrue(host.sender.messages.isEmpty)
        // It had the message, whatever became of its turn.
        host.sender.send("One more", files: [], to: f.target, through: f.client)
        try f.receipt(XCTUnwrap(host.prompts.last?.request_id), state: .outcome_unknown, detail: "the host restarted"); f.client.tick()
        XCTAssertTrue(host.sender.messages.isEmpty)
    }

    func testARefusedMessageStaysWithTheHostsReason() throws {
        let host = try FileHost(), f = host.fixture
        let id = host.sender.send("Run it", files: [], to: f.target, through: f.client)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[0].id; refusal.code = "busy"; refusal.detail = "an approval is waiting; answer it, then send"
        try f.receive(refusal); f.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .failed("An approval is waiting; answer it, then send."))
        XCTAssertEqual(f.client.status, AtemSessionClient.viewing, "the chat says it")
        host.sender.retry(id, through: f.client)
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertNotEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        try f.receipt(XCTUnwrap(host.prompts[1].request_id), state: .rejected, detail: "could not write to the terminal"); f.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .failed("Could not write to the terminal."))
        host.sender.retry(id, through: f.client)
        try f.receipt(XCTUnwrap(host.prompts[2].request_id), state: .outcome_unknown, detail: "write interrupted"); f.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .failed("It isn’t clear whether the agent got this message."))
        XCTAssertEqual(host.sender.cancel(id, through: f.client)?.text, "Run it")
    }

    func testARefusalWithoutWordsSaysWhatAstationKnows() throws {
        let host = try FileHost(), f = host.fixture
        let general = "The host didn’t take this message. Try again."
        for (text, code, detail, shown) in [
            ("Hello", "invalid_request", "the text is too long", "The text is too long."),
            ("/model opus", "invalid_request", nil, "Commands can’t be sent from the chat yet."),
            ("Hello", "invalid_request", nil, general),
            ("/model opus", "receipt_limit", nil, general),
        ] as [(String, String, String?, String)] {
            let id = host.sender.send(text, files: [], to: f.target, through: f.client)
            var refusal = AtemSessionMessage(op: "error")
            refusal.re = host.prompts.last?.id; refusal.code = code; refusal.detail = detail
            try f.receive(refusal); f.client.tick()
            XCTAssertEqual(host.sender.messages.last?.state, .failed(shown), "\(text), \(code)")
            _ = host.sender.cancel(id, through: f.client)
        }
    }

    func testOnlyAMessageMayWaitOnTheHost() throws {
        let host = try FileHost(), f = host.fixture
        for text in ["/compact", "Go on"] {
            let id = host.sender.send(text, files: [], to: f.target, through: f.client)
            var refusal = AtemSessionMessage(op: "error")
            refusal.re = host.prompts.last?.id; refusal.code = "busy"
            try f.receive(refusal); f.client.tick()
            _ = host.sender.cancel(id, through: f.client)
        }
        XCTAssertEqual(host.prompts.map(\.deliver), [nil, "queue"])

        let old = SessionFixture()
        try old.handshake(features: AtemSessionWire.features.subtracting(["chat.queue"]).sorted()); try old.snapshot()
        XCTAssertNotNil(old.client.submit(old.target, kind: "prompt", text: "Go on"))
        XCTAssertNil(old.sent.last?.deliver)
    }

    func testAnAgentThatIsGoneAnswersForWhatWaited() throws {
        for known in [true, false] {
            let host = try FileHost(), f = host.fixture
            host.sender.send("Go on", files: [], to: f.target, through: f.client)
            let request = try XCTUnwrap(host.prompts.first?.request_id)
            try f.receipt(request, state: .accepted); f.client.tick()
            try f.snapshot(sequence: 2, descriptors: [])
            f.time = 5; f.client.tick()
            let query = try XCTUnwrap(f.sent.last { $0.op == "receipt_query" })
            XCTAssertEqual(query.binding?.target, f.target)
            XCTAssertEqual(query.request_ids, [request])
            var reply = AtemSessionMessage(op: known ? "receipts" : "error")
            reply.re = query.id
            if known {
                reply.receipts = [AtemSessionReceipt(request_id: request, target: f.target, kind: "prompt", state: .rejected,
                    detail: "the session ended; not sent", updated_at: 101)]
            } else { reply.code = "unknown_session" }
            try f.receive(reply); f.client.tick()
            XCTAssertEqual(host.sender.messages.first?.state, known ? .back("The session ended; not sent.")
                : .failed("It isn’t clear whether the agent got this message."))
            f.time = 10; f.client.tick()
            XCTAssertEqual(f.sent.filter { $0.op == "receipt_query" }.count, 1)
        }
    }

    func testAnotherAccountStartsWithNothing() throws {
        let host = try FileHost(), file = try file("a.bin", 300_000, isCopy: true)
        host.sender.send("text", files: [file], to: host.fixture.target, through: host.fixture.client)
        host.sender.clear()
        try host.answer(); host.fixture.client.tick()
        XCTAssertTrue(host.sender.messages.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(host.asked.count, 1, "nothing goes on")
    }

    func testALostConnectionGoesOnWhereTheHostIs() throws {
        let host = try FileHost(), file = try file("a.bin", 1_000_000)
        host.sender.send("", files: [file], to: host.fixture.target, through: host.fixture.client)
        try host.answer(4)
        XCTAssertEqual(host.sender.messages.first?.received, 294_912)
        try host.reconnect()
        try host.answer()
        XCTAssertEqual(host.stored[file.id], try Data(contentsOf: file.url))
        XCTAssertEqual(host.prompts.count, 1)
        XCTAssertEqual(host.asked.filter { $0.op == "file_open" }.count, 2)
    }

    func testAnUnansweredPieceIsAskedAboutAgain() throws {
        let host = try FileHost(), file = try file("a.bin", 300_000)
        host.sender.send("", files: [file], to: host.fixture.target, through: host.fixture.client)
        try host.answer(1)
        host.fixture.time = 19
        host.fixture.client.tick()
        XCTAssertEqual(host.asked.filter { $0.op == "file_open" }.count, 1)
        host.fixture.time = 21
        host.fixture.client.tick()
        XCTAssertEqual(host.asked.filter { $0.op == "file_open" }.count, 2)
        try host.answer()
        XCTAssertEqual(host.stored[file.id], try Data(contentsOf: file.url))
        XCTAssertEqual(host.prompts.count, 1)
    }

    func testAChangedFileStopsTheMessage() throws {
        let host = try FileHost(), file = try file("a.bin", 300_000)
        let id = host.sender.send("text", files: [file], to: host.fixture.target, through: host.fixture.client)
        try Data(count: 10).write(to: file.url)
        try host.answer()
        XCTAssertEqual(host.sender.messages.first?.state, .failed("a.bin changed. Add it again."))
        XCTAssertEqual(host.sender.cancel(id, through: host.fixture.client)?.text, "text")
        XCTAssertEqual(host.asked.last?.op, "file_drop")
        XCTAssertTrue(host.prompts.isEmpty)
    }

    func testRefusalsAreShownAndABusyHostIsAskedAgain() throws {
        let host = try FileHost()
        host.sender.send("", files: [try file("a.bin", 10)], to: host.fixture.target, through: host.fixture.client)
        try host.answer(1, refusing: "busy")
        XCTAssertEqual(host.sender.messages.first?.state, .sending)
        host.fixture.time = 3
        host.fixture.client.tick()
        try host.answer(1, refusing: "no_space")
        XCTAssertEqual(host.sender.messages.first?.state, .failed("The host has no room for these files."))
        XCTAssertEqual(host.fixture.client.phase, .ready)
    }

    func testAnotherDeviceInControlAsksBeforeTakingOver() throws {
        let host = try FileHost()
        let id = host.sender.send("text", files: [try file("a.bin", 10)], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        let holder = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 4)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[0].id; refusal.code = "lease_held"; refusal.controller = holder
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .held(holder))
        XCTAssertEqual(host.fixture.client.status, AtemSessionClient.viewing, "The message says it itself")
        host.sender.retry(id, takeover: true, through: host.fixture.client)
        try host.answer()
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        XCTAssertEqual(host.prompts[1].expected_controller, holder)
    }

    func testTakingOverWhenControlCameHereMeanwhile() throws {
        let host = try FileHost()
        let id = host.sender.send("text", files: [try file("a.bin", 10)], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[0].id; refusal.code = "lease_held"
        refusal.controller = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 4)
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
        try host.fixture.takeControl(epoch: 5)
        host.sender.retry(id, takeover: true, through: host.fixture.client)
        try host.answer()
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertNotEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        XCTAssertNil(host.prompts[1].takeover)
        XCTAssertEqual(host.prompts[1].binding?.lease_epoch, 5)
    }

    /// The host refuses the last prompt because the agent has a menu open.
    private func refuseForMenu(_ host: FileHost) throws {
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts.last?.id; refusal.code = "busy"; refusal.detail = "a menu is open in the agent; close it, then send"
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
    }

    private func status(_ host: FileHost, _ sequence: UInt64, menu: Bool?) throws {
        let f = host.fixture
        if sequence == 0 { _ = f.client.readChat(f.target); try f.chat("opened", sequence: 0) }
        let opened = try XCTUnwrap(f.chats.last(where: { $0.op == "open" }))
        var data: [String: Any] = ["v": 1, "op": "status", "conversationId": opened.conversationId, "agentId": sessionID,
            "generation": processID, "sequence": sequence + 1, "state": "ready", "since": 1_760_500_000_000]
        data["menu"] = menu
        guard case .agentChat(let chat) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat", "data": data]))
        else { return XCTFail("chat") }
        f.client.receiveChat(chat, from: f.route)
        XCTAssertEqual(f.client.chatSnapshot(f.target)?.status?.menu, menu)
    }

    func testAMenuIsClosedBeforeTheMessageGoes() throws {
        let host = try FileHost(), f = host.fixture
        try status(host, 0, menu: true)
        let id = host.sender.send("Go on", files: [], to: f.target, through: f.client)
        try refuseForMenu(host)
        XCTAssertEqual(host.sender.messages.first?.state, .menu)
        XCTAssertEqual(host.sender.messages.first?.canCancel, true)
        XCTAssertEqual(host.prompts.count, 1, "only when asked")

        host.sender.retry(id, through: f.client)
        let acquire = try XCTUnwrap(f.sent.last)
        XCTAssertEqual([acquire.op, acquire.takeover.map(String.init)], ["acquire", "false"])
        try f.lease(replyTo: acquire.id)
        f.client.tick(); f.client.tick()
        XCTAssertEqual(host.prompts.map(\.kind), ["prompt", "interrupt"])
        try status(host, 1, menu: nil)
        f.client.tick()
        XCTAssertEqual(host.prompts.count, 2, "the host says when it is done")
        try closed(host)
        XCTAssertEqual(host.prompts.map(\.kind), ["prompt", "interrupt", "prompt"])
        XCTAssertNotEqual(host.prompts[2].request_id, host.prompts[0].request_id)
        XCTAssertEqual(host.prompts[2].payload?["text"]?.string, "Go on")
    }

    private func closed(_ host: FileHost, _ state: AtemReceiptState = .completed, detail: String = "the menu is closed") throws {
        var reply = AtemSessionMessage(op: "receipt")
        reply.request_id = host.prompts.last?.request_id; reply.target = host.fixture.target; reply.kind = "interrupt"
        reply.state = state; reply.detail = detail; reply.updated_at = 100
        try host.fixture.receive(reply)
        host.fixture.client.tick()
    }

    func testWithoutAMenuNothingIsPressed() throws {
        let host = try FileHost(), f = host.fixture
        try status(host, 0, menu: true)
        let id = host.sender.send("Go on", files: [], to: f.target, through: f.client)
        try refuseForMenu(host)
        // Somebody closed it in the terminal. The same request would stop the agent's work now.
        try status(host, 1, menu: nil)
        host.sender.retry(id, through: f.client)
        XCTAssertEqual(host.prompts.map(\.kind), ["prompt", "prompt"])
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" })
    }

    func testAMenuOfAnotherDevicesAgentNeedsTheTakeover() throws {
        let host = try FileHost(), f = host.fixture
        let holder = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 4)
        try status(host, 0, menu: true)
        let id = host.sender.send("Go on", files: [], to: f.target, through: f.client)
        try refuseForMenu(host)
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(controller: holder)])
        host.sender.retry(id, through: f.client)
        XCTAssertEqual(host.sender.messages.first?.state, .held(holder))
        XCTAssertFalse(f.sent.contains { $0.op == "acquire" })
        host.sender.retry(id, takeover: true, through: f.client)
        XCTAssertEqual(f.sent.last?.op, "acquire")
        XCTAssertEqual(f.sent.last?.takeover, true)
    }

    func testAMenuThatStaysOpenSaysSo() throws {
        for refused in [true, false] {
            let host = try FileHost(), f = host.fixture
            try status(host, 0, menu: true)
            try f.takeControl()
            let id = host.sender.send("Go on", files: [], to: f.target, through: f.client)
            try refuseForMenu(host)
            host.sender.retry(id, through: f.client)
            XCTAssertEqual(host.prompts.last?.kind, "interrupt")
            if refused { try closed(host, .rejected, detail: "the menu didn't close; use the terminal") } else {
                f.time += 20
                f.client.tick()
            }
            XCTAssertEqual(host.sender.messages.first?.state, .failed("The menu didn’t close. Close it in the agent’s terminal."))
            XCTAssertEqual(host.prompts.count, 2)
        }
    }

    func testACommandTakesNoFiles() throws {
        let host = try FileHost(), f = host.fixture
        host.sender.send(" /compact", files: [try file("a.bin", 10)], to: f.target, through: f.client)
        XCTAssertEqual(host.sender.messages.first?.state, .failed("A command can’t have files."))
        XCTAssertTrue(host.asked.isEmpty)
        host.sender.send("/compact", files: [], to: f.target, through: f.client)
        try f.receipt(XCTUnwrap(host.prompts.first?.request_id), state: .completed, detail: "sent as a command")
        f.client.tick()
        XCTAssertEqual(host.sender.messages.count, 1, "only the first one waits")
    }

    func testFilesTheHostLetGoAreSentAgainWithTheSameRequest() throws {
        let host = try FileHost(), file = try file("a.bin", 10)
        host.sender.send("text", files: [file], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[0].id; refusal.code = "files_not_ready"; refusal.file_ids = [file.id]
        host.stored = [:]
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
        try host.answer()
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        XCTAssertEqual(host.stored[file.id]?.count, 10)
    }

    func testAFileThatNeedsANewIdentityMakesANewRequest() throws {
        let host = try FileHost(), file = try file("a.bin", 10)
        host.sender.send("text", files: [file], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[0].id; refusal.code = "files_not_ready"; refusal.file_ids = [file.id]
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
        try host.answer(1, refusing: "request_id_reused")
        try host.answer()
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertNotEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        XCTAssertNotEqual(host.files(host.prompts[1]), [file.id])
        XCTAssertEqual(host.files(host.prompts[1]), host.sender.messages.first?.files.map(\.id))
    }

    func testAMessageTheHostMayHaveCanOnlyBeSentAgain() throws {
        let host = try FileHost()
        let id = host.sender.send("text", files: [try file("a.bin", 10)], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        host.fixture.time = 20
        host.fixture.client.tick()
        let unclear = ChatFileSender.Message.State.failed("It isn’t clear whether the host has this message. Try again.")
        XCTAssertEqual(host.sender.messages.first?.state, unclear)
        XCTAssertEqual(host.sender.messages.first?.canCancel, false)
        XCTAssertNil(host.sender.cancel(id, through: host.fixture.client), "sent as a new message, the agent would get it twice")
        host.sender.retry(id, takeover: false, through: host.fixture.client)
        XCTAssertEqual(host.sender.messages.first?.canCancel, false)
        XCTAssertEqual(host.asked.count, 2, "it goes as it was, and asks about no file first")
        XCTAssertEqual(host.prompts.count, 2)
        XCTAssertEqual(host.prompts[1].request_id, host.prompts[0].request_id)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts[1].id; refusal.code = "busy"
        try host.fixture.receive(refusal)
        host.fixture.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .failed("The host didn’t take this message. Try again."))
        XCTAssertEqual(host.sender.cancel(id, through: host.fixture.client)?.text, "text")
    }
}

/// A file of a message that isn't on this device comes from the agent's host.
final class ChatFileFetcherTests: XCTestCase {
    private var folder: URL!
    private var pictures: URL!
    private var host: FileHost!
    private var outcomes: [ChatFileFetcher.Outcome] = []
    private var fetcher: ChatFileFetcher { host.sender.fetcher }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pictures = ChatPictures.folder
        ChatPictures.folder = folder.appendingPathComponent("pictures")
        host = try FileHost()
    }

    override func tearDownWithError() throws {
        ChatPictures.folder = pictures
        try FileManager.default.removeItem(at: folder)
    }

    /// As another device sent it, and the host has it.
    private func sent(_ name: String, _ bytes: Data, digest: String? = nil) -> AgentChatFile {
        let file = AgentChatFile(file_id: UUID().uuidString.lowercased(), name: name, size: UInt64(bytes.count),
            media_type: name.hasSuffix(".png") ? "image/png" : "text/plain", digest: digest ?? ChatFileDraft.digest(hash(bytes)))
        host.kept[file.file_id] = bytes
        return file
    }

    private func hash(_ bytes: Data) -> SHA256 {
        var hash = SHA256()
        hash.update(data: bytes)
        return hash
    }

    private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }) }

    private func get(_ file: AgentChatFile) {
        fetcher.get(file, from: host.fixture.target, through: host.fixture.client) { [weak self] in self?.outcomes.append($0) }
    }

    private var offsets: [UInt64] { host.asked.compactMap(\.offset) }
    private var parts: [String] { (try? FileManager.default.contentsOfDirectory(atPath: ChatPictures.parts.path)) ?? [] }

    private func content(_ file: AgentChatFile) throws -> Data? { try ChatPictures.original(file.file_id).map { try Data(contentsOf: $0) } }

    func testAFileComesInPiecesAndStaysHere() throws {
        let whole = bytes(300_000), file = sent("notes.txt", whole)
        get(file)
        XCTAssertEqual(offsets, [0, 98_304], "two at a time")
        XCTAssertEqual(fetcher.shown, .init(id: file.file_id, percent: 0))
        try host.answer(1)
        XCTAssertEqual(fetcher.shown, .init(id: file.file_id, percent: 32))
        XCTAssertEqual(outcomes, [])
        XCTAssertNil(ChatPictures.original(file.file_id), "half a file isn't one")
        try host.answer()
        XCTAssertEqual(offsets, [0, 98_304, 196_608, 294_912])
        XCTAssertEqual(host.mostWaiting, 2)
        XCTAssertEqual(outcomes, [.here])
        XCTAssertNil(fetcher.shown)
        XCTAssertEqual(try content(file), whole)
        XCTAssertEqual(ChatPictures.original(file.file_id)?.lastPathComponent, "notes.txt")
        XCTAssertEqual(parts, [])

        get(file)
        XCTAssertEqual(outcomes, [.here, .here])
        XCTAssertEqual(offsets.count, 4, "it is here now")
    }

    func testAnEmptyFileNeedsNoRequest() throws {
        let file = sent("empty.txt", Data())
        host.disconnect()
        get(file)
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), Data())
        XCTAssertEqual(host.asked.count, 0)
        get(sent("wrong.txt", Data(), digest: file.digest!.reversed().map(String.init).joined()))
        XCTAssertEqual(outcomes, [.here, .damaged])
        XCTAssertEqual(parts, [])
    }

    func testWhatIsHereUnderAnotherIDIsNotFetched() throws {
        let whole = bytes(20), url = folder.appendingPathComponent("mine.txt")
        try whole.write(to: url)
        let mine = try ChatFileDraft(url)
        ChatPictures.keep(mine)
        let file = sent("theirs.txt", whole), unnamed = AgentChatFile(file_id: mine.id, name: "mine.txt", size: 20, media_type: "text/plain")
        for file in [file, unnamed] { get(file) }
        XCTAssertEqual(outcomes, [.here, .here], "a message of this device needs no digest")
        XCTAssertEqual(host.asked.count, 0)
        XCTAssertEqual(ChatPictures.original(file.file_id)?.lastPathComponent, "theirs.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("chat-originals").path), [mine.digest])
    }

    func testABusyHostIsAskedAgain() throws {
        let whole = bytes(150_000), file = sent("notes.txt", whole)
        get(file)
        // It still has another request, so only the first of these finds room.
        let first = host.asked[0]
        try refuse(host.asked[1], "busy")
        XCTAssertEqual(offsets, [0, 98_304], "the piece before it is due")
        try host.fixture.receive(host.piece(first))
        XCTAssertEqual(offsets, [0, 98_304, 98_304])
        try refuse(host.asked[2], "busy")
        host.fixture.client.tick()
        XCTAssertEqual(offsets.count, 3, "none is due, so it waits a second")
        host.fixture.time += 1
        host.fixture.client.tick()
        XCTAssertEqual(offsets.count, 4)
        try host.fixture.receive(host.piece(host.asked[3]))
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), whole)
    }

    func testAPieceAheadOfABusyOneComesAgain() throws {
        let whole = bytes(150_000), file = sent("notes.txt", whole)
        get(file)
        let asked = host.asked
        try refuse(asked[0], "busy")
        try host.fixture.receive(host.piece(asked[1]))
        XCTAssertEqual(offsets, [0, 98_304, 0, 98_304])
        for message in host.asked[2...] { try host.fixture.receive(host.piece(message)) }
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), whole)
    }

    private func refuse(_ asked: AtemSessionMessage, _ code: String) throws {
        var refusal = AtemSessionMessage(op: "error")
        (refusal.re, refusal.code) = (asked.id, code)
        try host.fixture.receive(refusal)
    }

    func testItGoesOnWhenTheHostIsBack() throws {
        let whole = bytes(300_000), file = sent("notes.txt", whole)
        get(file)
        try host.answer(1)
        host.disconnect()
        host.fixture.time += 300
        host.fixture.client.tick()
        XCTAssertEqual(fetcher.shown, .init(id: file.file_id, percent: 32), "its card stands still")
        XCTAssertEqual(outcomes, [])
        let before = offsets.count
        try host.reconnect()
        XCTAssertEqual(Array(offsets[before...]), [98_304, 196_608], "from the bytes that are here")
        try host.answer()
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), whole)
    }

    func testAHostThatSaysNothingIsAskedAgain() throws {
        let whole = bytes(300_000), file = sent("notes.txt", whole)
        get(file)
        try host.answer(1)
        let late = host.asked[1]
        host.fixture.time += 19
        host.fixture.client.tick()
        XCTAssertEqual(offsets, [0, 98_304, 196_608])
        host.fixture.time += 1
        host.fixture.client.tick()
        XCTAssertEqual(offsets, [0, 98_304, 196_608, 98_304, 196_608])
        try host.fixture.receive(host.piece(late))
        XCTAssertEqual(fetcher.shown?.percent, 32, "it was asked for again")
        for index in 3... {
            guard index < host.asked.count else { break }
            try host.fixture.receive(host.piece(host.asked[index]))
        }
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), whole)
    }

    func testAFileTheHostHasNoMoreIsNotFound() throws {
        for code in ["file_gone", "file_changed", "unknown_session", "stale_target", "forbidden"] {
            let file = sent("notes.txt", bytes(300_000))
            get(file)
            try host.answer(code == "file_gone" ? 0 : 1)
            XCTAssertEqual(parts.count, code == "file_gone" ? 0 : 1)
            let asked = host.asked.count
            try host.answer(1, refusing: code)
            XCTAssertEqual(outcomes.last, .notFound, code)
            XCTAssertEqual(fetcher.shown, .init(id: file.file_id, failure: .notFound))
            XCTAssertEqual(parts, [], "nothing of half a file stays")
            host.fixture.time += 30
            host.fixture.client.tick()
            XCTAssertEqual(host.asked.count, asked, "no other try")
            XCTAssertEqual(host.fixture.client.phase, .ready)
            try host.answer(.max, refusing: code)
        }
        XCTAssertEqual(outcomes.count, 5)
    }

    func testWhatCanNotBeAskedForSaysSo() throws {
        let whole = bytes(20), file = sent("notes.txt", whole)
        var bare = file, removed = file
        bare.digest = nil
        (removed.digest, removed.removed) = (nil, true)
        for file in [bare, removed] { get(file) }
        XCTAssertEqual(outcomes, [.notFound, .notFound])

        host.disconnect()
        get(file)
        fetcher.get(file, from: host.fixture.target, through: nil) { self.outcomes.append($0) }
        XCTAssertEqual(outcomes.suffix(2), [.away, .away])
        XCTAssertEqual(fetcher.shown, .init(id: file.file_id, failure: .away))
        fetcher.stop()
        XCTAssertNil(fetcher.shown)
        XCTAssertEqual(outcomes.count, 4)

        try host.reconnect()
        XCTAssertEqual(host.asked.count, 0, "it was answered")
        try host.fixture.snapshot(sequence: 3, descriptors: [SessionFixture.descriptor(state: "exited")])
        get(file)
        XCTAssertEqual(outcomes.last, .notFound, "the chat has ended there")
        XCTAssertEqual(host.asked.count, 0)
    }

    func testAChatThatEndsWhileTheHostIsAwayIsNotFound() throws {
        let file = sent("notes.txt", bytes(300_000))
        get(file)
        try host.answer(1)
        try host.fixture.snapshot(sequence: 2, descriptors: [])
        host.fixture.client.tick()
        XCTAssertEqual(outcomes, [.notFound])
        XCTAssertEqual(parts, [])
    }

    func testAWrongFileComesOnceMore() throws {
        let whole = bytes(150_000), wrong = Data(whole.reversed()), file = sent("notes.txt", whole)
        host.kept[file.file_id] = wrong
        get(file)
        try host.answer(2)
        XCTAssertEqual(outcomes, [])
        XCTAssertEqual(offsets, [0, 98_304, 0, 98_304])
        XCTAssertEqual(fetcher.shown, .init(id: file.file_id, percent: 0))
        XCTAssertNil(ChatPictures.content(try XCTUnwrap(file.digest)))
        host.kept[file.file_id] = whole
        try host.answer()
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(try content(file), whole)

        let other = sent("other.txt", bytes(150_001))
        host.kept[other.file_id] = Data(wrong + [0])
        get(other)
        try host.answer()
        XCTAssertEqual(offsets.count, 8)
        XCTAssertEqual(outcomes.last, .damaged)
        XCTAssertEqual(fetcher.shown, .init(id: other.file_id, failure: .damaged))
        XCTAssertNil(ChatPictures.original(other.file_id))
        XCTAssertEqual(parts, [])
        host.fixture.time += 30
        host.fixture.client.tick()
        XCTAssertEqual(offsets.count, 8)
    }

    func testAPieceThatIsNotDueIsAWrongFile() throws {
        let file = sent("notes.txt", bytes(150_000))
        for spoil: (inout AtemSessionMessage) -> Void in [{ $0.data = "not base64" }, { $0.data = "" }, { $0.data = Data(count: 10).base64EncodedString() },
            { $0.offset = 7 }, { $0.file_id = UUID().uuidString.lowercased() }, { $0.op = "file_state"; $0.received = 1; $0.ready = true }] {
            get(file)
            var piece = try host.piece(try XCTUnwrap(host.asked.last { $0.offset == 0 }))
            spoil(&piece)
            try host.fixture.receive(piece)
            XCTAssertNotEqual(outcomes.last, .here)
            XCTAssertEqual(parts, [])
            XCTAssertEqual(host.fixture.client.phase, .ready)
            fetcher.stop()
        }
    }

    func testWhatHasComeStaysForTheNextTry() throws {
        let whole = bytes(300_000), file = sent("notes.txt", whole), twin = sent("copy.txt", whole)
        get(file)
        try host.answer(1)
        fetcher.stop()
        XCTAssertEqual(outcomes, [.stopped])
        XCTAssertNil(fetcher.shown)
        try host.answer()
        XCTAssertEqual(offsets.count, 3, "nothing more is asked for")
        XCTAssertEqual(outcomes, [.stopped])

        get(twin)
        XCTAssertEqual(Array(offsets[3...]), [98_304, 196_608], "the same content")
        XCTAssertEqual(fetcher.shown, .init(id: twin.file_id, percent: 32))
        try host.answer()
        XCTAssertEqual(outcomes, [.stopped, .here])
        XCTAssertEqual(try content(twin), whole)
        XCTAssertNil(ChatPictures.original(file.file_id), "only what was asked for opens")
        get(file)
        XCTAssertEqual(outcomes.last, .here)
        XCTAssertEqual(offsets.count, 6)
    }

    func testAnotherFileTakesItsPlace() throws {
        let one = sent("one.txt", bytes(300_000)), two = sent("two.txt", bytes(10))
        get(one)
        try host.answer(1)
        get(two)
        XCTAssertEqual(outcomes, [.stopped])
        XCTAssertFalse(fetcher.isGetting(one.file_id))
        XCTAssertEqual(fetcher.shown, .init(id: two.file_id, percent: 0))
        try host.answer()
        XCTAssertEqual(outcomes, [.stopped, .here])
        XCTAssertEqual(try content(two), bytes(10))
        XCTAssertNil(ChatPictures.original(one.file_id))
    }

    func testNothingStaysOfItAfterSigningOut() throws {
        let file = sent("notes.txt", bytes(300_000))
        get(file)
        try host.answer(1)
        host.sender.clear()
        XCTAssertEqual(outcomes, [.stopped])
        XCTAssertEqual(parts, [])
        try host.answer()
        XCTAssertEqual(parts, [])
        XCTAssertNil(ChatPictures.original(file.file_id))
        let before = offsets.count
        get(file)
        XCTAssertEqual(Array(offsets[before...]), [0, 98_304], "from the start")
        try host.answer(1)
        XCTAssertEqual(parts.count, 1)
        ChatPictures.removeOld()
        XCTAssertEqual(parts, [], "as the app starts")
        try host.answer()
        XCTAssertEqual(outcomes, [.stopped, .here], "what it lost comes again")
        XCTAssertEqual(try content(file), bytes(300_000))
    }

    func testAFileComesWhileOthersGoAndWithoutControl() throws {
        let url = folder.appendingPathComponent("up.bin"), file = sent("notes.txt", bytes(300_000))
        try bytes(300_000).write(to: url)
        host.sender.send("Look", files: [try ChatFileDraft(url)], to: host.fixture.target, through: host.fixture.client)
        get(file)
        try host.answer()
        XCTAssertEqual(outcomes, [.here])
        XCTAssertEqual(host.stored.values.map(\.count), [300_000])
        XCTAssertEqual(host.prompts.count, 1)

        host = try FileHost()
        let fixture = host.fixture
        fixture.source = fixture.source.map { AtemSessionContext(route: .init(clientId: "host", connectionId: "socket-2"), account: $0.account,
            device: $0.device, pairingSession: $0.pairingSession) }
        fixture.client.connectionChanged()
        try fixture.handshake(attachment: "33333333-3333-4333-8333-333333333334", permissions: ["view"])
        try fixture.snapshot(sequence: 2)
        let other = sent("other.txt", bytes(10))
        get(other)
        try host.answer()
        XCTAssertEqual(outcomes, [.here, .here], "to look is enough")
    }

    func testAFetchedPictureShowsSmall() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 800, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let file = sent("shot.png", try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
        let item = ChatFileItem(file), made = expectation(description: "its small copy")
        XCTAssertNil(ChatPictures.image(item))
        fetcher.pictured = { ChatPictures.forget($0); made.fulfill() }
        get(file)
        try host.answer()
        XCTAssertEqual(outcomes, [.here])
        wait(for: [made], timeout: 5)
        XCTAssertNotNil(ChatPictures.image(item))
    }

    /// Atem's own examples of the messages, and of the files that break a rule.
    func testTheWireIsAsAtemHasIt() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/files-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let messages = try XCTUnwrap(vectors["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 41)
        for vector in messages {
            let name = try XCTUnwrap(vector["name"] as? String)
            let packet = try JSONSerialization.data(withJSONObject: ["type": "session", "data": try XCTUnwrap(vector["data"])])
            let isRead = (try? AtemSessionPacket.read(String(decoding: packet, as: UTF8.self)).validate()) != nil
            XCTAssertEqual(isRead, vector["decodes"] as? Bool, name)
        }
        let files = try XCTUnwrap(vectors["files"] as? [[String: Any]])
        for vector in files {
            var file = try XCTUnwrap(vector["file"] as? [String: Any])
            guard ["digest", nil].contains(vector["breaks"] as? String) else { continue }
            let isValid = try JSONDecoder().decode(AgentChatFile.self, from: JSONSerialization.data(withJSONObject: file)).isValid
            XCTAssertEqual(isValid, vector["breaks"] is NSNull, vector["name"] as? String ?? "")
            file["digest"] = nil
            XCTAssertTrue(try JSONDecoder().decode(AgentChatFile.self, from: JSONSerialization.data(withJSONObject: file)).isValid)
        }
    }
}

/// Files in the chat, as the view shows them.
@MainActor
final class ChatFilesViewTests: XCTestCase {
    private final class Prompt { var text = "" }
    private final class Hub: ObservableObject {}
    private struct Page: View {
        @ObservedObject var hub: Hub
        let client: AtemSessionClient, target: AtemSessionTarget, help: ChatHelp, box: ChatFileBox
        var openTerminal: () -> Void = {}
        var body: some View { AgentChatTimeline(client: client, target: target, help: help, files: box, host: "Genie", openTerminal: openTerminal) }
    }
    private var folder: URL!
    private var pictures: URL!
    private let prompt = Prompt()
    private let help = ChatHelp(prompt: .constant("")) { _ in throw CancellationError() }
    private var host: FileHost!
    private var box: ChatFileBox!
    private var window: NSWindow!
    private var sequence: UInt64 = 0
    private var terminals = 0
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pictures = ChatPictures.folder
        ChatPictures.folder = folder.appendingPathComponent("pictures")

        _ = NSApplication.shared
        // Only then a view tells what it shows.
        NSApp.accessibilitySetValue(true, forAttribute: Self.enhanced)
        host = try FileHost()
        box = ChatFileBox(prompt: Binding { [prompt] in prompt.text } set: { [prompt] in prompt.text = $0 }, sender: host.sender)
        let f = host.fixture, hub = Hub()
        f.client.onChange = { hub.objectWillChange.send() }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 745, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target, help: help, box: box,
            openTerminal: { [weak self] in self?.terminals += 1 }))
        window.orderBack(nil)
        settle { !f.chats.isEmpty }
        try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]])
    }

    override func tearDown() async throws {
        window.close()
        NSApp.accessibilitySetValue(false, forAttribute: Self.enhanced)
        ChatPictures.folder = pictures
        try FileManager.default.removeItem(at: folder)
    }

    private func settle(_ done: (() -> Bool)? = nil) {
        for _ in 0..<(done == nil ? 6 : 200) where done?() != true { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func event(_ op: String, _ fields: [String: Any]) throws {
        let f = host.fixture
        var data: [String: Any] = ["v": 1, "op": op, "conversationId": try XCTUnwrap(f.client.chatSnapshot(f.target)?.chat_id),
            "agentId": sessionID, "generation": processID, "sequence": sequence]
        fields.forEach { data[$0.key] = $0.value }
        sequence += 1
        guard case .agentChat(let chat) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat", "data": data]))
        else { return XCTFail("chat") }
        f.client.receiveChat(chat, from: f.route)
    }

    private func endPage() throws {
        try event("history_end", ["page": ["selector": "newest", "count": Int(sequence) - 1, "content_bytes": 100, "wire_bytes": 1000, "end": true,
            "coverage": "complete", "truncated": false, "holes": [], "oldest_retained": NSNull()]])
        settle()
    }

    private func own(_ id: String, text: String?, files: [[String: Any]], request: String? = nil, history: Bool = false) -> [String: Any] {
        var fields: [String: Any] = ["messageId": id, "role": "user", "turnId": "turn-1", "createdAt": 1_760_500_000_000, "history": history,
            "parts": text.map { [["id": "p1", "kind": "text", "markdown": $0]] } ?? [], "files": files]
        fields["requestId"] = request
        return fields
    }

    private func wire(_ file: ChatFileDraft, removed: Bool? = nil, digest: Bool = false) -> [String: Any] {
        var fields: [String: Any] = ["file_id": file.id, "name": file.name, "size": file.size, "media_type": file.mediaType]
        fields["removed"] = removed
        if digest { fields["digest"] = file.digest }
        return fields
    }

    private func file(_ name: String, _ size: Int) throws -> ChatFileDraft {
        let url = folder.appendingPathComponent(name)
        try Data(count: size).write(to: url)
        return try ChatFileDraft(url)
    }

    private struct Element { let text: String; let value: String?; let node: NSObject }

    /// What the view shows, row by row. SwiftUI's elements have the methods without the protocol.
    private var elements: [Element] {
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func read(_ object: NSObject) -> [Element] {
            let texts = [ask(object, "accessibilityLabel"), ask(object, "accessibilityValue")].map { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
            return ((texts[0] ?? texts[1]).map { [Element(text: $0, value: texts[1], node: object)] } ?? [])
                + (ask(object, "accessibilityChildren") as? [NSObject] ?? []).flatMap(read)
        }
        return window.contentView.map(read) ?? []
    }
    /// Without the line that stands below them as long as the agent works.
    private var texts: [String] { elements.map(\.text).filter { $0 != "Working…" } }

    private func press(_ name: String) throws {
        let button = try XCTUnwrap(elements.first { $0.text == name }, name).node
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        settle()
    }

    func testTheWaitingMessageGivesWayToTheChatsOwn() throws {
        let f = host.fixture, files = ["Open a.bin", "Open b.txt"]
        prompt.text = "Look at this"
        host.sender.send("Look at this", files: [try file("a.bin", 300_000), try file("b.txt", 0)], to: f.target, through: f.client)
        settle()
        XCTAssertEqual(texts, ["Loading messages..."], "the page may have it already")
        try endPage()
        XCTAssertEqual(texts, ["Look at this"] + files + ["Sending to Genie · 0% · ", "Cancel"])
        let changes = f.client.changes
        try host.answer(2); settle()
        XCTAssertEqual(texts.dropLast().last, "Sending to Genie · 32% · ")
        XCTAssertEqual(f.client.changes, changes, "progress doesn't draw the list")
        try host.answer(); settle()
        XCTAssertEqual(texts.last, "Sending to Genie · 100%", "the host may have it, so it can't be taken back")

        let request = try XCTUnwrap(host.prompts.first?.request_id), time = Date(timeIntervalSince1970: 1_760_500_000)
        try f.receipt(request, state: .accepted, time: 1_760_500_000_000); f.client.tick(); settle()
        let arrived = ["Look at this"] + files + ["Files on Genie · " + ActivityListView.when(time)]
        XCTAssertEqual(texts, arrived)
        XCTAssertEqual(host.sender.messages.count, 1)
        try event("message", own("m1", text: "Look at this", files: host.sender.messages[0].files.map { wire($0) }, request: request)); settle()
        XCTAssertEqual(texts, arrived, "once, as before")
        XCTAssertEqual(host.sender.messages.count, 0)
    }

    func testAMessageWithoutFilesShowsAtOnce() throws {
        let f = host.fixture
        try endPage()
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(activity: "working")])
        prompt.text = "Also the linter"
        XCTAssertEqual(box.send(to: f.target, through: f.client), "Also the linter"); settle()
        XCTAssertEqual(prompt.text, "")
        XCTAssertEqual(texts.suffix(2), ["Also the linter", "Sending to Genie"])
        let request = try XCTUnwrap(host.prompts.first?.request_id), time = Date(timeIntervalSince1970: 1_760_500_000)
        try f.receipt(request, state: .accepted, time: 1_760_500_000_000); f.client.tick(); settle()
        XCTAssertEqual(texts.last, "Sent · " + ActivityListView.when(time))
        try f.receipt(request, state: .completed, detail: "delivered while busy", time: 1_760_500_000_001); f.client.tick(); settle()
        XCTAssertEqual(texts.last, "Sent. The agent reads it at its next step.")
        try event("message", own("m1", text: "Also the linter", files: [], request: request)); settle()
        XCTAssertEqual(texts.filter { $0 == "Also the linter" }.count, 1)
        XCTAssertTrue(host.sender.messages.isEmpty)

        prompt.text = " \n"
        XCTAssertNil(box.send(to: f.target, through: f.client))
        XCTAssertEqual(prompt.text, " \n")
    }

    // MARK: - Messages that wait on the host

    private func waits(_ request: String, _ text: String, files: [[String: Any]] = [], reason: String = "task", anyway: Bool? = nil, n: Int = 1) throws {
        var fields: [String: Any] = ["requestId": request, "text": text, "at": 1_760_500_000_000]
        if !files.isEmpty { fields["files"] = files }
        try event("waiting", fields)
        try status(reason, anyway: anyway, n: n)
    }

    private func status(_ reason: String?, anyway: Bool? = nil, n: Int = 1) throws {
        var fields: [String: Any] = ["state": "ready", "since": 1_760_500_000_000]
        if let reason {
            var waiting: [String: Any] = ["n": n, "reason": reason]
            waiting["anyway"] = anyway
            fields["waiting"] = waiting
        }
        try event("status", fields); settle()
    }

    /// Sends a message that the host accepts and then keeps.
    @discardableResult private func keep(_ text: String, files: [ChatFileDraft] = [], reason: String = "task", anyway: Bool? = nil) throws -> String {
        let f = host.fixture
        host.sender.send(text, files: files, to: f.target, through: f.client)
        try host.answer()
        let request = try XCTUnwrap(host.prompts.last?.request_id)
        try f.receipt(request, state: .accepted); f.client.tick()
        try waits(request, text, files: files.map { wire($0) }, reason: reason, anyway: anyway)
        return request
    }

    private var asked: [AgentChatWire] { host.fixture.chats.filter { ["cancel", "send_anyway"].contains($0.op) } }
    private let another = "99999999-9999-4999-8999-999999999999"

    func testAMessageThatWaitsOnTheHostSaysWhy() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Also the linter")
        XCTAssertEqual(texts.suffix(3), ["Also the linter", "Waits on Genie: an Atem task is running · ", "Cancel"])
        for (reason, why) in [("approval", "an approval comes first"), ("question", "a question in the terminal comes first"),
                              ("menu", "Claude has a menu open"), ("agent", "Claude isn’t ready yet"), ("something new", "Claude isn’t ready yet")] {
            try status(reason)
            XCTAssertEqual(texts.suffix(3), ["Also the linter", "Waits on Genie: \(why) · ", "Cancel"])
        }
        try status("typing")
        XCTAssertEqual(texts.suffix(4), ["Waits on Genie: text is typed in the terminal · ", "Open Screen", " · ", "Cancel"])
        try waits(another, "And the tests", reason: "typing", anyway: true, n: 2)
        XCTAssertEqual(texts.suffix(10), ["Also the linter", "Waits on Genie: text is typed in the terminal · ", "Cancel", "And the tests",
            "Waits on Genie: text is typed in the terminal · ", "Send Anyway", " · ", "Open Screen", " · ", "Cancel"], "what sends them all stands once")
        try press("Open Screen")
        XCTAssertEqual(terminals, 1)

        // The first one goes to the working agent.
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(activity: "working")])
        try event("waiting_gone", ["requestId": request, "outcome": "given"]); try status("task")
        try f.receipt(request, state: .completed, detail: "delivered while busy", time: 101); f.client.tick(); settle()
        XCTAssertEqual(texts.suffix(5), ["And the tests", "Waits on Genie: an Atem task is running · ", "Cancel", "Also the linter",
            "Sent. The agent reads it at its next step."])
        try event("message", own("m1", text: "Also the linter", files: [], request: request)); settle()
        XCTAssertEqual(texts.filter { $0 == "Also the linter" }.count, 1)
        try event("waiting_gone", ["requestId": another, "outcome": "given"]); try status(nil)
        XCTAssertFalse(texts.contains("And the tests"))
        XCTAssertTrue(host.sender.messages.isEmpty)
        XCTAssertEqual(prompt.text, "")
    }

    func testAMessageThatWaitsComesBackWhereOneCancels() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Look at this", files: [try file("a.bin", 10)])
        XCTAssertEqual(texts.suffix(4), ["Look at this", "Open a.bin", "Waits on Genie: an Atem task is running · ", "Cancel"])
        try press("Cancel")
        XCTAssertEqual(asked.map(\.op), ["cancel"])
        XCTAssertEqual(asked.last?.requestId, request)
        XCTAssertEqual(asked.last?.binding?.target, f.target)
        XCTAssertEqual(texts.last, "Waits on Genie: an Atem task is running", "asked once")
        XCTAssertEqual(prompt.text, "")
        try event("waiting_gone", ["requestId": request, "outcome": "cancelled"])
        try event("cancel_result", ["requestId": request, "outcome": "cancelled"]); try status(nil)
        box.takeBack(for: f.target, through: f.client); settle()
        XCTAssertEqual(texts, ["No messages yet."])
        XCTAssertEqual(prompt.text, "Look at this")
        XCTAssertEqual(box.drafts.map(\.name), ["a.bin"])
        XCTAssertEqual(box.notes, [])

        // Another device's: its files aren't here.
        try waits(another, "And this", files: [wire(try file("b.txt", 4))])
        try press("Cancel")
        try event("waiting_gone", ["requestId": another, "outcome": "cancelled"])
        try event("cancel_result", ["requestId": another, "outcome": "cancelled"])
        box.takeBack(for: f.target, through: f.client)
        XCTAssertEqual(prompt.text, "And this\nLook at this")
        XCTAssertEqual(box.notes, ["This message had files. Add them again."])

        // The agent has it already.
        try waits(another, "Too late")
        try press("Cancel")
        try event("waiting_gone", ["requestId": another, "outcome": "given"])
        try event("cancel_result", ["requestId": another, "outcome": "given"]); try status(nil)
        box.takeBack(for: f.target, through: f.client)
        XCTAssertTrue(host.sender.messages.isEmpty)
        XCTAssertEqual(prompt.text, "And this\nLook at this")
    }

    func testWhatAnotherDeviceTookBackIsGone() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Go on")
        f.time = 1
        try event("waiting_gone", ["requestId": request, "outcome": "cancelled"])
        let query = try XCTUnwrap(f.sent.last { $0.op == "receipt_query" }, "the receipt says why, and at once")
        var reply = AtemSessionMessage(op: "receipts")
        reply.re = query.id
        reply.receipts = [AtemSessionReceipt(request_id: request, target: f.target, kind: "prompt", state: .rejected, detail: "cancelled", updated_at: 101)]
        try f.receive(reply); f.client.tick(); try status(nil)
        XCTAssertTrue(host.sender.messages.isEmpty)
        XCTAssertEqual(texts, ["No messages yet."])
        XCTAssertEqual(prompt.text, "")
    }

    func testWhatTheHostCouldNotGiveComesBackWithItsWords() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Go on")
        try event("waiting_gone", ["requestId": request, "outcome": "not_sent"])
        try f.receipt(request, state: .rejected, detail: "could not write to the terminal", time: 101); f.client.tick()
        XCTAssertEqual(host.sender.messages.first?.state, .back("Could not write to the terminal."))
        settle()
        XCTAssertFalse(texts.contains("Go on"), "it is on its way into the box")
        box.takeBack(for: f.target, through: f.client)
        XCTAssertEqual(prompt.text, "Go on")
        XCTAssertEqual(box.notes, ["Could not write to the terminal."])
    }

    func testALostAnswerIsAskedForAgain() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Go on")
        try press("Cancel")
        f.client.tick(); f.client.tick()
        XCTAssertEqual(asked.count, 1)
        try host.reconnect(); sequence = 0
        XCTAssertEqual(asked.count, 1, "the chat isn't open yet")
        try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000], "waiting": [request]]); try endPage()
        f.client.tick(); f.client.tick()
        XCTAssertEqual(asked.count, 2)
        var refusal: [String: Any] = ["requestId": request, "code": "forbidden"]
        try event("error", refusal)
        XCTAssertNil(f.client.chatSnapshot(f.target)?.error, "the chat goes on")
        try waits(request, "Go on")
        XCTAssertEqual(texts.suffix(3), ["Go on", "Waits on Genie: an Atem task is running · ", "Cancel"], "one can ask again")
        try press("Cancel")
        XCTAssertEqual(asked.count, 3)
        refusal = ["requestId": request, "outcome": "cancelled"]
        try event("cancel_result", refusal)
        XCTAssertEqual(host.sender.messages.first?.state, .back(nil))
    }

    func testAMessageFromBeforeTheAppStartedAgainIsStillThisMacs() throws {
        try endPage()
        let request = try keep("Go on", files: [try file("a.bin", 10)])
        let again = SessionFixture(disk: host.fixture.disk), sender = ChatFileSender()
        again.files = sender
        try again.ready()
        let id = try XCTUnwrap(again.client.chatSnapshot(again.target)?.chat_id)
        func event(_ op: String, _ sequence: Int, _ fields: [String: Any]) throws {
            let data: [String: Any] = ["v": 1, "op": op, "conversationId": id, "agentId": sessionID, "generation": processID, "sequence": sequence]
            guard case .agentChat(let chat) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat",
                "data": data.merging(fields) { $1 }])) else { return XCTFail("chat") }
            again.client.receiveChat(chat, from: again.route)
        }
        try event("opened", 0, ["status": ["state": "ready", "since": 1_760_500_000_000], "waiting": [request, another]])
        for (index, waiting) in [request, another].enumerated() {
            try event("waiting", index + 1, ["requestId": waiting, "text": "Go on", "files": [["file_id": another, "name": "a.bin", "size": 10,
                "media_type": "application/octet-stream"]], "at": 1_760_500_000_000])
        }
        XCTAssertEqual(sender.messages.map(\.requestID), [request], "the other one is another device's")
        try event("waiting_gone", 3, ["requestId": request, "outcome": "not_sent"])
        try again.receipt(request, state: .rejected, detail: "not sent", time: 101); again.client.tick()
        XCTAssertEqual(sender.messages.first?.state, .back("Not sent. This message had files. Add them again."))
    }

    func testSendAnywaySaysWhereTheTypedTextWent() throws {
        let f = host.fixture
        try endPage()
        let request = try keep("Go on", reason: "typing", anyway: true)
        try press("Send Anyway")
        XCTAssertEqual(asked.map(\.op), ["send_anyway"])
        XCTAssertEqual(asked.last?.binding?.target, f.target)
        XCTAssertNil(asked.last?.requestId)
        XCTAssertEqual(texts.suffix(4), ["Waits on Genie: text is typed in the terminal · ", "Open Screen", " · ", "Cancel"], "asked once")
        try event("send_anyway_result", ["outcome": "not_possible"]); settle()
        XCTAssertEqual(box.notes, ["The text in the terminal couldn’t be set aside, so your message still waits."])
        XCTAssertTrue(texts.contains("Send Anyway"))

        try press("Send Anyway")
        XCTAssertFalse(texts.contains("Send Anyway"))
        f.time = 16; f.client.tick(); settle()
        XCTAssertTrue(texts.contains("Send Anyway"), "no answer came")
        box.reset()
        for (provider, note) in [("claude", " Press Ctrl+S there to bring it back."), ("codex", " Press ↑ there to bring it back."), ("other", "")] {
            XCTAssertEqual(AtemSessionClient.Anyway.setAside.note(provider: provider), "The text typed in the terminal is set aside." + note)
        }
        try press("Send Anyway")
        try event("waiting_gone", ["requestId": request, "outcome": "given"])
        try event("send_anyway_result", ["outcome": "done", "draft": "back"]); try status(nil)
        XCTAssertEqual(box.notes, [], "it is where it was")
        try waits(another, "And this", reason: "typing", anyway: true)
        try press("Send Anyway")
        try event("send_anyway_result", ["outcome": "done", "draft": "set_aside"])
        XCTAssertEqual(box.notes, ["The text typed in the terminal is set aside. Press Ctrl+S there to bring it back."])
    }

    func testTheHostAwaySaysNothingOfWhatWaits() throws {
        let f = host.fixture
        try endPage()
        try keep("Go on", reason: "typing", anyway: true)
        f.source = nil; f.client.connectionChanged(); settle()
        XCTAssertEqual(texts.suffix(2), ["Go on", "Waits on Genie"])
    }

    func testAMessageStillWaitingHereIsHiddenOnceTheChatHasIt() throws {
        let f = host.fixture, sender = ChatFileSender(), box = ChatFileBox(prompt: .constant(""), sender: sender), hub = Hub()
        f.client.onChange = { hub.objectWillChange.send() }
        window.contentView = NSHostingView(rootView: Page(hub: hub, client: f.client, target: f.target, help: help, box: box))
        let request = sender.send("Look at this", files: [try file("b.txt", 0)], to: f.target, through: nil)
        sender.send("And this", files: [try file("c.txt", 0)], to: f.target, through: nil)
        try event("message", own("m1", text: "Look at this", files: [], request: request, history: true)); try endPage()
        XCTAssertEqual(texts.filter { $0 == "Look at this" }.count, 1)
        XCTAssertTrue(texts.contains("And this"))
    }

    func testAwayStoppedAndHeldMessagesSayWhatOneCanDo() throws {
        let f = host.fixture, source = f.source
        try endPage()
        prompt.text = "Look at this"
        host.sender.send("Look at this", files: [try file("a.bin", 10)], to: f.target, through: f.client)
        f.source = nil; f.client.connectionChanged(); settle()
        XCTAssertEqual(texts.suffix(2), ["Waiting for Genie · ", "Cancel"])

        f.source = source
        try host.reconnect(); sequence = 0
        try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]]); try endPage()
        try host.answer(1, refusing: "no_space"); settle()
        XCTAssertEqual(texts.suffix(4), ["The host has no room for these files. · ", "Try Again", " · ", "Cancel"])
        try press("Try Again")
        XCTAssertEqual(host.sender.messages.first?.state, .sending)
        try host.answer()

        let holder = AtemSessionController(controller_session: "99999999-9999-4999-8999-999999999999", lease_epoch: 4)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts.last?.id; refusal.code = "lease_held"; refusal.controller = holder
        try f.receive(refusal); f.client.tick(); settle()
        XCTAssertEqual(texts.suffix(4), ["Another device controls this agent. · ", "Take Over and Send", " · ", "Cancel"])
        try press("Take Over and Send")
        XCTAssertEqual(host.prompts.last?.expected_controller, holder)
        refusal.re = host.prompts.last?.id
        try f.receive(refusal); f.client.tick(); settle()
        try press("Cancel")
        XCTAssertEqual(texts, ["No messages yet."])
        XCTAssertEqual(prompt.text, "Look at this\nLook at this")
        XCTAssertEqual(box.drafts.map(\.name), ["a.bin"])
    }

    func testACommandIsALineAndAMenuCanBeClosed() throws {
        let f = host.fixture
        var command = own("m1", text: "/compact", files: [], history: true)
        command["command"] = true
        try event("message", command); try endPage()
        let time = ActivityListView.when(Date(timeIntervalSince1970: 1_760_500_000))
        XCTAssertEqual(texts, ["You sent /compact to Claude · " + time])

        try event("status", ["state": "ready", "since": 1_760_500_000_000, "menu": true])
        host.sender.send("Go on", files: [], to: f.target, through: f.client)
        var refusal = AtemSessionMessage(op: "error")
        refusal.re = host.prompts.last?.id; refusal.code = "busy"; refusal.detail = "a menu is open in the agent; close it, then send"
        try f.receive(refusal); f.client.tick(); settle()
        XCTAssertEqual(texts.suffix(5), ["Go on", "Claude has a menu open, so this wasn’t sent. · ", "Close Menu and Send", " · ", "Cancel"])
        try press("Close Menu and Send")
        XCTAssertEqual(f.sent.last?.op, "acquire")
        XCTAssertEqual(texts.last, "Cancel")
    }

    func testAMessageTheHostMayHaveOffersNoCancel() throws {
        try endPage()
        host.sender.send("Look at this", files: [try file("a.bin", 10)], to: host.fixture.target, through: host.fixture.client)
        try host.answer()
        host.fixture.time = 20
        host.fixture.client.tick(); settle()
        XCTAssertEqual(texts.suffix(2), ["It isn’t clear whether the host has this message. Try again. · ", "Try Again"])
    }

    func testAMessageOfFilesAloneShowsAndIsKnownByTheirNames() throws {
        try event("message", own("m1", text: nil, files: [wire(try file("shot.png", 1_200_000)), wire(try file("sign-in.log", 84_000), removed: true)],
            history: true))
        try event("message", own("m2", text: nil, files: [], history: true))
        try endPage()
        let time = ActivityListView.when(Date(timeIntervalSince1970: 1_760_500_000))
        XCTAssertEqual(texts, ["Open shot.png", "Open sign-in.log", "File on Genie · " + time])
        XCTAssertEqual(elements.prefix(2).map(\.value), ["1.2 MB", "Original file not found"])

        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let area = try XCTUnwrap(window.contentView.map(views)?.compactMap { $0 as? ChatMenuView }.first)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: area.convert(NSPoint(x: area.bounds.maxX - 60, y: 24), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(area.menu(for: click))
        XCTAssertEqual(menu.items.first?.title, "Copy Message")
        // The words every item of the menu gets.
        let explain = try XCTUnwrap(menu.items.first { $0.title == "Explain with AI" })
        _ = explain.target?.perform(explain.action, with: explain)
        XCTAssertEqual(help.explanation?.message, ChatWords(id: "m1", text: "shot.png\nsign-in.log", fromAgent: false))
    }

    func testASentPictureShowsAndIsReadOnce() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 800, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let url = folder.appendingPathComponent("shot.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        let picture = try ChatFileDraft(url)
        ChatPictures.keep(picture)
        try event("message", own("m1", text: nil, files: [wire(picture)], history: true)); try endPage()
        XCTAssertEqual(elements.first?.text, "Open shot.png")
        XCTAssertNil(elements.first?.value, "it shows as a picture")
        var opened: [URL] = []
        box.openFile = { opened.append($0); return true }
        try press("Open shot.png")
        XCTAssertEqual(opened.map(\.lastPathComponent), ["shot.png"])
        XCTAssertEqual(try opened.first.map { try Data(contentsOf: $0) }, try Data(contentsOf: url), "the whole one")
        try FileManager.default.removeItem(at: ChatPictures.folder)
        XCTAssertNotNil(ChatPictures.image(ChatFileItem(picture)))
    }

    func testAFileOfAnotherDeviceComesFromTheHost() throws {
        var opened: [URL] = []
        box.openFile = { opened.append($0); return true }
        box.source = { [host] in host.map { ($0.fixture.target, $0.fixture.client) } }
        let notes = try file("notes.txt", 300_000), other = try file("other.txt", 10)
        host.kept = [notes.id: Data(count: 300_000), other.id: Data(count: 10)]
        try event("message", own("m1", text: nil, files: [wire(notes, digest: true), wire(other, digest: true), wire(try file("old.txt", 10))],
            history: true))
        try endPage()
        let cards = { [self] in Array(elements.prefix(3)) }
        XCTAssertEqual(cards().map(\.value), ["300 KB", "10 bytes", "10 bytes"])
        let changes = host.fixture.client.changes
        try press("Open notes.txt")
        XCTAssertEqual(cards().map(\.text), ["notes.txt, 0 %, Stop", "Open other.txt", "Open old.txt"])
        try host.answer(1); settle()
        XCTAssertEqual(cards()[0].text, "notes.txt, 32 %, Stop")
        XCTAssertNil(cards()[0].value)
        XCTAssertEqual(host.fixture.client.changes, changes, "progress doesn't draw the list")
        try press("notes.txt, 32 %, Stop")
        XCTAssertEqual(cards().map(\.value), ["300 KB", "10 bytes", "10 bytes"])
        try press("Open notes.txt")
        try host.answer(); settle()
        XCTAssertEqual(opened.map(\.lastPathComponent), ["notes.txt"])
        XCTAssertEqual(cards()[0].text, "Open notes.txt")

        try press("Open old.txt")
        XCTAssertEqual(cards().map(\.value), ["300 KB", "10 bytes", "Original file not found"])
        let source = box.source
        box.source = { [host] in host.map { ($0.fixture.target, AtemSessionClient(context: { nil }, send: { _, _ in false }, openChannel: { _ in })) } }
        try press("Open other.txt")
        XCTAssertEqual(cards().map(\.value), ["300 KB", "Original file not found and Genie isn’t connected.", "10 bytes"])
        box.source = source
        host.kept[other.id] = Data(repeating: 1, count: 10)
        try press("Open other.txt")
        try host.answer(); settle()
        XCTAssertEqual(cards()[1].value, "This file didn’t arrive whole. Try again.")
        try press("Open notes.txt")
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(cards().map(\.value), ["300 KB", "10 bytes", "10 bytes"])

        host.kept[other.id] = Data(count: 10)
        try press("Open other.txt")
        box.reset()
        try host.answer(); settle()
        XCTAssertEqual(opened.count, 2, "the chat was left")
        XCTAssertEqual(box.notes, [])
    }

    func testARemovedFileThatIsHereStillOpens() throws {
        let notes = try file("notes.txt", 10)
        ChatPictures.keep(notes)
        try event("message", own("m1", text: nil, files: [wire(notes, removed: true)], history: true)); try endPage()
        XCTAssertEqual(elements.first?.value, "10 bytes")
        var opened = 0
        box.openFile = { _ in opened += 1; return true }
        try press("Open notes.txt")
        XCTAssertEqual(opened, 1)
    }

    private func ran(_ id: String, _ text: String, output: String?, code: Int? = nil, history: Bool = true) -> [String: Any] {
        var fields = own(id, text: text, files: [], history: history)
        fields["command"] = true
        if let output {
            var part: [String: Any] = ["id": "output", "kind": "output", "text": output]
            part["exit_code"] = code
            fields["parts"] = [["id": "p1", "kind": "text", "markdown": text], part]
        }
        return fields
    }

    func testAShellCommandShowsWithWhatItPrinted() throws {
        let printed = (1...12).map { "check-\($0).log" }.joined(separator: "\n")
        try event("message", ran("m1", "!ls", output: printed + "\n"))
        try event("message", ran("m2", "!make", output: "no rule\n", code: 2))
        try event("message", ran("m3", "!true", output: "", code: 0))
        try event("message", ran("m4", "!sleep 9", output: nil))
        try endPage()
        let start = (1...6).map { "check-\($0).log" }.joined(separator: "\n")
        let others = ["Command", "make", "Exit 2", "no rule", "Command", "true", "No output", "Command", "sleep 9"]
        XCTAssertEqual(texts, ["Command", "ls", start, "Show all"] + others)
        try press("Show all")
        XCTAssertEqual(texts, ["Command", "ls", printed, "Show less"] + others)
    }

    /// The message is there at once, and comes again with its output.
    func testAShellCommandRunsUntilItsOutputComes() throws {
        let f = host.fixture
        try endPage()
        try event("message", ran("m1", "!make", output: nil, history: false)); settle()
        XCTAssertEqual(texts, ["Command", "make"])
        try f.snapshot(sequence: 2, descriptors: [SessionFixture.descriptor(activity: "working")]); settle()
        XCTAssertEqual(texts, ["Command", "make", "Running"])
        try event("message", ran("m1", "!make", output: "done", history: false)); settle()
        XCTAssertEqual(texts, ["Command", "make", "done"], "its agent goes on")
        // One that was interrupted has none, and what the agent does later isn't its doing.
        try event("message", ran("m2", "!sleep 9", output: nil, history: false))
        try event("complete", ["turnId": "turn-1", "outcome": "interrupted"])
        try event("message", own("m3", text: "Go on", files: [])); settle()
        XCTAssertFalse(texts.contains("Running"))
    }

    /// Nothing shows the reader's buttons under a note.
    func testANoteOffersNoListen() throws {
        try event("message", own("m1", text: "<task-notification>\n<status>completed</status>\n<summary>CI is done</summary>\n</task-notification>", files: [],
            history: true))
        try endPage()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let all = try XCTUnwrap(window.contentView.map(views)), area = try XCTUnwrap(all.compactMap { $0 as? ChatMenuView }.first)
        let note = try XCTUnwrap(all.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("CI is done") })
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: note.convert(NSPoint(x: 10, y: 8), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertEqual(area.menu(for: click)?.items.map(\.title), ["Copy Message", "Share…", "", "Explain with AI"])
    }
}

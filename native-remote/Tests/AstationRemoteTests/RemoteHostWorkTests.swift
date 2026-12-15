import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class HostWorkFixture {
    let host = RemoteWorkHost(account: "account", device: "host", trust: 3)
    var saved: [RemoteLaunchRecord] = []
    var sent: [[String: Any]] = []
    var time: UInt64 = 1_793_620_800_000
    var failSave = false
    var failSend = false
    let workspace = ["root": "/projects", "path": "backend"]
    var starts = 0
    var attachment = UUID().uuidString.lowercased()
    lazy var client = makeClient()

    func makeClient() -> RemoteHostWork {
        let client = RemoteHostWork(load: { self.saved }, save: {
            if self.failSave { throw CocoaError(.fileWriteUnknown) }
            self.saved = $0
        }, clock: { self.time }, send: {
            let root = try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            let data = root["data"] as! [String: Any]
            if data["op"] as? String == "host_launch" {
                XCTAssertEqual(self.saved.last?.requestID, data["request_id"] as? String)
            }
            self.sent.append(data)
            return !self.failSend
        })
        client.onStarted = { _ in self.starts += 1 }
        return client
    }

    func connect(_ client: RemoteHostWork? = nil, features: Set<String> = ["host.launch", "host.work", "host.workspaces"], control: Bool = true) {
        (client ?? self.client).connected(host: host, attachment: attachment, features: features, control: control)
    }

    func reply(_ result: [String: Any], request: [String: Any]? = nil, attachment: String? = nil) -> String {
        let request = request ?? sent.last!
        let root: [String: Any] = ["type": "session", "data": ["v": 1, "op": "host_work_result",
            "id": UUID().uuidString.lowercased(), "re": request["id"]!,
            "host": ["account_id": host.account_id, "atem_device_id": host.atem_device_id, "host_trust_gen": host.host_trust_gen],
            "attachment_gen": attachment ?? self.attachment, "channel_id": "channel", "result": result]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    func profiles() {
        connect()
        XCTAssertTrue(client.receive(reply(["kind": "profiles", "profiles": [
            ["id": "backend", "revision": 2, "label": "Backend OSS", "provider": "codex"]
        ]])))
    }

    func launch() -> String {
        profiles()
        return client.launch(client.profiles[0], workspace: workspace)!
    }

    func launchResult(_ id: String, state: String = "started", process: String = "11111111-1111-4111-8111-111111111111") -> [String: Any] {
        ["kind": "launch", "launch": ["request_id": id, "session_id": "ses-aaaaaaaaaaaa", "process_gen": process, "state": state]]
    }
}

final class RemoteHostWorkTests: XCTestCase {
    private var session: SessionInfo {
        SessionInfo(sessionId: "ses-aaaaaaaaaaaa", processGen: "33333333-3333-4333-8333-333333333333",
            provider: "codex", cwdLabel: "phone", state: "running", activity: "ready", controllerSession: nil,
            leaseEpoch: nil, capabilities: [], model: nil, models: [], signIn: nil, lastMessage: nil, json: "{}")
    }

    @MainActor
    func testDelegatedTaskRequiresControlValidRouteAndDurableIdentity() {
        let f = HostWorkFixture()
        let features: Set<String> = ["host.delegated", "host.work"]
        var remembered = 0
        func enqueue(_ route: String = "phone") -> String? {
            f.client.enqueue(session: session, routeID: route, revision: 1, prompt: "Hello") { _, _ in
                remembered += 1
                throw CocoaError(.fileWriteUnknown)
            }
        }
        f.connect(features: features, control: false)
        XCTAssertNil(enqueue())
        f.connect(features: ["host.work"])
        XCTAssertNil(enqueue())
        f.connect(features: features)
        XCTAssertNil(enqueue(""))
        XCTAssertEqual(remembered, 0)
        XCTAssertNil(enqueue())
        XCTAssertEqual(remembered, 1)
        XCTAssertTrue(f.sent.isEmpty)
    }

    @MainActor
    func testTaskDeadlineIsChosenWithinAtemsRange() throws {
        let f = HostWorkFixture()
        f.connect(features: ["host.work", "host.delegated"])
        func enqueue(_ deadline: UInt64) -> String? {
            f.client.enqueue(session: session, routeID: "phone", revision: 1, prompt: "Long job",
                deadline: deadline) { _, _ in }
        }
        XCTAssertNil(enqueue(999))
        XCTAssertNil(enqueue(86_400_001))
        XCTAssertTrue(f.sent.isEmpty)
        _ = try XCTUnwrap(enqueue(14_400_000))
        let task = try XCTUnwrap(f.sent.last?["task"] as? [String: Any])
        XCTAssertEqual(task["expires_at"] as? UInt64, f.time + 14_400_000)
    }

    @MainActor
    func testCancelWithdrawsAnUnstartedTaskAndKeepsAStartedOnesRefusal() throws {
        let f = HostWorkFixture()
        f.connect(features: ["host.work", "host.delegated"])
        let waiting = try XCTUnwrap(f.client.enqueue(session: session, routeID: "phone", revision: 1,
            prompt: "Not yet") { _, _ in })
        let receiptID = UUID().uuidString.lowercased()
        func progress(_ id: String, _ state: String) -> String {
            f.reply(["kind": "work", "work": ["task_id": id, "receipt_id": receiptID, "state": state, "detail": state]])
        }
        XCTAssertTrue(f.client.receive(progress(waiting, "queued")))
        XCTAssertFalse(f.client.cancel(taskID: "not-a-uuid"))
        XCTAssertTrue(f.client.cancel(taskID: waiting))
        XCTAssertEqual(f.sent.last?["op"] as? String, "work_cancel")
        XCTAssertEqual(f.sent.last?["task_id"] as? String, waiting)
        XCTAssertTrue(f.client.isCancelling(waiting))
        XCTAssertFalse(f.client.cancel(taskID: waiting))
        XCTAssertTrue(f.client.receive(progress(waiting, "cancelled")))
        XCTAssertFalse(f.client.isCancelling(waiting))
        XCTAssertEqual(f.client.work.first { $0.task_id == waiting }?.state, "cancelled")

        let running = try XCTUnwrap(f.client.enqueue(session: session, routeID: "phone", revision: 1,
            prompt: "Started") { _, _ in })
        XCTAssertTrue(f.client.cancel(taskID: running))
        let requestID = try XCTUnwrap(f.sent.last?["id"] as? String)
        let refusal: [String: Any] = ["type": "session", "data": ["v": 1, "op": "error", "re": requestID, "code": "busy"]]
        XCTAssertTrue(f.client.receive(String(decoding: try JSONSerialization.data(withJSONObject: refusal), as: UTF8.self)))
        XCTAssertEqual(f.client.cancelRefusals[running], "busy")

        f.client.untrack(taskID: waiting)
        f.client.untrack(taskID: running)
        XCTAssertNil(f.client.cancelRefusals[running])
        XCTAssertTrue(f.client.work.isEmpty)
        let count = f.sent.count
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.sent.count, count)
    }

    @MainActor
    func testStopInterruptsARunningTurnWithoutStoringItsAnswer() throws {
        let f = HostWorkFixture()
        f.connect(features: ["host.work"])
        XCTAssertFalse(f.client.interrupt(taskID: UUID().uuidString.lowercased()), "needs host.delegated")
        f.connect(features: ["host.work", "host.delegated"])
        let task = try XCTUnwrap(f.client.enqueue(session: session, routeID: "phone", revision: 1,
            prompt: "Long job") { _, _ in })
        let receiptID = UUID().uuidString.lowercased()
        func progress(_ state: String, _ detail: String) -> String {
            f.reply(["kind": "work", "work": ["task_id": task, "receipt_id": receiptID, "state": state, "detail": detail]])
        }
        XCTAssertTrue(f.client.receive(progress("submitted", "in the agent's turn")))

        XCTAssertFalse(f.client.interrupt(taskID: "not-a-uuid"))
        XCTAssertTrue(f.client.interrupt(taskID: task))
        XCTAssertEqual(f.sent.last?["op"] as? String, "work_interrupt")
        XCTAssertEqual(f.sent.last?["task_id"] as? String, task)
        XCTAssertTrue(f.client.isInterrupting(task))
        XCTAssertFalse(f.client.interrupt(taskID: task), "one stop at a time")
        XCTAssertTrue(f.client.receive(progress("submitted", "in the agent's turn")))
        XCTAssertFalse(f.client.isInterrupting(task))
        XCTAssertEqual(f.client.interruptResults[task], "stopping")

        XCTAssertTrue(f.client.interrupt(taskID: task))
        XCTAssertNil(f.client.interruptResults[task])
        XCTAssertTrue(f.client.receive(progress("awaiting_result", "not running")))
        XCTAssertEqual(f.client.interruptResults[task], "not running")
        XCTAssertEqual(f.client.work.first { $0.task_id == task }?.detail, "in the agent's turn",
            "an interrupt's answer is never stored")

        XCTAssertTrue(f.client.interrupt(taskID: task))
        let requestID = try XCTUnwrap(f.sent.last?["id"] as? String)
        let refusal: [String: Any] = ["type": "session", "data": ["v": 1, "op": "error", "re": requestID, "code": "forbidden"]]
        XCTAssertTrue(f.client.receive(String(decoding: try JSONSerialization.data(withJSONObject: refusal), as: UTF8.self)))
        XCTAssertEqual(f.client.interruptResults[task], "forbidden")
        f.client.untrack(taskID: task)
        XCTAssertNil(f.client.interruptResults[task])
    }

    @MainActor
    func testPhoneRefreshesQueuedReceiptThroughDispatchAndRestoresItWithoutResending() throws {
        let f = HostWorkFixture()
        let features: Set<String> = ["host.work", "host.delegated"]
        f.connect(features: features)
        let id = try XCTUnwrap(f.client.enqueue(session: session, routeID: "phone", revision: 1,
            prompt: "First task") { _, _ in })
        let receiptID = UUID().uuidString.lowercased()
        func progress(_ state: String, _ detail: String) -> String {
            f.reply(["kind": "work", "work": ["task_id": id, "receipt_id": receiptID,
                "state": state, "detail": detail]])
        }
        XCTAssertTrue(f.client.receive(progress("queued", "waiting for a ready agent")))
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.sent.last?["op"] as? String, "work_query")
        XCTAssertEqual(f.sent.last?["task_id"] as? String, id)
        XCTAssertTrue(f.client.receive(progress("submitted", "in the agent's turn")))
        XCTAssertEqual(f.client.work.first?.state, "submitted")

        let reopened = f.makeClient()
        f.connect(reopened, features: features)
        reopened.selectTaskReceipt(id)
        XCTAssertEqual(f.sent.last?["task_id"] as? String, id)
        XCTAssertTrue(reopened.receive(progress("completed", "done")))
        let count = f.sent.count
        f.time += 5_000; reopened.tick()
        XCTAssertEqual(f.sent.count, count)
        XCTAssertEqual(f.sent.compactMap { $0["op"] as? String }, ["work_enqueue", "work_query", "work_query"])
    }

    @MainActor
    func testTwoPhoneTasksKeepTheirIDsAfterLostAnswerAndReconnectWithoutResubmission() throws {
        let f = HostWorkFixture()
        let features: Set<String> = ["host.work", "host.delegated", "host.reply"]
        f.connect(features: features)
        var ids: [String] = []
        for prompt in ["First task", "Second task"] {
            let id = try XCTUnwrap(f.client.enqueue(session: session, routeID: "phone", revision: 1, prompt: prompt) { host, id in
                XCTAssertEqual(host, f.host)
                XCTAssertEqual(f.sent.count, ids.count)
                ids.append(id)
            })
            let task = try XCTUnwrap(f.sent.last?["task"] as? [String: Any])
            let target = try XCTUnwrap(task["target"] as? [String: Any])
            XCTAssertEqual(task["task_id"] as? String, id)
            XCTAssertEqual(task["prompt"] as? String, prompt)
            XCTAssertEqual(target["session_id"] as? String, session.sessionId)
            XCTAssertEqual(target["process_gen"] as? String, session.processGen)
            // The second socket write may have reached the host even if local delivery reports a failure.
            f.failSend = true
        }
        XCTAssertEqual(Set(ids).count, 2)
        let firstRequest = f.sent[0]
        f.client.connected(host: nil, attachment: nil, features: [], control: false)
        f.failSend = false
        f.attachment = UUID().uuidString.lowercased()
        f.connect(features: features)
        XCTAssertFalse(f.client.receive(f.reply(["kind": "work", "work": [:]], request: firstRequest)))
        for id in ids {
            f.client.readReply(taskID: id)
            XCTAssertEqual(f.sent.last?["op"] as? String, "reply_query")
            XCTAssertEqual(f.sent.last?["task_id"] as? String, id)
            XCTAssertTrue(f.client.receive(f.reply(["kind": "reply", "reply": NSNull()])))
        }
        XCTAssertEqual(f.sent.filter { $0["op"] as? String == "work_enqueue" }.count, 2)
    }

    @MainActor
    func testReceiptRefusalAndTimeoutAreVisibleAndReconnectOnlyRepeatsQueries() throws {
        let f = HostWorkFixture()
        f.connect(features: ["host.work"], control: false)
        let id = UUID().uuidString.lowercased()
        f.client.track(taskID: id)
        let requestID = try XCTUnwrap(f.sent.last?["id"] as? String)
        let refusal: [String: Any] = ["type": "session", "data": ["v": 1, "op": "error", "re": requestID, "code": "forbidden"]]
        XCTAssertTrue(f.client.receive(String(decoding: try JSONSerialization.data(withJSONObject: refusal), as: UTF8.self)))
        XCTAssertTrue(f.client.trackingStatus?.contains("forbidden") == true)
        f.client.track(taskID: id)
        f.time += 16_000; f.client.tick()
        XCTAssertTrue(f.client.needsReconnect)
        XCTAssertFalse(f.client.canTrackTasks)
        XCTAssertTrue(f.client.trackingStatus?.contains("delayed") == true)
        f.attachment = UUID().uuidString.lowercased()
        f.connect(features: ["host.work"], control: false)
        XCTAssertTrue(f.client.canTrackTasks)
        XCTAssertNil(f.client.trackingStatus)
        XCTAssertEqual(f.sent.last?["task_id"] as? String, id)
        XCTAssertTrue(f.sent.allSatisfy { $0["op"] as? String == "work_query" })
    }

    @MainActor
    func testReceiptLookupWorksWithoutLaunchOrControlAndKeepsErrorsSeparateFromLaunchStatus() {
        let f = HostWorkFixture()
        f.connect(features: ["host.messages", "host.work"], control: false)
        XCTAssertFalse(f.client.available)
        XCTAssertTrue(f.client.canTrackMessages)
        XCTAssertTrue(f.client.canTrackTasks)
        let launchStatus = f.client.status
        f.client.track(messageID: "not-an-id")
        XCTAssertTrue(f.client.trackingStatus?.contains("valid message") == true)
        XCTAssertEqual(f.client.status, launchStatus)
        XCTAssertTrue(f.sent.isEmpty)
        let id = UUID().uuidString.lowercased()
        f.client.track(messageID: id)
        XCTAssertEqual(f.sent.last?["op"] as? String, "message_query")
        XCTAssertTrue(f.client.receive(f.reply(["kind": "message", "message": ["message_id": id,
            "digest": String(repeating: "a", count: 64), "sender": "service:test", "recipients": []]])))
        XCTAssertNil(f.client.trackingStatus)
        XCTAssertEqual(f.client.messages.first?.id, id)
        f.client.connected(host: nil, attachment: nil, features: [], control: false)
        XCTAssertFalse(f.client.canTrackMessages)
        XCTAssertFalse(f.client.canTrackTasks)
        XCTAssertTrue(f.client.messages.isEmpty)
        let count = f.sent.count
        f.client.track(taskID: UUID().uuidString.lowercased())
        XCTAssertEqual(f.sent.count, count)
        XCTAssertFalse(f.sent.contains { ["host_launch", "acquire", "submit"].contains($0["op"] as? String ?? "") })
    }

    @MainActor
    func testPersistsBeforeLaunchAndNeverReplaysAfterLostReplyOrAppRestart() {
        let f = HostWorkFixture(), id = f.launch()
        XCTAssertEqual(f.sent.filter { $0["op"] as? String == "host_launch" }.count, 1)
        XCTAssertEqual(f.sent.last?["workspace"] as? [String: String], f.workspace)
        f.time += 16_000; f.client.tick()
        XCTAssertTrue(f.client.needsReconnect)
        XCTAssertEqual(f.sent.last?["op"] as? String, "host_launch")
        let restarted = f.makeClient()
        f.attachment = UUID().uuidString.lowercased(); f.connect(restarted)
        XCTAssertEqual(f.sent.last?["op"] as? String, "host_launch_query")
        XCTAssertEqual(f.sent.filter { $0["op"] as? String == "host_launch" }.count, 1)
        XCTAssertTrue(restarted.receive(f.reply(f.launchResult(id))))
        XCTAssertEqual(restarted.currentLaunches.first?.status?.state, .started)
        XCTAssertEqual(f.starts, 1)
    }

    @MainActor
    func testFailedPersistenceOrMissingControlNeverLaunches() {
        let f = HostWorkFixture(); f.profiles(); f.failSave = true
        XCTAssertNil(f.client.launch(f.client.profiles[0], workspace: f.workspace))
        XCTAssertTrue(f.client.storageFailed)
        XCTAssertFalse(f.sent.contains { $0["op"] as? String == "host_launch" })
        f.connect(control: false)
        XCTAssertFalse(f.client.available)
        XCTAssertTrue(f.client.profiles.isEmpty)
    }

    @MainActor
    func testProfileRefreshCannotHideAPersistenceFailure() {
        let f = HostWorkFixture(); f.profiles()
        f.client.refreshProfiles()
        let profileRequest = f.sent.last!
        f.failSave = true
        XCTAssertNil(f.client.launch(f.client.profiles[0], workspace: f.workspace))
        let failure = f.client.status, sent = f.sent.count
        XCTAssertFalse(f.client.receive(f.reply(["kind": "profiles", "profiles": []], request: profileRequest)))
        f.client.refreshProfiles(); f.time += 16_000; f.client.tick()
        XCTAssertEqual(f.client.status, failure)
        XCTAssertEqual(f.sent.count, sent)
    }

    @MainActor
    func testStaleAttachmentAndWrongRequestCannotPublishLaunchOrRestoreState() {
        let f = HostWorkFixture(), id = f.launch(), original = f.sent.last!
        XCTAssertFalse(f.client.receive(f.reply(f.launchResult(id), attachment: UUID().uuidString.lowercased())))
        XCTAssertFalse(f.client.receive(f.reply(f.launchResult(UUID().uuidString.lowercased()))))
        XCTAssertNil(f.saved.last?.status)
        f.client.connected(host: nil, attachment: nil, features: [], control: false)
        XCTAssertFalse(f.client.receive(f.reply(f.launchResult(id), request: original)))
        XCTAssertEqual(f.starts, 0)
    }

    @MainActor
    func testAStartedLaunchDoesNotRegressOrChangeProcessIdentity() {
        let f = HostWorkFixture(), id = f.launch()
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id))))
        XCTAssertFalse(f.client.receive(f.reply(f.launchResult(id, state: "starting"))))
        XCTAssertEqual(f.saved.last?.status?.state, .started)
        XCTAssertEqual(f.starts, 1)
    }

    @MainActor
    func testSendFailureRetainsUnconfirmedIdentityForQuery() {
        let f = HostWorkFixture(); f.profiles(); f.failSend = true
        let id = f.client.launch(f.client.profiles[0], workspace: f.workspace)!
        XCTAssertEqual(f.saved.last?.requestID, id)
        f.failSend = false; f.client.refresh()
        XCTAssertEqual(f.sent.last?["op"] as? String, "host_launch_query")
        XCTAssertEqual(f.sent.last?["request_id"] as? String, id)
    }

    @MainActor
    func testTaskTurnEndRemainsAwaitingResultAndNeverLooksCompleted() {
        let f = HostWorkFixture(); f.connect()
        let id = UUID().uuidString.lowercased()
        f.client.track(taskID: id)
        XCTAssertTrue(f.client.receive(f.reply(["kind": "work", "work": ["task_id": id,
            "receipt_id": UUID().uuidString.lowercased(), "state": "awaiting_result", "detail": "turn finished", "result": NSNull()]])))
        XCTAssertEqual(f.client.work.first?.state, "awaiting_result")
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.sent.last?["op"] as? String, "work_query")
    }

    @MainActor
    func testOldHostsWithoutLaunchFeatureCannotSendLaunchRequests() {
        let f = HostWorkFixture(); f.connect(features: [])
        f.client.refreshProfiles(); f.client.refresh()
        XCTAssertFalse(f.client.available)
        XCTAssertTrue(f.sent.isEmpty)

        f.connect(features: ["host.launch"])
        XCTAssertTrue(f.client.receive(f.reply(["kind": "profiles", "profiles": [
            ["id": "backend", "revision": 2, "label": "Backend OSS", "provider": "codex"]
        ]])))
        XCTAssertNil(f.client.workspaceAttachment)
        XCTAssertNil(f.client.launch(f.client.profiles[0], workspace: f.workspace))
        XCTAssertTrue(f.saved.isEmpty)
        XCTAssertFalse(f.sent.contains { $0["op"] as? String == "host_launch" })
    }

    @MainActor
    func testTimeoutStopsFillingTheSdkExchangeLimitAndRecoversOnlyOnAFreshAttachment() {
        let f = HostWorkFixture(), id = f.launch()
        f.time += 16_000; f.client.tick()
        let sent = f.sent.count
        for _ in 0..<100 { f.time += 5_000; f.client.tick() }
        XCTAssertEqual(f.sent.count, sent)
        XCTAssertTrue(f.client.needsReconnect)
        f.attachment = UUID().uuidString.lowercased(); f.connect()
        XCTAssertFalse(f.client.needsReconnect)
        XCTAssertEqual(f.sent.last?["op"] as? String, "host_launch_query")
        XCTAssertEqual(f.sent.last?["request_id"] as? String, id)
        XCTAssertEqual(f.sent.filter { $0["op"] as? String == "host_launch" }.count, 1)
    }

    @MainActor
    func testStoredMessageIsNeitherAgentInputNorTaskCompletionAndDoesNotPollForever() {
        let f = HostWorkFixture(); f.connect(features: ["host.launch", "host.messages"])
        let id = UUID().uuidString.lowercased()
        f.client.track(messageID: id)
        XCTAssertTrue(f.client.receive(f.reply(["kind": "message", "message": ["message_id": id,
            "digest": String(repeating: "a", count: 64), "sender": "service:test",
            "recipients": [["recipient_id": UUID().uuidString.lowercased(), "delivery": ["state": "stored"]]]]])))
        XCTAssertEqual(f.client.messages.first?.recipients.first?.delivery.state, "stored")
        XCTAssertTrue(f.client.work.isEmpty)
        let sent = f.sent.count
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.sent.count, sent)
    }
}

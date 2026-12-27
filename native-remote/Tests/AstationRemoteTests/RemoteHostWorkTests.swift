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
    @MainActor
    func testTheWorkspacesAreAskedForAgainWhileTheHostReadsThem() async throws {
        let f = HostWorkFixture()
        /// Answers each ask after the ones so far, in turn. nil: `busy`.
        func list(_ answers: [[String: Any]?]) async throws -> [String: Any]? {
            let asked = Task { await f.client.listWorkspaces(pause: .milliseconds(1)) }
            for answer in answers {
                let before = f.sent.count
                while f.sent.count == before { await Task.yield() }
                XCTAssertEqual(f.sent.last?["op"] as? String, "workspace_list")
                if let answer { XCTAssertTrue(f.client.receive(f.reply(answer))) } else {
                    let busy: [String: Any] = ["type": "session", "data": ["v": 1, "op": "error", "re": f.sent.last!["id"]!,
                        "code": "busy", "detail": "reading the workspaces' projects"]]
                    f.client.receive(String(decoding: try JSONSerialization.data(withJSONObject: busy), as: UTF8.self))
                }
            }
            return await asked.value
        }
        f.profiles()
        let listing: [String: Any] = ["kind": "workspaces", "roots": ["~/Dev"], "repos": [], "workspaces": [], "more": false]
        let read = try await list([nil, nil, listing])
        XCTAssertEqual(read?["roots"] as? [String], ["~/Dev"])
        f.client.connected(host: nil, attachment: nil, features: [], control: false)
        let gone = await f.client.listWorkspaces()
        XCTAssertNil(gone)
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

    /// The core takes a launch with a project's ID, and one with none (projects.md §4).
    @MainActor
    func testALaunchNamesItsProjectAndSaysWhyAProjectWasRefused() {
        let f = HostWorkFixture(), project = "0b6c1f0e-5a7d-4c1b-9f3e-2d8a4b6c7e10"
        _ = f.launch()
        XCTAssertNil(f.sent.last?["project_id"])
        for (named, detail, code) in [
            (nil, "the workspace is in several projects; name one", "several_projects"),
            (project, "the workspace isn't in that project", "other_project"),
            (project, "not allowed", "forbidden"),
        ] {
            let error: [String: Any] = ["type": "session", "data": ["v": 1, "op": "error", "id": UUID().uuidString.lowercased(),
                "re": f.sent.last?["id"] ?? "", "code": "forbidden", "detail": detail]]
            XCTAssertTrue(f.client.receive(String(decoding: try! JSONSerialization.data(withJSONObject: error), as: UTF8.self)))
            XCTAssertEqual(f.saved.last?.refusal, code)
            f.time += 1
            XCTAssertNotNil(f.client.launch(f.client.profiles[0], workspace: f.workspace, project: named))
            XCTAssertEqual(f.sent.last?["project_id"] as? String, named)
        }
        XCTAssertNil(f.client.launch(f.client.profiles[0], workspace: f.workspace, project: "not an ID"))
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
}

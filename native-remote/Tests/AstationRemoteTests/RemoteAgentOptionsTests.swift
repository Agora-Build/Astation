import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// Sign-in modes, models, launch reports and sign-in steps (Atem designs/agent-auth.md §3–§4).
@MainActor
private final class AgentOptionsFixture {
    var host = RemoteWorkHost(account: "account", device: "host", trust: 3)
    var attachment = UUID().uuidString.lowercased()
    var saved: [RemoteLaunchRecord] = []
    var sent: [[String: Any]] = []
    var wire: [String] = []
    var ids: [String] = []
    var time: UInt64 = 1_793_620_800_000
    let workspace = ["root": "/projects", "path": "backend"]
    lazy var client = makeClient()

    func makeClient() -> RemoteHostWork {
        RemoteHostWork(load: { self.saved }, save: { self.saved = $0 }, clock: { self.time },
            makeID: { self.ids.isEmpty ? UUID().uuidString.lowercased() : self.ids.removeFirst() }, send: {
                self.wire.append($0)
                let root = try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
                self.sent.append(root["data"] as! [String: Any])
                return true
            })
    }

    nonisolated static let options: Set<String> = ["host.launch", "host.workspaces", "host.agent_options"]

    func connect(_ client: RemoteHostWork? = nil, features: Set<String> = AgentOptionsFixture.options) {
        (client ?? self.client).connected(host: host, attachment: attachment, features: features, control: true)
    }

    func reply(_ result: [String: Any], to request: [String: Any]) -> String {
        let root: [String: Any] = ["type": "session", "data": ["v": 1, "op": "host_work_result",
            "id": UUID().uuidString.lowercased(), "re": request["id"]!,
            "host": ["account_id": host.account_id, "atem_device_id": host.atem_device_id, "host_trust_gen": host.host_trust_gen],
            "attachment_gen": attachment, "channel_id": "channel", "result": result]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    func refusal(_ code: String, to request: [String: Any], detail: String? = nil) -> String {
        var body: [String: Any] = ["v": 1, "op": "error", "re": request["id"]!, "code": code]
        if let detail { body["detail"] = detail }
        let root: [String: Any] = ["type": "session", "data": body]
        return String(decoding: try! JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    func last(_ op: String) -> [String: Any]? { sent.last { $0["op"] as? String == op } }
    func count(_ op: String) -> Int { sent.filter { $0["op"] as? String == op }.count }

    nonisolated(unsafe) static let profile: [String: Any] = ["id": "claude-default", "revision": 4, "label": "Claude", "provider": "claude"]
    nonisolated(unsafe) static let option: [String: Any] = ["profile_id": "claude-default", "profile_revision": 4,
        "auth": ["oauth", "env"], "model": "sonnet", "models": ["sonnet", "opus"]]

    func load(options: [[String: Any]] = [AgentOptionsFixture.option]) {
        connect()
        XCTAssertTrue(client.receive(reply(["kind": "profiles", "profiles": [Self.profile]], to: last("host_profiles")!)))
        XCTAssertTrue(client.loadingProfiles)
        XCTAssertTrue(client.receive(reply(["kind": "agent_options", "options": options], to: last("host_agent_options")!)))
        XCTAssertFalse(client.loadingProfiles)
    }

    func report(_ id: String, mode: String = "oauth", check: String, model: String? = "sonnet",
                refusal: String? = nil, signIn: [String: Any]? = nil) -> [String: Any] {
        var body: [String: Any] = ["request_id": id, "auth": ["mode": mode, "check": check]]
        if let model { body["model"] = model }
        if let refusal { body["refusal"] = refusal }
        if let signIn { body["sign_in"] = signIn }
        return ["kind": "launch_report", "report": body]
    }

    func launchResult(_ id: String, state: String) -> [String: Any] {
        ["kind": "launch", "launch": ["request_id": id, "session_id": "ses-aaaaaaaaaaaa",
            "process_gen": "11111111-1111-4111-8111-111111111111", "state": state]]
    }
}

final class RemoteAgentOptionsTests: XCTestCase {
    private static let choose: [String: Any] = ["provider": "claude", "state": "choose",
        "expires_at": 1_793_621_400_000, "kinds": ["claudeai", "console", "sso"]]
    private static let open: [String: Any] = ["provider": "claude", "state": "open",
        "url": "https://claude.ai/oauth/authorize?code=true", "domain": "claude.ai", "code": "required",
        "expires_at": 1_793_621_400_000]

    private func vectors() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "host-work-requests-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private static let newOps = ["host_agent_options", "host_launch_report", "host_launch_sign_in"]

    func testTheSdkReadsEveryAgentOptionsRequestVector() throws {
        let cases = try XCTUnwrap(vectors()["cases"] as? [[String: Any]])
        var checked = 0
        for item in cases {
            let json = try (item["raw"] as? String)
                ?? String(decoding: JSONSerialization.data(withJSONObject: XCTUnwrap(item["message"])), as: UTF8.self)
            let message = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let data = message?["data"] as? [String: Any] ?? [:]
            let op = data["op"] as? String ?? ""
            guard Self.newOps.contains(op) || (op == "host_launch" && (data["auth"] != nil || data["model"] != nil)) else { continue }
            XCTAssertEqual(hostWorkRequestValid(messageJson: json), item["valid"] as? Bool, item["name"] as? String ?? "")
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 50)
        for item in try XCTUnwrap(vectors()["answers"] as? [[String: Any]]) {
            let request = try XCTUnwrap(item["request"] as? [String: Any])
            guard let op = (request["data"] as? [String: Any])?["op"] as? String, Self.newOps.contains(op)
                    || ((request["data"] as? [String: Any])?["auth"] != nil) else { continue }
            let requestJSON = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
            let resultJSON = String(decoding: try JSONSerialization.data(withJSONObject: XCTUnwrap(item["result"])), as: UTF8.self)
            XCTAssertEqual(hostWorkResultAnswers(requestJson: requestJSON, resultJson: resultJSON), item["answers"] as? Bool,
                item["name"] as? String ?? "")
        }
    }

    /// Each agent_options and launch_report result vector goes through the adapter: a valid one is
    /// stored, any other is dropped before it can change a profile or a launch.
    @MainActor
    func testResultVectorsReachTheLaunchStateOnlyWhenValid() throws {
        let fixtureHost = RemoteWorkHost(account: "account", device: "host", trust: 1)
        let request = "22222222-2222-4222-8222-222222222222", exchange = "11111111-1111-4111-8111-111111111111"
        var seen = Set<String>()
        for item in try XCTUnwrap(vectors()["results"] as? [[String: Any]]) {
            let result = try XCTUnwrap(item["result"] as? [String: Any])
            let kind = (result["result"] as? [String: Any])?["kind"] as? String
            guard kind == "agent_options" || kind == "launch_report", let valid = item["valid"] as? Bool else { continue }
            let f = AgentOptionsFixture()
            f.host = fixtureHost
            f.attachment = try XCTUnwrap(result["attachment_gen"] as? String)
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session", "data": result]), as: UTF8.self)
            if kind == "agent_options" {
                f.ids = [UUID().uuidString.lowercased(), exchange]
                f.connect()
                XCTAssertEqual(f.last("host_agent_options")?["id"] as? String, exchange)
                XCTAssertEqual(f.client.receive(wire), valid, item["name"] as? String ?? "")
                let listed = ((result["result"] as? [String: Any])?["options"] as? [Any])?.count ?? 0
                XCTAssertEqual(f.client.agentOptions.count, valid ? listed : 0, item["name"] as? String ?? "")
            } else {
                var record = try XCTUnwrap(try JSONDecoder().decode(RemoteLaunchRecord.self, from: JSONSerialization.data(withJSONObject: [
                    "host": ["account_id": "account", "atem_device_id": "host", "host_trust_gen": 1],
                    "requestID": request, "expiresAt": f.time + 60_000, "reportable": true,
                    "profile": AgentOptionsFixture.profile])))
                record.status = RemoteLaunchStatus(request_id: request, session_id: "ses-aaaaaaaaaaaa",
                    process_gen: "11111111-1111-4111-8111-111111111111", state: .started)
                f.saved = [record]
                // Connecting reads profiles and options, then the reportable launch's report.
                f.ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), exchange]
                f.connect()
                XCTAssertNotNil(f.client.checkLaunch(requestID: request))
                XCTAssertEqual(f.last("host_launch_report")?["id"] as? String, exchange, item["name"] as? String ?? "")
                XCTAssertEqual(f.client.receive(wire), valid, item["name"] as? String ?? "")
                XCTAssertEqual(f.saved.first?.report != nil, valid, item["name"] as? String ?? "")
            }
            seen.insert("\(kind!)/\(valid)")
        }
        XCTAssertEqual(seen, ["agent_options/true", "agent_options/false", "launch_report/true", "launch_report/false"])
    }

    @MainActor
    func testStoredLaunchRecordsWithoutTheNewFieldsStillLoad() throws {
        let f = AgentOptionsFixture()
        let id = UUID().uuidString.lowercased()
        let stored = """
        [{"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":3},"requestID":"\(id)",
          "profile":{"id":"backend","revision":2,"label":"Backend","provider":"codex"},"expiresAt":1793620900000,
          "status":{"request_id":"\(id)","session_id":"ses-aaaaaaaaaaaa","process_gen":"11111111-1111-4111-8111-111111111111","state":"started"}}]
        """
        f.saved = try JSONDecoder().decode([RemoteLaunchRecord].self, from: Data(stored.utf8))
        let client = f.makeClient()
        XCTAssertFalse(client.storageFailed)
        XCTAssertNil(client.launches.first?.report)
        XCTAssertNil(client.launches.first?.auth)
        let encoded = String(decoding: try JSONEncoder().encode(client.launches), as: UTF8.self)
        XCTAssertFalse(encoded.contains("report") || encoded.contains("\"auth\"") || encoded.contains("reportable"))
    }

    /// A failed launch's detail (workspaces Stage 2) is kept with its record; older records have none.
    func testAFailedLaunchKeepsItsDetail() throws {
        let id = UUID().uuidString.lowercased()
        let status = { (extra: String) in
            #"{"request_id":"\#(id)","session_id":"ses-aaaaaaaaaaaa","process_gen":"11111111-1111-4111-8111-111111111111","state":"failed"\#(extra)}"#
        }
        let failed = try JSONDecoder().decode(RemoteLaunchStatus.self,
            from: Data(status(#","detail":"its workspace was never ready; nothing was started""#).utf8))
        XCTAssertEqual(failed.detail, "its workspace was never ready; nothing was started")
        XCTAssertEqual(try JSONDecoder().decode(RemoteLaunchStatus.self, from: JSONEncoder().encode(failed)), failed)
        let old = try JSONDecoder().decode(RemoteLaunchStatus.self, from: Data(status("").utf8))
        XCTAssertNil(old.detail)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("detail"))
    }

    @MainActor
    func testOldHostsGetNoOptionsReportsOrNewLaunchFields() throws {
        let f = AgentOptionsFixture()
        f.connect(features: ["host.launch", "host.workspaces"])
        XCTAssertEqual(f.count("host_agent_options"), 0)
        XCTAssertTrue(f.client.receive(f.reply(["kind": "profiles", "profiles": [AgentOptionsFixture.profile]], to: f.last("host_profiles")!)))
        XCTAssertFalse(f.client.loadingProfiles)
        let profile = try XCTUnwrap(f.client.profiles.first)
        XCTAssertNil(f.client.agentOptions(for: profile))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "none"))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, model: "sonnet"))
        XCTAssertEqual(f.count("host_launch"), 0)
        let id = try XCTUnwrap(f.client.launch(profile, workspace: f.workspace))
        let launch = try XCTUnwrap(f.last("host_launch"))
        XCTAssertNil(launch["auth"]); XCTAssertNil(launch["model"])
        XCTAssertEqual(launch["expires_at"] as? UInt64, f.time + 5 * 60_000)
        XCTAssertNil(f.saved.last?.reportable)
        _ = f.client.checkLaunch(requestID: id)
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.count("host_launch_report"), 0)
        XCTAssertFalse(f.client.canSignIn(requestID: id, .cancel))
    }

    @MainActor
    func testLaunchNeedsAnApprovedModeAndModelFromTheProfilesOptions() throws {
        let f = AgentOptionsFixture()
        f.load()
        let profile = try XCTUnwrap(f.client.profiles.first)
        let options = try XCTUnwrap(f.client.agentOptions(for: profile))
        XCTAssertEqual(options.auth, ["oauth", "env"])
        XCTAssertEqual(options.model, "sonnet")
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "none"))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "credentials"))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "env", model: "haiku"))
        XCTAssertEqual(f.count("host_launch"), 0)
        XCTAssertTrue(f.saved.isEmpty)

        let id = try XCTUnwrap(f.client.launch(profile, workspace: f.workspace, auth: "oauth", model: "opus"))
        let launch = try XCTUnwrap(f.last("host_launch"))
        XCTAssertEqual(launch["auth"] as? String, "oauth")
        XCTAssertEqual(launch["model"] as? String, "opus")
        XCTAssertEqual(launch["expires_at"] as? UInt64, f.time + 15 * 60_000)
        XCTAssertEqual(f.saved.last?.requestID, id)
        XCTAssertEqual(f.saved.last?.auth, "oauth")
        XCTAssertEqual(f.saved.last?.model, "opus")
        XCTAssertEqual(f.saved.last?.reportable, true)
    }

    @MainActor
    func testAProfileWithoutModesLaunchesAsNoneWithoutAModel() throws {
        let f = AgentOptionsFixture()
        f.load(options: [["profile_id": "claude-default", "profile_revision": 4, "auth": ["none"], "models": []]])
        let profile = try XCTUnwrap(f.client.profiles.first)
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "none", model: "sonnet"))
        XCTAssertNotNil(f.client.launch(profile, workspace: f.workspace, auth: "none"))
        XCTAssertEqual(f.last("host_launch")?["auth"] as? String, "none")
        XCTAssertNil(f.last("host_launch")?["model"])
        XCTAssertEqual(f.last("host_launch")?["expires_at"] as? UInt64, f.time + 5 * 60_000)
    }

    /// `--settings` is the report's `settings_args` (Atem agent-auth.md §1), never read from a refusal's detail.
    @MainActor
    func testSettingsArgsComesFromTheReportAndAForbiddenLaunchKeepsItsCode() throws {
        let f = AgentOptionsFixture()
        f.load(options: [AgentOptionsFixture.option])
        let profile = try XCTUnwrap(f.client.profiles.first)
        _ = try XCTUnwrap(f.client.launch(profile, workspace: f.workspace, auth: "oauth"))
        XCTAssertTrue(f.client.receive(f.refusal("forbidden", to: f.last("host_launch")!,
            detail: "auth mode `oauth` is not available: the profile's args pass `--settings`")))
        XCTAssertEqual(f.saved.last?.refusal, "forbidden")

        let g = AgentOptionsFixture()
        g.load(options: [AgentOptionsFixture.option])
        let id = try XCTUnwrap(g.client.launch(try XCTUnwrap(g.client.profiles.first), workspace: g.workspace, auth: "env"))
        XCTAssertTrue(g.client.receive(g.reply(g.launchResult(id, state: "failed"), to: g.last("host_launch")!)))
        _ = g.client.checkLaunch(requestID: id)
        XCTAssertTrue(g.client.receive(g.reply(g.report(id, mode: "env", check: "refused", model: nil, refusal: "settings_args"),
            to: try XCTUnwrap(g.last("host_launch_report")))))
        XCTAssertEqual(g.saved.last?.report?.refusal, "settings_args")
        XCTAssertNil(g.saved.last?.refusal)
    }

    @MainActor
    func testOptionsForAnotherRevisionOrAFailedReadBlockTheLaunch() throws {
        let f = AgentOptionsFixture()
        var stale = AgentOptionsFixture.option; stale["profile_revision"] = 5
        f.load(options: [stale])
        let profile = try XCTUnwrap(f.client.profiles.first)
        XCTAssertNil(f.client.agentOptions(for: profile))
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "oauth"))

        f.client.refreshProfiles()
        XCTAssertTrue(f.client.receive(f.refusal("busy", to: f.last("host_agent_options")!)))
        XCTAssertTrue(f.client.agentOptionsFailed)
        XCTAssertTrue(f.client.receive(f.reply(["kind": "profiles", "profiles": [AgentOptionsFixture.profile]], to: f.last("host_profiles")!)))
        XCTAssertFalse(f.client.loadingProfiles)
        XCTAssertNil(f.client.launch(profile, workspace: f.workspace, auth: "oauth"))
        XCTAssertEqual(f.count("host_launch"), 0)
    }

    @MainActor
    func testClaudeSignInRunsChooseOpenCodeAndVerifyWithoutStoringTheCode() throws {
        let f = AgentOptionsFixture()
        f.load()
        let profile = try XCTUnwrap(f.client.profiles.first)
        let id = try XCTUnwrap(f.client.launch(profile, workspace: f.workspace, auth: "oauth"))
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id, state: "starting"), to: f.last("host_launch")!)))
        _ = f.client.checkLaunch(requestID: id)
        XCTAssertEqual(f.last("host_launch_report")?["request_id"] as? String, id)
        XCTAssertFalse(f.client.canSignIn(requestID: id, .start(kind: "claudeai")))
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "pending"), to: f.last("host_launch_report")!)))
        XCTAssertEqual(f.saved.last?.report?.auth.check, "pending")

        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.count("host_launch_report"), 2)
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signing_in", signIn: Self.choose), to: f.last("host_launch_report")!)))
        XCTAssertEqual(f.saved.last?.report?.sign_in?.kinds, ["claudeai", "console", "sso"])
        XCTAssertFalse(f.client.canSignIn(requestID: id, .code("abc")))
        XCTAssertFalse(f.client.signIn(requestID: id, .start(kind: "bedrock")))
        XCTAssertTrue(f.client.signIn(requestID: id, .start(kind: "claudeai")))
        let start = try XCTUnwrap(f.last("host_launch_sign_in"))
        XCTAssertEqual(start["action"] as? String, "start")
        XCTAssertEqual(start["kind"] as? String, "claudeai")
        XCTAssertTrue(f.client.isSigningIn(requestID: id))
        XCTAssertFalse(f.client.signIn(requestID: id, .cancel))
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signing_in", signIn: Self.open), to: start)))
        XCTAssertEqual(f.saved.last?.report?.sign_in?.domain, "claude.ai")

        XCTAssertFalse(f.client.signIn(requestID: id, .code("has space")))
        XCTAssertFalse(f.client.signIn(requestID: id, .code("")))
        XCTAssertFalse(f.client.signIn(requestID: id, .code(String(repeating: "a", count: 4097))))
        let code = "Xy7_k2-PqR9sTuV0wZ#3f9a1c2e"
        XCTAssertTrue(f.client.signIn(requestID: id, .code(code)))
        let pasted = try XCTUnwrap(f.last("host_launch_sign_in"))
        XCTAssertEqual(pasted["code"] as? String, code)
        let verifying: [String: Any] = ["provider": "claude", "state": "verifying", "expires_at": 1_793_621_400_000]
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signing_in", signIn: verifying), to: pasted)))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(f.saved), as: UTF8.self).contains(code))

        _ = f.client.checkLaunch(requestID: id)
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id, state: "started"), to: f.last("host_launch_query")!)))
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signed_in"), to: f.last("host_launch_report")!)))
        XCTAssertEqual(f.saved.last?.report?.auth.check, "signed_in")
        let reports = f.count("host_launch_report")
        f.time += 5_000; f.client.tick()
        _ = f.client.checkLaunch(requestID: id)
        XCTAssertEqual(f.count("host_launch_report"), reports)
    }

    @MainActor
    func testCodexDeviceSignInAndCancel() throws {
        let f = AgentOptionsFixture()
        f.load(options: [["profile_id": "claude-default", "profile_revision": 4, "auth": ["oauth"], "models": []]])
        let id = try XCTUnwrap(f.client.launch(try XCTUnwrap(f.client.profiles.first), workspace: f.workspace, auth: "oauth"))
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id, state: "starting"), to: f.last("host_launch")!)))
        let device: [String: Any] = ["provider": "codex", "state": "open", "url": "https://auth.openai.com/codex/device",
            "domain": "auth.openai.com", "code": "none", "user_code": "WXYZ-1234", "expires_at": 1_793_621_400_000]
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signing_in", model: nil, signIn: device), to: f.last("host_launch_report")!)))
        XCTAssertEqual(f.saved.last?.report?.sign_in?.user_code, "WXYZ-1234")
        XCTAssertFalse(f.client.canSignIn(requestID: id, .code("anything")))
        XCTAssertTrue(f.client.signIn(requestID: id, .cancel))
        let cancel = try XCTUnwrap(f.last("host_launch_sign_in"))
        XCTAssertEqual(cancel["action"] as? String, "cancel")
        XCTAssertNil(cancel["kind"]); XCTAssertNil(cancel["code"])
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "refused", model: nil, refusal: "sign_in_canceled"), to: cancel)))
        XCTAssertEqual(f.saved.last?.report?.refusal, "sign_in_canceled")
        XCTAssertFalse(f.client.canSignIn(requestID: id, .cancel))
    }

    @MainActor
    func testAReportOfAnotherLaunchOrARefusedStepChangesNothing() throws {
        let f = AgentOptionsFixture()
        f.load()
        let id = try XCTUnwrap(f.client.launch(try XCTUnwrap(f.client.profiles.first), workspace: f.workspace, auth: "oauth"))
        // Before the host answers the launch it may not know the request, so nothing reads its report yet.
        _ = f.client.checkLaunch(requestID: id)
        XCTAssertEqual(f.count("host_launch_report"), 0)
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id, state: "starting"), to: f.last("host_launch")!)))
        let query = try XCTUnwrap(f.last("host_launch_report"))
        XCTAssertFalse(f.client.receive(f.reply(f.report(UUID().uuidString.lowercased(), check: "signed_in"), to: query)))
        XCTAssertNil(f.saved.last?.report)
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, check: "signing_in", signIn: Self.choose), to: query)))
        XCTAssertTrue(f.client.signIn(requestID: id, .start(kind: "console")))
        XCTAssertTrue(f.client.receive(f.refusal("invalid_request", to: f.last("host_launch_sign_in")!)))
        XCTAssertNotNil(f.client.signInStatus)
        XCTAssertEqual(f.saved.last?.report?.sign_in?.state, "choose")
        XCTAssertEqual(f.sent.last?["op"] as? String, "host_launch_report")
        XCTAssertNil(f.saved.last?.refusal)
    }

    @MainActor
    func testARefusedReportReadStopsPollingAndAFinishedLaunchIsReadOnce() throws {
        let f = AgentOptionsFixture()
        f.load()
        let id = try XCTUnwrap(f.client.launch(try XCTUnwrap(f.client.profiles.first), workspace: f.workspace, auth: "env"))
        XCTAssertTrue(f.client.receive(f.reply(f.launchResult(id, state: "failed"), to: f.last("host_launch")!)))
        _ = f.client.checkLaunch(requestID: id)
        XCTAssertEqual(f.count("host_launch_report"), 1)
        XCTAssertTrue(f.client.receive(f.reply(f.report(id, mode: "env", check: "refused", refusal: "no_key"), to: f.last("host_launch_report")!)))
        XCTAssertEqual(f.saved.last?.report?.refusal, "no_key")
        f.time += 5_000; f.client.tick()
        XCTAssertEqual(f.count("host_launch_report"), 1)

        let g = AgentOptionsFixture()
        g.load()
        let other = try XCTUnwrap(g.client.launch(try XCTUnwrap(g.client.profiles.first), workspace: g.workspace, auth: "env"))
        XCTAssertTrue(g.client.receive(g.reply(g.launchResult(other, state: "starting"), to: g.last("host_launch")!)))
        // A busy host is asked again; another refusal ends the reads for this launch.
        XCTAssertTrue(g.client.receive(g.refusal("busy", to: g.last("host_launch_report")!)))
        g.time += 5_000; g.client.tick()
        _ = g.client.checkLaunch(requestID: other)
        XCTAssertEqual(g.count("host_launch_report"), 2)
        XCTAssertTrue(g.client.receive(g.refusal("forbidden", to: g.last("host_launch_report")!)))
        g.time += 5_000; g.client.tick()
        _ = g.client.checkLaunch(requestID: other)
        XCTAssertEqual(g.count("host_launch_report"), 2)
    }
}

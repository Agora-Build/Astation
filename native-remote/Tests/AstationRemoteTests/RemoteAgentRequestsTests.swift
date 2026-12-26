import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The `cred_requested` hints of r9-vectors-push-hint.json, with the vectors' device keys and the custody vectors' list
/// of the same account.
@MainActor
final class RemoteCredRequestHintsTests: XCTestCase {
    private var vectors: CustodyVectors!
    private var texts: [String] = []
    private var now: UInt64 = 0

    override func setUp() async throws {
        vectors = try CustodyVectors()
        let push = try KeyVectors.load("r9-vectors-push-hint")
        texts = try XCTUnwrap(push["cred_requested"] as? [Any]).map { try CustodyVectors.json($0) }
        now = try XCTUnwrap(push["verifier_now"] as? UInt64)
    }

    private func reader(_ device: String) throws -> RemoteCredRequestHints {
        RemoteCredRequestHints(device: device, encKeyID: "enc", provider: try vectors.provider(device))
    }

    private func body(_ text: String) throws -> [String: Any] {
        let hint = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try XCTUnwrap(hint["body"] as? [String: Any])
    }

    func testEveryOpenHintOpensForItsOwnCustodianOnceAndAResolvedOneEndsIt() throws {
        let log = try vectors.log(head: 7, now: now)
        var opened = 0, resolved = 0
        for text in texts {
            let body = try body(text), id = try XCTUnwrap(body["request_id"] as? String)
            if body["state"] as? String == "open" {
                let device = try XCTUnwrap((body["recipient"] as? [String: Any])?["device_id"] as? String)
                let mine = try reader(device), other = try reader(device == "dev-mac" ? "dev-phone" : "dev-mac")
                guard case .open(let host, let request)? = try mine.receive(text, log: log, now: now) else { return XCTFail(id) }
                XCTAssertEqual(host, "host-a")
                XCTAssertEqual(request.requestId, id)
                XCTAssertFalse(request.why.isEmpty)
                XCTAssertNil(try mine.receive(text, log: log, now: now), "a repeat")
                XCTAssertNil(try other.receive(text, log: log, now: now), "another custodian's")
                opened += 1
            } else {
                let mine = try reader("dev-mac")
                XCTAssertEqual(try mine.receive(text, log: log, now: now), .resolved(host: "host-a", request: id))
                for open in try texts.filter({ try self.body($0)["request_id"] as? String == id && $0 != text }) {
                    XCTAssertNil(try mine.receive(open, log: log, now: now), "an open after its end")
                }
                resolved += 1
            }
        }
        XCTAssertGreaterThanOrEqual(opened, 2)
        XCTAssertGreaterThanOrEqual(resolved, 1)
    }

    func testAHintThatDoesntOpenIsTriedAgain() throws {
        let log = try vectors.log(head: 7, now: now), text = try XCTUnwrap(texts.first {
            ((try? body($0)["recipient"]) as? [String: Any])?["device_id"] as? String == "dev-mac"
        })
        let keys = try vectors.provider("dev-mac")
        let mine = RemoteCredRequestHints(device: "dev-mac", encKeyID: "enc", provider: keys)
        keys.openFails = true
        XCTAssertThrowsError(try mine.receive(text, log: log, now: now))
        keys.openFails = false
        XCTAssertNotNil(try mine.receive(text, log: log, now: now))
    }
}

/// The host at the other end of a channel: it lists its requests, takes answers and serves its messages, in the wire
/// forms the library reads.
@MainActor
final class RequestingHost {
    static let account = CredVectors.account, id = "dev-1"
    var requests: [[String: Any]] = []
    /// How many answers it is too busy to take.
    var busy = 0
    var outcome = "recorded"
    var entries: [[String: Any]] = []
    var texts: [String: String] = [:]
    var sent: [RemoteAgentOperation] = []
    var answers: [CredAnswer] { sent.compactMap { if case .credAnswer(_, let answer) = $0 { return answer } else { return nil } } }
    /// The `data` of each message a person sent.
    var published: [[String: Any]] = []
    /// What happened, in order, beside what a test notes itself.
    var events: [String] = []
    private(set) lazy var items = RemoteHostItems(host: RemoteWorkHost(account: Self.account, device: Self.id, trust: 1),
        clock: { 1_800_000_000_000 }) { [unowned self] in try perform($0) }

    private func perform(_ operation: RemoteAgentOperation) throws -> String {
        sent.append(operation)
        let id = UUID().uuidString.lowercased()
        switch operation {
        case .credRequests: try reply("cred_requests_result", re: id, ["requests": requests])
        case .credAnswer(let request, _):
            events.append("answer")
            if busy > 0 {
                busy -= 1
                deliver(.error(code: "busy", re: id, detail: nil, json: "{}"))
            } else {
                try reply("cred_answer_result", re: id, ["request_id": request, "outcome": outcome])
                requests.removeAll { $0["request_id"] as? String == request }
            }
        case .activityList: try result(["kind": "activity", "entries": entries, "next": entries.count, "more": false], re: id)
        case .messageQuery(let message):
            try result(["kind": "item", "item": ["at": 1_800_000_000_000, "id": message, "kind": "message", "n": 1, "status": "consumed",
                "context": [Any](), "from_session": "ses-abcdefgh2345", "text": texts[message] ?? ""] as [String: Any]], re: id)
        case .message(let wire):
            let root = try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any]
            let data = root?["data"] as? [String: Any] ?? [:]
            published.append(data)
            try result(["kind": "item", "item": ["at": 1_800_000_000_000, "id": (data["message"] as? [String: Any])?["message_id"] ?? "",
                "kind": "message", "n": 1, "status": "delivered"] as [String: Any]], re: data["id"] as? String ?? "")
        default: XCTFail("an unexpected \(operation)")
        }
        return id
    }

    private func result(_ result: [String: Any], re: String) throws {
        try reply("host_work_result", re: re, ["attachment_gen": "44444444-4444-4444-8444-444444444444", "channel_id": "channel",
            "host": ["account_id": Self.account, "atem_device_id": Self.id, "host_trust_gen": 1] as [String: Any], "result": result])
    }

    private func reply(_ op: String, re: String, _ fields: [String: Any]) throws {
        let data = fields.merging(["v": 1, "op": op, "id": UUID().uuidString.lowercased(), "re": re]) { mine, _ in mine }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session", "data": data]), as: UTF8.self)
        deliver(.family(family: "session", op: op, json: json))
    }

    private func deliver(_ event: ClientEvent) {
        Task { XCTAssertTrue(items.receive(event), "\(event)") }
    }
}

/// Requests and session access as an app holds them: the requesting host over real library reads and checks, and
/// acct-1's credentials at the Station in memory, written by the real custodian.
@MainActor
final class RemoteAgentRequestsTests: XCTestCase {
    private var account: Account!
    private var host: RequestingHost!
    private var agents: [String: RemoteAgentRequests.Agent]? = [:]
    private var pauses = 0
    /// Runs with each pause.
    private var listed: () -> Void = {}
    private var changes = 0
    private var fetched: [String] = []
    private var now: UInt64 = 1_800_000_000_000
    private let session = "ses-abcdefgh2345", other = "ses-bcdefghj2345"
    private let request = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private let message = "2c3d4e5f-6a7b-4c8d-a9e0-f1a2b3c4d5e6"
    private let appID = String(repeating: "0a", count: 16)

    override func setUp() async throws {
        account = try await Account()
        host = RequestingHost()
        agents = [session: .init(provider: "claude", process: "9b2e4c6d-8f0a-4b1c-9d3e-5f7a9b1c3d5e", project: CredVectors.projectID, state: "running")!]
    }

    private func subject() -> RemoteAgentRequests {
        let store = account.store, appID = appID
        return RemoteAgentRequests(device: "mgr-1", environment: .init(
            items: { [unowned self] in $0 == RequestingHost.id ? host.items : nil },
            agents: { [unowned self] in $0 == RequestingHost.id ? agents : nil },
            store: { store },
            connections: { [RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora",
                items: [.init(id: appID, name: "Astation dev")])] },
            key: { [unowned self] id in
                fetched.append(id)
                return RemoteAgoraKey(appID: id, certificate: String(repeating: "0b", count: 16))
            },
            changed: { [unowned self] in changes += 1 },
            pause: { [unowned self] _ in await MainActor.run { pauses += 1; listed() } }, now: { [unowned self] in now }))
    }

    private func ask(_ reference: String = "NPM_TOKEN", id: String? = nil, terminal: Bool = false, at created: UInt64 = 1_799_999_999_000) -> [String: Any] {
        var row: [String: Any] = ["request_id": id ?? request, "ref": reference, "why": "Publish the package", "created_at": created,
            "expires_at": created + 86_400_000]
        guard !terminal else { return row }
        row["session_id"] = session
        row["project_id"] = CredVectors.projectID
        row["repo"] = CredVectors.repo.id
        return row
    }

    private func need(_ status: String = "sent", at created: UInt64 = 1_799_999_999_000, from session: String? = "ses-abcdefgh2345",
        seq: Int = 1) -> [String: Any] {
        var from: [String: Any] = ["sender": "host:dev-1"]
        from["session"] = session
        return ["changed_at": created, "created_at": created, "from": from, "id": message, "kind": "message",
            "n": status == "sent" ? 0 : 1, "seq": seq, "status": status, "to": ["astation": true]]
    }

    private func entry(_ row: [String: Any]) throws -> ActivityEntry {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session", "data": ["v": 1, "op": "activity_changed",
            "id": "33333333-3333-4333-8333-333333333333", "entry": row] as [String: Any]]), as: UTF8.self)
        return try activityChangedRead(messageJson: json).entry
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "it didn't settle")
    }

    private func save(_ name: String = "NPM_TOKEN", in scope: CredScope = CredVectors.repo) async throws {
        try await account.custodian.save(name, "npm-1", in: scope)
    }

    // MARK: Reading

    func testAReadyChannelReadsTheHostsRequestsAndItsListIsWhatCounts() async throws {
        let requests = subject()
        host.requests = [ask(id: message, terminal: true, at: 1_799_999_998_000), ask(), ask(appID, id: UUID().uuidString.lowercased(), at: 1_799_999_999_500)]
        requests.channelReady("dev-1")
        try await settle { requests.open.count == 3 }
        XCTAssertEqual(requests.open.map(\.kind), [.credential, .credential, .connection], "oldest first; an App ID is a connection's")
        let asked = requests.open[1]
        XCTAssertEqual([asked.id, asked.host, asked.reference, asked.why, asked.session, asked.project, asked.repo],
            [request, "dev-1", "NPM_TOKEN", "Publish the package", session, CredVectors.projectID, CredVectors.repo.id])
        XCTAssertNil(requests.open[0].session, "from a terminal")
        XCTAssertNil(requests.open[0].place(.session), "a terminal's has no session to give it to")

        host.requests = [ask()]
        await requests.read("dev-1")
        XCTAssertEqual(requests.open.map(\.id), [request], "one it no longer lists is over")
        now = 1_800_086_399_000
        XCTAssertTrue(requests.open.isEmpty, "a day after it was made")
    }

    func testAHintOpensACardWithNoChannelAndItsEndClosesIt() async throws {
        let requests = subject()
        let hinted = try credRequestRead(json: String(decoding: JSONSerialization.data(withJSONObject: ask(), options: [.sortedKeys,
            .withoutEscapingSlashes]), as: UTF8.self))
        requests.hinted(.open(host: "another-host", hinted))
        XCTAssertEqual(requests.open.map(\.host), ["another-host"], "no channel to it: the hint itself says enough")
        requests.hinted(.resolved(host: "another-host", request: request))
        XCTAssertTrue(requests.open.isEmpty)
        requests.hinted(.open(host: "another-host", hinted))
        XCTAssertTrue(requests.open.isEmpty, "over stays over")

        host.requests = []
        let second = subject()
        second.hinted(.open(host: "dev-1", hinted))
        try await settle { second.open.isEmpty }
        XCTAssertEqual(host.sent, [.credRequests], "an open channel is asked, and its list counts")
    }

    // MARK: Answering

    func testApprovingForTheSessionPutsARowInTheHostsScopeAndThenTellsTheHost() async throws {
        try await save()
        let asked = account.asked
        let requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        account.station.beforeCommit = { [unowned host] in DispatchQueue.main.async { host?.events.append("stored") } }
        let outcome = try await requests.answer(request, .session, over: host.items)
        XCTAssertEqual(outcome, .recorded)
        XCTAssertEqual(host.events, ["stored", "answer"], "the Station first")
        XCTAssertEqual(host.answers, [.session])
        XCTAssertEqual(account.asked, asked + 1, "one confirmation")
        XCTAssertEqual(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), .value(value: "npm-1", sessions: [session]))
        let names = try await account.names()
        XCTAssertEqual(names.entries.map(\.scopes), [[CredVectors.repo]], "a sessions row isn't listed")
        XCTAssertTrue(requests.open.isEmpty)
        XCTAssertTrue(fetched.isEmpty)
    }

    func testAnotherChoiceWritesARowThereWithItsEntry() async throws {
        try await save(in: .host("dev-1"))
        for (answer, scope) in [(CredAnswer.repo, CredVectors.repo), (.project, CredVectors.project), (.global, .global)] {
            let requests = subject()
            host.requests = [ask()]
            await requests.read("dev-1")
            let outcome = try await requests.answer(request, answer, over: host.items)
            XCTAssertEqual(outcome, .recorded)
            XCTAssertEqual(try account.hostRead(scope, "NPM_TOKEN"), .value(value: "npm-1", sessions: []))
            let names = try await account.names()
            XCTAssertEqual(names.entries.last?.scopes, [scope])
            XCTAssertEqual(host.answers.last, answer)
        }
    }

    func testAValueThatDiffersBetweenScopesIsRefusedAndTheSameOneEverywhereIsGiven() async throws {
        try await save()
        try await account.custodian.save("NPM_TOKEN", "npm-2", in: .global)
        let commits = account.commits, requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        for answer in [CredAnswer.session, .project] {
            do { _ = try await requests.answer(request, answer, over: host.items); XCTFail("which of the two?") }
            catch {
                XCTAssertEqual(error.localizedDescription,
                    "NPM_TOKEN has different values in different scopes. In Credentials, copy the one the agent needs.")
            }
        }
        XCTAssertEqual(account.commits, commits)
        XCTAssertTrue(host.answers.isEmpty)
        XCTAssertEqual(requests.open.map(\.id), [request], "it stays, to be answered once the owner chose")

        try await account.custodian.save("NPM_TOKEN", "npm-1", in: .global)
        let outcome = try await requests.answer(request, .session, over: host.items)
        XCTAssertEqual(outcome, .recorded)
        XCTAssertEqual(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), .value(value: "npm-1", sessions: [session]))
    }

    func testABusyHostIsToldAgainAndNothingIsWrittenTwice() async throws {
        try await save()
        let requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        host.busy = 2
        let outcome = try await requests.answer(request, .session, over: host.items)
        XCTAssertEqual(outcome, .recorded)
        XCTAssertEqual(host.answers.count, 3)
        XCTAssertEqual(pauses, 2)

        let commits = account.commits
        host.requests = [ask(id: message)]
        await requests.read("dev-1")
        host.busy = 100
        do { _ = try await requests.answer(message, .session, over: host.items); XCTFail("recorded nothing") }
        catch { XCTAssertEqual(error as? RemoteAgentRequests.Failure, .busy) }
        XCTAssertEqual(requests.open.map(\.id), [message], "it stays, to be answered again")
        XCTAssertEqual(account.commits, commits, "the session has it already")
    }

    func testADenialWritesNothingAndAsksNobody() async throws {
        try await save()
        let asked = account.asked, commits = account.commits
        let requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        let outcome = try await requests.answer(request, .denied, over: host.items)
        XCTAssertEqual(outcome, .recorded)
        XCTAssertEqual(host.answers, [.denied])
        XCTAssertEqual([account.asked, account.commits], [asked, commits])
    }

    func testARequestThatEndedWritesNothing() async throws {
        try await save()
        let commits = account.commits
        let requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        host.requests = []
        let gone = try await requests.answer(request, .session, over: host.items)
        XCTAssertEqual(gone, .ended)
        XCTAssertEqual(account.commits, commits)
        XCTAssertTrue(host.answers.isEmpty)

        host.requests = [ask(id: message)]
        await requests.read("dev-1")
        host.outcome = "ended"
        let late = try await requests.answer(message, .denied, over: host.items)
        XCTAssertEqual(late, .ended, "another device answered first")
        XCTAssertTrue(requests.open.isEmpty)
    }

    func testAnApprovalTheOwnerDoesntConfirmTellsTheHostNothing() async throws {
        try await save()
        let requests = subject()
        host.requests = [ask()]
        await requests.read("dev-1")
        account.signer.cancel = true
        do { _ = try await requests.answer(request, .session, over: host.items); XCTFail("approved without the owner") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(host.answers.isEmpty)
        XCTAssertEqual(requests.open.map(\.id), [request])
    }

    /// Ticked, with no access yet: its key comes from the service. An App ID names the same connection.
    func testAConnectionWithNoRowIsFetchedFromItsService() async throws {
        try await account.custodian.connect("Agora:Astation dev", .connection(publicFields: [], secretFields: [], sessions: []), in: [])
        for (answer, reference) in [(CredAnswer.project, "Agora:Astation dev"), (.session, appID)] {
            let requests = subject()
            host.requests = [ask(reference)]
            await requests.read("dev-1")
            _ = try await requests.answer(request, answer, over: host.items)
        }
        XCTAssertEqual(fetched, [appID], "the second copies the first's row")
        let row = CredContent.connection(publicFields: [CredField(name: "app_id", value: appID)],
            secretFields: [CredField(name: "certificate", value: String(repeating: "0b", count: 16))], sessions: [])
        XCTAssertEqual(try account.hostRead(CredVectors.project, "Agora:Astation dev"), row)
        guard case .connection(_, _, let sessions)? = try account.hostRead(.host("dev-1"), "Agora:Astation dev") else { return XCTFail("no row") }
        XCTAssertEqual(sessions, [session])
    }

    // MARK: Messages to Astation

    func testANeedShowsItsWholeTextUntilAPersonAnswersIt() async throws {
        let requests = subject()
        host.entries = [need()]
        host.texts[message] = "I need the staging password.\nWhere is it?"
        requests.channelReady("dev-1")
        try await settle { requests.open.count == 1 }
        XCTAssertEqual(requests.open[0].kind, .need)
        XCTAssertEqual(requests.open[0].why, "I need the staging password.\nWhere is it?")
        XCTAssertEqual(requests.open[0].session, session)
        XCTAssertNil(requests.open[0].reference)

        // Its reading, as the host then lists it, is no answer.
        requests.take(try entry(need("consumed", seq: 2)), host: "dev-1")
        XCTAssertEqual(requests.open.count, 1)
        XCTAssertEqual(host.sent.filter { $0 == .messageQuery(id: message) }.count, 1)

        try await requests.reply(message, "Use the GitHub registry", over: host.items)
        XCTAssertTrue(requests.open.isEmpty)
        let sent = try XCTUnwrap(host.published.first?["message"] as? [String: Any])
        XCTAssertEqual(sent["text"] as? String, "Use the GitHub registry")
        XCTAssertEqual(sent["sender"] as? String, "member:mgr-1")
        XCTAssertEqual((sent["target"] as? [String: Any])?["session_id"] as? String, session)
        XCTAssertEqual((sent["target"] as? [String: Any])?["process_gen"] as? String, agents?[session]?.process)
    }

    func testANeedIsOverWhenAnotherDeviceRepliedOrItsAgentStopped() async throws {
        host.texts[message] = "Which registry?"
        let requests = subject()
        requests.take(try entry(need()), host: "dev-1")
        try await settle { requests.open.count == 1 }
        agents = [:]
        XCTAssertTrue(requests.open.isEmpty, "its agent stopped")
        do { try await requests.reply(message, "Too late", over: host.items); XCTFail("nobody to tell") }
        catch { XCTAssertEqual(error as? RemoteAgentRequests.Failure, .agentStopped) }
        agents = [session: .init(provider: "codex", process: "p", project: nil, state: "running")!]
        XCTAssertEqual(requests.open.count, 1)

        func person(_ created: UInt64, _ session: String, seq: Int) throws -> ActivityEntry {
            try entry(["changed_at": created, "created_at": created, "from": ["sender": "member:mgr-2"], "id": UUID().uuidString.lowercased(),
                "kind": "message", "n": 1, "seq": seq, "status": "consumed", "to": ["host_id": "dev-1", "sessions": [session]] as [String: Any]])
        }
        requests.take(try person(1_799_999_998_000, session, seq: 5), host: "dev-1")
        requests.take(try person(1_800_000_000_000, other, seq: 6), host: "dev-1")
        XCTAssertEqual(requests.open.count, 1, "one sent before it, and one to another agent")
        requests.take(try person(1_800_000_000_000, session, seq: 7), host: "dev-1")
        XCTAssertTrue(requests.open.isEmpty)
        XCTAssertTrue(host.published.isEmpty)
    }

    private func said(_ text: String = "I need the staging", from session: String? = "ses-abcdefgh2345", on host: String = "dev-1",
        at created: UInt64 = 1_799_999_999_000) -> RemoteAstationMessage {
        RemoteAstationMessage(host: RemoteWorkHost(account: RequestingHost.account, device: host, trust: 1), messageID: message,
            fromSession: session, text: text, createdAt: created)
    }

    func testAMessagesHintIsACardUntilTheHostsListHasTheWholeText() async throws {
        let requests = subject()
        requests.hinted(said())
        XCTAssertEqual(requests.open.map(\.id), [message], "no channel is needed")
        XCTAssertEqual(requests.open[0].kind, .need)
        XCTAssertEqual([requests.open[0].host, requests.open[0].why, requests.open[0].session], ["dev-1", "I need the staging", session])
        XCTAssertTrue(host.sent.isEmpty)

        host.entries = [need()]
        host.texts[message] = "I need the staging password.\nWhere is it?"
        requests.channelReady("dev-1")
        try await settle { requests.open.first?.why == "I need the staging password.\nWhere is it?" }
        XCTAssertEqual(requests.open.count, 1, "the same message once")
        requests.hinted(said())
        XCTAssertEqual(requests.open.map(\.why), ["I need the staging password.\nWhere is it?"], "a copy of the hint changes nothing")

        try await requests.reply(message, "In the vault", over: host.items)
        XCTAssertTrue(requests.open.isEmpty)
        requests.hinted(said())
        requests.take(try entry(need("consumed", seq: 2)), host: "dev-1")
        XCTAssertTrue(requests.open.isEmpty, "it has its reply")
    }

    func testAHintedMessageEndsWithItsDayAndItsSession() async throws {
        let requests = subject()
        requests.hinted(said())
        agents = [:]
        XCTAssertTrue(requests.open.isEmpty, "its session is over")
        agents = [session: .init(provider: "codex", process: "p", project: nil, state: "running")!]
        XCTAssertEqual(requests.open.count, 1)
        now = 1_800_086_399_000
        XCTAssertTrue(requests.open.isEmpty, "a day after it was sent")

        let late = subject()
        late.hinted(said())
        now = 1_800_000_000_000
        XCTAssertTrue(late.open.isEmpty, "stale when it came")
        late.hinted(said(from: nil))
        late.hinted(said(""))
        XCTAssertTrue(late.open.isEmpty, "a terminal's has nobody to answer, and one with no text says nothing")
    }

    /// The channel a reply opens lists the host's agents a moment after it is ready.
    func testAReplyWaitsForTheListOfAChannelJustOpened() async throws {
        let requests = subject(), running = agents
        requests.hinted(said())
        agents = nil
        listed = { [unowned self] in if pauses == 2 { agents = running } }
        try await requests.reply(message, "In the vault", over: host.items)
        XCTAssertEqual(pauses, 2)
        XCTAssertEqual(host.published.count, 1)
        XCTAssertTrue(requests.open.isEmpty)

        let other = subject()
        other.hinted(said())
        agents = nil
        listed = {}
        do { try await other.reply(message, "In the vault", over: host.items); XCTFail("nobody to tell yet") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .notReady) }
        XCTAssertEqual(other.open.count, 1, "it stays, to be answered again")
        XCTAssertEqual(host.published.count, 1)
    }

    func testAMessageFromTheOwnersOwnTerminalIsNoNeed() async throws {
        let requests = subject()
        requests.take(try entry(need(from: nil)), host: "dev-1")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(requests.open.isEmpty)
        XCTAssertTrue(host.sent.isEmpty)
    }

    // MARK: Access for one session

    func testASessionsAccessIsListedAndTakenAwayWithNobodyAsked() async throws {
        try await save()
        let store = account.store
        let place = RemoteConnectionPlace(scope: "host", id: "dev-1")
        for id in [session, other] {
            try await store.approve("npm_token", in: place, session: id, connections: { [] }, key: { _ in throw RemoteCredentialError.notFound })
        }
        XCTAssertEqual(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), .value(value: "npm-1", sessions: [session, other]))
        var list = try await store.sessions()
        XCTAssertEqual(list, [.init(reference: "NPM_TOKEN", host: "dev-1", session: session), .init(reference: "NPM_TOKEN", host: "dev-1", session: other)])
        XCTAssertEqual(Set(list.map(\.id)).count, 2)

        let asked = account.asked
        try await store.end([list[1]])
        XCTAssertEqual(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), .value(value: "npm-1", sessions: [session]))
        try await store.end([list[1]])
        try await store.end([list[0]])
        XCTAssertNil(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), "the row goes with its last session")
        XCTAssertEqual(account.asked, asked, "routine: no confirmation")
        list = try await store.sessions()
        XCTAssertTrue(list.isEmpty)
        let names = try await account.names()
        XCTAssertEqual(names.entries.map(\.scopes), [[CredVectors.repo]])
    }

    func testASessionThatIsGoneLosesItsAccessByItself() async throws {
        try await save()
        let place = RemoteConnectionPlace(scope: "host", id: "dev-1")
        for id in [session, other] {
            try await account.store.approve("NPM_TOKEN", in: place, session: id, connections: { [] }, key: { _ in throw RemoteCredentialError.notFound })
        }
        let asked = account.asked
        var commits = account.commits
        let requests = subject()
        agents = nil
        requests.agentsChanged("dev-1")
        agents = [session: .init(provider: "claude", process: "p", project: nil, state: "running")!, other: .init(provider: "codex", process: "q", project: nil, state: "running")!]
        requests.agentsChanged("dev-1")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(account.commits, commits, "no list, and then one with both: nothing ends")

        agents?[other] = .init(provider: "codex", process: "q", project: nil, state: "interrupted")
        requests.agentsChanged("dev-1")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(account.commits, commits, "Atem restarts and the session goes on: it keeps what it has")

        agents?[other] = .init(provider: "codex", process: "q", project: nil, state: "exited")
        XCTAssertNil(agents?[other])
        requests.agentsChanged("dev-1")
        try await settle { account.commits == commits + 1 }
        commits += 1
        XCTAssertEqual(try account.hostRead(.host("dev-1"), "NPM_TOKEN"), .value(value: "npm-1", sessions: [session]))
        requests.agentsChanged("dev-1")
        agents?["ses-cdefghjk2345"] = .init(provider: "claude", process: "r", project: nil, state: "running")
        requests.agentsChanged("dev-1")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(account.commits, commits, "one that starts ends nothing")
        XCTAssertEqual(account.asked, asked)
    }
}

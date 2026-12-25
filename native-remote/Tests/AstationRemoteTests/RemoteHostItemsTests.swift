import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class ItemsFixture {
    /// The host of the vectors' requests and results.
    let host = RemoteWorkHost(account: "acct-test-1", device: "host-a", trust: 1)
    var sent: [RemoteAgentOperation] = []
    var time: UInt64 = 1_793_264_000_000
    var failSend = false
    /// The `id` the channel gives the next typed request, and the next `work_cancel`'s own.
    var nextID = "11111111-1111-4111-8111-111111111111"
    var changed: [ActivityEntry] = []
    lazy var items: RemoteHostItems = {
        let items = RemoteHostItems(host: host, clock: { self.time }, makeID: { self.nextID }) { operation in
            if self.failSend { throw RemoteChannelError.notReady }
            self.sent.append(operation)
            // The channel names only its typed requests.
            if case .message = operation { return "" }
            return self.nextID
        }
        items.onChanged = { self.changed.append($0) }
        return items
    }()

    /// Sends the request a vector holds, as the app would.
    func ask(_ request: [String: Any], page: @escaping RemoteHostItems.Answer<ActivityPage> = { _ in },
             item: @escaping RemoteHostItems.Answer<ItemInfo> = { _ in }) throws {
        let data = try XCTUnwrap(request["data"] as? [String: Any])
        nextID = try XCTUnwrap(data["id"] as? String)
        let task = data["task_id"] as? String ?? "", decision = data["request_id"] as? String ?? ""
        switch data["op"] as? String {
        case "activity_list":
            items.list(project: data["project_id"] as? String, after: try XCTUnwrap(data["after"] as? UInt64), completion: page)
        case "work_resume": items.resume(taskID: task, requestID: decision, completion: item)
        case "work_done": items.done(taskID: task, requestID: decision, completion: item)
        default: XCTFail("No such request")
        }
    }
}

final class RemoteHostItemsTests: XCTestCase {
    private let task = "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a"
    private let decision = "22222222-2222-4222-8222-222222222222"

    private func cases(_ name: String) throws -> [[String: Any]] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "host-work-items-v1", withExtension: "json", subdirectory: "Fixtures"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root[name] as? [[String: Any]])
    }

    /// The vectors' answers to the requests `ItemsFixture.ask` makes. The pin's four requests for one item's status
    /// (`work_cancel`, `work_query`, `message_query`, `work_interrupt`) aren't asked through the channel yet.
    private func answers(_ answers: Bool) throws -> [[String: Any]] {
        try cases("answers").filter { item in
            let op = ((item["request"] as? [String: Any])?["data"] as? [String: Any])?["op"] as? String
            return item["answers"] as? Bool == answers && ["activity_list", "work_resume", "work_done"].contains(op)
        }
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    /// A `host_work_result`'s `data`, as the channel hands it over.
    private func answer(_ data: Any) throws -> (wire: String, event: ClientEvent) {
        let wire = try json(["type": "session", "data": data])
        return (wire, .family(family: "session", op: "host_work_result", json: wire))
    }

    private func refusal(_ code: String, re: String?) -> ClientEvent {
        .error(code: code, re: re, detail: nil, json: "{}")
    }

    @MainActor
    func testEachRequestGoesOutAsItsOperation() throws {
        let f = ItemsFixture()
        f.items.list(project: nil, after: 0) { _ in }
        f.items.list(project: "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8", after: 41) { _ in }
        f.items.resume(taskID: task, requestID: decision) { _ in }
        f.items.done(taskID: task, requestID: decision) { _ in }
        XCTAssertEqual(f.sent, [.activityList(project: nil, after: 0),
            .activityList(project: "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8", after: 41),
            .workResume(task: task, request: decision), .workDone(task: task, request: decision)])

        f.nextID = "33333333-3333-4333-8333-333333333333"
        f.items.cancel(id: task) { _ in }
        guard case .message(let wire)? = f.sent.last else { return XCTFail("A cancel goes as a host-work message") }
        XCTAssertTrue(hostWorkRequestValid(messageJson: wire))
        XCTAssertTrue(hostWorkRequestAvailable(messageJson: wire, features: ["host.work"]))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        XCTAssertEqual(root["type"] as? String, "session")
        let data = try XCTUnwrap(root["data"] as? [String: Any])
        XCTAssertEqual(Set(data.keys), ["v", "op", "id", "host", "task_id"])
        XCTAssertEqual(data["op"] as? String, "work_cancel")
        XCTAssertEqual(data["id"] as? String, "33333333-3333-4333-8333-333333333333")
        XCTAssertEqual(data["task_id"] as? String, task)
        let host = try XCTUnwrap(data["host"] as? [String: Any])
        XCTAssertEqual(Set(host.keys), ["account_id", "atem_device_id", "host_trust_gen"])
        XCTAssertEqual(host["account_id"] as? String, "acct-test-1")
        XCTAssertEqual(host["atem_device_id"] as? String, "host-a")
        XCTAssertEqual(host["host_trust_gen"] as? Int, 1)
    }

    @MainActor
    func testAnAnswerInTheVectorsReachesItsRequest() throws {
        var read = 0
        for item in try answers(true) {
            let name = try XCTUnwrap(item["name"] as? String)
            let f = ItemsFixture()
            var page: Result<ActivityPage, RemoteHostRouteError>?, status: Result<ItemInfo, RemoteHostRouteError>?
            try f.ask(XCTUnwrap(item["request"] as? [String: Any]), page: { page = $0 }, item: { status = $0 })
            let (wire, event) = try answer(XCTUnwrap(item["result"]))
            XCTAssertTrue(itemResultAnswers(requestJson: try json(XCTUnwrap(item["request"])), resultJson: wire), name)

            XCTAssertTrue(f.items.receive(event), name)
            switch try itemResultRead(messageJson: wire).result {
            case .activity(let expected): XCTAssertEqual(try page?.get(), expected, name)
            case .item(let expected): XCTAssertEqual(try status?.get(), expected, name)
            }
            XCTAssertFalse(f.items.receive(event), "An answer is taken once: \(name)")
            read += 1
        }
        XCTAssertEqual(read, 9)
    }

    /// The connection closes the channel on a result that doesn't answer its request, so these never arrive. One
    /// with another `re`, kind or item is still not handed to the request.
    @MainActor
    func testAResultThatDoesntAnswerIsNotHandedOver() throws {
        var waiting: [String] = [], failed: [String] = []
        for item in try answers(false) {
            let name = try XCTUnwrap(item["name"] as? String)
            let f = ItemsFixture()
            var failure: RemoteHostRouteError?, answered = false
            try f.ask(XCTUnwrap(item["request"] as? [String: Any]), page: {
                answered = true
                if case .failure(let error) = $0 { failure = error }
            }, item: {
                answered = true
                if case .failure(let error) = $0 { failure = error }
            })
            let (wire, event) = try answer(XCTUnwrap(item["result"]))
            XCTAssertFalse(itemResultAnswers(requestJson: try json(XCTUnwrap(item["request"])), resultJson: wire), name)
            XCTAssertEqual(f.items.receive(event), answered, name)
            if !answered { waiting.append(name) }
            if let failure {
                XCTAssertEqual(failure, .unavailable, name)
                failed.append(name)
            }
        }
        XCTAssertEqual(waiting, ["another request's answer"])
        XCTAssertEqual(failed, ["another task's status", "a page for a decision", "a status for the list",
            "a status for the list, from a query's answer"])
    }

    @MainActor
    func testACancelIsAnsweredByTheItemsStatus() throws {
        let cancelled = try XCTUnwrap(cases("items").first { $0["name"] as? String == "a task cancelled" }?["result"])
        var result = try XCTUnwrap(cases("results").first?["result"] as? [String: Any])
        result["result"] = cancelled

        let f = ItemsFixture()
        f.nextID = "55555555-5555-4555-8555-555555555555"
        var status: Result<ItemInfo, RemoteHostRouteError>?
        f.items.cancel(id: task) { status = $0 }
        XCTAssertFalse(f.items.receive(try answer(result).event), "Its own id names the request, not the one the channel returns")
        result["re"] = "55555555-5555-4555-8555-555555555555"
        XCTAssertTrue(f.items.receive(try answer(result).event))
        let item = try XCTUnwrap(status).get()
        XCTAssertEqual(item.id, task)
        XCTAssertEqual(item.status, .cancelled)
        XCTAssertEqual(item.reason?.kind, .bySender)

        var other: Result<ItemInfo, RemoteHostRouteError>?
        f.items.cancel(id: "2c3d4e5f-6a7b-4c8d-a9e0-f1a2b3c4d5e6") { other = $0 }
        XCTAssertTrue(f.items.receive(try answer(result).event))
        XCTAssertEqual(other, .failure(.unavailable), "Another item's status doesn't answer it")
    }

    @MainActor
    func testARefusalComesBackWithItsCode() {
        let f = ItemsFixture()
        var page: Result<ActivityPage, RemoteHostRouteError>?, status: Result<ItemInfo, RemoteHostRouteError>?
        f.items.list(project: nil, after: 99) { page = $0 }
        XCTAssertFalse(f.items.receive(refusal("stale_target", re: "22222222-2222-4222-8222-222222222222")), "Another request's refusal")
        XCTAssertFalse(f.items.receive(refusal("stale_target", re: nil)))
        XCTAssertNil(page)
        XCTAssertTrue(f.items.receive(refusal("stale_target", re: f.nextID)))
        XCTAssertEqual(page, .failure(.refused("stale_target")))

        f.nextID = "44444444-4444-4444-8444-444444444444"
        f.items.resume(taskID: task, requestID: decision) { status = $0 }
        XCTAssertTrue(f.items.receive(refusal("busy", re: f.nextID)))
        XCTAssertEqual(status, .failure(.refused("busy")))
        XCTAssertFalse(f.items.receive(refusal("busy", re: f.nextID)), "A refusal ends its request")
    }

    @MainActor
    func testAnUnsentUnansweredOrCutOffRequestFailsOnce() throws {
        let f = ItemsFixture()
        var outcomes: [Result<ItemInfo, RemoteHostRouteError>] = []
        f.failSend = true
        f.items.done(taskID: task, requestID: decision) { outcomes.append($0) }
        XCTAssertEqual(outcomes, [.failure(.unavailable)])
        let resumed = try answer(XCTUnwrap(cases("results").first?["result"]))
        XCTAssertFalse(f.items.receive(resumed.event), "Nothing waits for an answer")

        f.failSend = false
        f.items.resume(taskID: task, requestID: decision) { outcomes.append($0) }
        f.time += 14_999; f.items.tick()
        XCTAssertEqual(outcomes.count, 1)
        f.time += 1; f.items.tick(); f.items.tick()
        XCTAssertEqual(outcomes, [.failure(.unavailable), .failure(.timedOut)])
        XCTAssertFalse(f.items.receive(resumed.event), "A late answer is no longer this request's")

        var page: Result<ActivityPage, RemoteHostRouteError>?
        f.items.list(project: nil, after: 0) { page = $0 }
        f.nextID = "66666666-6666-4666-8666-666666666666"
        f.items.cancel(id: task) { outcomes.append($0) }
        f.items.disconnected(); f.items.disconnected()
        XCTAssertEqual(page, .failure(.disconnected))
        XCTAssertEqual(outcomes, [.failure(.unavailable), .failure(.timedOut), .failure(.disconnected)])
        f.time += 60_000; f.items.tick()
        XCTAssertEqual(outcomes.count, 3)
    }

    @MainActor
    func testAnActivityChangedIsHandedOver() throws {
        let f = ItemsFixture()
        var expected: [ActivityEntry] = []
        for item in try cases("activity_changed") {
            let wire = try json(XCTUnwrap(item["message"]))
            expected.append(try activityChangedRead(messageJson: wire).entry)
            XCTAssertTrue(f.items.receive(.family(family: "session", op: "activity_changed", json: wire)), item["name"] as? String ?? "")
        }
        XCTAssertEqual(f.changed, expected)
        XCTAssertEqual(f.changed.map(\.seq), [1, 5, 6])
        XCTAssertEqual(f.changed[1].to, .astation)

        // The connection reads each one first, so one that doesn't read never arrives. It is dropped all the same.
        let unread = try json(XCTUnwrap(cases("activity_changed_refused").first?["message"]))
        XCTAssertTrue(f.items.receive(.family(family: "session", op: "activity_changed", json: unread)))
        XCTAssertEqual(f.changed.count, 3)
        XCTAssertFalse(f.items.receive(.family(family: "session", op: "sessions", json: "{}")), "Another message is not this client's")
        XCTAssertFalse(f.items.receive(.family(family: "agentChat", op: "activity_changed", json: unread)))
    }

    // MARK: - For the Flutter bridge

    private func entry(_ name: String) throws -> ActivityEntry {
        let item = try XCTUnwrap(cases("entries").first { $0["name"] as? String == name }, name)
        return try activityEntryRead(entryJson: json(XCTUnwrap(item["entry"])))
    }

    /// What Dart's `ActivityEntry.fromJson` reads.
    func testAnEntryIsPresentedAsThePhonesReadIt() throws {
        var read = 0
        for item in try cases("entries") {
            let wire = try XCTUnwrap(item["entry"] as? [String: Any]), name = item["name"] as? String ?? ""
            var expected: [String: Any] = [:]
            for key in ["id", "kind", "status", "n"] { expected[key] = wire[key] }
            expected["from"] = (wire["from"] as? [String: Any])?["sender"]
            expected["host"] = (wire["to"] as? [String: Any])?["host_id"]
            expected["project"] = wire["project_id"]
            expected["reason"] = wire["reason"]
            expected["createdAt"] = wire["created_at"]
            XCTAssertEqual(try activityEntryRead(entryJson: json(wire)).presentation as NSDictionary, expected as NSDictionary, name)
            read += 1
        }
        XCTAssertEqual(read, 11)

        XCTAssertEqual(try entry("a task this host sent, its target offline").presentation as NSDictionary,
            ["id": "aaaaaaaa-0000-4000-8000-000000000004", "kind": "task", "from": "host:host-a", "host": "host-b",
             "project": "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8", "status": "relayed", "reason": "host-b is offline", "n": 0,
             "createdAt": 1_793_264_005_000] as NSDictionary)
        XCTAssertEqual(try entry("a message to the people in Astation, read").presentation as NSDictionary,
            ["id": "aaaaaaaa-0000-4000-8000-000000000005", "kind": "message", "from": "host:host-a",
             "project": "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8", "status": "consumed", "n": 1,
             "createdAt": 1_793_264_005_000] as NSDictionary, "no host, and no reason")
        XCTAssertNil(try entry("an item with no project").presentation["project"])
        XCTAssertEqual(try entry("a reason the table doesn't hold").presentation["reason"] as? String, "queued behind a backup")
    }

    /// What Dart's `ActivityAnswer` reads.
    func testAPageIsPresentedAsThePhonesReadIt() throws {
        func page(_ name: String) throws -> ActivityPage {
            let result = try XCTUnwrap(cases("results").first { $0["name"] as? String == name }?["result"], name)
            guard case .activity(let page) = try itemResultRead(messageJson: json(["type": "session", "data": result])).result else {
                return try XCTUnwrap(nil as ActivityPage?, "Expected a page: \(name)")
            }
            return page
        }
        let first = try page("the first page, more to come")
        XCTAssertEqual(first.presentation as NSDictionary,
            ["entries": first.entries.map(\.presentation), "next": 4, "more": true] as NSDictionary)
        XCTAssertEqual((first.presentation["entries"] as? [[String: Any]])?.compactMap { $0["status"] as? String },
            ["working", "delivered", "sent", "relayed"])
        XCTAssertEqual(try page("nothing new").presentation as NSDictionary,
            ["entries": [[String: Any]](), "next": 9, "more": false] as NSDictionary)
    }

    func testAFailureIsPresentedWithItsCodeAndText() {
        let stale = RemoteHostItems.failure(.refused("stale_target"))
        XCTAssertEqual(stale.code, "stale_target", "the phones read a host again from 0 on this code")
        XCTAssertEqual(stale.message, "Atem refused the request (stale_target).")
        XCTAssertEqual(RemoteHostItems.failure(.refused("busy")).code, "busy")
        XCTAssertEqual(RemoteHostItems.failure(.unavailable).message, "The request wasn’t sent. Try again.")
        for error in [RemoteHostRouteError.disconnected, .timedOut] {
            XCTAssertEqual(RemoteHostItems.failure(error).message, "The host didn’t answer. Try again.")
        }
        for error in [RemoteHostRouteError.unavailable, .disconnected, .timedOut] {
            XCTAssertEqual(RemoteHostItems.failure(error).code, "request_unavailable")
        }
    }
}

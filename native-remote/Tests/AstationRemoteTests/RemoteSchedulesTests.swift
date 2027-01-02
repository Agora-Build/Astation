import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemoteSchedulesTests: XCTestCase {
    private let host = RemoteWorkHost(account: "acct-test-1", device: "host-a", trust: 1)
    private var sent: [RemoteAgentOperation] = []
    private var ids = 0
    private var time: UInt64 = 0
    private var changed: [ScheduleInfo] = []
    private let session = ScheduleSession(sessionId: "ses-aaaaaaaaaaaa", processGen: "c26b7a8f-9e0d-4c1b-9a2f-4e3d2c1b0a9f")
    private let daily = ScheduleTiming(everyMs: 86_400_000, lengthMs: 30 * 86_400_000, firstAt: nil)

    /// The channel's ID for its nth request.
    private static func request(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

    /// The nth ID made here.
    private static func made(_ n: Int) -> String { String(format: "11111111-0000-4000-8000-%012d", n) }

    private func items() -> RemoteHostItems {
        let items = RemoteHostItems(host: host, clock: { self.time }, makeID: { self.ids += 1; return Self.made(self.ids) }) { operation in
            self.sent.append(operation)
            return Self.request(self.sent.count)
        }
        items.onSchedule = { self.changed.append($0) }
        return items
    }

    /// `schedule` of the contract's section 16.6, with what a test changes.
    private func schedule(_ id: String = "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c", _ fields: [String: Any] = [:]) -> [String: Any] {
        ["schedule_id": id, "rev": 1, "sender": "member:dev-phone", "agent": ["provider": "claude", "cwd_label": "Vox",
            "session": ["session_id": session.sessionId, "process_gen": session.processGen]],
         "text": "Run the tests.", "every_ms": 86_400_000, "length_ms": 1_209_600_000, "run_ms": 7_200_000,
         "starts_at": 1_793_264_400_000, "ends_at": 1_794_474_000_000, "state": "active", "asks_renewal": false, "may_renew": false,
         "next_at": 1_793_437_200_000, "done": 2, "failed": 0, "missed": 0, "failures": 0,
         "last": ["task_id": "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a", "due_at": 1_793_350_800_000, "status": "completed",
            "at": 1_793_351_220_000, "answer": "All 412 tests pass."]].merging(fields) { _, new in new }
    }

    private func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private func answer(_ result: [String: Any]) throws -> ClientEvent {
        .family(family: "session", op: "host_work_result", json: try json(["type": "session", "data": ["v": 1, "op": "host_work_result",
            "id": "33333333-3333-4333-8333-333333333333", "re": Self.request(sent.count), "host": ["account_id": "acct-test-1",
            "atem_device_id": "host-a", "host_trust_gen": 1] as [String: Any], "channel_id": "channel",
            "attachment_gen": "44444444-4444-4444-8444-444444444444", "result": result] as [String: Any]]))
    }

    private func refusal(_ code: String) -> ClientEvent { .error(code: code, re: Self.request(sent.count), detail: nil, json: "{}") }

    /// Starts `work`, waits until its request is out, and hands `event` over.
    private func exchange<T: Sendable>(_ items: RemoteHostItems, _ event: () throws -> ClientEvent?, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let before = sent.count, task = Task { try await work() }
        while sent.count == before { await Task.yield() }
        if let event = try event() { XCTAssertTrue(items.receive(event)) }
        // Without an answer the channel closes.
        items.disconnected()
        return try await task.value
    }

    func testTheListIsReadAndThenFollowed() async throws {
        let items = items()
        let rows = try await exchange(items, { try self.answer(["kind": "schedules", "schedules": [self.schedule()]]) }) { try await items.schedules() }
        XCTAssertEqual(sent, [.scheduleList])
        var list = RemoteSchedules()
        list.read(rows)
        XCTAssertEqual(list.rows.map(\.text), ["Run the tests."])

        // A change counts whatever its `rev`, and keeps its place. Another one is new.
        for fields in [["done": 3], ["schedule_id": "1f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"]] as [[String: Any]] {
            XCTAssertTrue(items.receive(.family(family: "session", op: "schedule_changed", json: try json(["type": "session", "data": ["v": 1,
                "op": "schedule_changed", "id": "33333333-3333-4333-8333-333333333333", "schedule": schedule(fields["schedule_id"] as? String
                    ?? rows[0].scheduleId, fields)] as [String: Any]]))))
        }
        changed.forEach { list.take($0) }
        XCTAssertEqual(list.rows.map(\.done), [3, 2])
        list.drop(rows[0].scheduleId)
        XCTAssertEqual(list.rows.map(\.scheduleId), ["1f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"])
    }

    func testTheListIsAskedForAgainWithoutAnAnswer() async throws {
        let items = items(), list = Task { try await items.schedules() }
        for asked in 1...3 {
            while sent.count < asked { await Task.yield() }
            if asked < 3 { time += 15_000; items.tick() }
        }
        XCTAssertTrue(items.receive(try answer(["kind": "schedules", "schedules": [schedule()]])))
        let rows = try await list.value
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(sent, Array(repeating: .scheduleList, count: 3))

        // Not over a channel that closed.
        do { _ = try await exchange(items, { nil }) { try await items.schedules() }; XCTFail("no answer") }
        catch { XCTAssertEqual(error as? RemoteHostReadError, .disconnected) }
        XCTAssertEqual(sent.count, 4)
    }

    func testOneIsReadWithItsWholeTextAndItsRuns() async throws {
        let items = items(), id = "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"
        let run: [String: Any] = ["task_id": "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a", "due_at": 1_793_350_800_000, "status": "paused",
            "reason": "failed", "at": 1_793_351_220_000]
        let (read, detail) = try await exchange(items, {
            try self.answer(["kind": "schedule", "schedule": self.schedule(id, ["text": "Run the tests.\nAll of them.", "last": run]),
                "text": "Run the tests.\nAll of them.", "runs": [run]])
        }) { try await items.schedule(id) }
        XCTAssertEqual(sent, [.scheduleGet(id: id)])
        XCTAssertEqual(read.scheduleId, id)
        XCTAssertEqual(detail.text, "Run the tests.\nAll of them.")
        XCTAssertEqual(detail.presentation["runs"] as? NSArray, [["id": "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a", "dueAt": 1_793_350_800_000,
            "status": "paused", "reason": "failed", "at": 1_793_351_220_000]])
    }

    func testARequestTheHostDidntAnswerGoesAgainUnderItsIDs() async throws {
        let items = items()
        let new = ScheduleRequest.add(session, text: "Run the tests.", run: 3_600_000, timing: daily)
        func put(_ index: Int) -> (id: String, request: String)? {
            guard case .schedulePut(let id, let request, 0, "Run the tests.", 3_600_000, daily, session) = sent[index] else { return nil }
            return (id, request)
        }
        do { _ = try await exchange(items, { nil }) { try await items.send(new) }; XCTFail("no answer") }
        catch { XCTAssertEqual(error as? RemoteHostReadError, .disconnected) }
        let first = try XCTUnwrap(put(0))
        XCTAssertNotEqual(first.id, first.request)
        let made = try await exchange(items, { try self.answer(["kind": "schedule", "schedule": self.schedule(first.id)]) }) { try await items.send(new) }
        XCTAssertEqual(made.scheduleId, first.id)
        XCTAssertEqual(put(1)?.request, first.request)

        // Once it is there, the same words make another one. A refusal ends it too.
        do { _ = try await exchange(items, { self.refusal("busy") }) { try await items.send(new) }; XCTFail("refused") }
        catch { XCTAssertEqual(error as? RemoteHostReadError, .refused("busy")) }
        do { _ = try await exchange(items, { nil }) { try await items.send(new) }; XCTFail("no answer") } catch {}
        XCTAssertEqual(Set([0, 2, 3].compactMap { put($0)?.request }).count, 3)
        XCTAssertEqual(Set([0, 2, 3].compactMap { put($0)?.id }).count, 3)
    }

    func testAChangeAndADecisionNameTheRevLastRead() async throws {
        let items = items(), id = "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"
        let result = ["kind": "schedule", "schedule": schedule(id, ["rev": 4, "state": "paused", "reason": "by owner"]).filter { $0.key != "next_at" }] as [String: Any]
        _ = try await exchange(items, { try self.answer(result) }) { try await items.send(.change(id, rev: 3, text: "New words", run: 3_600_000, timing: nil)) }
        let now = try await exchange(items, { try self.answer(result) }) { try await items.send(.act(id, rev: 3, .pause)) }
        XCTAssertEqual(sent, [.schedulePut(id: id, request: Self.made(1), rev: 3, text: "New words", run: 3_600_000, timing: nil, session: nil),
            .scheduleAct(id: id, request: Self.made(2), rev: 3, act: .pause)])
        XCTAssertEqual(now.state, .paused(reason: .byOwner))
    }

    func testAScheduleIsPresentedAsThePhonesReadIt() throws {
        func row(_ fields: [String: Any], without gone: String? = nil) throws -> [String: Any] {
            try scheduleRead(scheduleJson: json(schedule("9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c", fields).filter { $0.key != gone })).presentation
        }
        XCTAssertEqual(try row([:]) as NSDictionary, ["id": "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c", "rev": 1, "sender": "member:dev-phone",
            "provider": "claude", "cwd": "Vox", "session": session.sessionId, "text": "Run the tests.", "every": 86_400_000,
            "length": 1_209_600_000, "run": 7_200_000, "startsAt": 1_793_264_400_000, "endsAt": 1_794_474_000_000, "state": "active",
            "asksRenewal": false, "mayRenew": false, "nextAt": 1_793_437_200_000, "done": 2, "failed": 0, "missed": 0, "failures": 0,
            "last": ["id": "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a", "dueAt": 1_793_350_800_000, "status": "completed",
                "at": 1_793_351_220_000, "answer": "All 412 tests pass."]])
        let waits = try row(["waits": ["due_at": 1_793_350_800_000, "reason": "no agent running"],
            "last_missed": ["due_at": 1_793_264_400_000, "reason": "run not over"]])
        XCTAssertEqual(waits["waits"] as? NSDictionary, ["dueAt": 1_793_350_800_000, "reason": "no_agent_running"])
        XCTAssertEqual(waits["lastMissed"] as? NSDictionary, ["dueAt": 1_793_264_400_000, "reason": "run_not_over"])
        let orphan = try row(["state": "paused", "reason": "sender removed"], without: "next_at")
        XCTAssertEqual([orphan["state"] as? String, orphan["reason"] as? String], ["paused", "sender_removed"])
        for (by, device) in [("time", nil), ("member:dev-mac", "dev-mac")] as [(String, String?)] {
            let ended = try row(["state": "ended", "ended": ["at": 1_793_437_200_000, "by": by]], without: "next_at")
            XCTAssertEqual([ended["state"] as? String, ended["endedBy"] as? String], ["ended", device])
            XCTAssertEqual(ended["endedAt"] as? UInt64, 1_793_437_200_000)
        }
    }

    func testARefusalSaysWhatToDo() {
        for (error, code, message) in [
            (RemoteHostReadError.refused("busy"), "busy", "This host has 20 schedules. End one first."),
            (.refused("stale_target"), "stale_target", "This schedule has changed. Look at it again."),
            (.timedOut, "request_unavailable", "The host didn’t answer. Try again.")
        ] {
            let failure = RemoteHostItems.scheduleFailure(error)
            XCTAssertEqual([failure.code, failure.message], [code, message])
        }
    }
}

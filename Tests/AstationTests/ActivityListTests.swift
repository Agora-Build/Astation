import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

/// The app's entry. The shared core's is `AtemClient.ActivityEntry`.
private typealias ActivityEntry = Menubar.ActivityEntry

final class ActivityListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let names = ["host:truck": "Truck", "host:genie": "Genie", "member:mac-1": "Studio Mac", "host:host-b": "Wraith"]

    private func name(_ principal: String) -> String { names[principal] ?? principal }

    /// `reason` is read beside `status`, as the shared core reads an entry's.
    private func entry(_ id: String = "b19e04d7", kind: MessageKind = .task, status: MessageStatus = .sent, reason: String? = nil,
        n: UInt64 = 0, from: String = "host:truck", to host: String? = "genie", seq: UInt64 = 1, minutes: Double = 0,
        group: String? = "p1") -> ActivityEntry {
        ActivityEntry(seq: seq, id: id, kind: kind, from: from, host: host, status: status,
            reason: reason.flatMap { itemReasonRead(status: status, text: $0) }, n: n, createdAt: t0.addingTimeInterval(minutes * 60),
            group: group)
    }

    /// Atem's released vectors for messages and tasks.
    private func vectors(_ name: String) throws -> [[String: Any]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/host-work-items-v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root[name] as? [[String: Any]])
    }

    private func vector(_ list: String, _ name: String) throws -> [String: Any] {
        try XCTUnwrap(vectors(list).first { $0["name"] as? String == name }, name)
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    // MARK: - Statuses, reasons and decisions

    func testAStatusIsItsLowercaseNameOnTheWire() throws {
        let wire = try vectors("statuses").compactMap { $0["status"] as? String }
        XCTAssertEqual(wire, ["sent", "relayed", "delivered", "consumed", "working", "paused", "completed", "cancelled"])
        XCTAssertEqual(wire.map { itemStatusRead(name: $0) }, MessageStatus.lifecycle, "The contract's order")
        XCTAssertEqual(MessageStatus.lifecycle.map(\.label),
            ["Sent", "Relayed", "Delivered", "Consumed", "Working", "Paused", "Completed", "Cancelled"])
        XCTAssertNil(itemStatusRead(name: "Paused"))
        XCTAssertNil(itemStatusRead(name: "failed"), "There is no Failed status")
    }

    func testAnItemIsFinishedWhenTheSharedCoreSaysSo() throws {
        for item in try vectors("statuses") {
            let status = try XCTUnwrap(itemStatusRead(name: XCTUnwrap(item["status"] as? String)))
            XCTAssertEqual(entry(kind: .message, status: status).isFinal, item["finished_message"] as? Bool, status.label)
            XCTAssertEqual(entry(status: status).isFinal, item["finished_task"] as? Bool, status.label)
        }
    }

    func testAMessageEndsAtConsumedAndCompletedAndCancelledEndEitherKind() {
        XCTAssertTrue(entry(kind: .message, status: .consumed, n: 2).isFinal)
        XCTAssertFalse(entry(status: .consumed, n: 2).isFinal, "A task goes on past Consumed")
        XCTAssertTrue(entry(status: .completed, n: 5).isFinal)
        XCTAssertTrue(entry(status: .cancelled, reason: "by sender").isFinal)
        XCTAssertTrue(entry(kind: .message, status: .cancelled, reason: "expired").isFinal)
        for status in [MessageStatus.sent, .relayed, .delivered, .working, .paused] {
            XCTAssertFalse(entry(status: status).isFinal, status.label)
        }
    }

    func testEachStatusOffersItsDecisions() {
        for status in [MessageStatus.sent, .relayed, .delivered] {
            XCTAssertEqual(entry(kind: .message, status: status).actions, [.cancel], status.label)
            XCTAssertEqual(entry(status: status).actions, [.cancel], status.label)
        }
        XCTAssertEqual(entry(kind: .message, status: .consumed, n: 2).actions, [], "A message can be cancelled until Consumed")
        XCTAssertEqual(entry(status: .consumed, n: 2).actions, [.cancel])
        XCTAssertEqual(entry(status: .working, n: 3).actions, [.cancel], "Cancelling a Working task interrupts the turn")
        XCTAssertEqual(entry(status: .completed, n: 5).actions, [])
        XCTAssertEqual(entry(status: .cancelled, reason: "expired").actions, [])
        XCTAssertEqual([MessageAction.cancel, .tryAgain, .resume, .markDone].map(\.title), ["Cancel", "Try Again", "Resume", "Mark Done"])
    }

    func testAPausedTaskOffersADecisionOnlyWhenItsTurnIsOver() {
        XCTAssertEqual(entry(status: .paused, reason: "failed", n: 4).actions, [.tryAgain, .cancel])
        for reason in ["needs a decision", "interrupted", "answer not read"] {
            XCTAssertEqual(entry(status: .paused, reason: reason, n: 4).actions, [.resume, .markDone, .cancel], reason)
        }
        for reason in ["waiting for approval", "waiting for an answer"] {
            XCTAssertEqual(entry(status: .paused, reason: reason, n: 4).actions, [.cancel], "\(reason): the turn goes on by itself")
        }
        XCTAssertEqual(entry(status: .paused, n: 4).actions, [.cancel])
        XCTAssertEqual(entry(status: .paused, reason: "failed: exit code 1", n: 4).actions, [.cancel], "A reason is matched exactly")
        XCTAssertEqual(entry(status: .paused, reason: "Failed", n: 4).actions, [.cancel])
        XCTAssertEqual(entry(status: .delivered, reason: "failed", n: 1).actions, [.cancel], "Only a paused task waits for a decision")
    }

    func testOnlyAPausedTaskWhoseTurnIsOverNeedsADecision() {
        for reason in ["failed", "needs a decision", "interrupted", "answer not read"] {
            XCTAssertTrue(entry(status: .paused, reason: reason, n: 4).needsDecision, reason)
        }
        XCTAssertFalse(entry(status: .paused, reason: "waiting for approval", n: 4).needsDecision, "It is answered in the chat")
        XCTAssertFalse(entry(status: .working, n: 3).needsDecision)
        XCTAssertFalse(entry(status: .completed, n: 5).needsDecision)
    }

    func testTheSharedCoreSaysWhetherAPausedTasksTurnIsOver() throws {
        var over = 0
        for item in try vectors("reasons") where item["status"] as? String == "paused" {
            let text = try XCTUnwrap(item["text"] as? String)
            let turnOver = try XCTUnwrap((item["reason"] as? [String: Any])?["turn_over"] as? Bool, text)
            let actions = entry(status: .paused, reason: text, n: 4).actions
            XCTAssertEqual(actions, !turnOver ? [.cancel] : text == "failed" ? [.tryAgain, .cancel] : [.resume, .markDone, .cancel], text)
            if turnOver { over += 1 }
        }
        XCTAssertEqual(over, 4)
    }

    func testAReasonTheContractDoesntHoldIsShownAsItIs() throws {
        for item in try vectors("reasons_unknown") {
            let status = try XCTUnwrap(itemStatusRead(name: XCTUnwrap(item["status"] as? String)))
            let text = try XCTUnwrap(item["text"] as? String)
            let unknown = entry(status: status, reason: text, n: 2)
            XCTAssertEqual(unknown.line, "\(status.label) · \(text)")
            XCTAssertEqual(unknown.shownReason(name: name), text)
            XCTAssertEqual(unknown.actions, unknown.isFinal ? [] : [.cancel], text)
        }
        for item in try vectors("reasons_refused") {
            let text = try XCTUnwrap(item["text"] as? String)
            XCTAssertEqual(entry(status: .delivered, reason: text, n: 1).line, "Delivered", "No reason at all: \(item["name"] ?? "")")
        }
    }

    func testADecisionIsItsChannelRequest() {
        XCTAssertEqual(MessageAction.cancel.request("t1"), .cancel(taskID: "t1"))
        XCTAssertEqual(MessageAction.resume.request("t1", requestID: "r1"), .resume(taskID: "t1", requestID: "r1"))
        XCTAssertEqual(MessageAction.tryAgain.request("t1", requestID: "r1"), .resume(taskID: "t1", requestID: "r1"),
            "Try Again is a resume")
        XCTAssertEqual(MessageAction.markDone.request("t1", requestID: "r1"), .done(taskID: "t1", requestID: "r1"))

        guard case .resume(_, let first) = MessageAction.resume.request("t1"), case .done(_, let second) = MessageAction.markDone.request("t1") else {
            return XCTFail("Expected a resume and a done")
        }
        XCTAssertNotEqual(first, second, "Each decision has its own request ID")
        XCTAssertEqual(first, first.lowercased())
        XCTAssertEqual(UUID(uuidString: first)?.uuidString.lowercased(), first)
        XCTAssertEqual(Array(first)[14], "4", "A UUID v4")
    }

    func testTheLineIsTheStatusAndItsReason() {
        XCTAssertEqual(entry(kind: .message, status: .delivered, reason: "agent not ready", n: 1).line, "Delivered · agent not ready")
        XCTAssertEqual(entry(status: .paused, reason: "failed", n: 4).line, "Paused · failed")
        XCTAssertEqual(entry(status: .cancelled, reason: "expired").line, "Cancelled · expired")
        XCTAssertEqual(entry(status: .completed, n: 5).line, "Completed")
    }

    func testARowShowsTheFirstEightCharactersOfAnID() {
        XCTAssertEqual(entry("b19e04d7-3c1a-4f6e-9a52-0d4c7be81f20").shortID, "b19e04d7")
        XCTAssertEqual(entry("b19e").shortID, "b19e")
    }

    func testAnOfflineHostIsNamedInItsReason() {
        XCTAssertEqual(entry(status: .relayed, reason: "genie is offline").shownReason(name: name), "Genie is offline")
        XCTAssertEqual(entry(status: .relayed, reason: "wraith is offline").shownReason(name: name), "host:wraith is offline",
            "The naming is the caller's")
        XCTAssertEqual(entry(status: .delivered, reason: "agent not ready", n: 1).shownReason(name: name), "agent not ready")
        XCTAssertEqual(entry(status: .cancelled, reason: "several agents match: ses-a, ses-b").shownReason(name: name),
            "several agents match: ses-a, ses-b")
        XCTAssertNil(entry(status: .relayed).shownReason(name: name))
        XCTAssertEqual(entry(status: .delivered, reason: "genie is offline", n: 1).shownReason(name: name), "genie is offline",
            "Only a Relayed item's host is offline")
        XCTAssertEqual(entry(status: .relayed, reason: "host b is offline").shownReason(name: name), "host b is offline",
            "No host ID: the text is shown as it is")
    }

    func testTheRouteNamesTheSenderAndTheTarget() {
        XCTAssertEqual(entry().route(name: name), "Truck → Genie")
        XCTAssertEqual(entry(from: "host:genie", to: "truck").route(name: name), "Genie → Truck")
        XCTAssertEqual(entry(from: "member:mac-1").route(name: name), "Studio Mac → Genie")
        XCTAssertEqual(entry(kind: .message, to: nil).route(name: name), "Truck → Astation")
    }

    func testAGroupsPageNamesItsHostsAndTheOwnersDevicesAsAstation() {
        let names = ["host:truck": "Truck"]
        XCTAssertEqual(entry().route { GroupActivityView.name($0, names: names) }, "Truck → genie")
        XCTAssertEqual(entry(from: "member:mac-1", to: "truck").route { GroupActivityView.name($0, names: names) }, "Astation → Truck")
        XCTAssertEqual(GroupActivityView.name("service:ci", names: names), "service:ci")
    }

    func testTheBarShowsAMessagesFourStepsAndATasksSix() {
        let message = entry(kind: .message, status: .delivered, reason: "agent not ready", n: 1)
        XCTAssertEqual(message.steps, [.sent, .relayed, .delivered, .consumed])
        XCTAssertEqual(message.current, 2)
        XCTAssertEqual(message.tone, .waiting)
        XCTAssertEqual(entry(kind: .message, status: .relayed, reason: "genie is offline").tone, .waiting)
        XCTAssertEqual(entry(kind: .message, status: .consumed, n: 2).tone, .good)

        XCTAssertEqual(entry().steps, [.sent, .relayed, .delivered, .consumed, .working, .completed])
        XCTAssertEqual(entry().current, 0)
        XCTAssertEqual(entry().tone, .plain)
        XCTAssertEqual(entry(status: .consumed, n: 2).tone, .plain, "A task goes on past Consumed")
        XCTAssertEqual(entry(status: .working, n: 3).current, 4)
        let failed = entry(status: .paused, reason: "failed", n: 4)
        XCTAssertEqual(failed.steps, [.sent, .relayed, .delivered, .consumed, .paused, .completed])
        XCTAssertEqual(failed.current, 4)
        XCTAssertEqual(failed.tone, .bad)
        XCTAssertEqual(entry(status: .paused, reason: "needs a decision", n: 4).tone, .waiting)
        XCTAssertEqual(entry(status: .paused, reason: "waiting for approval", n: 4).tone, .waiting)
        let done = entry(status: .completed, n: 5)
        XCTAssertEqual(done.current, 5)
        XCTAssertEqual(done.tone, .good)

        let cancelled = entry(status: .cancelled, reason: "by sender", n: 3)
        XCTAssertEqual(cancelled.steps, [], "An entry doesn't say where a cancelled item stopped")
        XCTAssertNil(cancelled.current)
        XCTAssertEqual(cancelled.tone, .bad)
    }

    // MARK: - Which entry a row keeps

    func testAReaderKeepsTheHighestNumber() {
        let working = entry(status: .working, n: 3)
        XCTAssertTrue(entry(status: .paused, reason: "failed", n: 4).replaces(working))
        XCTAssertTrue(entry(status: .working, n: 5).replaces(entry(status: .paused, reason: "failed", n: 4)),
            "Working and Paused alternate")
        XCTAssertFalse(entry(status: .consumed, n: 2).replaces(working), "An older receipt never moves it back")
        XCTAssertFalse(entry(status: .completed, n: 2).replaces(working), "Whatever its status")
        XCTAssertFalse(entry(status: .working, n: 3).replaces(working), "The same receipt changes nothing")
        XCTAssertTrue(entry(kind: .message, status: .delivered, reason: "taken by 1 of 2 agents", n: 2)
            .replaces(entry(kind: .message, status: .delivered, n: 1)), "A newer receipt at the same status brings its reason")
    }

    func testAHostsOwnRecordsOrderByStatusAtTheSameNumber() {
        let sent = entry(kind: .message), relayed = entry(kind: .message, status: .relayed, reason: "genie is offline")
        XCTAssertTrue(relayed.replaces(sent), "Sent and Relayed come before the target's first receipt")
        XCTAssertFalse(sent.replaces(relayed))
        XCTAssertFalse(sent.replaces(sent))
        XCTAssertTrue(entry(kind: .message, status: .delivered, n: 1).replaces(relayed), "A receipt is past both")
        XCTAssertFalse(relayed.replaces(entry(kind: .message, status: .delivered, n: 1)))

        let cancelled = entry(status: .cancelled, reason: "messaging off", n: 3)
        XCTAssertTrue(cancelled.replaces(entry(status: .working, n: 3)), "The sender's own cancel after the receipt it holds")
        XCTAssertFalse(entry(status: .working, n: 3).replaces(cancelled))
        XCTAssertTrue(entry(status: .completed, n: 4).replaces(cancelled), "The target's later receipt is the item's status")
    }

    func testAHostsLaterEntryReplacesItsOwnAtTheSameNumberAndStatus() {
        let offline = entry(kind: .message, status: .relayed, reason: "genie is offline", seq: 4)
        let online = entry(kind: .message, status: .relayed, seq: 6)
        XCTAssertFalse(online.replaces(offline), "The number and the status alone don't say which is newer")
        XCTAssertTrue(online.replaces(offline, itsHostsLater: true))
        XCTAssertFalse(entry(status: .consumed, n: 2).replaces(entry(status: .working, n: 3), itsHostsLater: true),
            "A higher number still wins")

        var list = ActivityList()
        list.take(offline, from: "truck")
        list.take(online, from: "truck")
        XCTAssertEqual(list.entries.map(\.line), ["Relayed"], "Each change takes the host's next seq, so the later one is its newest")
        list.take(offline, from: "truck")
        XCTAssertEqual(list.entries.map(\.line), ["Relayed"], "An earlier one read again changes nothing")
        list.take(entry(kind: .message, status: .relayed, reason: "wraith is offline", seq: 40), from: "genie")
        XCTAssertEqual(list.entries.map(\.line), ["Relayed"], "Another host's seq doesn't order them")

        list.restart("truck")
        list.take(entry(kind: .message, status: .relayed, reason: "genie is offline", seq: 1), from: "truck")
        XCTAssertEqual(list.entries.map(\.line), ["Relayed · genie is offline"],
            "A host read from 0 again counts from the start, so what it lists now is its newest")
    }

    func testAnotherItemTargetOrKindIsAnotherRow() {
        let listed = entry(status: .delivered, n: 1)
        XCTAssertFalse(entry("5a0c7e12", status: .consumed, n: 2).replaces(listed))
        XCTAssertFalse(entry(status: .consumed, n: 2, to: "wraith").replaces(listed), "An item has one status for each host")
        XCTAssertFalse(entry(status: .consumed, n: 2, to: nil).replaces(listed))
        XCTAssertFalse(entry(kind: .message, status: .consumed, n: 2).replaces(listed))
        XCTAssertEqual(listed.row, entry(status: .consumed, n: 2, from: "host:genie", seq: 9).row)
    }

    // MARK: - The list

    func testTheListIsNewestFirstWithOneRowForEachTarget() {
        var list = ActivityList()
        [entry("a", minutes: 1), entry("c", minutes: 3), entry("b", minutes: 3), entry("a", to: "wraith", minutes: 1)]
            .forEach { list.take($0, from: "truck") }
        XCTAssertEqual(list.entries.map(\.row), ["b genie", "c genie", "a genie", "a wraith"])

        list.take(entry("a", status: .delivered, n: 1, minutes: 1), from: "truck")
        XCTAssertEqual(list.entries.map(\.status), [.sent, .sent, .delivered, .sent], "Only that target's row changes")
        list.take(entry("d", kind: .message, to: nil, minutes: 2), from: "truck")
        XCTAssertEqual(list.entries.map(\.row), ["b genie", "c genie", "d astation", "a genie", "a wraith"])
    }

    func testTwoHostsViewsOfAnItemGiveTheSameRowInEitherOrder() {
        let senders = entry(status: .consumed, n: 2, seq: 40), targets = entry(status: .paused, reason: "needs a decision", n: 4, seq: 7)
        var first = ActivityList(), second = ActivityList()
        first.take(senders, from: "truck")
        first.take(targets, from: "genie")
        second.take(targets, from: "genie")
        second.take(senders, from: "truck")
        XCTAssertEqual(first.entries.map(\.line), ["Paused · needs a decision"])
        XCTAssertEqual(second.entries.map(\.line), ["Paused · needs a decision"], "The listing host's seq doesn't order them")

        let cancelled = entry(status: .cancelled, reason: "sender removed", n: 4, seq: 41)
        first.take(cancelled, from: "truck")
        XCTAssertEqual(first.entries.map(\.line), ["Cancelled · sender removed"])
        first.take(targets, from: "genie")
        XCTAssertEqual(first.entries.map(\.line), ["Cancelled · sender removed"])
        first.take(entry(status: .completed, n: 5, seq: 8), from: "genie")
        XCTAssertEqual(first.entries.map(\.line), ["Completed"])
    }

    func testAnItemOfTodayShowsItsTimeAndAnEarlierOneItsDate() {
        let calendar = Calendar.current, earlier = t0.addingTimeInterval(-3 * 86_400)
        XCTAssertEqual(ActivityListView.when(t0, now: t0, calendar: calendar), t0.formatted(date: .omitted, time: .shortened) + ActivityListView.zone(t0))
        XCTAssertEqual(ActivityListView.when(earlier, now: t0, calendar: calendar), earlier.formatted(date: .abbreviated, time: .shortened) + ActivityListView.zone(earlier))
        let zone = TimeZone.current.abbreviation(for: t0) ?? ""
        XCTAssertFalse(zone.isEmpty)
        XCTAssertTrue(ActivityListView.when(t0, now: t0).hasSuffix(" " + zone))
    }

    // MARK: - Reading and deciding through the seam

    private struct Refused: LocalizedError {
        var errorDescription: String? { "Genie is offline." }
    }

    @MainActor
    private final class Hosts {
        /// Answers by "host after".
        var answers: [String: Result<ActivityAnswer, Error>] = [:]
        var reads: [String] = []
        var sent: [(request: WorkRequest, row: String)] = []
        var refuses = false
        /// A read waits until it is cancelled.
        var hangs = false
        /// Hosts it was asked to connect to.
        var asked: [String] = []
        var connect: (String) throws -> Void = { _ in }

        func model(_ hosts: [String] = ["truck", "genie"], group: String? = "p1") -> ActivityModel {
            var owners: [OwnerConfirmation] = []
            return ActivityModel(group: group, hosts: hosts, reading: ActivityReading(
                list: { host, after in
                    self.reads.append("\(host) \(after)")
                    if self.hangs { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    return try (self.answers["\(host) \(after)"] ?? .success(ActivityAnswer(entries: [], next: after, more: false))).get()
                },
                send: { request, entry in
                    self.sent.append((request, entry.row))
                    if self.refuses { throw Refused() }
                }), connect: { host, owner in
                    if host == hosts.first { owners = [owner] }
                    XCTAssertTrue(owners.last === owner, "one confirmation for all the hosts")
                    self.asked.append(host)
                    try self.connect(host)
                })
        }
    }

    @MainActor
    func testEachHostIsReadFromZeroToItsLastPage() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1, minutes: 1), entry("b", seq: 2, minutes: 2)], next: 2, more: true))
        hosts.answers["truck 2"] = .success(ActivityAnswer(entries: [entry("c", seq: 3, minutes: 3)], next: 3, more: false))
        hosts.answers["genie 0"] = .success(ActivityAnswer(entries: [entry("a", status: .delivered, n: 1, seq: 12, minutes: 1)], next: 12, more: false))
        let model = hosts.model()
        XCTAssertFalse(model.read)

        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 2", "genie 0"])
        XCTAssertTrue(model.read)
        XCTAssertFalse(model.unread)
        XCTAssertEqual(model.list.entries.map(\.id), ["c", "b", "a"], "The newest are on the last page, and first in the list")
        XCTAssertEqual(model.list.entries.last?.status, .delivered, "The target's view of an item both hosts list")
    }

    @MainActor
    func testALaterReadGoesOnFromEachHostsCursor() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 5)], next: 5, more: false))
        let model = hosts.model(["truck"])
        await model.load()

        model.take(entry("a", status: .relayed, seq: 6), from: "truck")
        XCTAssertEqual(model.list.entries.map(\.status), [.relayed], "activity_changed changes the row")
        hosts.answers["truck 6"] = .success(ActivityAnswer(entries: [entry("a", status: .delivered, n: 1, seq: 7)], next: 7, more: false))
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 6"], "And moves the cursor")
        XCTAssertEqual(model.list.entries.map(\.status), [.delivered])
    }

    /// The channel lists every group, so a host pushes the others' entries too.
    @MainActor
    func testAPushedEntryOfAnotherGroupOrHostIsNotTaken() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 5)], next: 5, more: false))
        let model = hosts.model(["truck"])
        await model.load()

        model.take(entry("b", seq: 9, group: "p2"), from: "truck")
        model.take(entry("c", seq: 9, group: nil), from: "truck")
        model.take(entry("d", seq: 9), from: "genie")
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 5"], "And none of them moves the cursor")

        model.take(entry("e", seq: 6, minutes: 1), from: "truck")
        XCTAssertEqual(model.list.entries.map(\.id), ["e", "a"], "The group's own is taken")
    }

    /// The channel lists every group, so one read serves the group pages and the Agents window.
    @MainActor
    func testAGroupShowsItsOwnItemsAndTheAgentsWindowEveryOne() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1, minutes: 1), entry("b", seq: 2, minutes: 2, group: "p2"),
            entry("c", seq: 3, minutes: 3, group: nil)], next: 3, more: false))
        let group = hosts.model(["truck"]), all = hosts.model(["truck"], group: nil)
        await group.load()
        await all.load()
        XCTAssertEqual(group.list.entries.map(\.id), ["a"])
        XCTAssertEqual(all.list.entries.map(\.id), ["c", "b", "a"])
        await group.load()
        XCTAssertEqual(hosts.reads.last, "truck 3", "What it leaves out moves its cursor too")

        all.take(entry("b", status: .delivered, n: 1, seq: 4, minutes: 2, group: "p2"), from: "truck")
        XCTAssertEqual(all.list.entries.map(\.status), [.sent, .delivered, .sent])
        all.clear()
        XCTAssertEqual(all.list.entries, [], "Another account's list is not this one's")
        all.hosts = ["truck"]
        await all.load()
        XCTAssertEqual(hosts.reads.last, "truck 0")
    }

    /// A host's entry has no text, and names no agent for a task none took.
    @MainActor
    func testASentTaskIsListedWithItsWordsUntilItsHostListsIt() async {
        let hosts = Hosts()
        let model = hosts.model(["genie"], group: nil)
        var sent = entry("t", from: "member:mac-1", seq: 0, group: nil)
        sent.sessions = ["ses-1"]
        model.sent(sent, words: "Count the files", to: "genie")
        XCTAssertEqual(model.list.entries, [sent])
        XCTAssertEqual(model.words, ["t": "Count the files"])

        model.take(entry("t", from: "member:mac-1", seq: 4), from: "genie")
        XCTAssertEqual(model.list.entries.map(\.group), ["p1"], "the host's entry replaces it at the same status")
        XCTAssertEqual(model.list.entries.map(\.sessions), [["ses-1"]], "and it stays the agent's")
        var working = entry("t", status: .working, n: 3, from: "member:mac-1", seq: 5)
        working.sessions = ["ses-1"]
        model.take(working, from: "genie")
        XCTAssertEqual(model.list.entries, [working])
        XCTAssertEqual(model.words, ["t": "Count the files"])

        model.sent(entry("u"), words: "Another account's", to: "truck")
        XCTAssertEqual(model.list.entries, [working], "a host this Mac no longer reaches")
        model.clear()
        XCTAssertEqual(model.words, [:])
        XCTAssertEqual(model.list.entries, [])
    }

    @MainActor
    func testAPushedEntryMovesTheCursorOnlyOnceItsHostWasReadToTheEnd() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1, minutes: 1)], next: 1, more: true))
        hosts.answers["truck 1"] = .failure(Refused())
        let model = hosts.model(["truck"])
        model.take(entry("c", seq: 9, minutes: 3), from: "truck")
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 1"], "An entry pushed before the first read doesn't skip it")

        model.take(entry("c", status: .relayed, seq: 10, minutes: 3), from: "truck")
        XCTAssertEqual(model.list.entries.map(\.line), ["Relayed", "Sent"], "The row shows what was pushed")
        hosts.answers["truck 1"] = .success(ActivityAnswer(
            entries: [entry("b", seq: 2, minutes: 2), entry("c", status: .relayed, seq: 10, minutes: 3)], next: 10, more: false))
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck 1", "The read goes on from its last page, so what lay between isn't skipped")
        XCTAssertEqual(model.list.entries.map(\.id), ["c", "b", "a"])

        model.take(entry("c", status: .delivered, n: 1, seq: 11, minutes: 3), from: "truck")
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck 11", "Once the host was read to its end, a pushed entry moves the cursor")
    }

    @MainActor
    func testACancelledReadLeavesTheNextOneToRun() async {
        let hosts = Hosts()
        hosts.hangs = true
        let model = hosts.model(["truck"])
        let first = Task { await model.load() }
        while hosts.reads.isEmpty { await Task.yield() }
        // Asked for while the first is still reading, as when the page shows again.
        let second = Task { await model.load() }
        await Task.yield()

        hosts.hangs = false
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1)], next: 1, more: false))
        first.cancel()
        await first.value
        XCTAssertFalse(model.unread, "A cancelled read says nothing")
        await second.value
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 0"], "The second read runs once the first is out of the way")
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])
        XCTAssertTrue(model.read)

        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck 1", "And the model reads on as usual")
    }

    @MainActor
    func testAPageWhoseCursorDoesntMoveEndsTheRead() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1)], next: 0, more: true))
        let model = hosts.model(["truck"])
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0"])
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])
    }

    @MainActor
    func testAStaleCursorReadsThatHostFromZero() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 9)], next: 9, more: false))
        let model = hosts.model(["truck"])
        await model.load()

        hosts.answers["truck 9"] = .failure(ActivityReadError.staleTarget)
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", status: .delivered, n: 1, seq: 2), entry("b", seq: 1, minutes: 1)], next: 2, more: false))
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck 0", "truck 9", "truck 0"])
        XCTAssertEqual(model.list.entries.map(\.line), ["Sent", "Delivered"])
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck 2")
    }

    @MainActor
    func testOneHostThatAnswersIsEnoughAndNoneSaysSo() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .failure(Refused())
        hosts.answers["genie 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1)], next: 1, more: false))
        let model = hosts.model()
        await model.load()
        XCTAssertTrue(model.read)
        XCTAssertFalse(model.unread)
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])

        hosts.answers["genie 1"] = .failure(Refused())
        await model.load()
        XCTAssertFalse(model.unread, "A list already read stays as it is")
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])

        hosts.answers["genie 0"] = .failure(Refused())
        let none = hosts.model()
        await none.load()
        XCTAssertTrue(none.unread)
        XCTAssertFalse(none.read)
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [], next: 0, more: false))
        await none.load()
        XCTAssertFalse(none.unread)
        XCTAssertTrue(none.read)

        let empty = hosts.model([])
        await empty.load()
        XCTAssertTrue(empty.read, "A group with no hosts has nothing to read")
        XCTAssertFalse(empty.unread)
    }

    @MainActor
    func testOpeningConnectsToTheGroupsHostsOnceAndReadsWhatTheyHave() async {
        let hosts = Hosts()
        for host in ["truck", "genie"] { hosts.answers["\(host) 0"] = .failure(Refused()) }
        let model = hosts.model()
        hosts.connect = { host in
            XCTAssertFalse(model.unread, "still connecting")
            hosts.answers["\(host) 0"] = .success(ActivityAnswer(entries: [self.entry(host, seq: 1)], next: 1, more: false))
        }
        await model.open()
        XCTAssertEqual(hosts.asked, ["truck", "genie"])
        XCTAssertEqual(Set(model.list.entries.map(\.id)), ["truck", "genie"])
        await model.load()
        XCTAssertEqual(hosts.asked.count, 2, "a host that connects later is only read")
    }

    @MainActor
    func testAHostThatCantBeReachedDoesntKeepTheNextFromBeingAsked() async {
        let hosts = Hosts()
        hosts.connect = { if $0 == "truck" { throw Refused() } }
        await hosts.model().open()
        XCTAssertEqual(hosts.asked, ["truck", "genie"])
    }

    @MainActor
    func testDecliningAsksForNoFurtherHostUntilTryAgain() async {
        let hosts = Hosts()
        for host in ["truck", "genie"] { hosts.answers["\(host) 0"] = .failure(Refused()) }
        hosts.connect = { _ in throw CancellationError() }
        let model = hosts.model()
        await model.open()
        XCTAssertEqual(hosts.asked, ["truck"])
        XCTAssertTrue(model.unread)

        hosts.connect = { host in
            hosts.answers["\(host) 0"] = .success(ActivityAnswer(entries: [self.entry(host, seq: 1)], next: 1, more: false))
        }
        await model.open() // Try Again
        XCTAssertEqual(hosts.asked, ["truck", "truck", "genie"])
        XCTAssertFalse(model.unread)
        XCTAssertEqual(model.list.entries.count, 2)
    }

    @MainActor
    func testADecisionGoesOutAsItsRequestAndARefusalIsShown() async {
        let hosts = Hosts()
        let model = hosts.model()
        let paused = entry(status: .paused, reason: "needs a decision", n: 4)

        await model.perform(.markDone, on: paused)
        await model.perform(.tryAgain, on: paused)
        await model.perform(.cancel, on: entry("5a0c7e12", status: .completed, n: 5))
        XCTAssertEqual(hosts.sent.count, 1, "Only a decision the row offers is sent")
        guard case .done(taskID: "b19e04d7", requestID: _)? = hosts.sent.first?.request else { return XCTFail("Expected work_done") }
        XCTAssertEqual(hosts.sent[0].row, "b19e04d7 genie")
        XCTAssertNil(model.failure)
        XCTAssertTrue(model.acting.isEmpty)

        await model.perform(.tryAgain, on: entry(status: .paused, reason: "failed", n: 4))
        guard case .resume(taskID: "b19e04d7", requestID: _)? = hosts.sent.last?.request else { return XCTFail("Expected work_resume") }

        hosts.refuses = true
        await model.perform(.cancel, on: paused)
        XCTAssertEqual(hosts.sent.last?.request, .cancel(taskID: "b19e04d7"))
        XCTAssertEqual(model.failure?.title, "Couldn’t Cancel")
        XCTAssertEqual(model.failure?.text, "Genie is offline.")
        XCTAssertTrue(model.acting.isEmpty)
    }

    // MARK: - Entries as the shared core reads them

    func testAnEntryIsTheHostsAsTheSharedCoreReadsIt() throws {
        var lines: [String] = []
        for item in try vectors("entries") {
            let wire = try XCTUnwrap(item["entry"] as? [String: Any]), name = item["name"] as? String ?? ""
            let read = ActivityEntry(try activityEntryRead(entryJson: json(wire)))
            XCTAssertEqual(read.seq, wire["seq"] as? UInt64, name)
            XCTAssertEqual(read.id, wire["id"] as? String, name)
            XCTAssertEqual(read.kind == .task ? "task" : "message", wire["kind"] as? String, name)
            XCTAssertEqual(read.from, (wire["from"] as? [String: Any])?["sender"] as? String, name)
            XCTAssertEqual(read.host, (wire["to"] as? [String: Any])?["host_id"] as? String, name)
            XCTAssertEqual(read.sessions, (wire["to"] as? [String: Any])?["sessions"] as? [String] ?? [], name)
            XCTAssertEqual(read.status, itemStatusRead(name: try XCTUnwrap(wire["status"] as? String)), name)
            XCTAssertEqual(read.reason?.text, wire["reason"] as? String, name)
            XCTAssertEqual(read.n, wire["n"] as? UInt64, name)
            XCTAssertEqual(read.schedule, wire["schedule_id"] as? String, name)
            XCTAssertEqual(read.createdAt, Date(timeIntervalSince1970: 1_793_264_005), name)
            lines.append(read.line)
        }
        XCTAssertEqual(lines, ["Working", "Delivered · taken by 1 of 3 agents", "Sent", "Relayed · host-b is offline", "Consumed",
            "Delivered · agent working", "Paused · needs a decision", "Cancelled · by sender", "Completed", "Cancelled · expired",
            "Delivered · queued behind a backup", "Working"])

        let offline = ActivityEntry(try activityEntryRead(entryJson: json(vector("entries", "a task this host sent, its target offline")["entry"]!)))
        XCTAssertEqual(offline.shownReason(name: name), "Wraith is offline")
        XCTAssertEqual(offline.route(name: name), "host:host-a → Wraith")
        XCTAssertEqual(offline.actions, [.cancel])

        let toPeople = ActivityEntry(try activityEntryRead(entryJson: json(vector("entries", "a message to the people in Astation, read")["entry"]!)))
        XCTAssertNil(toPeople.host)
        XCTAssertEqual(toPeople.row, "aaaaaaaa-0000-4000-8000-000000000005 astation")
        XCTAssertTrue(toPeople.isFinal)

        let undecided = ActivityEntry(try activityEntryRead(entryJson: json(vector("entries", "a service's task that needs a decision")["entry"]!)))
        XCTAssertEqual(undecided.actions, [.resume, .markDone, .cancel])
        XCTAssertEqual(undecided.tone, .waiting)
    }

    func testAPageIsItsEntriesCursorAndWhetherMoreFollow() throws {
        let wire = try json(["type": "session", "data": vector("results", "the first page, more to come")["result"]!])
        guard case .activity(let page) = try itemResultRead(messageJson: wire).result else { return XCTFail("Expected a page") }
        let answer = ActivityAnswer(page)
        XCTAssertEqual(answer.entries.map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(answer.entries, page.entries.map(ActivityEntry.init))
        XCTAssertEqual(answer.next, 4)
        XCTAssertTrue(answer.more)
    }

    // MARK: - Reading and deciding over the hosts' channels

    private let task = "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a"
    private let decision = "22222222-2222-4222-8222-222222222222"

    /// Each host's channel, with the test in the host's place.
    @MainActor
    private final class Channels {
        private(set) var items: [String: RemoteHostItems] = [:]
        var sent: [(host: String, operation: RemoteAgentOperation)] = []
        var time: UInt64 = 1_793_264_000_000
        /// The `id` of each host's last request.
        private var asked: [String: String] = [:]

        var reading: ActivityReading { .hosts { self.items[$0] } }

        func connect(_ host: String) {
            items[host] = RemoteHostItems(host: RemoteWorkHost(account: "acct-test-1", device: host, trust: 1), clock: { self.time }) { operation in
                self.sent.append((host, operation))
                let id = UUID().uuidString.lowercased()
                self.asked[host] = id
                return id
            }
        }

        func disconnect(_ host: String) { items.removeValue(forKey: host)?.disconnected() }

        func sent(_ count: Int) async { while sent.count < count { await Task.yield() } }

        /// The host answers its last request with a vector's `host_work_result`.
        func answer(_ host: String, _ result: Any?) throws {
            var data = try XCTUnwrap(result as? [String: Any])
            data["re"] = try XCTUnwrap(asked[host])
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session", "data": data]), as: UTF8.self)
            XCTAssertEqual(items[host]?.receive(.family(family: "session", op: "host_work_result", json: wire)), true)
        }

        func refuse(_ host: String, _ code: String) throws {
            XCTAssertEqual(items[host]?.receive(.error(code: code, re: try XCTUnwrap(asked[host]), detail: nil, json: "{}")), true)
        }
    }

    private func failure(_ work: Task<some Sendable, Error>) async -> Error? {
        do { _ = try await work.value; return nil } catch { return error }
    }

    @MainActor
    func testAHostsPagesAreReadOverItsChannel() async throws {
        let channels = Channels()
        channels.connect("host-a")
        let reading = channels.reading

        let first = Task { try await reading.list("host-a", 0) }
        await channels.sent(1)
        XCTAssertEqual(channels.sent[0].operation, .activityList(group: nil, after: 0))
        try channels.answer("host-a", vector("results", "the first page, more to come")["result"])
        let page = try await first.value
        XCTAssertEqual(page.entries.map(\.line), ["Working", "Delivered · taken by 1 of 3 agents", "Sent", "Relayed · host-b is offline"])
        XCTAssertEqual(page.next, 4)
        XCTAssertTrue(page.more)

        let last = Task { try await reading.list("host-a", 4) }
        await channels.sent(2)
        XCTAssertEqual(channels.sent[1].operation, .activityList(group: nil, after: 4))
        try channels.answer("host-a", vector("results", "the last page")["result"])
        let rest = try await last.value
        XCTAssertEqual(rest.entries.map(\.seq), [5, 6, 7, 8, 9])
        XCTAssertEqual(rest.next, 9)
        XCTAssertFalse(rest.more)
    }

    @MainActor
    func testAReadThatGetsNoPageSaysWhy() async throws {
        let channels = Channels()
        channels.connect("host-a")
        let reading = channels.reading

        let stale = Task { try await reading.list("host-a", 99) }
        await channels.sent(1)
        try channels.refuse("host-a", "stale_target")
        guard case ActivityReadError.staleTarget? = await failure(stale) else { return XCTFail("A cursor beyond the host's last seq reads from 0") }

        let refused = Task { try await reading.list("host-a", 0) }
        await channels.sent(2)
        try channels.refuse("host-a", "forbidden")
        let forbidden = await failure(refused)
        XCTAssertEqual(forbidden as? ActivityFailure, .refused("forbidden"))

        let unanswered = Task { try await reading.list("host-a", 0) }
        await channels.sent(3)
        channels.time += 15_000
        channels.items["host-a"]?.tick()
        let late = await failure(unanswered)
        XCTAssertEqual(late as? ActivityFailure, .noAnswer)

        let cut = Task { try await reading.list("host-a", 0) }
        await channels.sent(4)
        channels.disconnect("host-a")
        let closed = await failure(cut)
        XCTAssertEqual(closed as? ActivityFailure, .noAnswer)
        let unsent = await failure(Task { try await reading.list("host-a", 0) })
        XCTAssertEqual(unsent as? ActivityFailure, .notSent, "This Mac has no channel to the host")
    }

    @MainActor
    func testTheListReadsItsHostsChannelsAndTakesWhatTheyPush() async throws {
        let channels = Channels()
        channels.connect("host-a")
        let model = ActivityModel(group: nil, hosts: ["host-a", "host-b"], reading: channels.reading)
        channels.items["host-a"]?.onChanged = { model.take(ActivityEntry($0), from: "host-a") }

        let load = Task { await model.load() }
        await channels.sent(1)
        try channels.answer("host-a", vector("results", "the first page, more to come")["result"])
        await channels.sent(2)
        XCTAssertEqual(channels.sent[1].operation, .activityList(group: nil, after: 4))
        try channels.answer("host-a", vector("results", "the last page")["result"])
        await load.value
        XCTAssertEqual(channels.sent.map(\.host), ["host-a", "host-a"], "A host with no channel isn't asked")
        XCTAssertTrue(model.read)
        XCTAssertFalse(model.unread)
        XCTAssertEqual(model.list.entries.count, 9)
        let working = try XCTUnwrap(model.list.entries.first { $0.id == task })
        XCTAssertEqual(working.line, "Working")

        var changed = try XCTUnwrap(vector("activity_changed", "a task's change")["message"] as? [String: Any])
        var data = try XCTUnwrap(changed["data"] as? [String: Any]), pushed = try XCTUnwrap(data["entry"] as? [String: Any])
        pushed["seq"] = 10; pushed["n"] = 5; pushed["status"] = "paused"; pushed["reason"] = "needs a decision"
        data["entry"] = pushed; changed["data"] = data
        XCTAssertEqual(channels.items["host-a"]?.receive(.family(family: "session", op: "activity_changed", json: try json(changed))), true)
        let paused = try XCTUnwrap(model.list.entries.first { $0.id == task })
        XCTAssertEqual(paused.line, "Paused · needs a decision")
        XCTAssertEqual(model.list.entries.count, 9)

        let done = Task { await model.perform(.markDone, on: paused) }
        await channels.sent(3)
        guard case .workDone(task: task, request: let request) = channels.sent[2].operation else { return XCTFail("Expected work_done") }
        XCTAssertEqual(UUID(uuidString: request)?.uuidString.lowercased(), request)
        XCTAssertEqual(model.acting, [paused.row])
        try channels.answer("host-a", vector("results", "a task done as it stands")["result"])
        await done.value
        XCTAssertNil(model.failure)
        XCTAssertTrue(model.acting.isEmpty)

        let reload = Task { await model.load() }
        await channels.sent(4)
        XCTAssertEqual(channels.sent[3].operation, .activityList(group: nil, after: 10), "A pushed entry moved the cursor")
        try channels.answer("host-a", vector("results", "nothing new")["result"])
        await reload.value
    }

    @MainActor
    func testACancelledReadOverAChannelSaysNothing() async throws {
        let channels = Channels()
        channels.connect("host-a")
        let model = ActivityModel(group: nil, hosts: ["host-a"], reading: channels.reading)
        let load = Task { await model.load() }
        await channels.sent(1)
        load.cancel()
        try channels.answer("host-a", vector("results", "the last page")["result"])
        await load.value
        XCTAssertFalse(model.read)
        XCTAssertFalse(model.unread)
        XCTAssertTrue(model.list.entries.isEmpty)

        let again = Task { await model.load() }
        await channels.sent(2)
        XCTAssertEqual(channels.sent[1].operation, .activityList(group: nil, after: 0), "The cursor stayed where it was")
        try channels.answer("host-a", vector("results", "the last page")["result"])
        await again.value
        XCTAssertEqual(model.list.entries.count, 5)
    }

    @MainActor
    func testADecisionGoesToTheTargetHostOrElseTheSendingOne() async throws {
        let channels = Channels()
        channels.connect("host-a")
        channels.connect("host-b")
        let reading = channels.reading
        let paused = entry(task, status: .paused, reason: "needs a decision", n: 5, from: "host:host-a", to: "host-b")

        let resume = Task { try await reading.send(.resume(taskID: self.task, requestID: self.decision), paused) }
        await channels.sent(1)
        XCTAssertEqual(channels.sent[0].host, "host-b", "The target host acts at once")
        XCTAssertEqual(channels.sent[0].operation, .workResume(task: task, request: decision))
        try channels.answer("host-b", vector("results", "a resumed task, delivered to its agent again")["result"])
        try await resume.value

        channels.disconnect("host-b")
        let done = Task { try await reading.send(.done(taskID: self.task, requestID: self.decision), paused) }
        await channels.sent(2)
        XCTAssertEqual(channels.sent[1].host, "host-a", "Without the target's channel the sending host passes it on")
        XCTAssertEqual(channels.sent[1].operation, .workDone(task: task, request: decision))
        try channels.answer("host-a", vector("results", "a task done as it stands")["result"])
        try await done.value

        let message = "2c3d4e5f-6a7b-4c8d-a9e0-f1a2b3c4d5e6"
        let toPeople = entry(message, kind: .message, from: "host:host-a", to: nil)
        let cancel = Task { try await reading.send(.cancel(taskID: message), toPeople) }
        await channels.sent(3)
        XCTAssertEqual(channels.sent[2].host, "host-a", "A message to the people in Astation stays on its sending host")
        XCTAssertEqual(channels.sent[2].operation, .workCancel(item: message))
        var cancelled = try XCTUnwrap(vector("results", "a task done as it stands")["result"] as? [String: Any])
        cancelled["result"] = try vector("items", "a message cancelled")["result"]
        try channels.answer("host-a", cancelled)
        try await cancel.value

        let refused = Task { try await reading.send(.resume(taskID: self.task, requestID: self.decision), paused) }
        await channels.sent(4)
        try channels.refuse("host-a", "busy")
        let busy = await failure(refused)
        XCTAssertEqual(busy as? ActivityFailure, .refused("busy"))
        XCTAssertEqual(busy?.localizedDescription, "Atem refused the request (busy).")

        channels.disconnect("host-a")
        let model = ActivityModel(group: nil, hosts: [], reading: reading)
        await model.perform(.cancel, on: entry(task, status: .working, n: 4, from: "member:mac-1", to: "host-a"))
        XCTAssertEqual(channels.sent.count, 4)
        XCTAssertEqual(model.failure?.title, "Couldn’t Cancel")
        XCTAssertEqual(model.failure?.text, "The request wasn’t sent. Try again.")
        XCTAssertEqual(ActivityFailure.noAnswer.localizedDescription, "The host didn’t answer. Try again.")
    }
}

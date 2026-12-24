import XCTest
@testable import Menubar

final class ActivityListTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let names = ["host:truck": "Truck", "host:genie": "Genie", "member:mac-1": "Studio Mac"]

    private func name(_ principal: String) -> String { names[principal] ?? principal }

    private func entry(_ id: String = "b19e04d7", kind: MessageKind = .task, status: MessageStatus = .sent, reason: String? = nil,
        n: UInt64 = 0, from: String = "host:truck", to host: String? = "genie", seq: UInt64 = 1, minutes: Double = 0) -> ActivityEntry {
        ActivityEntry(seq: seq, id: id, kind: kind, from: from, host: host, status: status, reason: reason, n: n,
            createdAt: t0.addingTimeInterval(minutes * 60))
    }

    // MARK: - Statuses, reasons and decisions

    func testAStatusIsItsLowercaseNameOnTheWire() {
        XCTAssertEqual(MessageStatus.allCases.map(\.rawValue),
            ["sent", "relayed", "delivered", "consumed", "working", "paused", "completed", "cancelled"])
        XCTAssertEqual(MessageStatus.allCases.map(\.label),
            ["Sent", "Relayed", "Delivered", "Consumed", "Working", "Paused", "Completed", "Cancelled"])
        XCTAssertEqual(MessageStatus(rawValue: "paused"), .paused)
        XCTAssertNil(MessageStatus(rawValue: "Paused"))
        XCTAssertNil(MessageStatus(rawValue: "failed"), "There is no Failed status")
        XCTAssertEqual(MessageKind(rawValue: "task"), .task)
        XCTAssertEqual(MessageKind(rawValue: "message"), .message)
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
    }

    func testTheRouteNamesTheSenderAndTheTarget() {
        XCTAssertEqual(entry().route(name: name), "Truck → Genie")
        XCTAssertEqual(entry(from: "host:genie", to: "truck").route(name: name), "Genie → Truck")
        XCTAssertEqual(entry(from: "member:mac-1").route(name: name), "Studio Mac → Genie")
        XCTAssertEqual(entry(kind: .message, to: nil).route(name: name), "Truck → Astation")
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
        XCTAssertEqual(ActivityListView.when(t0, now: t0, calendar: calendar), t0.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(ActivityListView.when(earlier, now: t0, calendar: calendar), earlier.formatted(date: .abbreviated, time: .shortened))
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

        func model(_ hosts: [String] = ["truck", "genie"]) -> ActivityModel {
            ActivityModel(project: "p1", hosts: hosts, reading: ActivityReading(
                list: { host, project, after in
                    self.reads.append("\(host) \(project) \(after)")
                    if self.hangs { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    return try (self.answers["\(host) \(after)"] ?? .success(ActivityAnswer(entries: [], next: after, more: false))).get()
                },
                send: { request, entry in
                    self.sent.append((request, entry.row))
                    if self.refuses { throw Refused() }
                }))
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
        XCTAssertEqual(hosts.reads, ["truck p1 0", "truck p1 2", "genie p1 0"])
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
        XCTAssertEqual(hosts.reads, ["truck p1 0", "truck p1 6"], "And moves the cursor")
        XCTAssertEqual(model.list.entries.map(\.status), [.delivered])
    }

    @MainActor
    func testAPushedEntryMovesTheCursorOnlyOnceItsHostWasReadToTheEnd() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1, minutes: 1)], next: 1, more: true))
        hosts.answers["truck 1"] = .failure(Refused())
        let model = hosts.model(["truck"])
        model.take(entry("c", seq: 9, minutes: 3), from: "truck")
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck p1 0", "truck p1 1"], "An entry pushed before the first read doesn't skip it")

        model.take(entry("c", status: .relayed, seq: 10, minutes: 3), from: "truck")
        XCTAssertEqual(model.list.entries.map(\.line), ["Relayed", "Sent"], "The row shows what was pushed")
        hosts.answers["truck 1"] = .success(ActivityAnswer(
            entries: [entry("b", seq: 2, minutes: 2), entry("c", status: .relayed, seq: 10, minutes: 3)], next: 10, more: false))
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck p1 1", "The read goes on from its last page, so what lay between isn't skipped")
        XCTAssertEqual(model.list.entries.map(\.id), ["c", "b", "a"])

        model.take(entry("c", status: .delivered, n: 1, seq: 11, minutes: 3), from: "truck")
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck p1 11", "Once the host was read to its end, a pushed entry moves the cursor")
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
        XCTAssertEqual(hosts.reads, ["truck p1 0", "truck p1 0"], "The second read runs once the first is out of the way")
        XCTAssertEqual(model.list.entries.map(\.id), ["a"])
        XCTAssertTrue(model.read)

        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck p1 1", "And the model reads on as usual")
    }

    @MainActor
    func testAPageWhoseCursorDoesntMoveEndsTheRead() async {
        let hosts = Hosts()
        hosts.answers["truck 0"] = .success(ActivityAnswer(entries: [entry("a", seq: 1)], next: 0, more: true))
        let model = hosts.model(["truck"])
        await model.load()
        XCTAssertEqual(hosts.reads, ["truck p1 0"])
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
        XCTAssertEqual(hosts.reads, ["truck p1 0", "truck p1 9", "truck p1 0"])
        XCTAssertEqual(model.list.entries.map(\.line), ["Sent", "Delivered"])
        await model.load()
        XCTAssertEqual(hosts.reads.last, "truck p1 2")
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
        XCTAssertTrue(empty.read, "A project with no hosts has nothing to read")
        XCTAssertFalse(empty.unread)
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
}

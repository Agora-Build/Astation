import AstationRemote
import Foundation
import XCTest
@testable import Menubar

/// Presence reports across sources, in the order they were sent.
@MainActor
private final class PresenceJournal {
    var entries: [String] = []
}

@MainActor
private final class FakeManagerRequestSource: ManagerRequestSource {
    let name: String
    let journal: PresenceJournal?
    var manager = true
    var presence: [Bool] = []
    var polls = 0
    var next: ManagerRequestPoll = .inbox(due: [], listed: [])
    var presenceError: Error?
    var pollError: Error?
    var keyRounds = 0
    var keysError: Error?
    /// Holds an `active: false` report until cancelled, like a Station that doesn't answer.
    var hangAway = false
    /// Holds each inbox read until `release()`, like a Station slow to answer.
    var stallPolls = false
    private var stalled: [CheckedContinuation<Void, Never>] = []

    init(name: String = "account-a", journal: PresenceJournal? = nil) {
        self.name = name
        self.journal = journal
    }

    func reportManagerPresence(active: Bool, current: () -> Bool) async throws -> Bool {
        guard manager else { return false }
        guard current() else { throw AccountLoginError.changed }
        if !active && hangAway { try await Task.sleep(for: .seconds(3600)) }
        presence.append(active)
        journal?.entries.append("\(name) \(active ? "active" : "away")")
        if let presenceError { throw presenceError }
        return true
    }

    func managerRequestPoll(current: () -> Bool) async throws -> ManagerRequestPoll {
        guard manager else { return .notManager }
        polls += 1
        if stallPolls { await withCheckedContinuation { stalled.append($0) } }
        if let pollError { throw pollError }
        return next
    }

    func sendManagerKeys(current: () -> Bool) async throws {
        keyRounds += 1
        if let keysError { throw keysError }
    }

    func release() {
        stallPolls = false
        let held = stalled
        stalled = []
        for read in held { read.resume() }
    }
}

/// Virtual time for the watcher's loops: a sleep ends only when a test moves the clock past it.
@MainActor
private final class ManualClock {
    private(set) var now: Duration = .zero
    private var sleepers: [Int: (deadline: Duration, wake: CheckedContinuation<Void, Error>)] = [:]
    private var nextID = 0

    var sleeping: Int { sleepers.count }

    func sleep(_ duration: Duration) async throws {
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { wake.resume(throwing: CancellationError()) }
                else { sleepers[id] = (now + duration, wake) }
            }
        } onCancel: {
            Task { @MainActor in self.end(id, throwing: CancellationError()) }
        }
    }

    func advance(by duration: Duration) {
        now += duration
        for (id, sleeper) in sleepers where sleeper.deadline <= now { end(id, throwing: nil) }
    }

    private func end(_ id: Int, throwing error: Error?) {
        guard let sleeper = sleepers.removeValue(forKey: id) else { return }
        if let error { sleeper.wake.resume(throwing: error) } else { sleeper.wake.resume() }
    }
}

private extension ManagerRequestWatcher {
    /// One presence report, then one inbox read.
    func poll() async {
        _ = await reportPresence()
        _ = await checkInbox()
    }
}

@MainActor
private final class FakeManagerRequestNotifier: ManagerRequestNotifying {
    var shown: [ManagerRequestNotice] = []
    var removed: [[String]] = []
    var removedAll = 0

    func show(_ notice: ManagerRequestNotice) { shown.append(notice) }
    func remove(_ ids: [String]) { removed.append(ids) }
    func removeAll() { removedAll += 1 }
}

@MainActor
final class ManagerRequestWatcherTests: XCTestCase {
    private let phone = ManagerRequestNotice(id: "request-a", name: "Hai's phone", device: "device-a")
    private let tablet = ManagerRequestNotice(id: "request-b", name: "Tablet", device: "device-b")
    private var source: FakeManagerRequestSource!
    private var notifier: FakeManagerRequestNotifier!
    private var scope: String?

    override func setUp() async throws {
        source = FakeManagerRequestSource()
        notifier = FakeManagerRequestNotifier()
        scope = "account-a"
    }

    /// Rounds run only when a test calls them, or once per loop for each start or resume: the loops' sleep never ends.
    private func watcher(sleep: @escaping (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3600)) })
        -> ManagerRequestWatcher {
        ManagerRequestWatcher(context: { [unowned self] in
            scope.map { .init(scope: $0, source: source, current: { true }) }
        }, notifier: notifier, sleep: sleep)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testEachDueRequestIsNotifiedOnceAndClosedWhenItLeavesTheInbox() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id, tablet.id])
        let presence = await watcher.reportPresence(), inbox = await watcher.checkInbox()
        XCTAssertEqual([presence, inbox], [.seconds(10), .seconds(10)])
        XCTAssertEqual(notifier.shown, [phone], "a listed request that isn't due for desktops has no notice yet")
        XCTAssertEqual(source.presence, [true])

        await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone], "no second notice on a later poll")

        source.next = .inbox(due: [phone, tablet], listed: [phone.id, tablet.id])
        await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone, tablet])

        // Decided, cancelled, expired or the list changed: it leaves the inbox and its notice closes.
        source.next = .inbox(due: [tablet], listed: [tablet.id])
        await watcher.poll()
        XCTAssertEqual(notifier.removed, [[phone.id]])
        source.next = .inbox(due: [], listed: [])
        await watcher.poll()
        XCTAssertEqual(notifier.removed, [[phone.id], [tablet.id]])
        XCTAssertEqual(notifier.shown, [phone, tablet])
        XCTAssertEqual(source.presence, Array(repeating: true, count: 5))
        XCTAssertEqual(notifier.removedAll, 0)
    }

    /// Devices and Security's line: every open request, whether or not its notice is due, and none once this
    /// Mac can't review them.
    func testOpenRequestsArePublishedWhenTheyChangeAndClearedWhenThisMacStopsManaging() async {
        let watcher = watcher()
        var published: [[ManagerRequestNotice]] = []
        watcher.openRequestsChanged = { published.append($0) }
        source.next = .inbox(due: [], listed: [phone.id], open: [phone])
        await watcher.poll()
        XCTAssertEqual(published, [[phone]], "listed before its desktop notice is due")
        await watcher.poll()
        XCTAssertEqual(published, [[phone]], "nothing is published while the requests are the same")
        source.next = .inbox(due: [phone, tablet], listed: [phone.id, tablet.id], open: [phone, tablet])
        await watcher.poll()
        XCTAssertEqual(published, [[phone], [phone, tablet]])
        source.manager = false
        await watcher.poll()
        XCTAssertEqual(published, [[phone], [phone, tablet], []])
    }

    func testLockEndsPresenceOnceAndStopsPollingUntilUnlock() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        watcher.start()
        XCTAssertEqual(notifier.removedAll, 1, "notices a previous run left are closed at start")
        await waitUntil { source.presence == [true] && notifier.shown == [phone] }
        XCTAssertTrue(watcher.isPresent)

        await watcher.pause(.locked)?.value
        XCTAssertEqual(source.presence, [true, false])
        XCTAssertFalse(watcher.isPresent)
        XCTAssertNil(watcher.pause(.asleep), "already away: no second report")
        let polls = source.polls
        await watcher.poll()
        XCTAssertEqual(source.polls, polls, "no polling while locked")
        XCTAssertEqual(source.presence, [true, false])

        watcher.resume(.asleep)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(source.presence, [true, false], "still locked")

        watcher.resume(.locked)
        await waitUntil { source.presence == [true, false, true] }
        XCTAssertEqual(notifier.shown, [phone], "the open request isn't notified again")
        XCTAssertEqual(notifier.removed, [])
    }

    func testALaunchWhileLockedWaitsForUnlock() async {
        let watcher = ManagerRequestWatcher(context: { [unowned self] in
            scope.map { .init(scope: $0, source: source, current: { true }) }
        }, notifier: notifier, pauses: [.locked], sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        watcher.start()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(source.presence, [])
        XCTAssertEqual(source.polls, 0)
        watcher.resume(.locked)
        await waitUntil { source.presence == [true] && source.polls == 1 }
    }

    func testNothingIsReportedOrPolledWhenSignedOutOrNotAManager() async {
        let watcher = watcher()
        scope = nil
        await watcher.poll()
        XCTAssertEqual(source.presence, [])
        XCTAssertEqual(source.polls, 0)

        scope = "account-a"
        source.manager = false
        await watcher.poll()
        XCTAssertEqual(source.presence, [])
        XCTAssertEqual(source.polls, 0)
        XCTAssertFalse(watcher.isPresent)

        source.manager = true
        source.next = .inbox(due: [phone], listed: [phone.id])
        await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone])

        // No longer a manager: it can't review, so its notices close.
        source.manager = false
        await watcher.poll()
        XCTAssertEqual(notifier.removedAll, 1)
        XCTAssertFalse(watcher.isPresent)
    }

    func testABusyCoordinatorSkipsTheRoundQuietly() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        await watcher.poll()
        source.next = .busy
        let wait = await watcher.checkInbox()
        XCTAssertEqual(wait, .seconds(10), "a skipped round isn't a failure")
        XCTAssertEqual(notifier.shown, [phone])
        XCTAssertEqual(notifier.removed, [])
        XCTAssertEqual(notifier.removedAll, 0)
    }

    /// The key round follows each inbox read that found this Mac managing, with no window open. The source sends
    /// only what its list still owes, so asking every round costs nothing.
    func testTheKeyRoundFollowsAnInboxReadAndNeverRunsWhilePausedBusyOrNotAManager() async {
        let watcher = watcher()
        await watcher.poll()
        await watcher.poll()
        XCTAssertEqual(source.keyRounds, 2)

        source.next = .busy
        await watcher.poll()
        source.next = .inbox(due: [], listed: [])
        source.manager = false
        await watcher.poll()
        source.manager = true
        source.pollError = URLError(.timedOut)
        await watcher.poll()
        source.pollError = nil
        scope = nil
        await watcher.poll()
        scope = "account-a"
        await watcher.pause(.locked)?.value
        await watcher.poll()
        XCTAssertEqual(source.keyRounds, 2, "busy, not a manager, a failed read, signed out, locked")

        watcher.resume(.locked)
        await watcher.poll()
        XCTAssertEqual(source.keyRounds, 3)
    }

    /// A key round that fails is tried again 20 s, 40 s, then every 80 s later, so it logs once and never every
    /// round, while the inbox keeps its own 10 s. After an unlock it is tried at once.
    func testAFailingKeyRoundBacksOffAloneWhileTheInboxIsReadEvery10Seconds() async {
        let watcher = watcher()
        source.keysError = AstationKeyRotationError.keysMissing
        var tried: [Int] = []
        func round(_ number: Int) async {
            let rounds = source.keyRounds
            let wait = await watcher.checkInbox()
            XCTAssertEqual(wait, .seconds(10), "the inbox's pace is its own")
            if source.keyRounds > rounds { tried.append(number) }
        }
        for number in 1...24 {
            if number == 23 { source.keysError = nil }
            await round(number)
        }
        XCTAssertEqual(tried, [1, 3, 7, 15, 23, 24])
        XCTAssertEqual(source.polls, 24)

        source.keysError = URLError(.timedOut)
        await round(25)
        await watcher.pause(.locked)?.value
        watcher.resume(.locked)
        await round(26)
        XCTAssertEqual(tried, [1, 3, 7, 15, 23, 24, 25, 26])
    }

    func testWhenBothFailEachBacksOffAndNoticesStay() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        await watcher.poll()
        source.presenceError = URLError(.notConnectedToInternet)
        source.pollError = URLError(.notConnectedToInternet)
        var presence: [Duration] = [], inbox: [Duration] = []
        for _ in 0..<5 {
            presence.append(await watcher.reportPresence())
            inbox.append(await watcher.checkInbox())
        }
        let backoff: [Duration] = [.seconds(20), .seconds(40), .seconds(80), .seconds(80), .seconds(80)]
        XCTAssertEqual(presence, backoff)
        XCTAssertEqual(inbox, backoff)
        XCTAssertEqual(source.presence.count, 6)
        XCTAssertEqual(source.polls, 6)
        XCTAssertEqual(notifier.removed, [])
        XCTAssertEqual(notifier.removedAll, 0)
        source.presenceError = nil
        source.pollError = nil
        let recovered = [await watcher.reportPresence(), await watcher.checkInbox()]
        XCTAssertEqual(recovered, [.seconds(10), .seconds(10)])
        XCTAssertEqual(notifier.shown, [phone])
    }

    /// Station refusing presence, such as 400 manager_clock_skew or 409 manager_presence_stale, never holds up the
    /// inbox: on the loops' own clock the inbox is read every 10 s while presence retries 20, 40, then 80 s apart.
    func testARefusedPresenceReportBacksOffAloneWhileTheInboxIsReadEvery10Seconds() async {
        let clock = ManualClock()
        let watcher = watcher(sleep: { try await clock.sleep($0) })
        source.presenceError = URLError(.badServerResponse)
        source.next = .inbox(due: [phone], listed: [phone.id])
        watcher.start()
        await waitUntil { source.presence.count == 1 && source.polls == 1 && clock.sleeping == 2 }
        XCTAssertTrue(watcher.isPresent, "a refused report may still have reached Station")
        var reported: [Int] = []
        for second in stride(from: 10, through: 160, by: 10) {
            if second == 50 { source.next = .inbox(due: [phone, tablet], listed: [phone.id, tablet.id]) }
            if second == 140 { source.presenceError = nil }
            let reports = source.presence.count
            clock.advance(by: .seconds(10))
            await waitUntil { source.polls == second / 10 + 1 && clock.sleeping == 2 }
            if source.presence.count > reports { reported.append(second) }
        }
        XCTAssertEqual(reported, [20, 60, 140, 150, 160], "presence retries 20, 40, then 80 s apart, then every 10 s again")
        XCTAssertEqual(notifier.shown, [phone, tablet])
        await watcher.pause(.locked)?.value
    }

    func testAFailingInboxBacksOffAloneWhilePresenceIsReportedEvery10Seconds() async {
        let clock = ManualClock()
        let watcher = watcher(sleep: { try await clock.sleep($0) })
        source.next = .inbox(due: [phone], listed: [phone.id])
        watcher.start()
        await waitUntil { source.presence.count == 1 && notifier.shown == [phone] && clock.sleeping == 2 }
        source.pollError = URLError(.timedOut)
        source.next = .inbox(due: [phone, tablet], listed: [phone.id, tablet.id])
        var read: [Int] = []
        for second in stride(from: 10, through: 170, by: 10) {
            if second == 150 { source.pollError = nil }
            let polls = source.polls
            clock.advance(by: .seconds(10))
            await waitUntil { source.presence.count == second / 10 + 1 && clock.sleeping == 2 }
            if source.polls > polls { read.append(second) }
        }
        XCTAssertEqual(read, [10, 30, 70, 150, 160, 170], "the inbox retries 20, 40, then 80 s apart, then every 10 s again")
        XCTAssertEqual(notifier.removed, [], "a failing read keeps its notices")
        XCTAssertEqual(notifier.removedAll, 1, "only the start's sweep of notices a previous run left")
        XCTAssertEqual(notifier.shown, [phone, tablet])
        await watcher.pause(.locked)?.value
    }

    /// Station keeps presence 30 s after a report. A read stuck for longer than that never lets it lapse: presence
    /// goes on every 10 s while the read is outstanding.
    func testAStalledInboxReadNeverHoldsUpPresence() async {
        let clock = ManualClock()
        let watcher = watcher(sleep: { try await clock.sleep($0) })
        source.stallPolls = true
        source.next = .inbox(due: [phone], listed: [phone.id])
        watcher.start()
        await waitUntil { source.presence == [true] && source.polls == 1 && clock.sleeping == 1 }
        for second in stride(from: 10, through: 60, by: 10) {
            clock.advance(by: .seconds(10))
            await waitUntil { source.presence.count == second / 10 + 1 && clock.sleeping == 1 }
        }
        XCTAssertEqual(source.polls, 1, "the first read is still outstanding")
        XCTAssertTrue(watcher.isPresent)
        XCTAssertEqual(notifier.shown, [])

        source.release()
        await waitUntil { notifier.shown == [phone] && clock.sleeping == 2 }
        clock.advance(by: .seconds(10))
        await waitUntil { source.polls == 2 && source.presence.count == 8 && clock.sleeping == 2 }
        await watcher.pause(.locked)?.value
        XCTAssertEqual(source.presence, Array(repeating: true, count: 8) + [false])
        await waitUntil { clock.sleeping == 0 }
    }

    func testAnAccountChangeClosesEveryNoticeAndEndsTheOldPresence() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        await watcher.poll()
        // A token refresh posts the same notification without changing the account.
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 0)

        scope = "account-b"
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 1)
        await watcher.away?.value
        XCTAssertEqual(source.presence, [true, false])
        await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone, phone], "shown again for the account now signed in")

        scope = nil
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 2)
    }

    func testAnAccountChangeEndsTheOldAccountsPresenceThroughItsOwnSourceFirst() async {
        let journal = PresenceJournal()
        let sources = ["account-a": FakeManagerRequestSource(name: "account-a", journal: journal),
                       "account-b": FakeManagerRequestSource(name: "account-b", journal: journal)]
        // Like the hub's check, a context is current only while its own account is the signed-in one.
        let watcher = ManagerRequestWatcher(context: { [unowned self] in
            scope.map { account in
                .init(scope: account, source: sources[account]!, current: { [unowned self] in self.scope == account })
            }
        }, notifier: notifier, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        watcher.start()
        await waitUntil { journal.entries == ["account-a active"] }

        scope = "account-b"
        watcher.accountChanged()
        await waitUntil { journal.entries == ["account-a active", "account-a away", "account-b active"] }
        XCTAssertEqual(sources["account-a"]?.presence, [true, false])
        XCTAssertEqual(sources["account-b"]?.presence, [true])
        XCTAssertTrue(watcher.isPresent)
    }

    func testFinishEndsPresenceOrGivesUpWithinTheLimit() async {
        let watcher = watcher(sleep: { try await Task.sleep(for: $0) })
        await watcher.poll()
        await watcher.finish(within: .seconds(5))
        XCTAssertEqual(source.presence, [true, false])
        XCTAssertFalse(watcher.isPresent)

        await watcher.poll()
        source.hangAway = true
        let started = ContinuousClock.now
        await watcher.finish(within: .milliseconds(50))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(source.presence, [true, false, true])
    }

    /// Always allow can't reach a manager request: the notice carries no action, only the request to open.
    func testTheNoticeHasNoActionsAndOnlyNamesTheRequest() {
        let content = ManagerRequestNotification.content(for: phone)
        XCTAssertEqual(content.categoryIdentifier, "")
        XCTAssertEqual(content.userInfo as? [String: String], ["kind": "manager_request", "id": phone.id])
        XCTAssertTrue(ManagerRequestNotification.isManagerRequest(content.userInfo))
        XCTAssertEqual(ManagerRequestNotification.identifier(phone.id), "manager-request-request-a")
        XCTAssertEqual(content.title, "Manager access requested")
        XCTAssertTrue(content.body.contains("Hai's phone") && content.body.contains("device-a"))
    }
}

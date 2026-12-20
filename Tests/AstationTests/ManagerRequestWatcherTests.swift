import AstationRemote
import Foundation
import XCTest
@testable import Menubar

@MainActor
private final class FakeManagerRequestSource: ManagerRequestSource {
    var manager = true
    var presence: [Bool] = []
    var polls = 0
    var next: ManagerRequestPoll = .inbox(due: [], listed: [])
    var presenceError: Error?
    var pollError: Error?
    /// Holds an `active: false` report until cancelled, like a Station that doesn't answer.
    var hangAway = false

    func reportManagerPresence(active: Bool, current: () -> Bool) async throws -> Bool {
        guard manager else { return false }
        guard current() else { throw AccountLoginError.changed }
        if !active && hangAway { try await Task.sleep(for: .seconds(3600)) }
        presence.append(active)
        if let presenceError { throw presenceError }
        return true
    }

    func managerRequestPoll(current: () -> Bool) async throws -> ManagerRequestPoll {
        guard manager else { return .notManager }
        polls += 1
        if let pollError { throw pollError }
        return next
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

    /// Rounds run only when a test calls `poll()`, or once per start or resume: the loop's sleep never ends.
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
        let wait = await watcher.poll()
        XCTAssertEqual(wait, .seconds(10))
        XCTAssertEqual(notifier.shown, [phone], "a listed request that isn't due for desktops has no notice yet")
        XCTAssertEqual(source.presence, [true])

        _ = await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone], "no second notice on a later poll")

        source.next = .inbox(due: [phone, tablet], listed: [phone.id, tablet.id])
        _ = await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone, tablet])

        // Decided, cancelled, expired or the list changed: it leaves the inbox and its notice closes.
        source.next = .inbox(due: [tablet], listed: [tablet.id])
        _ = await watcher.poll()
        XCTAssertEqual(notifier.removed, [[phone.id]])
        source.next = .inbox(due: [], listed: [])
        _ = await watcher.poll()
        XCTAssertEqual(notifier.removed, [[phone.id], [tablet.id]])
        XCTAssertEqual(notifier.shown, [phone, tablet])
        XCTAssertEqual(source.presence, Array(repeating: true, count: 5))
        XCTAssertEqual(notifier.removedAll, 0)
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
        _ = await watcher.poll()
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
        _ = await watcher.poll()
        XCTAssertEqual(source.presence, [])
        XCTAssertEqual(source.polls, 0)

        scope = "account-a"
        source.manager = false
        _ = await watcher.poll()
        XCTAssertEqual(source.presence, [])
        XCTAssertEqual(source.polls, 0)
        XCTAssertFalse(watcher.isPresent)

        source.manager = true
        source.next = .inbox(due: [phone], listed: [phone.id])
        _ = await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone])

        // No longer a manager: it can't review, so its notices close.
        source.manager = false
        _ = await watcher.poll()
        XCTAssertEqual(notifier.removedAll, 1)
        XCTAssertFalse(watcher.isPresent)
    }

    func testABusyCoordinatorSkipsTheRoundQuietly() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        _ = await watcher.poll()
        source.next = .busy
        let wait = await watcher.poll()
        XCTAssertEqual(wait, .seconds(10), "a skipped round isn't a failure")
        XCTAssertEqual(notifier.shown, [phone])
        XCTAssertEqual(notifier.removed, [])
        XCTAssertEqual(notifier.removedAll, 0)
    }

    func testFailuresBackOffAndKeepNotices() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        _ = await watcher.poll()
        source.pollError = URLError(.notConnectedToInternet)
        var waits: [Duration] = []
        for _ in 0..<5 { waits.append(await watcher.poll()) }
        XCTAssertEqual(waits, [.seconds(20), .seconds(40), .seconds(80), .seconds(80), .seconds(80)])
        XCTAssertEqual(notifier.removed, [])
        XCTAssertEqual(notifier.removedAll, 0)
        source.pollError = nil
        let recovered = await watcher.poll()
        XCTAssertEqual(recovered, .seconds(10))
        XCTAssertEqual(notifier.shown, [phone])
    }

    func testAnAccountChangeClosesEveryNoticeAndEndsTheOldPresence() async {
        let watcher = watcher()
        source.next = .inbox(due: [phone], listed: [phone.id])
        _ = await watcher.poll()
        // A token refresh posts the same notification without changing the account.
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 0)

        scope = "account-b"
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 1)
        await watcher.away?.value
        XCTAssertEqual(source.presence, [true, false])
        _ = await watcher.poll()
        XCTAssertEqual(notifier.shown, [phone, phone], "shown again for the account now signed in")

        scope = nil
        watcher.accountChanged()
        XCTAssertEqual(notifier.removedAll, 2)
    }

    func testFinishEndsPresenceOrGivesUpWithinTheLimit() async {
        let watcher = watcher(sleep: { try await Task.sleep(for: $0) })
        _ = await watcher.poll()
        await watcher.finish(within: .seconds(5))
        XCTAssertEqual(source.presence, [true, false])
        XCTAssertFalse(watcher.isPresent)

        _ = await watcher.poll()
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

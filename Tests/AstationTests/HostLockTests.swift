import XCTest
@testable import Menubar

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// A time in December 2026.
private func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
    utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

@MainActor
final class HostLockTests: XCTestCase {
    private let truck = ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let mini = ProjectHost(id: "Mini-3c4d", name: "Mac mini", label: "Mac mini (Mini-3c4d)", pairing: "Paired on Wraith",
        status: .available, hasKey: true)
    private let runner = ProjectHost(id: "CI-5e6f", name: "CI Runner", label: "CI Runner (CI-5e6f)", pairing: "Paired on Truck",
        status: .offline, hasKey: true)

    private let claude = HostLockSession(id: "ses-1", name: "Claude Code in Astation", project: "truck-genie")
    private let codex = HostLockSession(id: "ses-2", name: "Codex in Atem")

    /// Dec 22 at 22:00, on a 24-hour clock.
    private let times = HostLockTimes(now: at(22, 22, 0), calendar: utc, locale: Locale(identifier: "en_US@hours=h23"))

    private func state(_ state: HostLockState.State, _ cause: HostLockState.Cause, since: Date = at(22, 21, 40),
        sessions: [HostLockSession] = []) -> HostLockState {
        HostLockState(state: state, since: since, cause: cause, sessions: sessions)
    }

    private var unlocked: HostLock { HostLock(state: state(.unlocked, .grant)) }
    private var byHand: HostLock { HostLock(state: state(.locked, .manager)) }
    private var forClaude: HostLock { HostLock(state: state(.session, .grant, sessions: [claude])) }
    /// It restarted on another network, so it asks.
    private var restarted: HostLock {
        HostLock(state: state(.locked, .start, since: at(22, 21, 12)), request: HostUnlockRequest(id: "u1", by: .auto(.network)))
    }
    /// Locked by hand, and an agent needs a credential.
    private var agentAsks: HostLock {
        HostLock(state: state(.locked, .manager),
            request: HostUnlockRequest(id: "u2", by: .session(claude), why: "Run the audio test with FISH_AUDIO_API_KEY"))
    }

    private struct Unreachable: LocalizedError {
        var errorDescription: String? { "Truck can’t be reached." }
    }

    /// The hosts behind the seam, with what they were sent. A change that goes shows in the next read.
    private final class Hosts {
        var locks: [String: HostLock]
        var unread: Error?
        var refusal: Error?
        var sent: [String] = []

        init(_ locks: [String: HostLock]) {
            self.locks = locks
        }

        private func send(_ call: String, _ host: String, _ change: (inout HostLock) -> Void) throws {
            sent.append(call)
            if let refusal { throw refusal }
            change(&locks[host, default: HostLock()])
        }

        private func set(_ lock: inout HostLock, _ state: HostLockState.State, _ cause: HostLockState.Cause,
            sessions: [HostLockSession] = []) {
            // A host that has reported nothing isn't there to change.
            guard lock.state != nil else { return }
            lock.state = HostLockState(state: state, since: at(22, 21, 50), cause: cause, sessions: sessions)
            lock.request = nil
        }

        var store: HostLockStore {
            HostLockStore(read: { host in
                if let unread = self.unread { throw unread }
                return self.locks[host] ?? HostLock()
            }, lock: { host in
                try self.send("lock \(host)", host) { self.set(&$0, .locked, .manager) }
            }, unlock: { host, session, reason in
                try self.send("unlock \(host) for \(session ?? "every agent"): \(reason)", host) { lock in
                    guard let session else { return self.set(&lock, .unlocked, .grant) }
                    self.set(&lock, .session, .grant, sessions: [HostLockSession(id: session, name: "Claude Code in Astation")])
                }
            }, deny: { host, request in
                try self.send("deny \(host) \(request.id)", host) { $0.request = nil }
            }, endSessions: { host in
                try self.send("end \(host)", host) { self.set(&$0, .locked, .manager) }
            }, setAutomatic: { host, on, reason in
                try self.send("automatic \(host) \(on ? "on" : "off"): \(reason)", host) {
                    $0.statement = HostLockStatement(counter: ($0.statement?.counter ?? 0) + 1, locked: false, auto: on,
                        time: at(22, 21, 50))
                }
            })
        }
    }

    private func read(_ hosts: Hosts) async -> HostLocks {
        let locks = HostLocks(store: hosts.store)
        for host in [truck, mini, runner] { await locks.read(host.id) }
        return locks
    }

    // MARK: - The state

    func testAStateIsNamedAsAtemWritesIt() {
        XCTAssertEqual([HostLockState.State.locked, .unlocked, .session].map(\.rawValue), ["locked", "unlocked", "session"])
        XCTAssertEqual([HostLockState.Cause.start, .command, .manager, .sessionEnd, .removed, .grant].map(\.rawValue),
            ["start", "command", "manager", "session_end", "removed", "grant"])
    }

    func testAHostIsLockedUnlessItsKeysAreOpenForEveryAgent() {
        XCTAssertEqual(byHand.isLocked, true)
        XCTAssertEqual(forClaude.isLocked, true, "open for one session only")
        XCTAssertEqual(unlocked.isLocked, false)
        XCTAssertNil(HostLock().isLocked, "nothing says")
        XCTAssertEqual(HostLock(request: HostUnlockRequest(id: "u1", by: .auto(.network))).isLocked, true,
            "a host that asks to be unlocked is locked, also before this Mac has its report")
    }

    func testAutomaticUnlockIsOnUntilAStatementSwitchesItOff() {
        XCTAssertTrue(HostLock().automatic, "the host has no statement")
        XCTAssertTrue(HostLock(statement: HostLockStatement(counter: 2, locked: true, auto: true, time: at(22, 21, 0))).automatic)
        XCTAssertFalse(HostLock(statement: HostLockStatement(counter: 3, locked: false, auto: false, time: at(22, 21, 0))).automatic)
    }

    // MARK: - The badge

    func testTheBadgeSaysLockedOrUnlocked() {
        XCTAssertEqual(HostLockPage.badge(unlocked, host: truck, times: times),
            HostLockBadge(word: "Unlocked", locked: false, help: "Agents here can use their credentials. Unlocked at 21:40"))
        XCTAssertEqual(HostLockPage.badge(HostLock(state: state(.unlocked, .grant, since: at(21, 9, 5))), host: truck, times: times)?.help,
            "Agents here can use their credentials. Unlocked on Dec 21")
        let locked = HostLockBadge(word: "Locked", locked: true, help: "Agents here can’t use credentials")
        XCTAssertEqual(HostLockPage.badge(byHand, host: truck, times: times), locked)
        XCTAssertEqual(HostLockPage.badge(forClaude, host: truck, times: times), locked)
        XCTAssertEqual(HostLockPage.badge(restarted, host: mini, times: times), locked)
    }

    func testAnOfflineHostHasNoBadge() {
        XCTAssertNil(HostLockPage.badge(byHand, host: runner, times: times))
        XCTAssertNil(HostLockPage.badge(HostLock(), host: truck, times: times), "it has reported nothing")
        XCTAssertNil(HostLockPage.badge(nil, host: truck, times: times))
    }

    func testTheHostListPutsItAfterTheConnectionStatus() {
        XCTAssertEqual(HostLockPage.status(byHand, host: truck), "Connected · Locked")
        XCTAssertEqual(HostLockPage.status(unlocked, host: truck), "Connected · Unlocked")
        XCTAssertEqual(HostLockPage.status(restarted, host: mini), "Available · Locked")
        XCTAssertEqual(HostLockPage.status(byHand, host: runner), "Offline")
        XCTAssertEqual(HostLockPage.status(nil, host: truck), "Connected")
    }

    // MARK: - The bar

    func testAnUnlockedHostHasNoBar() {
        XCTAssertNil(HostLockPage.bar(unlocked, host: truck))
        XCTAssertNil(HostLockPage.bar(HostLock(), host: truck))
        XCTAssertNil(HostLockPage.bar(nil, host: truck))
    }

    func testARestartedHostAsksWithWhatChanged() {
        XCTAssertEqual(HostLockPage.bar(restarted, host: mini), HostLockBar(title: "Unlock Mac mini?",
            text: "It restarted on a different network, so Astation didn’t unlock it by itself.",
            hint: "Agents there can’t use credentials, and memory doesn’t sync.", actions: [.review]))
        XCTAssertEqual(HostLockBar.Action.review.rawValue, "Review Request…")
        XCTAssertEqual([HostUnlockRequest.Change.copy, .machine, .oldKey, .unchecked].map(\.sentence), [
            "Another machine says it is this host, so Astation didn’t unlock it by itself.",
            "It restarted on a different machine, so Astation didn’t unlock it by itself.",
            "Its key copy is more than 7 days old, so Astation didn’t unlock it by itself.",
            "It restarted and what changed couldn’t be checked, so Astation didn’t unlock it by itself."
        ])
    }

    func testAnAgentAsks() {
        let bar = HostLockPage.bar(agentAsks, host: truck)
        XCTAssertEqual(bar?.title, "Unlock Truck?")
        XCTAssertEqual(bar?.text, "Claude Code in Astation, project truck-genie asks.")
        XCTAssertEqual(bar?.actions, [.review])
        XCTAssertEqual(HostUnlockRequest(id: "u3", by: .session(codex)).asks, "Codex in Atem asks.", "a session with no project")
        XCTAssertEqual(HostUnlockRequest(id: "u4", by: .person).asks, "Someone in a terminal on this host asks.")
    }

    func testALockByHandStaysUntilYouUnlockIt() {
        XCTAssertEqual(HostLockPage.bar(byHand, host: truck), HostLockBar(title: "Truck is locked",
            text: "You locked it, so it stays locked until you unlock it.",
            hint: "Agents there can’t use credentials, and memory doesn’t sync.", actions: [.unlock]))
        XCTAssertEqual(HostLockBar.Action.unlock.rawValue, "Unlock…")
        XCTAssertEqual(HostLockPage.bar(HostLock(state: state(.locked, .command)), host: truck)?.text,
            "It was locked with atem cred lock, so it stays locked until you unlock it.")
    }

    func testADeniedRequestStaysLocked() {
        let bar = HostLockPage.bar(HostLock(state: state(.locked, .start)), host: mini, denied: true)
        XCTAssertEqual(bar?.title, "Mac mini is locked")
        XCTAssertEqual(bar?.text, "You denied the request, so it stays locked until you unlock it.")
        XCTAssertEqual(bar?.actions, [.unlock])
        XCTAssertEqual(HostLockPage.bar(byHand, host: truck, denied: true)?.text,
            "You denied the request, so it stays locked until you unlock it.")
    }

    func testASecondCopyIsNamedWithNoRequest() {
        let copy = HostLock(state: state(.locked, .start), copied: true)
        XCTAssertEqual(HostLockPage.bar(copy, host: truck)?.text,
            "Another machine says it is this host, so it stays locked until you unlock it.")
    }

    func testALockWithNoOneToNameSaysOnlyThatItStays() {
        for cause in [HostLockState.Cause.start, .sessionEnd, .removed] {
            XCTAssertEqual(HostLockPage.bar(HostLock(state: state(.locked, cause)), host: truck)?.text,
                "It stays locked until you unlock it.", cause.rawValue)
        }
    }

    func testAHostCanBeLockedExceptForOneSession() {
        XCTAssertEqual(HostLockPage.bar(forClaude, host: truck), HostLockBar(title: "Truck is locked, except for Claude Code in Astation",
            text: "That ends when the agent stops.", hint: "Other agents there can’t use credentials, and memory doesn’t sync.",
            actions: [.endNow, .unlock]))
        XCTAssertEqual(HostLockBar.Action.endNow.rawValue, "End Now")
        XCTAssertEqual(HostLockPage.bar(HostLock(state: state(.session, .grant, sessions: [claude, codex])), host: truck)?.title,
            "Truck is locked, except for Claude Code in Astation and Codex in Atem")
        var asked = forClaude
        asked.request = HostUnlockRequest(id: "u5", by: .session(codex))
        XCTAssertEqual(HostLockPage.bar(asked, host: truck), HostLockBar(title: "Unlock Truck?", text: "Codex in Atem asks.",
            hint: "Other agents there can’t use credentials, and memory doesn’t sync.", actions: [.review]),
            "another session's request comes first")
    }

    // MARK: - The unlock request

    private func review(_ lock: HostLock, host: ProjectHost) throws -> HostUnlockReview {
        HostUnlockReview(try XCTUnwrap(lock.request), state: lock.state, host: host, times: times)
    }

    private func lines(_ review: HostUnlockReview) -> [String] { review.lines.map { "\($0.label): \($0.value)" } }

    func testARestartedHostsRequestSaysWhatChanged() throws {
        let sheet = try review(restarted, host: mini)
        XCTAssertEqual(sheet.title, "Unlock Mac mini?")
        XCTAssertEqual(lines(sheet), ["Asked by: Atem on this host, after a restart", "Why: To open its keys again",
            "Locked: When it restarted at 21:12", "What changed: A different network"])
        XCTAssertEqual(sheet.choices, [], "the whole host or nothing")
        XCTAssertNil(sheet.session(untilLocked: false))
        XCTAssertEqual(sheet.text, "Agents there can use their credentials again, until you lock it. If you didn’t expect this, deny it.")
        XCTAssertTrue(sheet.offersRevoke)
        XCTAssertEqual([HostUnlockRequest.Change.copy, .machine, .oldKey, .unchecked].map(\.text), ["Another machine says it is this host",
            "A different machine", "Its key copy is more than 7 days old", "Astation couldn’t check"])
    }

    func testAnAgentsRequestIsForThisSessionOrUntilLocked() throws {
        let sheet = try review(agentAsks, host: truck)
        XCTAssertEqual(sheet.title, "Unlock Truck?")
        XCTAssertEqual(lines(sheet), ["Asked by: Claude Code in Astation, project truck-genie",
            "Why: “Run the audio test with FISH_AUDIO_API_KEY”", "Locked: By you at 21:40", "What changed: Nothing"])
        XCTAssertEqual(HostUnlockReview.label, "For how long?")
        XCTAssertEqual(sheet.choices.map(\.title), ["This session", "Until locked"])
        XCTAssertEqual(sheet.choices.map(\.detail), ["Only Claude Code in Astation, until it stops. Truck stays locked for everything else.",
            "Every agent on Truck, until you lock it."])
        XCTAssertEqual(sheet.choices.map(\.untilLocked), [false, true], "this session is picked first")
        XCTAssertEqual(sheet.session(untilLocked: false), claude)
        XCTAssertNil(sheet.session(untilLocked: true))
        XCTAssertEqual(sheet.text, "If you didn’t expect this, deny it.")
        XCTAssertFalse(sheet.offersRevoke)
    }

    func testARequestSaysOnlyWhatIsKnown() throws {
        let terminal = HostUnlockRequest(id: "u4", by: .person)
        let typed = HostLock(state: state(.locked, .command), request: terminal)
        XCTAssertEqual(lines(try review(typed, host: truck)), ["Asked by: Someone in a terminal on this host",
            "Locked: With atem cred lock at 21:40", "What changed: Nothing"], "it gave no reason")
        XCTAssertEqual(try review(typed, host: truck).choices, [])
        XCTAssertTrue(try review(typed, host: truck).offersRevoke)
        XCTAssertEqual(lines(try review(HostLock(request: terminal), host: mini)), ["Asked by: Someone in a terminal on this host",
            "What changed: Nothing"], "this Mac has no report from the host")
        var asked = forClaude
        asked.request = HostUnlockRequest(id: "u5", by: .session(codex))
        XCTAssertEqual(lines(try review(asked, host: truck)), ["Asked by: Codex in Atem", "What changed: Nothing"],
            "the host isn't locked for every session")
    }

    func testLockedSaysHowAndWhen() {
        func since(_ cause: HostLockState.Cause, _ date: Date = at(22, 21, 40)) -> String? {
            HostLockPage.since(state(.locked, cause, since: date), times: times)
        }
        XCTAssertEqual(since(.start), "When it restarted at 21:40")
        XCTAssertEqual(since(.start, at(21, 9, 5)), "When it restarted on Dec 21")
        XCTAssertEqual(since(.manager), "By you at 21:40")
        XCTAssertEqual(since(.command), "With atem cred lock at 21:40")
        XCTAssertEqual(since(.sessionEnd), "At 21:40")
        XCTAssertEqual(since(.sessionEnd, at(21, 9, 5)), "On Dec 21")
        XCTAssertNil(HostLockPage.since(nil, times: times))
    }

    func testTheHostsPageSaysWhenAndWhyItsLockLastChanged() {
        func change(_ state: HostLockState, by: String? = nil, copied: Bool = false) -> String? {
            var state = state
            state.by = by
            return HostLockPage.change(HostLock(state: state, copied: copied), times: times) { $0 == "dev-mac" ? "Truck" : $0 }
        }
        XCTAssertEqual(change(state(.locked, .manager), by: "dev-mac"), "Locked at 21:40 by you, on Truck")
        XCTAssertEqual(change(state(.locked, .manager), by: "dev-mac", copied: true),
            "Locked at 21:40 by Astation, because another machine says it is this host")
        XCTAssertEqual(change(state(.locked, .start, since: at(21, 9, 5))), "Locked on Dec 21, when it restarted")
        XCTAssertEqual(change(state(.locked, .command)), "Locked at 21:40 with atem cred lock")
        XCTAssertEqual(change(state(.locked, .sessionEnd)), "Locked at 21:40, when the agent it was unlocked for stopped")
        XCTAssertEqual(change(state(.unlocked, .grant), by: "dev-mac"), "Unlocked at 21:40, on Truck")
        XCTAssertEqual(change(state(.session, .grant, sessions: [claude]), by: "dev-mac"),
            "Unlocked for Claude Code in Astation at 21:40, on Truck")
        XCTAssertNil(HostLockPage.change(HostLock(), times: times) { $0 }, "it has reported nothing")
    }

    func testAnOfflineHostsPageKeepsTheLastChangeItReported() async {
        for (last, line) in [(byHand, "Locked at 21:40 by you"), (unlocked, "Unlocked at 21:40")] {
            let hosts = Hosts([truck.id: last])
            let locks = await read(hosts)
            func change(_ host: ProjectHost) -> String? { locks.change(host, times: times) { $0 } }
            XCTAssertEqual(change(truck), line)

            // It went offline, so no channel says what its lock is.
            hosts.locks[truck.id] = HostLock()
            await locks.read(truck.id)
            let gone = ProjectHost(id: truck.id, name: truck.name, label: truck.label, pairing: truck.pairing, status: .offline, hasKey: true)
            XCTAssertEqual(change(gone), line)
            XCTAssertNil(locks.badge(gone), "an offline host shows only Offline")
            XCTAssertEqual(locks.status(gone), "Offline")
            XCTAssertNil(locks.locks[truck.id]?.isLocked, "nothing says it is locked or unlocked")
            XCTAssertNil(locks.bar(gone))
            XCTAssertFalse(locks.isLocked(gone), "the menu has Lock Host…, which waits for the host")
            XCTAssertNil(change(truck), "once it is back, only what it reports then")
            XCTAssertNil(change(runner), "nothing came from it in this run")

            locks.forget()
            XCTAssertNil(change(gone), "another account is signed in")
        }
    }

    // MARK: - Lock Host…

    func testTheLockSheetSaysWhatStops() {
        XCTAssertEqual(HostLockPage.lockTitle(truck), "Lock Truck?")
        XCTAssertEqual(HostLockPage.lockText, "Its keys are cleared from memory. Agents there can’t use credentials, and memory doesn’t "
            + "sync, until you unlock it here, on a phone, or with atem cred unlock. Astation won’t unlock it by itself.")
        XCTAssertEqual(HostLockPage.lockNote(truck), "Agents signed in on the host itself keep running, and so do messages between hosts.")
        XCTAssertEqual(HostLockPage.lockNote(runner), "Agents signed in on the host itself keep running, and so do messages between hosts. "
            + "It’s offline now, so it locks when it’s back.")
        XCTAssertEqual(HostLockPage.lockButton, "Lock Host")
    }

    func testLockingByHandNeedsNoTouchID() async {
        let hosts = Hosts([truck.id: unlocked])
        let locks = await read(hosts)
        XCTAssertFalse(locks.isLocked(truck), "the menu has Lock Host…")
        await locks.lock(truck)
        XCTAssertEqual(hosts.sent, ["lock Truck-1a2b"])
        XCTAssertEqual(locks.message, "Truck locked")
        XCTAssertTrue(locks.isLocked(truck), "the menu has Unlock Host…")
        XCTAssertEqual(locks.badge(truck)?.word, "Locked")
        XCTAssertEqual(locks.status(truck), "Connected · Locked")
        XCTAssertEqual(locks.bar(truck)?.text, "You locked it, so it stays locked until you unlock it.")
        XCTAssertNil(locks.failure)
        XCTAssertFalse(locks.busy)
    }

    func testAnOfflineHostLocksWhenItIsBack() async {
        let hosts = Hosts([:])
        let locks = await read(hosts)
        XCTAssertFalse(locks.isLocked(runner))
        await locks.lock(runner)
        XCTAssertEqual(hosts.sent, ["lock CI-5e6f"])
        XCTAssertEqual(locks.message, "CI Runner locks when it’s back online")
        XCTAssertNil(locks.badge(runner), "it shows Locked once the host says so")
        XCTAssertNil(locks.bar(runner))
    }

    // MARK: - Unlocking

    func testUnlockingTheHostAsksForTouchID() async {
        let hosts = Hosts([truck.id: byHand])
        let locks = await read(hosts)
        await locks.unlock(truck)
        XCTAssertEqual(hosts.sent, ["unlock Truck-1a2b for every agent: unlock Truck"])
        XCTAssertEqual(locks.message, "Truck unlocked")
        XCTAssertEqual(locks.badge(truck)?.word, "Unlocked")
        XCTAssertNil(locks.bar(truck))
        XCTAssertFalse(locks.isLocked(truck))
    }

    func testApprovingForThisSessionKeepsTheHostLockedForTheRest() async throws {
        let hosts = Hosts([truck.id: agentAsks])
        let locks = await read(hosts)
        let sheet = try XCTUnwrap(locks.review(truck))
        await locks.unlock(truck, for: sheet.session(untilLocked: false))
        XCTAssertEqual(hosts.sent, ["unlock Truck-1a2b for ses-1: unlock Truck for Claude Code in Astation"])
        XCTAssertEqual(locks.message, "Truck unlocked for Claude Code in Astation")
        XCTAssertEqual(locks.bar(truck)?.title, "Truck is locked, except for Claude Code in Astation")
        XCTAssertEqual(locks.badge(truck)?.word, "Locked")
        XCTAssertNil(locks.review(truck))
    }

    func testApprovingUntilLockedUnlocksTheWholeHost() async throws {
        let hosts = Hosts([truck.id: agentAsks])
        let locks = await read(hosts)
        let sheet = try XCTUnwrap(locks.review(truck))
        await locks.unlock(truck, for: sheet.session(untilLocked: true))
        XCTAssertEqual(hosts.sent, ["unlock Truck-1a2b for every agent: unlock Truck"])
        XCTAssertEqual(locks.message, "Truck unlocked")
        XCTAssertNil(locks.bar(truck))
    }

    func testADeclinedTouchIDChangesNothing() async {
        let hosts = Hosts([mini.id: restarted])
        hosts.refusal = CancellationError()
        let locks = await read(hosts)
        await locks.unlock(mini)
        XCTAssertEqual(locks.bar(mini)?.actions, [.review], "the request is still open")
        XCTAssertNil(locks.message)
        XCTAssertNil(locks.failure, "the owner changed their mind; nothing went wrong")
        XCTAssertFalse(locks.busy)
    }

    func testAChangeThatDoesntGoSaysWhy() async {
        let hosts = Hosts([truck.id: unlocked])
        hosts.refusal = Unreachable()
        let locks = await read(hosts)
        await locks.lock(truck)
        XCTAssertEqual(locks.failure, "Truck can’t be reached.")
        XCTAssertNil(locks.message)
        XCTAssertFalse(locks.isLocked(truck))
        XCTAssertFalse(locks.busy)
    }

    // MARK: - Deny, and End Now

    func testDenyingNeedsNoTouchIDAndTheHostStaysLocked() async {
        let hosts = Hosts([mini.id: restarted])
        let locks = await read(hosts)
        await locks.deny(mini)
        XCTAssertEqual(hosts.sent, ["deny Mini-3c4d u1"])
        XCTAssertEqual(locks.message, "Denied. It stays locked")
        XCTAssertEqual(locks.bar(mini), HostLockBar(title: "Mac mini is locked",
            text: "You denied the request, so it stays locked until you unlock it.",
            hint: "Agents there can’t use credentials, and memory doesn’t sync.", actions: [.unlock]))
        XCTAssertNil(locks.review(mini))

        await locks.deny(mini)
        XCTAssertEqual(hosts.sent.count, 1, "nothing is open to deny")
    }

    func testADenialIsForgottenOnceTheHostAsksAgainOrIsUnlocked() async {
        let hosts = Hosts([mini.id: restarted, truck.id: agentAsks])
        let locks = await read(hosts)
        await locks.deny(mini)
        await locks.deny(truck)
        hosts.locks[mini.id]?.request = HostUnlockRequest(id: "u6", by: .person)
        await locks.read(mini.id)
        XCTAssertEqual(locks.bar(mini)?.title, "Unlock Mac mini?")
        hosts.locks[mini.id]?.request = nil
        await locks.read(mini.id)
        XCTAssertEqual(locks.bar(mini)?.text, "It stays locked until you unlock it.", "that request ended without the owner")

        XCTAssertEqual(locks.bar(truck)?.text, "You denied the request, so it stays locked until you unlock it.")
        await locks.unlock(truck)
        await locks.lock(truck)
        XCTAssertEqual(locks.bar(truck)?.text, "You locked it, so it stays locked until you unlock it.")
    }

    func testEndNowLocksTheHostForEveryAgent() async {
        let hosts = Hosts([truck.id: forClaude])
        let locks = await read(hosts)
        XCTAssertEqual(locks.bar(truck)?.actions, [.endNow, .unlock])
        await locks.endSessions(truck)
        XCTAssertEqual(hosts.sent, ["end Truck-1a2b"])
        XCTAssertEqual(locks.message, "Truck is locked for every agent")
        XCTAssertEqual(locks.bar(truck)?.title, "Truck is locked")
    }

    // MARK: - Unlock Automatically

    func testTurningAutomaticUnlockOff() async {
        let hosts = Hosts([truck.id: unlocked])
        let locks = await read(hosts)
        XCTAssertTrue(locks.automatic(truck), "on by default")
        XCTAssertTrue(locks.automatic(runner), "also for a host that has reported nothing")
        await locks.setAutomatic(truck, false)
        XCTAssertEqual(hosts.sent, ["automatic Truck-1a2b off: stop unlocking Truck by itself after a restart"],
            "shown only when the last statement's signer isn't a manager any more")
        XCTAssertEqual(locks.message, "Truck asks you after every restart")
        XCTAssertFalse(locks.automatic(truck))
    }

    func testTurningAutomaticUnlockOnAsksForTouchID() async {
        let hosts = Hosts([truck.id: HostLock(state: state(.unlocked, .grant),
            statement: HostLockStatement(counter: 4, locked: false, auto: false, time: at(22, 21, 0)))])
        let locks = await read(hosts)
        XCTAssertFalse(locks.automatic(truck))
        hosts.refusal = CancellationError()
        await locks.setAutomatic(truck, true)
        XCTAssertFalse(locks.automatic(truck), "not confirmed")
        XCTAssertNil(locks.message)
        hosts.refusal = nil
        await locks.setAutomatic(truck, true)
        XCTAssertEqual(hosts.sent.last, "automatic Truck-1a2b on: unlock Truck by itself after a restart")
        XCTAssertEqual(locks.message, "Astation unlocks Truck by itself after a restart")
        XCTAssertTrue(locks.automatic(truck))
        XCTAssertEqual(hosts.locks[truck.id]?.statement?.counter, 5)
    }

    // MARK: - Reading

    func testALockThatCantBeReadStaysAsItWas() async {
        let hosts = Hosts([truck.id: byHand])
        let locks = await read(hosts)
        hosts.unread = Unreachable()
        hosts.locks[truck.id] = unlocked
        await locks.read(truck.id)
        XCTAssertEqual(locks.badge(truck)?.word, "Locked")
        XCTAssertNil(locks.failure)
        hosts.unread = nil
        await locks.read(truck.id)
        XCTAssertEqual(locks.badge(truck)?.word, "Unlocked")
    }

    func testARequestAnsweredElsewhereClosesItsSheet() async {
        let hosts = Hosts([mini.id: restarted, truck.id: unlocked])
        let locks = await read(hosts)
        locks.sheet = .request(mini)
        await locks.read(truck.id)
        XCTAssertEqual(locks.sheet, .request(mini), "another host's read")
        hosts.locks[mini.id] = unlocked
        await locks.read(mini.id)
        XCTAssertNil(locks.sheet)
        locks.sheet = .lock(truck)
        await locks.read(truck.id)
        XCTAssertEqual(locks.sheet, .lock(truck))
        XCTAssertNotEqual(HostLockSheet.lock(truck).id, HostLockSheet.request(truck).id)
    }
}

import XCTest
@testable import Menubar

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// A time on Dec 24, 2026.
private func at(_ hour: Int, _ minute: Int) -> Date {
    utc.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: hour, minute: minute))!
}

@MainActor
final class SessionAccessTests: XCTestCase {
    private let truck = ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = ProjectHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: true)
    private var hosts: [ProjectHost] { [truck, genie] }

    private var projects: [AccountProject] {
        [AccountProject(id: "p1", name: "truck-genie", address: "truck-genie", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
            repos: ["github.com/agora-build/astation"])]
    }

    /// A 24-hour clock in UTC.
    private let clock = Date.FormatStyle(locale: Locale(identifier: "en_US@hours=h23"), calendar: utc, timeZone: utc.timeZone)

    private var token: SessionAccess {
        SessionAccess(id: "s1", name: "NPM_TOKEN", host: "Genie-3c4d", agent: "Claude Code", project: "p1", since: at(21, 40))
    }
    private var router: SessionAccess {
        SessionAccess(id: "s2", name: "OpenRouter", host: "Truck-1a2b", agent: "Codex", project: "p1", since: at(21, 52))
    }

    private func request(_ id: String, _ ref: String) -> AgentRequest {
        AgentRequest(id: id, kind: .credential, ref: ref, why: "Publish the test package", host: "Genie-3c4d", session: "ses-1",
            agent: "Claude Code", project: "p1", createdAt: at(21, 30))
    }

    private func detail(_ access: SessionAccess) -> String { access.detail(projects: projects, hosts: hosts, style: clock) }

    private struct Unreachable: LocalizedError {
        var errorDescription: String? { "Genie can’t be reached." }
    }

    /// The hosts behind the seams, with what they were sent. A removal that goes shows in the next read.
    private final class Hosts {
        var list: [SessionAccess]
        var unread: Error?
        var refusal: Error?
        var answer: Result<AgentRequest.Outcome, Error> = .success(.recorded)
        var reads = 0
        var removed: [String] = []

        init(_ list: [SessionAccess]) {
            self.list = list
        }

        var store: SessionAccessStore {
            SessionAccessStore(read: {
                self.reads += 1
                if let unread = self.unread { throw unread }
                return self.list
            }, remove: { access in
                self.removed.append(access.id)
                if let refusal = self.refusal { throw refusal }
                self.list.removeAll { $0.id == access.id }
            })
        }

        /// An approval for this session gives the asking agent its row, at 21:40.
        var requests: AgentRequestStore {
            AgentRequestStore(read: { [] }, answer: { request, answer, _ in
                let outcome = try self.answer.get()
                if answer == .session, outcome == .recorded {
                    self.list.append(SessionAccess(id: request.id, name: request.ref, host: request.host, agent: request.agent,
                        project: request.project, since: at(21, 40)))
                }
                return outcome
            }, reply: { _, _ in })
        }
    }

    private func read(_ hosts: Hosts) async -> SessionAccesses {
        let sessions = SessionAccesses(store: hosts.store)
        await sessions.read()
        return sessions
    }

    /// Reads that answer only when the test lets them go, in any order.
    @MainActor
    private final class Held {
        private var waiting: [CheckedContinuation<[SessionAccess], Never>] = []
        var count: Int { waiting.count }

        func read() async -> [SessionAccess] {
            await withCheckedContinuation { waiting.append($0) }
        }

        func answer(_ index: Int, _ list: [SessionAccess]) {
            waiting[index].resume(returning: list)
        }

        /// Returns once `count` reads wait on the hosts.
        func wait(for count: Int) async {
            while self.count < count { await Task.yield() }
        }
    }

    // MARK: - The rows

    func testARowSaysWhatWhoWhereAndSinceWhen() {
        XCTAssertEqual(SessionAccess.title, "For one session")
        XCTAssertEqual(SessionAccess.note, "Ends when the agent stops")
        XCTAssertEqual(token.who(hosts: hosts), "Claude Code on Genie")
        XCTAssertEqual(detail(token), "Claude Code on Genie · truck-genie · since 21:40")
        XCTAssertEqual(detail(router), "Codex on Truck · truck-genie · since 21:52", "a connection's reads the same")

        var other = token
        other.project = nil
        XCTAssertEqual(detail(other), "Claude Code on Genie · since 21:40")
        other.project = "p9"
        XCTAssertEqual(detail(other), "Claude Code on Genie · since 21:40", "a project this Mac doesn't have")
        XCTAssertEqual(detail(SessionAccess(id: "s3", name: "NPM_TOKEN", host: "Gone-7a8b", agent: "Claude Code", since: at(10, 5))),
            "Claude Code on Gone-7a8b · since 10:05")
    }

    func testTheListHasWhatAgentsHaveForTheirSession() async {
        let sessions = await read(Hosts([token, router]))
        XCTAssertEqual(sessions.list.map(\.id), ["s1", "s2"], "oldest first")
        let none = await read(Hosts([]))
        XCTAssertTrue(none.list.isEmpty, "with none, the section isn't shown")
    }

    func testAListThatCantBeReadStaysAsItWas() async {
        let hosts = Hosts([token, router])
        let sessions = await read(hosts)
        hosts.unread = Unreachable()
        await sessions.read()
        XCTAssertEqual(sessions.list.map(\.id), ["s1", "s2"])
        XCTAssertNil(sessions.failure)
        hosts.unread = nil
        hosts.list = [router]
        await sessions.read()
        XCTAssertEqual(sessions.list.map(\.id), ["s2"], "Claude Code on Genie stopped")
    }

    func testAnOlderReadNeverReplacesANewerOne() async {
        let held = Held()
        let sessions = SessionAccesses(store: SessionAccessStore(read: { await held.read() }, remove: { _ in }))
        let older = Task { await sessions.read() }
        await held.wait(for: 1)
        let newer = Task { await sessions.read() }
        await held.wait(for: 2)
        held.answer(1, [router])
        await newer.value
        XCTAssertEqual(sessions.list.map(\.id), ["s2"])
        held.answer(0, [token, router])
        await older.value
        XCTAssertEqual(sessions.list.map(\.id), ["s2"], "the read that began first answered last, and changes nothing")
    }

    // MARK: - Remove

    func testRemoveEndsItAtOnce() async {
        let hosts = Hosts([token, router])
        let sessions = await read(hosts)
        await sessions.remove(token, hosts: self.hosts)
        XCTAssertEqual(hosts.removed, ["s1"], "nothing to confirm, and no Touch ID")
        XCTAssertEqual(sessions.list.map(\.id), ["s2"])
        XCTAssertEqual(sessions.message, "Claude Code on Genie can’t use NPM_TOKEN any more")
        XCTAssertNil(sessions.failure)
        XCTAssertFalse(sessions.busy)

        await sessions.remove(router, hosts: self.hosts)
        XCTAssertEqual(sessions.message, "Codex on Truck can’t use OpenRouter any more")
        XCTAssertTrue(sessions.list.isEmpty)
    }

    func testARemovalThatDoesntGoLeavesTheRowAndSaysWhy() async {
        let hosts = Hosts([token, router])
        let sessions = await read(hosts)
        hosts.refusal = Unreachable()
        await sessions.remove(token, hosts: self.hosts)
        XCTAssertEqual(sessions.list.map(\.id), ["s1", "s2"])
        XCTAssertEqual(sessions.failure, "Genie can’t be reached.")
        XCTAssertNil(sessions.message)
        XCTAssertFalse(sessions.busy)
    }

    func testARemovedRowGoesThoughTheListCantBeReadAgain() async {
        let hosts = Hosts([token, router])
        let sessions = await read(hosts)
        hosts.unread = Unreachable()
        await sessions.remove(token, hosts: self.hosts)
        XCTAssertEqual(sessions.list.map(\.id), ["s2"])
        XCTAssertNil(sessions.failure)
    }

    func testAReadBegunBeforeARemovalNeverBringsTheRowBack() async {
        let held = Held()
        let sessions = SessionAccesses(store: SessionAccessStore(read: { await held.read() }, remove: { _ in }))
        let first = Task { await sessions.read() }
        await held.wait(for: 1)
        held.answer(0, [token])
        await first.value

        // A read is on its way while the owner removes one; what it brings was true before the removal.
        let during = Task { await sessions.read() }
        await held.wait(for: 2)
        let removal = Task { await sessions.remove(self.token, hosts: self.hosts) }
        await held.wait(for: 3)
        held.answer(1, [token, router])
        await during.value
        XCTAssertTrue(sessions.list.isEmpty, "the removed row stays away, and the rest waits for the read after the removal")
        held.answer(2, [router])
        await removal.value
        XCTAssertEqual(sessions.list.map(\.id), ["s2"], "what was approved meanwhile is listed")
    }

    // MARK: - This session

    func testAnApprovalForThisSessionIsListedOnceItWent() async {
        let hosts = Hosts([router])
        let sessions = await read(hosts)
        let requests = AgentRequests(store: hosts.requests, sessions: sessions)
        await requests.answer(request("q1", "NPM_TOKEN"), .session, reason: "let Claude Code on Genie use NPM_TOKEN until it stops")
        XCTAssertEqual(sessions.list.map(\.id), ["s2", "q1"])
        XCTAssertEqual(sessions.list.last.map(detail), "Claude Code on Genie · truck-genie · since 21:40")
        XCTAssertEqual(sessions.list.last?.name, "NPM_TOKEN")
    }

    func testOnlyAnApprovalForThisSessionThatWentReadsTheList() async {
        let hosts = Hosts([])
        let sessions = await read(hosts)
        let requests = AgentRequests(store: hosts.requests, sessions: sessions)
        await requests.answer(request("q1", "NPM_TOKEN"), .project, reason: "let agents use NPM_TOKEN in truck-genie")
        await requests.answer(request("q2", "NPM_TOKEN"), .denied, reason: nil)
        hosts.answer = .success(.ended)
        await requests.answer(request("q3", "NPM_TOKEN"), .session, reason: "let Claude Code on Genie use NPM_TOKEN until it stops")
        hosts.answer = .failure(CancellationError())
        await requests.answer(request("q4", "NPM_TOKEN"), .session, reason: "let Claude Code on Genie use NPM_TOKEN until it stops")
        hosts.answer = .failure(Unreachable())
        await requests.answer(request("q5", "NPM_TOKEN"), .session, reason: "let Claude Code on Genie use NPM_TOKEN until it stops")
        XCTAssertEqual(hosts.reads, 1, "another scope, a denial, a request that had ended, a declined Touch ID and a failure")
        XCTAssertTrue(sessions.list.isEmpty)

        hosts.answer = .success(.recorded)
        await requests.answer(request("q6", "NPM_TOKEN"), .session, reason: "let Claude Code on Genie use NPM_TOKEN until it stops")
        XCTAssertEqual(hosts.reads, 2)
        XCTAssertEqual(sessions.list.map(\.id), ["q6"])
    }
}

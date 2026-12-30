import XCTest
@testable import Menubar

@MainActor
final class AgentRequestsTests: XCTestCase {
    private let truck = GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = GroupHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: true)
    private let linux = GroupHost(id: "Linux-5e6f", name: "Build Linux", label: "Build Linux (Linux-5e6f)",
        pairing: "Paired on Xiaomi", status: .disconnected, hasKey: true)
    private var hosts: [GroupHost] { [truck, genie, linux] }
    private let astation = "github.com/agora-build/astation"

    private var truckGenie: AccountGroup {
        AccountGroup(id: "p1", name: "truck-genie", address: "truck-genie", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
            repos: [astation])
    }
    private var app: AccountGroup {
        AccountGroup(id: "p2", name: "Astation app", address: "Astation-app", hosts: ["Truck-1a2b", "Linux-5e6f"], messaging: false,
            repos: [astation])
    }
    private var groups: [AccountGroup] { [truckGenie, app] }

    private let made = Date(timeIntervalSince1970: 1_793_264_007)

    private func request(_ id: String, _ kind: AgentRequest.Kind, _ ref: String = "", why: String = "Publish the test package",
        host: String = "Genie-3c4d", session: String? = "ses-1", agent: String? = "Claude Code", group: String? = "p1",
        repo: String? = "github.com/agora-build/astation") -> AgentRequest {
        AgentRequest(id: id, kind: kind, ref: ref, why: why, host: host, session: session, agent: agent, group: group,
            repo: repo, createdAt: made, expiresAt: kind == .need ? nil : made.addingTimeInterval(86_400))
    }

    private var token: AgentRequest { request("q1", .credential, "NPM_TOKEN") }
    private var router: AgentRequest { request("q2", .connection, "OpenRouter", why: "Compare answers from two models", agent: "Codex") }
    private var docker: AgentRequest {
        request("q3", .need, why: "I need a Docker Hub token that can push images, to publish the relay image.", host: "Truck-1a2b")
    }

    private func review(_ request: AgentRequest, groups: [AccountGroup]? = nil) -> AgentRequestReview {
        AgentRequestReview(request, groups: groups ?? self.groups, hosts: hosts)
    }

    private struct Unreachable: LocalizedError {
        var errorDescription: String? { "Genie can’t be reached." }
    }

    /// The hosts behind the seam, with what they were sent.
    private final class Hosts {
        var open: [AgentRequest]
        var answer: Result<AgentRequest.Outcome, Error> = .success(.recorded)
        var failing: Error?
        var answers: [String] = []
        var replies: [String] = []

        init(_ open: [AgentRequest]) {
            self.open = open
        }

        var store: AgentRequestStore {
            AgentRequestStore(read: {
                if let failing = self.failing { throw failing }
                return self.open
            }, answer: { request, answer, reason in
                self.answers.append("\(request.id) \(answer.rawValue): \(reason ?? "no Touch ID")")
                return try self.answer.get()
            }, reply: { request, text in
                if let failing = self.failing { throw failing }
                self.replies.append("\(request.id): \(text)")
            })
        }
    }

    /// Read an hour after the requests were made.
    private func read(_ hosts: Hosts) async -> AgentRequests {
        let now = made.addingTimeInterval(3_600)
        let requests = AgentRequests(store: hosts.store, now: { now })
        await requests.read()
        return requests
    }

    /// Reads that answer only when the test lets them go, in any order.
    @MainActor
    private final class Held {
        private var waiting: [CheckedContinuation<[AgentRequest], Never>] = []
        var count: Int { waiting.count }

        func read() async -> [AgentRequest] {
            await withCheckedContinuation { waiting.append($0) }
        }

        func answer(_ index: Int, _ requests: [AgentRequest]) {
            waiting[index].resume(returning: requests)
        }

        /// Starts a read and returns once it waits on the hosts.
        func begin(_ requests: AgentRequests) async -> Task<Void, Never> {
            let before = count
            let task = Task { await requests.read() }
            while count == before { await Task.yield() }
            return task
        }
    }

    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    // MARK: - The rows

    func testARowSaysWhoAsksAndForWhat() {
        XCTAssertEqual(token.title(hosts: hosts), "Claude Code on Genie asks for NPM_TOKEN")
        XCTAssertEqual(router.title(hosts: hosts), "Codex on Genie asks for OpenRouter")
        XCTAssertEqual(docker.title(hosts: hosts), "Claude Code on Truck needs something")
        XCTAssertEqual(token.quote, "“Publish the test package”")
        XCTAssertEqual(request("q4", .credential, "NPM_TOKEN", session: nil, agent: nil).title(hosts: hosts), "Genie asks for NPM_TOKEN",
            "from a terminal, the host alone")
        XCTAssertEqual(request("q5", .credential, "NPM_TOKEN", host: "Gone-7a8b").who(hosts: hosts), "Claude Code on Gone-7a8b")
    }

    func testConnectionsHasTheRequestsForAConnectionAndCredentialsTheRest() async {
        let requests = await read(Hosts([token, router, docker]))
        XCTAssertEqual(requests.on(.connections).map(\.id), ["q2"])
        XCTAssertEqual(requests.on(.credentials).map(\.id), ["q1", "q3"], "a named value, and something new")
        XCTAssertEqual(requests.count(on: .connections), 1)
        XCTAssertEqual(requests.count(on: .credentials), 2)
        let none = await read(Hosts([]))
        XCTAssertEqual(none.count(on: .connections), 0)
        XCTAssertEqual(none.count(on: .credentials), 0)
    }

    func testTheMenuBarsApprovalsCountEveryRequestAndOpenThePageThatAnswersIt() async {
        let requests = await read(Hosts([token, router, docker]))
        let notifications = ApprovalNotifications(defaults: UserDefaults(suiteName: "requests-\(UUID().uuidString)")!, platform: nil,
            register: { _ in }, unregister: { _ in }, open: { _ in })
        XCTAssertEqual(notifications.pendingCount, 0)
        var changes = 0
        let watch = notifications.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        notifications.agentRequests = requests
        XCTAssertEqual(notifications.pendingCount, 3)
        XCTAssertEqual(requests.waiting.map(\.id), ["q1", "q2", "q3"])
        XCTAssertEqual(requests.waiting.map(AgentRequests.page), [.credentials, .connections, .credentials])
        await requests.answer(token, .denied, reason: nil)
        XCTAssertEqual(notifications.pendingCount, 2)
        XCTAssertGreaterThan(changes, 0, "the window shows the list as it is now")
    }

    func testAListThatCantBeReadStaysAsItWas() async {
        let hosts = Hosts([token, router])
        let requests = await read(hosts)
        hosts.failing = Unreachable()
        await requests.read()
        XCTAssertEqual(requests.open.map(\.id), ["q1", "q2"])
        XCTAssertNil(requests.failure)
        hosts.failing = nil
        hosts.open = [router]
        await requests.read()
        XCTAssertEqual(requests.open.map(\.id), ["q2"])
    }

    func testAnOlderReadNeverReplacesANewerOne() async {
        let held = Held()
        let requests = AgentRequests(store: AgentRequestStore(read: { await held.read() }, answer: { _, _, _ in .recorded },
            reply: { _, _ in }))
        let older = await held.begin(requests), newer = await held.begin(requests)
        held.answer(1, [router])
        await newer.value
        XCTAssertEqual(requests.open.map(\.id), ["q2"])
        held.answer(0, [token, router])
        await older.value
        XCTAssertEqual(requests.open.map(\.id), ["q2"], "the read that began first answered last, and changes nothing")
    }

    func testAnAnsweredRequestNeverComesBackFromARead() async {
        let held = Held()
        var outcome = AgentRequest.Outcome.recorded
        let requests = AgentRequests(store: AgentRequestStore(read: { await held.read() }, answer: { _, _, _ in outcome },
            reply: { _, _ in }))
        let first = await held.begin(requests)
        held.answer(0, [token, router, docker])
        await first.value

        // A read is on its way while the owner answers; what it brings was true before the answer.
        let during = await held.begin(requests)
        await requests.answer(token, .denied, reason: nil)
        outcome = .ended
        await requests.answer(router, .global, reason: "let agents use OpenRouter in Global")
        XCTAssertEqual(requests.open.map(\.id), ["q3"])
        held.answer(1, [token, router, docker])
        await during.value
        XCTAssertEqual(requests.open.map(\.id), ["q3"], "neither the answered one nor the ended one is offered again")

        // A host that hasn't caught up yet lists it once more.
        let later = await held.begin(requests)
        held.answer(2, [token, docker])
        await later.value
        XCTAssertEqual(requests.open.map(\.id), ["q3"])
    }

    func testARequestPastItsEndIsNotOffered() async {
        let clock = Clock(made.addingTimeInterval(3_600))
        let requests = AgentRequests(store: Hosts([token, router, docker]).store, now: { clock.now })
        await requests.read()
        XCTAssertEqual(requests.on(.credentials).map(\.id), ["q1", "q3"])
        XCTAssertEqual(requests.count(on: .connections), 1)

        clock.now = made.addingTimeInterval(86_400)
        XCTAssertEqual(requests.on(.credentials).map(\.id), ["q3"], "a day after it was made the request has ended; a message has no end")
        XCTAssertEqual(requests.on(.connections), [])
        XCTAssertEqual(requests.count(on: .credentials), 1)
        XCTAssertEqual(requests.count(on: .connections), 0)
        XCTAssertTrue(token.isOpen(at: made.addingTimeInterval(86_399)))
        XCTAssertFalse(token.isOpen(at: made.addingTimeInterval(86_400)))
        XCTAssertTrue(docker.isOpen(at: .distantFuture))
    }

    // MARK: - Review…

    func testTheSheetSaysWhoAsksWhereAndWhy() {
        let sheet = review(token)
        XCTAssertEqual(sheet.title, "Let agents use NPM_TOKEN?")
        XCTAssertEqual(sheet.who, "Claude Code on Genie")
        XCTAssertEqual(sheet.text, "Claude Code on Genie asks for it while working in truck-genie. In its words: “Publish the test package”")
        XCTAssertEqual(sheet.hint, "With access, an agent can also read the value. With any other choice than this session, every agent "
            + "there can use it until you remove it.")
        XCTAssertEqual(AgentRequestReview.label, "Choose the scope")
        XCTAssertEqual(review(request("q4", .credential, "NPM_TOKEN", group: nil)).text,
            "Claude Code on Genie asks for it. In its words: “Publish the test package”")
    }

    func testEveryScopeIsOfferedWithThisSessionPickedFirst() {
        let sheet = review(token)
        XCTAssertEqual(sheet.choices.map(\.answer), [.session, .repo, .group, .host, .global])
        XCTAssertEqual(sheet.choices.map(\.title), ["This session", "This Git repo: agora-build/astation", "This group: truck-genie",
            "This host: Genie", "Every host"])
        XCTAssertEqual(sheet.choices.map(\.detail), ["Only Claude Code on Genie, until it stops", "Truck, Genie and Build Linux",
            "Truck and Genie", "Only Genie", "Every paired host"])
        XCTAssertEqual(sheet.initial, .session)
        XCTAssertEqual(sheet.choices.map(\.answer.rawValue), ["session", "repo", "group", "host", "global"], "as Atem writes them")
    }

    func testAChoiceIsOfferedOnlyWhenTheRequestCarriesWhatItNeeds() {
        func answers(_ request: AgentRequest, groups: [AccountGroup]? = nil) -> [AgentRequest.Answer] {
            review(request, groups: groups).choices.map(\.answer)
        }
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", repo: nil)), [.session, .group, .host, .global])
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", group: nil)), [.session, .repo, .host, .global])
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", group: "p9")), [.session, .repo, .host, .global],
            "a group this Mac doesn't have")
        XCTAssertEqual(answers(token, groups: []), [.session, .host, .global], "no group holds the repo, so no host would get it")
        let terminal = request("q", .credential, "NPM_TOKEN", session: nil, agent: nil, group: nil, repo: nil)
        XCTAssertEqual(answers(terminal), [.host, .global])
        XCTAssertNil(review(terminal).initial, "with no session, nothing is picked for the owner")
    }

    func testThisGitRepoIsOfferedOnlyWhenAGroupHoldsTheRepoAndTheAskingHost() {
        func offered(_ request: AgentRequest, groups: [AccountGroup]? = nil) -> Bool {
            review(request, groups: groups).choices.contains { $0.answer == .repo }
        }
        XCTAssertTrue(offered(token), "truck-genie holds the repo and Genie")
        XCTAssertTrue(offered(request("q", .credential, "NPM_TOKEN", host: "Linux-5e6f", group: nil)), "Astation app does")
        XCTAssertFalse(offered(token, groups: [app]), "Astation app holds the repo, but Genie isn't in it")
        XCTAssertFalse(offered(request("q", .credential, "NPM_TOKEN", repo: "github.com/agora-build/vox")), "no group holds that repo")
        XCTAssertFalse(offered(request("q", .connection, "OpenRouter", repo: "local:scratch")), "a folder with no remote")
        XCTAssertFalse(offered(router, groups: [app]), "the same for a connection")
    }

    func testAConnectionNeverGivesItsKey() {
        let sheet = review(router)
        XCTAssertEqual(sheet.title, "Let agents use OpenRouter?")
        XCTAssertEqual(sheet.text, "Codex on Genie asks for it while working in truck-genie. In its words: “Compare answers from two models”")
        XCTAssertEqual(sheet.hint, "Agents never see its key. With any other choice than this session, every agent there can use it "
            + "until you remove it.")
        XCTAssertEqual(sheet.choices.map(\.detail), ["Only Codex on Genie, until it stops", "Truck, Genie and Build Linux",
            "Truck and Genie", "Only Genie", "Every paired host"], "the repo's row names the hosts that get it")
        let access = ConnectionAccess(AccountConnection.Item(id: "a1", name: "OpenRouter"),
            of: AccountConnection(id: "c", source: "OpenRouter", service: "OpenRouter", items: []), groups: groups, hosts: hosts)
        XCTAssertEqual(access.parts.last?.rows.map(\.detail), ["Truck, Genie and Build Linux"], "as Change Access says it")
    }

    func testAnMCPServerIsAskedForByItsName() {
        let github = request("q", .connection, "MCP:GitHub", why: "Read the issues")
        XCTAssertEqual(github.title(hosts: hosts), "Claude Code on Genie asks for MCP server GitHub")
        let sheet = review(github)
        XCTAssertEqual(sheet.title, "Let agents use MCP server GitHub?")
        XCTAssertEqual(sheet.choices.first?.reason, "let agents use MCP server GitHub in agora-build/astation")
        XCTAssertNil(sheet.initial, "a running session never gets it")
        XCTAssertEqual(sheet.hint, "Agents never see its key. Every agent you start there afterwards gets it, until you remove it.")
    }

    func testEachChoiceSaysWhatTouchIDConfirms() {
        XCTAssertEqual(review(token).choices.map(\.reason), ["let Claude Code on Genie use NPM_TOKEN until it stops",
            "let agents use NPM_TOKEN in agora-build/astation", "let agents use NPM_TOKEN in truck-genie",
            "let agents use NPM_TOKEN in Genie", "let agents use NPM_TOKEN in Global"])
        XCTAssertEqual(review(router).choices.map(\.reason).prefix(2), ["let Codex on Genie use OpenRouter until it stops",
            "let agents use OpenRouter in agora-build/astation"])
    }

    func testAnApprovalWritesWhereTheAnswerSays() {
        XCTAssertEqual(AgentRequest.Answer.allCases.map(token.place), [.host("Genie-3c4d"), .repo(astation), .group("p1"),
            .host("Genie-3c4d"), .global, nil], "this session's row is in the asking host's scope; a denial writes nothing")
        let terminal = request("q", .credential, "NPM_TOKEN", session: nil, agent: nil, group: nil, repo: nil)
        XCTAssertEqual(AgentRequest.Answer.allCases.map(terminal.place), [nil, nil, nil, .host("Genie-3c4d"), .global, nil])
    }

    // MARK: - Answering

    func testApprovingHandsTheAnswerWithItsReasonAndTheRowGoes() async throws {
        let hosts = Hosts([token, router, docker])
        let requests = await read(hosts)
        let group = try XCTUnwrap(review(token).choices.first { $0.answer == .group })
        await requests.answer(token, group.answer, reason: group.reason)
        let session = try XCTUnwrap(review(router).choices.first)
        await requests.answer(router, session.answer, reason: session.reason)
        XCTAssertEqual(hosts.answers, ["q1 group: let agents use NPM_TOKEN in truck-genie",
            "q2 session: let Codex on Genie use OpenRouter until it stops"])
        XCTAssertEqual(requests.open.map(\.id), ["q3"])
        XCTAssertNil(requests.failure)
        XCTAssertFalse(requests.busy)
    }

    func testDenyingNeedsNoTouchID() async {
        let hosts = Hosts([token, router])
        let requests = await read(hosts)
        await requests.answer(token, .denied, reason: nil)
        XCTAssertEqual(hosts.answers, ["q1 denied: no Touch ID"])
        XCTAssertEqual(requests.open.map(\.id), ["q2"])
    }

    func testADeclinedTouchIDLeavesTheRequestOpen() async {
        let hosts = Hosts([token, router])
        hosts.answer = .failure(CancellationError())
        let requests = await read(hosts)
        await requests.answer(token, .global, reason: "let agents use NPM_TOKEN in Global")
        XCTAssertEqual(requests.open.map(\.id), ["q1", "q2"])
        XCTAssertNil(requests.failure, "the owner changed their mind; nothing went wrong")
        XCTAssertFalse(requests.busy)
    }

    func testARequestThatAlreadyEndedLeavesTheList() async {
        let hosts = Hosts([token, router])
        hosts.answer = .success(.ended)
        let requests = await read(hosts)
        await requests.answer(token, .host, reason: "let agents use NPM_TOKEN in Genie")
        XCTAssertEqual(requests.open.map(\.id), ["q2"], "its session stopped, or another manager answered first")
        XCTAssertNil(requests.failure)
        XCTAssertEqual(requests.notice, "That request had already ended: another device answered it first, or its agent stopped.")

        let recorded = await read(Hosts([token]))
        await recorded.answer(token, .denied, reason: nil)
        XCTAssertNil(recorded.notice, "an answer that went says nothing")
    }

    func testAnAnswerThatDoesntGoStaysOpenAndSaysWhy() async {
        let hosts = Hosts([token])
        hosts.answer = .failure(Unreachable())
        let requests = await read(hosts)
        await requests.answer(token, .denied, reason: nil)
        XCTAssertEqual(requests.open.map(\.id), ["q1"])
        XCTAssertEqual(requests.failure, "Genie can’t be reached.")
    }

    // MARK: - Something new

    func testAReplyGoesToTheAgentThatNeedsSomething() async {
        XCTAssertEqual(AgentReply.title(docker, hosts: hosts), "Reply to Claude Code on Truck")
        XCTAssertEqual(AgentReply.placeholder, "e.g. Use the GitHub registry instead")
        XCTAssertEqual(AgentReply.hint, "It goes to that agent’s chat. Never put a password or key here. Use Add Credential… instead.")
        let hosts = Hosts([token, docker])
        let requests = await read(hosts)
        await requests.reply(docker, "Use the GitHub registry instead")
        XCTAssertEqual(hosts.replies, ["q3: Use the GitHub registry instead"])
        XCTAssertEqual(requests.open.map(\.id), ["q1"])

        hosts.open = [docker]
        hosts.failing = Unreachable()
        let unsent = AgentRequests(store: AgentRequestStore(read: { [self.docker] }, answer: hosts.store.answer, reply: hosts.store.reply))
        await unsent.read()
        await unsent.reply(docker, "Use the GitHub registry instead")
        XCTAssertEqual(unsent.open.map(\.id), ["q3"], "a reply that didn't go leaves the row")
        XCTAssertEqual(unsent.failure, "Genie can’t be reached.")
    }

    func testAReplyNeedsAMessage() {
        XCTAssertNil(AgentReply.text(""))
        XCTAssertNil(AgentReply.text("  \n "))
        XCTAssertEqual(AgentReply.text("  Use the GitHub registry\n"), "Use the GitHub registry")
        XCTAssertEqual(AgentReply.empty, "Write a message first.")
    }

    func testAddingTheCredentialTellsTheAgentWhereItIs() {
        func added(_ scope: ConnectionPlace) -> String {
            AgentReply.added(ScopedItem(kind: .credential, name: "DOCKER_HUB_TOKEN", scope: scope), groups: groups, hosts: hosts)
        }
        XCTAssertEqual(added(.group("p1")), "DOCKER_HUB_TOKEN was added for the group truck-genie")
        XCTAssertEqual(added(.repo(astation)), "DOCKER_HUB_TOKEN was added for the Git repo agora-build/astation")
        XCTAssertEqual(added(.host("Truck-1a2b")), "DOCKER_HUB_TOKEN was added for the host Truck")
        XCTAssertEqual(added(.global), "DOCKER_HUB_TOKEN was added for every host")
    }
}

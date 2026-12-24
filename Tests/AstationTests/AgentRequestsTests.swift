import XCTest
@testable import Menubar

@MainActor
final class AgentRequestsTests: XCTestCase {
    private let truck = ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = ProjectHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: true)
    private let linux = ProjectHost(id: "Linux-5e6f", name: "Build Linux", label: "Build Linux (Linux-5e6f)",
        pairing: "Paired on Xiaomi", status: .disconnected, hasKey: true)
    private var hosts: [ProjectHost] { [truck, genie, linux] }
    private let astation = "github.com/agora-build/astation"

    private var truckGenie: AccountProject {
        AccountProject(id: "p1", name: "truck-genie", address: "truck-genie", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
            repos: [astation])
    }
    private var app: AccountProject {
        AccountProject(id: "p2", name: "Astation app", address: "Astation-app", hosts: ["Truck-1a2b", "Linux-5e6f"], messaging: false,
            repos: [astation])
    }
    private var projects: [AccountProject] { [truckGenie, app] }

    private func request(_ id: String, _ kind: AgentRequest.Kind, _ ref: String = "", why: String = "Publish the test package",
        host: String = "Genie-3c4d", session: String? = "ses-1", agent: String? = "Claude Code", project: String? = "p1",
        repo: String? = "github.com/agora-build/astation") -> AgentRequest {
        let made = Date(timeIntervalSince1970: 1_793_264_007)
        return AgentRequest(id: id, kind: kind, ref: ref, why: why, host: host, session: session, agent: agent, project: project,
            repo: repo, createdAt: made, expiresAt: kind == .need ? nil : made.addingTimeInterval(86_400))
    }

    private var token: AgentRequest { request("q1", .credential, "NPM_TOKEN") }
    private var router: AgentRequest { request("q2", .connection, "OpenRouter", why: "Compare answers from two models", agent: "Codex") }
    private var docker: AgentRequest {
        request("q3", .need, why: "I need a Docker Hub token that can push images, to publish the relay image.", host: "Truck-1a2b")
    }

    private func review(_ request: AgentRequest, projects: [AccountProject]? = nil) -> AgentRequestReview {
        AgentRequestReview(request, projects: projects ?? self.projects, hosts: hosts)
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

    private func read(_ hosts: Hosts) async -> AgentRequests {
        let requests = AgentRequests(store: hosts.store)
        await requests.read()
        return requests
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

    // MARK: - Review…

    func testTheSheetSaysWhoAsksWhereAndWhy() {
        let sheet = review(token)
        XCTAssertEqual(sheet.title, "Let agents use NPM_TOKEN?")
        XCTAssertEqual(sheet.who, "Claude Code on Genie")
        XCTAssertEqual(sheet.text, "Claude Code on Genie asks for it while working in truck-genie. In its words: “Publish the test package”")
        XCTAssertEqual(sheet.hint, "With access, an agent can also read the value. With any other choice than this session, every agent "
            + "there can use it until you remove it.")
        XCTAssertEqual(AgentRequestReview.label, "Choose the scope")
        XCTAssertEqual(review(request("q4", .credential, "NPM_TOKEN", project: nil)).text,
            "Claude Code on Genie asks for it. In its words: “Publish the test package”")
    }

    func testEveryScopeIsOfferedWithThisSessionPickedFirst() {
        let sheet = review(token)
        XCTAssertEqual(sheet.choices.map(\.answer), [.session, .repo, .project, .host, .global])
        XCTAssertEqual(sheet.choices.map(\.title), ["This session", "This Git repo: agora-build/astation", "This project: truck-genie",
            "This host: Genie", "Every host"])
        XCTAssertEqual(sheet.choices.map(\.detail), ["Only Claude Code on Genie, until it stops", "Truck, Genie and Build Linux",
            "Truck and Genie", "Only Genie", "Every paired host"])
        XCTAssertEqual(sheet.initial, .session)
        XCTAssertEqual(sheet.choices.map(\.answer.rawValue), ["session", "repo", "project", "host", "global"], "as Atem writes them")
    }

    func testAChoiceIsOfferedOnlyWhenTheRequestCarriesWhatItNeeds() {
        func answers(_ request: AgentRequest, projects: [AccountProject]? = nil) -> [AgentRequest.Answer] {
            review(request, projects: projects).choices.map(\.answer)
        }
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", repo: nil)), [.session, .project, .host, .global])
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", project: nil)), [.session, .repo, .host, .global])
        XCTAssertEqual(answers(request("q", .credential, "NPM_TOKEN", project: "p9")), [.session, .repo, .host, .global],
            "a project this Mac doesn't have")
        XCTAssertEqual(answers(token, projects: []), [.session, .repo, .host, .global])
        let terminal = request("q", .credential, "NPM_TOKEN", session: nil, agent: nil, project: nil, repo: nil)
        XCTAssertEqual(answers(terminal), [.host, .global])
        XCTAssertNil(review(terminal).initial, "with no session, nothing is picked for the owner")
    }

    func testAConnectionNeverGivesItsKey() {
        let sheet = review(router)
        XCTAssertEqual(sheet.title, "Let agents use OpenRouter?")
        XCTAssertEqual(sheet.text, "Codex on Genie asks for it while working in truck-genie. In its words: “Compare answers from two models”")
        XCTAssertEqual(sheet.hint, "Agents never see its key. With any other choice than this session, every agent there can use it "
            + "until you remove it.")
        XCTAssertEqual(sheet.choices.map(\.detail), ["Only Codex on Genie, until it stops", "Agents working in this repo",
            "Truck and Genie", "Only Genie", "Every paired host"])
    }

    func testEachChoiceSaysWhatTouchIDConfirms() {
        XCTAssertEqual(review(token).choices.map(\.reason), ["let Claude Code on Genie use NPM_TOKEN until it stops",
            "let agents use NPM_TOKEN in agora-build/astation", "let agents use NPM_TOKEN in truck-genie",
            "let agents use NPM_TOKEN in Genie", "let agents use NPM_TOKEN in Global"])
        XCTAssertEqual(review(router).choices.map(\.reason).prefix(2), ["let Codex on Genie use OpenRouter until it stops",
            "let agents use OpenRouter in agora-build/astation"])
    }

    func testAnApprovalWritesWhereTheAnswerSays() {
        XCTAssertEqual(AgentRequest.Answer.allCases.map(token.place), [.host("Genie-3c4d"), .repo(astation), .project("p1"),
            .host("Genie-3c4d"), .global, nil], "this session's row is in the asking host's scope; a denial writes nothing")
        let terminal = request("q", .credential, "NPM_TOKEN", session: nil, agent: nil, project: nil, repo: nil)
        XCTAssertEqual(AgentRequest.Answer.allCases.map(terminal.place), [nil, nil, nil, .host("Genie-3c4d"), .global, nil])
    }

    // MARK: - Answering

    func testApprovingHandsTheAnswerWithItsReasonAndTheRowGoes() async throws {
        let hosts = Hosts([token, router, docker])
        let requests = await read(hosts)
        let project = try XCTUnwrap(review(token).choices.first { $0.answer == .project })
        await requests.answer(token, project.answer, reason: project.reason)
        let session = try XCTUnwrap(review(router).choices.first)
        await requests.answer(router, session.answer, reason: session.reason)
        XCTAssertEqual(hosts.answers, ["q1 project: let agents use NPM_TOKEN in truck-genie",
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
            AgentReply.added(ScopedItem(kind: .credential, name: "DOCKER_HUB_TOKEN", scope: scope), projects: projects, hosts: hosts)
        }
        XCTAssertEqual(added(.project("p1")), "DOCKER_HUB_TOKEN was added for the project truck-genie")
        XCTAssertEqual(added(.repo(astation)), "DOCKER_HUB_TOKEN was added for the Git repo agora-build/astation")
        XCTAssertEqual(added(.host("Truck-1a2b")), "DOCKER_HUB_TOKEN was added for the host Truck")
        XCTAssertEqual(added(.global), "DOCKER_HUB_TOKEN was added for every host")
    }
}

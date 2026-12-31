import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// The Agents window with some agents on two hosts, whose chats come when a test says so, and a discussion with nobody.
@MainActor
final class TalkPages {
    struct Agent {
        let host: String, session: String, name: String, provider: String
        var client: String { StationHostSessions.clientID(host) }
    }

    static let agents = [Agent(host: "genie", session: "ses-aaaaaaaaaaaa", name: "Portal", provider: "claude"),
        Agent(host: "genie", session: "ses-bbbbbbbbbbbb", name: "Atem", provider: "codex"),
        Agent(host: "truck", session: "ses-cccccccccccc", name: "Vox", provider: "claude")]
    let agents = TalkPages.agents
    let f: TerminalHubFixture
    let made = MadeUpTalk(), controller: AgentTerminalController
    let defaults: UserDefaults, suite = "talk-switch-\(UUID())"
    private let sockets: StationSockets
    private let process = "22222222-2222-4222-8222-222222222222"
    /// The hub's channels never open here, so the chats have their own.
    private(set) var clients: [String: AtemSessionClient] = [:]
    private var sequences: [String: UInt64] = [:]
    private var registries: [ObjectIdentifier: UInt64] = [:]
    var stopped: Set<String> = []

    var hub: AstationHubManager { f.hub }
    var repos: TalkRepos { TalkRepos(defaults: defaults, account: "owner") }
    var chats: TalkChats { controller.talk.chats! }
    var talk: RemoteTalk {
        guard case .talk(let talk)? = controller.talk.page else { fatalError("no discussion") }
        return talk
    }
    var items: [RemoteTalk.Entry.Item] { talk.entries.map(\.item) }
    var openPage: String? { controller.opened?.name }

    init() throws {
        let manager = AstationIdentity.shared.id, hosts = ["genie", "truck"]
        let membership = try ListedHostsFixture(account: manager, manager: manager, hosts: hosts), log = membership.log
        let signer = try AstationChannelSigner(identity: membership.identity, keyID: manager, active: { true }, confirm: { true }, restoreForeground: {})
        sockets = StationSockets()
        f = try TerminalHubFixture(prepareR9Channel: { _ in (log, signer) }, stationConnector: sockets.connector())
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        controller = AgentTerminalController(hubManager: f.hub)
        f.hub.earlierMessages.use(account: "owner")
        made.put(in: controller)
        for host in hosts {
            f.hub.openStationHost(host)
            let id = StationHostSessions.clientID(host), client = AtemSessionClient(context: { [hub] in hub.sessionContext(for: id) }, send: { _, _ in true },
                files: hub.chatFiles, sendChat: { _, _ in true }, openChannel: { _ in })
            client.start()
            clients[host] = client
            for client in [client, try XCTUnwrap(hub.sessionClient(for: id))] { try welcome(client, host) }
        }
    }

    func close() {
        controller.closeTalk()
        controller.close()
        defaults.removePersistentDomain(forName: suite)
    }

    private func welcome(_ client: AtemSessionClient, _ host: String) throws {
        let context = try XCTUnwrap(client.context)
        var welcome = AtemSessionMessage(op: "welcome")
        (welcome.revision, welcome.features, welcome.client_kind, welcome.permissions) = (9, AtemSessionWire.features.sorted(), "native", ["view", "control"])
        (welcome.account_id, welcome.atem_device_id, welcome.host_trust_gen) = (context.account, host, 1)
        welcome.runtime_gen = "11111111-1111-4111-8111-111111111111"
        welcome.controller_session = "44444444-4444-4444-8444-444444444444"
        welcome.attachment_gen = "33333333-3333-4333-8333-333333333333"
        (welcome.authorization_ms_left, welcome.server_time) = (60_000, 1_760_500_000_000)
        client.channelWelcomed(welcome, from: context.route)
        list(host, on: client)
    }

    /// The host says which agents it has.
    func list(_ host: String, on client: AtemSessionClient, activity: String = "ready") {
        let sequence = (registries[ObjectIdentifier(client)] ?? 0) + 1
        registries[ObjectIdentifier(client)] = sequence
        var list = AtemSessionMessage(op: "sessions")
        (list.runtime_gen, list.runtime_epoch, list.seq) = ("11111111-1111-4111-8111-111111111111", 1, sequence)
        list.sessions = agents.filter { $0.host == host }.map { agent in
            let fields: [String: Any] = ["session_id": agent.session, "process_gen": process, "provider": agent.provider, "cwd_label": agent.name,
                "state": stopped.contains(agent.name) ? "exited" : "running", "activity": activity, "activity_since": 1, "controller": NSNull(),
                "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1]
            return try! JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        client.receive(list, from: client.context!.route)
    }

    func stop(_ agent: Agent) {
        stopped.insert(agent.name)
        for client in [clients[agent.host], hub.sessionClient(for: agent.client)] { list(agent.host, on: client!) }
    }

    /// The host goes away.
    func leave(_ host: String) {
        for client in [clients[host], hub.sessionClient(for: StationHostSessions.clientID(host))] { client!.channelFailed("The connection ended.") }
    }

    func target(_ agent: Agent) -> AtemSessionTarget { clients[agent.host]!.target(of: agent.session)! }

    // MARK: Their chats

    func event(_ agent: Agent, _ op: String, _ fields: [String: Any]) throws {
        let client = clients[agent.host]!, chat = try XCTUnwrap(client.activitySnapshot(target(agent))?.chat_id), sequence = sequences[chat] ?? 0
        sequences[chat] = sequence + 1
        let data: [String: Any] = ["v": 1, "op": op, "conversationId": chat, "agentId": agent.session, "generation": process, "sequence": sequence]
        let packet: [String: Any] = ["type": "agentChat", "data": data.merging(fields) { $1 }]
        guard case .agentChat(let event) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: packet)) else { return XCTFail("chat") }
        client.receiveChat(event, from: client.context!.route)
    }

    func message(_ agent: Agent, _ id: String, _ role: String, _ text: String, request: String? = nil, history: Bool = false) throws {
        var fields: [String: Any] = ["messageId": id, "role": role, "turnId": "turn-1", "createdAt": 1_760_500_000_000, "history": history,
            "parts": [["id": "p1", "kind": "text", "markdown": text]]]
        fields["requestId"] = request
        try event(agent, "message", fields)
    }

    /// The host sends a chat with one message.
    func load(_ agent: Agent, _ text: String) throws {
        _ = clients[agent.host]!.readChat(target(agent))
        try event(agent, "opened", ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try message(agent, agent.session + "-1", "assistant", text, history: true)
        try event(agent, "history_end", ["page": ["selector": "newest", "count": 1, "content_bytes": 100, "wire_bytes": 1000, "end": true,
            "coverage": "complete", "truncated": false, "holes": [], "oldest_retained": NSNull()] as [String: Any]])
    }

    /// The host has a message of the user's.
    func take(_ message: ChatFileSender.Message) {
        let client = clients[message.target.atem_device_id]!
        var receipt = AtemSessionMessage(op: "receipt")
        (receipt.request_id, receipt.target, receipt.kind, receipt.state, receipt.updated_at) = (message.requestID, message.target, "prompt", .completed, 100)
        client.receive(receipt, from: client.context!.route)
        client.tick()
    }

    // MARK: The window

    /// As a click on it in the list.
    func click(_ agent: Agent) throws {
        controller.select(client: agent.client)
        controller.open(clientId: agent.client, agent: try XCTUnwrap(hub.agentsByClientId[agent.client]?.first { $0.id == agent.session }))
    }

    /// A discussion about the first agent.
    func start() async throws {
        try load(agents[0], "Portal is ready.")
        try click(agents[0])
        controller.openTalk()
        try await until("it is asked") { if case .ask? = controller.talk.page { true } else { false } }
        controller.talk.allow()
        connect()
        made.start()
    }

    func connect() {
        chats.client = { [weak self, vox = agents[2].client] in self?.clients[$0.clientID == vox ? "truck" : "genie"] }
        chats.hosts = { [agents] in [agents[0].client, agents[2].client] }
        chats.repos = { [weak self] in self?.repos }
    }

    func call(_ tool: RemoteTalkReply.Tool, id: String = "call") { made.link.heard(.call(id: id, tool)) }

    func until(_ what: String, _ met: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !met() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(met(), what, file: file, line: line)
    }

    func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }
}

@MainActor
final class TalkSwitchTests: XCTestCase {
    private var pages: TalkPages!
    private var portal: TalkPages.Agent { pages.agents[0] }
    private var atem: TalkPages.Agent { pages.agents[1] }
    private var vox: TalkPages.Agent { pages.agents[2] }

    override func setUp() async throws { pages = try TalkPages() }
    override func tearDown() async throws { pages.close() }

    private func allow(_ agent: TalkPages.Agent) { pages.repos.add(agent.session) }

    private var asks: String? {
        pages.items.compactMap { if case .allow(let chat) = $0 { chat } else { nil } }.last
    }

    private var switched: [String] {
        pages.items.compactMap { if case .switched(let chat, let agent, let upTo) = $0 { "\(chat), \(agent), \(upTo != nil)" } else { nil } }
    }

    func testTheVoiceAISwitchesToAnotherChat() async throws {
        try await pages.start()
        XCTAssertEqual(pages.talk.others.map { "\($0.chat), \($0.about)" }, ["Atem, Codex on genie", "Vox, Claude on truck"])
        XCTAssertEqual(pages.talk.others.map(pages.chats.status), ["Ready", "Ready"])
        XCTAssertEqual(pages.chats.place(of: pages.chats.about.agent), "Claude on genie")
        allow(atem)
        try pages.load(atem, "Atem is ready.")
        pages.controller.tab = .terminal
        pages.call(.switchChat("Atem"))
        try await pages.until("it switched") { !self.switched.isEmpty }
        XCTAssertEqual(pages.openPage, "Atem")
        XCTAssertEqual(pages.controller.tab, .chat)
        XCTAssertEqual(switched, ["Atem, Codex, true"])
        guard case .switched("Atem", let context)? = pages.made.link.results.last else { return XCTFail("\(pages.made.link.results)") }
        XCTAssertTrue(context.contains("Atem is ready.") && context.contains("Portal, Claude on genie"))
        XCTAssertFalse(context.contains("Portal is ready."))
        XCTAssertEqual([pages.talk.chatName, pages.talk.agent, pages.talk.firstAgent], ["Atem", "Codex", "Claude"])
        XCTAssertEqual(pages.talk.others.map(\.chat), ["Portal", "Vox"])
        XCTAssertTrue(pages.controller.talk.isRunning && pages.made.voice.isOn)

        // To a page on another host, and back.
        allow(vox)
        try pages.load(vox, "Vox is ready.")
        pages.call(.switchChat("vox"))
        try await pages.until("the other host") { self.switched.count == 2 }
        XCTAssertEqual([pages.openPage, pages.controller.selectedClientId], ["Vox", vox.client])
        allow(portal)
        pages.call(.switchChat("Portal"))
        try await pages.until("back") { self.switched.count == 3 }
        XCTAssertEqual(pages.openPage, "Portal")
    }

    func testAnotherRepoNeedsTheOwnersYes() async throws {
        try await pages.start()
        try pages.load(atem, "Atem is ready.")
        pages.call(.switchChat("Atem"))
        try await pages.until("it asks") { self.asks == "Atem" }
        XCTAssertEqual(pages.openPage, "Portal", "nothing is opened")
        guard case .error(let reason)? = pages.made.link.results.last else { return XCTFail("the voice AI is told") }
        XCTAssertTrue(reason.contains("press Allow"))
        pages.talk.allowChat(false)
        XCTAssertNil(asks)
        XCTAssertEqual(pages.openPage, "Portal")
        XCTAssertFalse("\(pages.made.link.sent)".contains("Atem is ready."))
        XCTAssertFalse(pages.repos.contains(atem.session))

        pages.call(.switchChat("Atem"))
        try await pages.until("it asks again") { self.asks == "Atem" }
        pages.talk.allowChat(true)
        try await pages.until("it switched") { !self.switched.isEmpty }
        XCTAssertEqual(pages.openPage, "Atem")
        XCTAssertTrue(pages.repos.contains(atem.session))
        XCTAssertTrue(try XCTUnwrap(pages.made.link.contexts.last).contains("Atem is ready."))
    }

    func testTheDiscussionGoesAlongWithAClick() async throws {
        try await pages.start()
        try pages.load(atem, "Atem is ready.")
        pages.controller.recall.open(.links)
        XCTAssertFalse(pages.controller.talk.isShown)
        try pages.click(atem)
        XCTAssertTrue(pages.controller.talk.isShown)
        XCTAssertEqual(pages.openPage, "Atem", "as always")
        try await pages.until("it asks") { self.asks == "Atem" }
        XCTAssertEqual(pages.talk.chatName, "Portal")

        // Until the yes the voice AI hears nothing of it, and all of the other one.
        try pages.message(atem, "a2", "assistant", "A secret of Atem.")
        try pages.message(portal, "p2", "assistant", "News of Portal.")
        try await pages.until("Portal's news") { self.pages.made.link.contexts.last?.contains("News of Portal.") == true }
        XCTAssertFalse("\(pages.made.link.sent)".contains("secret"))
        pages.talk.allowChat(false)
        pages.controller.openTalk()
        try await pages.settle()
        XCTAssertEqual([pages.talk.chatName, pages.openPage], ["Portal", "Atem"], "the sound wave there only shows the panel")

        // Its own agent, a host and a group change nothing.
        try pages.click(portal)
        pages.controller.select(client: vox.client)
        pages.controller.close()
        pages.controller.selectedGroup = "group"
        try await pages.settle()
        XCTAssertTrue(pages.controller.talk.isRunning && pages.controller.talk.isShown)
        XCTAssertNil(asks)
        XCTAssertEqual(switched, [])

        allow(atem)
        try pages.click(atem)
        XCTAssertNil(pages.controller.selectedGroup)
        try await pages.until("it goes along") { self.switched == ["Atem, Codex, true"] }
        XCTAssertEqual(pages.made.link.told, [], "by hand it says nothing")
        // The question leaves the page as it is.
        pages.controller.tab = .tasks
        pages.talk.go(to: pages.talk.others[0])
        try await pages.until("it asks") { self.asks == "Portal" }
        XCTAssertEqual(pages.controller.tab, .tasks)
    }

    func testOnlyTheNewestSwitchCounts() async throws {
        try await pages.start()
        for agent in [portal, atem, vox] { allow(agent) }
        try pages.load(vox, "Vox is ready.")
        try pages.click(atem)
        try await pages.settle()
        XCTAssertEqual(pages.talk.chatName, "Portal", "its chat hasn't come yet")
        try pages.click(vox)
        try await pages.until("the second") { self.switched == ["Vox, Claude, true"] }
        try pages.load(atem, "Atem is ready.")
        try await pages.settle()
        XCTAssertEqual(switched.count, 1)
        XCTAssertEqual([pages.talk.chatName, pages.openPage], ["Vox", "Vox"])
        XCTAssertEqual(pages.talk.others.map(\.chat), ["Portal", "Atem"])
        XCTAssertEqual(pages.chats.about.agent.name, "Vox")
    }

    func testAChatThatDoesNotCome() async throws {
        try await pages.start()
        for agent in [atem, vox] { allow(agent) }
        pages.chats.patience = 0.2
        pages.talk.go(to: pages.talk.others[0])
        try await pages.until("why") { self.pages.items.last == .trouble("Atem couldn’t be opened. Try again.") }
        XCTAssertEqual([pages.talk.chatName, pages.openPage], ["Portal", "Atem"])
        XCTAssertEqual(pages.talk.others.map(\.chat), ["Atem", "Vox"], "it is still about the first one")

        // Its agent stops while it opens, and then before.
        pages.chats.patience = 20
        let others = pages.talk.others
        pages.talk.go(to: others[0])
        try await pages.settle()
        pages.stop(atem)
        try await pages.until("it stopped") { self.pages.items.last == .trouble("This agent isn’t running any more.") }
        XCTAssertEqual(pages.talk.others.map(\.chat), ["Vox"])
        pages.call(.switchChat("Atem"))
        guard case .error(let reason)? = pages.made.link.results.last else { return XCTFail("\(pages.made.link.results)") }
        XCTAssertTrue(reason.contains("Vox, Claude on truck") && !reason.contains("Atem"))

        // Its host goes away.
        pages.talk.go(to: others[1])
        try await pages.settle()
        XCTAssertEqual(pages.openPage, "Vox")
        pages.leave("truck")
        try await pages.until("it is away") { self.pages.items.last == .trouble(StationChannelSocket.notConnected) }
        XCTAssertTrue(pages.controller.talk.isRunning)
    }

    func testItEndsWhileAChatOpens() async throws {
        try await pages.start()
        allow(atem)
        pages.talk.go(to: pages.talk.others[0])
        try await pages.settle()
        XCTAssertEqual(pages.openPage, "Atem")
        pages.controller.talk.close()
        XCTAssertNil(pages.controller.talk.page)
        try pages.load(atem, "Atem is ready.")
        try await pages.settle()
        XCTAssertEqual(pages.made.link.sent.last, .stop)
        XCTAssertNil(pages.controller.talk.page)

        // Ended before the page could open.
        pages.controller.openTalk()
        try await pages.until("it is asked") { if case .ask? = self.pages.controller.talk.page { true } else { false } }
        pages.controller.talk.allow()
        pages.connect()
        pages.made.start()
        allow(vox)
        pages.talk.go(to: pages.talk.others[1])
        pages.controller.closeTalk()
        try await pages.settle()
        XCTAssertEqual(pages.openPage, "Atem")
    }

    func testAnEarlierAgentsAnswerComesUnderItsName() async throws {
        try await pages.start()
        allow(atem)
        try pages.load(atem, "Atem is ready.")
        pages.call(.askAgent("Is a restore tested?"), id: "ask")
        let sender = pages.hub.chatFiles, asked = try XCTUnwrap(sender.messages.first)
        pages.call(.showMessage("Run the tests."), id: "show")
        try pages.click(atem)
        try await pages.until("it switched") { !self.switched.isEmpty }
        XCTAssertTrue(pages.items.contains(.trouble("The message for Claude wasn’t sent.")))
        XCTAssertNil(pages.talk.openCard)

        pages.take(asked)
        try pages.message(portal, "p2", "user", "Is a restore tested?", request: asked.requestID)
        try pages.message(portal, "p3", "assistant", "Not yet.")
        try await pages.until("the answer") { self.pages.made.link.told.last == "[Claude in Portal answered] Not yet." }
        XCTAssertFalse(try XCTUnwrap(pages.made.link.contexts.last).contains("Not yet."))
        XCTAssertEqual(pages.openPage, "Atem")
    }

    func testAMessageGoesToItsChatWhateverPageIsOpen() async throws {
        try await pages.start()
        pages.controller.close()
        pages.call(.askAgent("Is a restore tested?"))
        let sent = try XCTUnwrap(pages.hub.chatFiles.messages.first)
        XCTAssertEqual(sent.target, pages.target(portal))
        try pages.click(atem)
        for words in ["And the docs?", "And the phones?"] {
            pages.call(.showMessage(words))
            if words == "And the phones?" { pages.leave("genie") }
            pages.talk.sendCard()
        }
        XCTAssertEqual(pages.hub.chatFiles.messages.map(\.target.session_id), [portal.session, portal.session])
        XCTAssertEqual(pages.made.link.told.last, "[The message couldn’t be sent to Claude.] This chat can’t be sent to right now.")
    }

    // MARK: - The canvas

    private func add(_ id: String, _ x: Int) -> RemoteTalkJSON {
        .fields(["do": .text("add"), "kind": .text("box"), "id": .text(id), "x": .number(Double(x)), "y": .number(100), "w": .number(100), "h": .number(80)])
    }

    func testADrawingGoesOnBehindAnotherPage() async throws {
        try await pages.start()
        let canvas = pages.controller.canvas, store = pages.hub.earlierMessages
        var shows: [Bool] = []
        canvas.showWindow = { shows.append($0) }
        canvas.press(.box)
        pages.made.link.heard(.draw(call: "draw", changes: [add("v1", 100)]))
        pages.controller.openCanvas()

        // On the host's page.
        pages.controller.close()
        XCTAssertEqual(shows, [true, false], "the window closes with its page")
        pages.made.link.heard(.draw(call: "draw", changes: [add("v2", 300), add("1", 300)]))
        try pages.click(atem)
        canvas.press(.circle)
        pages.made.link.heard(.draw(call: "draw", changes: [add("v3", 500)]))
        try pages.click(portal)
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "v1", "v2", "v3"])
        pages.made.link.heard(.draw(call: "draw", changes: [add("v4", 700)]))
        pages.call(.draw, id: "draw")
        XCTAssertEqual(pages.made.link.results.last, .drew(drawn: 4, leftOut: 1))
        XCTAssertEqual(canvas.canvas.things.count, 5)
        XCTAssertEqual(store.canvas(in: .init(pages.target(atem))).things.map(\.kind), [.circle], "the other chat's canvas")

        // What the panel shows opens the page, and then the window.
        pages.controller.selectedGroup = "group"
        pages.controller.close()
        pages.chats.canvas(of: pages.chats.about.chat).open()
        XCTAssertEqual([pages.openPage, pages.controller.selectedGroup], ["Portal", nil])
        XCTAssertTrue(canvas.isOpen)
        XCTAssertEqual(canvas.canvas.things.count, 5)
        XCTAssertEqual(shows, [true, false, true])
    }

    func testTheVoiceAISeesTheCanvasOfItsChat() async throws {
        func seen() throws -> (things: Int, isOpen: Bool) {
            pages.call(.seeCanvas)
            guard case .canvas(let seen)? = pages.made.link.results.last, case .list(let things)? = seen["things"],
                  case .context(_, let isOpen)? = pages.made.link.sent.last(where: { if case .context = $0 { true } else { false } }) else { throw AgentTalkChat.Refused() }
            return (things.count, isOpen)
        }
        try await pages.start()
        let canvas = pages.controller.canvas
        canvas.press(.box)
        canvas.sent("m", as: "r1")
        pages.controller.close()
        try pages.message(portal, "p2", "user", "Draw it", request: "r1")
        try pages.message(portal, "p3", "assistant", "```canvas\n{\"do\":\"add\",\"kind\":\"box\",\"id\":\"c1\",\"x\":10,\"y\":10,\"w\":100,\"h\":80}\n```")
        XCTAssertEqual(try seen().things, 2, "what the agent drew behind the page too")
        try pages.click(atem)
        for _ in 0..<3 { canvas.press(.circle) }
        XCTAssertEqual(try seen().things, 2)

        // And then the other one's.
        allow(atem)
        try pages.load(atem, "Atem is ready.")
        pages.talk.go(to: pages.talk.others[0])
        try await pages.until("it switched") { !self.switched.isEmpty }
        XCTAssertEqual(try seen().things, 3)
        pages.made.link.heard(.draw(call: "draw", changes: [add("v1", 100)]))
        XCTAssertEqual(canvas.canvas.things.count, 4)
        XCTAssertEqual(pages.hub.earlierMessages.canvas(in: .init(pages.target(portal))).things.map(\.id), ["1", "c1"])
    }

    func testADrawingUnderWayStaysWithItsChat() async throws {
        try await pages.start()
        allow(atem)
        try pages.load(atem, "Atem is ready.")
        pages.made.link.heard(.draw(call: "draw", changes: [add("v1", 100)]))
        pages.talk.go(to: pages.talk.others[0])
        try await pages.until("it switched") { !self.switched.isEmpty }
        // The rest of it came too late.
        pages.made.link.heard(.draw(call: "draw", changes: [add("v2", 300)]))
        pages.call(.draw, id: "draw")
        XCTAssertEqual(pages.made.link.results.last, .drew(drawn: 1, leftOut: 0))
        pages.made.link.heard(.draw(call: "draw-2", changes: [add("v3", 500)]))
        pages.call(.draw, id: "draw-2")
        XCTAssertEqual(pages.made.link.results.last, .drew(drawn: 1, leftOut: 0))
        let canvas = pages.controller.canvas
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["v3"])
        XCTAssertFalse(canvas.isBusy)
        try pages.click(portal)
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["v1"])
        XCTAssertFalse(canvas.isBusy)
    }

    // MARK: - Hanging up

    func testHangingUpClosesThePanelAsEndDoes() async throws {
        try await pages.start()
        func speaks(_ state: String) { pages.made.hear(["object": "message.state", "state": state]) }
        for what in ["with words", "muted", "a card is open", "hidden", "on a host's page"] {
            if !pages.controller.talk.isRunning {
                try pages.click(portal)
                pages.controller.openTalk()
                try await pages.until("it is asked") { if case .ask? = pages.controller.talk.page { true } else { false } }
                pages.controller.talk.allow()
                pages.connect()
                pages.made.start()
            }
            switch what {
            case "muted": pages.talk.setMuted(true)
            case "a card is open": pages.call(.showMessage("Run the tests."))
            case "hidden": pages.controller.recall.open(.links)
            case "on a host's page": pages.controller.close()
            default: break
            }
            pages.call(.hangUp)
            XCTAssertEqual(pages.talk.activity, .ending, what)
            speaks("speaking")
            XCTAssertTrue(pages.controller.talk.isRunning, what)
            speaks("listening")
            XCTAssertNil(pages.controller.talk.page, what)
            XCTAssertFalse(pages.controller.talk.isShown || pages.made.voice.isOn, what)
        }
        XCTAssertEqual(pages.hub.chatFiles.messages, [], "the card's message didn't go")
    }

    // MARK: - The panel

    func testTheMenuHasTheOthers() async throws {
        guard #available(macOS 14.4, *) else { return }
        try await pages.start()
        let menu = NSHostingMenu(rootView: TalkMenu(talk: pages.talk, chats: pages.chats, others: pages.talk.others))
        menu.update()
        XCTAssertEqual(menu.items.map(\.title), ["Atem", "Vox"])
        XCTAssertEqual(menu.items.map(\.subtitle), ["Ready · Codex on genie", "Ready · Claude on truck"])
    }
}

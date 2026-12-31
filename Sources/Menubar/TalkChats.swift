import AstationRemote
import Combine
import Foundation

/// The chats one discussion can be about: every running agent's, on all connected hosts. It opens their pages.
@MainActor
final class TalkChats: ObservableObject, RemoteTalkChats {
    typealias Agent = AgentTerminalController.Opened

    struct NotOpened: LocalizedError {
        let errorDescription: String?
    }
    /// Whom it is about.
    struct About {
        let agent: Agent
        let chat: EarlierMessages.ChatID
    }

    let hub: AstationHubManager
    private(set) var about: About
    /// The last one the discussion went to. It takes no chat that was opened too late.
    private var last: About
    /// All it went to. It is kept with each of them.
    private var been: [EarlierMessages.ChatID] = []
    /// What the owner can load, and has loaded, of discussions before it.
    @Published private(set) var earlier = EarlierRounds([])
    private weak var page: AgentTerminalController?
    private weak var talk: RemoteTalk?
    private var watch: Set<AnyCancellable> = []
    private var chats: [String: AgentTalkChat] = [:]
    private var listed: [String: Agent] = [:]
    private var opens = 0
    /// So long a page has to show its chat.
    var patience: TimeInterval = 20
    /// The connected ones, in the order of their list.
    var hosts: () -> [String]
    var client: (Agent) -> AtemSessionClient?
    /// What the owner allowed.
    var repos: () -> TalkRepos?

    init(_ agent: Agent, page: AgentTerminalController, hub: AstationHubManager) {
        (self.page, self.hub) = (page, hub)
        about = Self.about(agent, hub)
        last = about
        hosts = { hub.hostRows.filter { $0.status == .connected }.map(\.clientID) }
        client = { hub.sessionClient(for: $0.clientID) }
        repos = { hub.talkRepos }
    }

    static func about(_ agent: Agent, _ hub: AstationHubManager) -> About {
        About(agent: agent, chat: .init(host: hub.device(clientID: agent.clientID) ?? "", session: agent.agentID))
    }

    func follow(_ talk: RemoteTalk) {
        self.talk = talk
        talk.$chatName.sink { [weak self] _ in self?.arrived() }.store(in: &watch)
        // A crash loses little.
        talk.$entries.dropFirst().removeDuplicates().throttle(for: 10, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in if self?.talk?.isOver == false { self?.keep($0) } }.store(in: &watch)
    }

    /// The discussion is about this one now.
    private func arrived() {
        last = about
        if !been.contains(last.chat) { been.append(last.chat) }
        guard earlier.shown.isEmpty else { return }
        let talks = hub.earlierMessages.talks(in: last.chat).filter { $0.at != talk?.startedAt }
        earlier = EarlierRounds(talks) { [weak self] in self?.talk?.remember($0) }
    }

    func keep(_ entries: [RemoteTalk.Entry]? = nil) {
        guard let talk, let kept = EarlierTalk(talk, entries ?? talk.entries) else { return }
        for chat in been { hub.earlierMessages.keep(kept, in: chat) }
    }

    // MARK: - Whom else it can be about

    private static func id(_ agent: Agent) -> String { agent.clientID + "/" + agent.agentID }

    /// In the order of the lists.
    var others: [RemoteTalkOther] {
        let agents = hosts().flatMap { host in
            (hub.agentsByClientId[host] ?? []).filter(\.isRunning).map { Agent(clientID: host, agentID: $0.id, kind: $0.kind, name: $0.name) }
        }.filter { agent in
            Self.id(agent) != Self.id(about.agent) && client(agent)?.registry[agent.agentID]?.capabilities.contains("chat-v1") == true
        }
        for agent in agents { listed[Self.id(agent)] = agent }
        return agents.map { RemoteTalkOther(id: Self.id($0), chat: $0.name, about: place(of: $0)) }
    }

    func other(_ agent: Agent) -> RemoteTalkOther? { others.first { $0.id == Self.id(agent) } }

    /// "Claude on Genie"
    func place(of agent: Agent) -> String {
        "\(AgentAuthText.provider(agent.kind)) on \(hub.hostName(clientID: agent.clientID, device: hub.device(clientID: agent.clientID)))"
    }

    func status(of other: RemoteTalkOther) -> String { listed[other.id].flatMap(info)?.activityLabel ?? "Stopped" }

    private func info(_ agent: Agent) -> AtemAgentInfo? { hub.agentsByClientId[agent.clientID]?.first { $0.id == agent.agentID } }

    // MARK: - Their chats

    func chat(of agent: Agent) -> AgentTalkChat {
        if let chat = chats[Self.id(agent)] { return chat }
        let chat = AgentTalkChat(of: agent, hub: hub) { [weak self] in self?.client(agent) }
        chats[Self.id(agent)] = chat
        return chat
    }

    func canvas(of chat: EarlierMessages.ChatID) -> OpenCanvas { page?.canvas(of: chat) ?? OpenCanvas(store: hub.earlierMessages) }

    /// The canvas of the chat it is about now, as it is given to the discussion.
    var remoteCanvas: RemoteTalkCanvas {
        RemoteTalkCanvas({ [weak self, id = about.chat, hub] in self?.canvas(of: id) ?? OpenCanvas(store: hub.earlierMessages) },
            chat: chat(of: about.agent), sender: hub.chatFiles)
    }

    func open(_ other: RemoteTalkOther, allowed: Bool) async throws -> (chat: RemoteTalkChat, canvas: RemoteTalkCanvas?)? {
        (about, opens) = (last, opens + 1)
        let this = opens
        guard let agent = listed[other.id] else { throw AgentTalkChat.Refused() }
        if let problem = problem(with: agent) { throw NotOpened(errorDescription: problem) }
        let repo = hub.talkRepo(of: agent)
        if allowed { repos()?.add(repo) }
        guard repos()?.contains(repo) == true else { return nil }
        let new = Self.about(agent, hub), chat = chat(of: agent), until = Date().addingTimeInterval(patience)
        guard talk?.isOver == false else { throw AgentTalkChat.Refused() }
        page?.show(agent)
        while chat.messages == nil {
            if let client = client(agent), let target = client.target(of: agent.agentID) { _ = client.readChat(target) }
            if let problem = problem(with: agent) { throw NotOpened(errorDescription: problem) }
            guard Date() < until else { throw NotOpened(errorDescription: "\(other.chat) couldn’t be opened. Try again.") }
            try await Task.sleep(for: .milliseconds(50))
            guard this == opens, talk?.isOver == false else { throw AgentTalkChat.Refused() }
        }
        about = new
        return (chat, remoteCanvas)
    }

    /// Why there is no chat to open.
    private func problem(with agent: Agent) -> String? {
        switch hub.hostStatus(clientID: agent.clientID) {
        case .connected: info(agent)?.isRunning == true ? nil : "This agent isn’t running any more."
        case .connecting: nil
        default: StationChannelSocket.notConnected
        }
    }
}

extension AgentTalkChat {
    /// It stays with this agent, whatever page is open.
    convenience init(of agent: TalkChats.Agent, hub: AstationHubManager, client: @escaping () -> AtemSessionClient?) {
        // Its process can be another one after a restart, and unknown while the host is away.
        var last: AtemSessionTarget?
        let target = {
            last = client()?.target(of: agent.agentID) ?? last
            return last
        }
        let reached = { (target: AtemSessionTarget) in client().flatMap { $0.target(of: agent.agentID) == target ? $0 : nil } }
        self.init(sender: hub.chatFiles, .init(
            target: target,
            open: { target().flatMap { reached($0)?.takesMessages($0) == true ? $0 : nil } },
            client: reached,
            about: { [hub] in
                let info = hub.agentsByClientId[agent.clientID]?.first { $0.id == agent.agentID }, device = target()?.atem_device_id
                return RemoteTalkContext(agent: AgentAuthText.provider(agent.kind), chat: agent.name, group: hub.accountGroups.name(info?.groupID),
                    repo: hub.repo(of: agent, host: device) ?? agent.name, host: hub.hostName(clientID: agent.clientID, device: device),
                    status: info?.activityLabel ?? "Stopped", messages: [])
            },
            approvals: { [hub] target in Set(hub.approvalInbox.pending(sourceID: agent.clientID, target: target).map(\.id)) }))
    }
}

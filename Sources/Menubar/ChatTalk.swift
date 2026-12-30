import AstationRemote
import Combine
import Foundation

/// The repos the voice AI may hear of, as the owner allowed on this Mac, per account.
struct TalkRepos {
    let defaults: UserDefaults
    let account: String

    private var key: String { "AstationTalkRepos." + account }
    private var repos: [String] { defaults.stringArray(forKey: key) ?? [] }

    func contains(_ repo: String) -> Bool { repos.contains(repo) }
    func add(_ repo: String) { if !contains(repo) { defaults.set(repos + [repo], forKey: key) } }
}

/// "Real-time discussion" beside the open agent's chat, one at a time. It goes on while something else stands there or
/// another tab shows.
@MainActor
final class ChatTalk: ObservableObject {
    enum Page {
        /// Whether the Station has the voice AI.
        case checking
        /// The owner is asked once per repo.
        case ask
        case refused(String)
        case talk(RemoteTalk)
    }

    struct Environment {
        /// Why it can't start now.
        var refusal: () -> String?
        /// The owner's yes for this repo, kept on this Mac.
        var isAllowed: () -> Bool
        var allow: () -> Void
        var isSetUp: () async throws -> Bool
        var make: () throws -> RemoteTalk
    }

    @Published private(set) var page: Page?
    @Published private(set) var isShown = false
    @Published private(set) var isRunning = false
    /// Something else may stand where it opens.
    var willOpen: () -> Void = {}

    private let environment: Environment
    private var check: Task<Void, Never>?
    private var watch: AnyCancellable?

    init(_ environment: Environment) { self.environment = environment }

    /// The sound wave was clicked.
    func open() {
        willOpen()
        isShown = true
        guard !isRunning else { return }
        check?.cancel()
        guard environment.refusal() == nil, !environment.isAllowed() else { return start() }
        page = .checking
        check = Task { [weak self, environment] in
            let next: Page
            do { next = try await environment.isSetUp() ? .ask : .refused(RemoteTalk.problem("talk_not_set_up")) } catch {
                next = .refused(RemoteTalk.problem(RemoteTalkSocket.code(error)))
            }
            if !Task.isCancelled { self?.page = next }
        }
    }

    func allow() {
        environment.allow()
        start()
    }

    private func start() {
        if let refusal = environment.refusal() { return page = .refused(refusal) }
        do {
            let talk = try environment.make()
            page = .talk(talk)
            isRunning = true
            watch = talk.$state.sink { [weak self] state in
                guard case .over(let why) = state else { return }
                self?.isRunning = false
                // The owner ended it. Any other end stays, with its reason.
                if why.isEmpty { self?.leave() }
            }
            talk.start(language: Locale.preferredLanguages.first ?? "en")
        } catch { page = .refused(RemoteTalk.problem(RemoteTalkSocket.code(error))) }
    }

    /// Ends it and closes its panel.
    func close() {
        if case .talk(let talk) = page { talk.end() }
        leave()
    }

    /// Another panel opens in its place.
    func hide() {
        if isRunning { isShown = false } else { leave() }
    }

    func refresh() {
        if isRunning, case .talk(let talk) = page { talk.refresh() }
    }

    private func leave() {
        check?.cancel()
        watch = nil
        (page, isShown, isRunning) = (nil, false, false)
    }
}

/// The open agent's chat, as a discussion about it reads it and sends to it.
@MainActor
final class AgentTalkChat: RemoteTalkChat {
    struct Refused: LocalizedError {
        var errorDescription: String? { "This chat can’t be sent to right now." }
    }
    private struct Look: Equatable {
        let target: AtemSessionTarget
        let sequence: UInt64?
    }

    private weak var terminal: AgentTerminalController?
    private let hub: AstationHubManager
    private let opened: AgentTerminalController.Opened
    /// The host's client.
    private let client: (AtemSessionTarget) -> AtemSessionClient?
    private var targets: [String: AtemSessionTarget] = [:]
    private var seen: (look: Look, since: Date)?
    private var read: Look?

    init(terminal: AgentTerminalController, hub: AstationHubManager, opened: AgentTerminalController.Opened,
         client: ((AtemSessionTarget) -> AtemSessionClient?)? = nil) {
        (self.terminal, self.hub, self.opened) = (terminal, hub, opened)
        self.client = client ?? { [hub] in hub.sessionClient(for: opened.clientID, at: $0) }
    }

    private var target: AtemSessionTarget? { terminal?.session?.target ?? terminal?.chat }

    var context: RemoteTalkContext {
        let agent = hub.agentsByClientId[opened.clientID]?.first { $0.id == opened.agentID }
        let chat = target.flatMap { client($0)?.activitySnapshot($0) }
        read = target.map { Look(target: $0, sequence: chat?.sequence) }
        return RemoteTalkContext(agent: AgentAuthText.provider(opened.kind), chat: opened.name, group: hub.accountGroups.name(agent?.groupID),
            repo: hub.repo(of: opened, host: target?.atem_device_id), host: hub.hostName(clientID: opened.clientID, device: target?.atem_device_id),
            status: approvals.isEmpty ? agent?.activityLabel ?? "Stopped" : "Waiting for an approval",
            messages: chat?.messages.compactMap(\.discussed) ?? [])
    }

    var approvals: Set<String> {
        Set(target.map { hub.approvalInbox.pending(sourceID: opened.clientID, target: $0).map(\.id) } ?? [])
    }

    var hasNews: Bool {
        guard let target, settled(target) != nil else { return false }
        return seen?.look != read
    }

    func send(_ text: String) throws -> String {
        guard let terminal, terminal.composer.canSend, let target = terminal.session?.target else { throw Refused() }
        let message = hub.chatFiles.send(text, files: [], to: target, through: client(target), discussed: true)
        targets[message] = target
        return message
    }

    func delivery(of message: String) -> RemoteTalkDelivery {
        if let waiting = hub.chatFiles.messages.first(where: { $0.id == message }) {
            switch waiting.state {
            case .sending: return .sending
            case .held: return .failed("Another device controls this agent.")
            case .failed(let reason): return .failed(reason)
            case .sent, .queued: return .delivered
            }
        }
        guard let request = hub.chatFiles.discussed[message], let target = targets[message] else { return .withdrawn }
        guard let chat = settled(target), let index = chat.messages.lastIndex(where: { $0.requestId == request }) else { return .delivered }
        if let last = chat.messages[index...].last(where: { $0.role == "assistant" && !$0.written.isEmpty }) { return .done(last.written) }
        // Stopped before it said anything.
        return seen.map { Date().timeIntervalSince($0.since) >= 10 } == true ? .done("") : .delivered
    }

    /// The chat, once no turn runs and nothing has come for a second: the turn's end can be known before its last message.
    private func settled(_ target: AtemSessionTarget) -> AtemSessionChat.Snapshot? {
        guard let client = client(target), client.registry[target.session_id]?.activity == "ready",
              let chat = client.activitySnapshot(target), chat.loaded, !chat.closed else { seen = nil; return nil }
        let look = Look(target: target, sequence: chat.sequence)
        if seen?.look != look { seen = (look, Date()) }
        return seen.map { Date().timeIntervalSince($0.since) >= 1 } == true ? chat : nil
    }
}

private extension AgentChatWire {
    /// Without what approvals ask, and without what was run in the agent's terminal and printed there.
    var discussed: RemoteTalkContext.Message? {
        let agent = role == "assistant", text = written
        let tools = agent ? (parts ?? []).filter { $0.kind == "tool" }.map { RemoteTalkContext.Message.Tool($0.name ?? "", $0.summary ?? "") } : []
        let files = (files ?? []).map(\.name)
        guard !text.isEmpty || !tools.isEmpty || !files.isEmpty else { return nil }
        return .init(fromAgent: agent, at: createdAt?.date, text: text, tools: tools, files: files)
    }
}

extension AstationHubManager {
    /// The agent's repo among those its host has, or its folder's name.
    @MainActor func repo(of agent: AgentTerminalController.Opened, host: String?) -> String {
        host.flatMap { seenRepos.byHost[$0]?.values.filter { ($0 as NSString).lastPathComponent.lowercased() == agent.name.lowercased() }.min() } ?? agent.name
    }

    /// The host as people named it.
    @MainActor func hostName(clientID: String, device: String?) -> String {
        guard let client = client(withId: clientID) else { return device.map(name(of:)) ?? "Host" }
        return HostDisplayName.read(client.displayName) ?? client.label
    }
}

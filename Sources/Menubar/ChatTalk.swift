import AstationRemote
import Combine
import Foundation

/// The repos the voice AI may hear of, as the owner allowed on this Mac, per account. A chat whose repo isn't known is allowed by itself.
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

    func usesCanvas() {
        if isRunning, case .talk(let talk) = page { talk.usesCanvas() }
    }

    private func leave() {
        check?.cancel()
        watch = nil
        (page, isShown, isRunning) = (nil, false, false)
    }
}

extension AgentTalkChat {
    /// The chat of the page's open agent.
    convenience init(terminal: AgentTerminalController, hub: AstationHubManager, opened: AgentTerminalController.Opened,
                     client: ((AtemSessionTarget) -> AtemSessionClient?)? = nil) {
        let target: () -> AtemSessionTarget? = { [weak terminal] in terminal?.session?.target ?? terminal?.chat }
        self.init(sender: hub.chatFiles, .init(
            target: target,
            open: { [weak terminal] in terminal?.composer.canSend == true ? terminal?.session?.target : nil },
            client: client ?? { [hub] in hub.sessionClient(for: opened.clientID, at: $0) },
            about: { [hub] in
                let agent = hub.agentsByClientId[opened.clientID]?.first { $0.id == opened.agentID }, device = target()?.atem_device_id
                return RemoteTalkContext(agent: AgentAuthText.provider(opened.kind), chat: opened.name, group: hub.accountGroups.name(agent?.groupID),
                    repo: hub.repo(of: opened, host: device) ?? opened.name, host: hub.hostName(clientID: opened.clientID, device: device),
                    status: agent?.activityLabel ?? "Stopped", messages: [])
            },
            approvals: { [hub] target in Set(hub.approvalInbox.pending(sourceID: opened.clientID, target: target).map(\.id)) }))
    }
}

extension RemoteTalkCanvas {
    /// The canvas of the open chat, which a discussion never outlives.
    init(_ canvas: OpenCanvas, chat: AgentTalkChat, sender: ChatFileSender) {
        self.init(isOpen: { canvas.isOpen }, see: canvas.see, draw: canvas.draw, finish: { then in
            let (drawn, out) = canvas.endDrawing()
            then(drawn, out)
        }, send: { text in
            canvas.finish()
            let id = canvas.chat, files = try await canvas.drafts()
            do {
                guard canvas.chat == id else { throw AgentTalkChat.Refused() }
                let message = try chat.send(text, files: files)
                canvas.sent(message, as: sender.messages.first { $0.id == message }?.requestID ?? message)
                return message
            } catch {
                files.forEach { $0.removeCopy() }
                throw error
            }
        })
    }
}

extension AstationHubManager {
    /// The agent's repo among those its host has.
    @MainActor func repo(of agent: AgentTerminalController.Opened, host: String?) -> String? {
        host.flatMap { seenRepos.repo(of: agent.name, on: $0) }
    }

    /// The host as people named it.
    @MainActor func hostName(clientID: String, device: String?) -> String {
        guard let client = client(withId: clientID) else { return device.map(name(of:)) ?? "Host" }
        return HostDisplayName.read(client.displayName) ?? client.label
    }
}

import AstationRemote
import Combine
import CoreGraphics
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

/// "Real-time discussion" at the right of the Agents window, one at a time. It goes on whatever page is open, and as a
/// small bar where its panel isn't.
@MainActor
final class ChatTalk: ObservableObject {
    enum Page {
        /// Whether the Station has the voice AI.
        case checking
        /// The owner is asked once per repo.
        case ask
        case refused(String)
        case talk(RemoteTalk)
        /// What was said in earlier ones about a chat.
        case earlier(chat: String, EarlierRounds)
    }

    struct Environment {
        /// Why it can't start now.
        var refusal: () -> String?
        /// The owner's yes for this repo, kept on this Mac.
        var isAllowed: () -> Bool
        var allow: () -> Void
        var isSetUp: () async throws -> Bool
        var make: () throws -> (RemoteTalk, TalkPictures)
        var mac: TalkScreen.Mac
        /// The open chat's.
        var earlier: () -> (chat: String, rounds: EarlierRounds)
    }

    @Published private(set) var page: Page? { didSet { shrinkOrGrow() } }
    @Published private(set) var isShown = false { didSet { shrinkOrGrow() } }
    @Published private(set) var isRunning = false
    /// The small bar stands for it. One that ended by itself waits there with its reason.
    @Published private(set) var isSmall = false
    /// Nothing shows of it but the sound wave, which brings it back.
    private var isHidden = false { didSet { shrinkOrGrow() } }
    /// Another panel took its place, only until another page opens.
    private var comesBack = false
    /// The screen that the discussion on the page shares.
    private(set) var screen: TalkScreen?
    /// The screen the owner looks at, without the small bar.
    var wholeScreen: () -> TalkScreen.Place = { .display(CGMainDisplayID(), bar: nil) }
    /// Something else may stand where it opens.
    var willOpen: () -> Void = {}
    /// Those the running one can be about.
    var chats: TalkChats?

    private let environment: Environment
    private var check: Task<Void, Never>?
    private var watch: AnyCancellable?
    private var cards: AnyCancellable?

    init(_ environment: Environment) { self.environment = environment }

    /// Makes it large again.
    func show() {
        willOpen()
        isShown = page != nil
        isHidden = false
    }

    /// The sound wave was clicked.
    func open() {
        guard !isRunning else { return show() }
        willOpen()
        isShown = true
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

    /// The sound wave was held.
    func openEarlier() {
        guard !isRunning else { return open() }
        willOpen()
        check?.cancel()
        let (chat, rounds) = environment.earlier()
        rounds.more()
        (page, isShown) = (.earlier(chat: chat, rounds), true)
    }

    func allow() {
        environment.allow()
        start()
    }

    private func start() {
        if let refusal = environment.refusal() { return page = .refused(refusal) }
        do {
            let (talk, pictures) = try environment.make()
            screen = TalkScreen(talk: talk, pictures: pictures, mac: environment.mac, wholeScreen: wholeScreen)
            page = .talk(talk)
            isRunning = true
            watch = talk.$state.sink { [weak self] state in
                guard case .over(let why) = state else { return }
                self?.chats?.keep()
                self?.isRunning = false
                // The owner ended it. Any other end stays, with its reason.
                if why.isEmpty { self?.leave() } else { self?.isHidden = false }
            }
            var waiting: Set<Int> = []
            cards = talk.$entries.sink { [weak self] entries in
                let now = Set(entries.filter(\.waits).map(\.id))
                // One that needs the owner isn't hidden.
                if !now.isSubset(of: waiting) { self?.isHidden = false }
                waiting = now
            }
            talk.start(language: Locale.preferredLanguages.first ?? "en")
        } catch { page = .refused(RemoteTalk.problem(RemoteTalkSocket.code(error))) }
    }

    /// Ends it and closes its panel.
    func close() {
        if case .talk(let talk) = page { talk.end() }
        leave()
    }

    /// Before quit or sign-out: ends it while others can still be told.
    func finish(within limit: Duration) async {
        guard case .talk(let talk) = page, isRunning else { return close() }
        await wait(limit) { await talk.finish() }
    }

    /// "Make it small", or its window goes. Nothing to keep before it runs.
    func shrink() {
        comesBack = false
        guard isShown else { return }
        if isRunning { isShown = false } else { leave() }
    }

    /// The small bar's dash. A shared screen has its sign, always.
    func hide() {
        guard isRunning, screen?.shared == nil else { return }
        (comesBack, isHidden, isShown) = (false, true, false)
    }

    /// Another panel opens in its place.
    func giveWay() {
        guard isShown else { return }
        shrink()
        comesBack = isRunning
    }

    /// Another page opens. What wasn't started yet belonged to the one before.
    func pageChanged() {
        if isShown, !isRunning { leave() }
        if comesBack { isShown = true }
        comesBack = false
    }

    /// The user opened this agent's page. The discussion goes along.
    func go(to agent: AgentTerminalController.Opened) {
        guard isRunning, case .talk(let talk) = page, let other = chats?.other(agent) else { return }
        talk.go(to: other)
    }

    func refresh() {
        if isRunning, case .talk(let talk) = page { talk.refresh() }
    }

    func usesCanvas() {
        if isRunning, case .talk(let talk) = page { talk.usesCanvas() }
    }

    private func shrinkOrGrow() {
        let small = if case .talk = page { !isShown && !isHidden } else { false }
        if small != isSmall { isSmall = small }
    }

    private func leave() {
        check?.cancel()
        (watch, cards, chats, comesBack) = (nil, nil, nil, false)
        (page, screen, isShown, isRunning) = (nil, nil, false, false)
        isHidden = false
    }
}

/// Waits for the work, but not longer than this.
@MainActor func wait(_ limit: Duration, for work: @escaping @MainActor () async -> Void) async {
    let (done, end) = AsyncStream<Void>.makeStream()
    Task { await work(); end.finish() }
    Task { try? await Task.sleep(for: limit); end.finish() }
    for await _ in done {}
}

extension RemoteTalk.Entry {
    /// It needs the owner: a message to send, a chat to allow, or a guest who wants the voice AI to hear them.
    var waits: Bool {
        switch item {
        case .allow, .wish: true
        case .card(let card): card.state == .open
        default: false
        }
    }
}

extension RemoteTalkCanvas {
    /// `canvas` has the chat's canvas now, whatever page is open.
    init(_ canvas: @escaping () -> OpenCanvas, chat: AgentTalkChat, sender: ChatFileSender) {
        self.init(isOpen: { canvas().isOpen }, see: { then in
            // Its page may be closed.
            if let messages = chat.messages { canvas().read(messages.all, writing: messages.isWorking) }
            canvas().see(then)
        }, draw: { canvas().draw($0) }, finish: { then in
            let (drawn, out) = canvas().endDrawing()
            then(drawn, out)
        }, send: { text in
            canvas().finish()
            let files = try await canvas().drafts()
            do {
                let message = try chat.send(text, files: files)
                canvas().sent(message, as: sender.messages.first { $0.id == message }?.requestID ?? message)
                return message
            } catch {
                files.forEach { $0.discard() }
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

    /// What the owner allows for a discussion about this agent.
    @MainActor func talkRepo(of agent: AgentTerminalController.Opened) -> String { repo(of: agent, host: device(clientID: agent.clientID)) ?? agent.agentID }

    @MainActor func device(clientID: String) -> String? { client(withId: clientID)?.atemId ?? StationHostSessions.host(clientID: clientID) }

    /// The host as people named it.
    @MainActor func hostName(clientID: String, device: String?) -> String {
        guard let client = client(withId: clientID) else { return device.map(name(of:)) ?? "Host" }
        return HostDisplayName.read(client.displayName) ?? client.label
    }
}

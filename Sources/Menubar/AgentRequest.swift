import AstationRemote
import Foundation

/// What an agent on a host asks the owner for: access to a credential or a connection it sees by name, or something
/// that isn't in the list.
struct AgentRequest: Equatable, Identifiable {
    enum Kind: Equatable {
        /// Access to a named value.
        case credential
        /// Access to what a connection brings.
        case connection
        /// A message to `astation`, for something that has no name yet.
        case need
    }

    /// The owner's answer, as Atem writes it.
    enum Answer: String, CaseIterable {
        case session, repo, group, host, global, denied
    }

    /// What the host says of an answer. `ended`: the request already had an answer, or it ended.
    enum Outcome: Equatable {
        case recorded, ended
    }

    /// The request's id, or the message's.
    let id: String
    let kind: Kind
    /// A reference, a service or an App ID, as the agent wrote it. A message has none.
    var ref = ""
    /// The agent's reason, or its message.
    let why: String
    /// The host it came from.
    let host: String
    /// The asking session. None from a terminal.
    var session: String?
    /// The session's agent: "Claude Code".
    var agent: String?
    /// The session's group and repo, when it has them.
    var group: String?
    var repo: String?
    let createdAt: Date
    /// A day after it was made. A message has none.
    var expiresAt: Date?

    /// What it asks for, as the pages name it: "NPM_TOKEN", "MCP server GitHub".
    var name: String { RemoteMcpServer.label(ref) }

    /// An agent gets its MCP servers at its start, so access for a session that runs already would do nothing.
    var isMcpServer: Bool { name != ref }

    /// "Claude Code on Genie". From a terminal, the host alone.
    func who(hosts: [GroupHost]) -> String { Self.who(agent: agent, host: host, hosts: hosts) }

    static func who(agent: String?, host: String, hosts: [GroupHost]) -> String {
        let host = hosts.first { $0.id == host }?.name ?? host
        return agent.map { "\($0) on \(host)" } ?? host
    }

    /// "Claude Code on Genie asks for NPM_TOKEN", "Claude Code on Truck needs something"
    func title(hosts: [GroupHost]) -> String {
        who(hosts: hosts) + (kind == .need ? " needs something" : " asks for \(name)")
    }

    var quote: String { "“\(why)”" }

    /// A request ends a day after it was made. A message has no end.
    func isOpen(at now: Date) -> Bool { expiresAt.map { $0 > now } ?? true }

    /// Where an approval writes the credential's row. This session's is in the asking host's scope and names the
    /// session. nil for a denial, and for a choice the request carries nothing for.
    func place(_ answer: Answer) -> ConnectionPlace? {
        switch answer {
        case .session: return session == nil || isMcpServer ? nil : .host(host)
        case .repo: return repo.map { .repo($0) }
        case .group: return group.map { .group($0) }
        case .host: return .host(host)
        case .global: return .global
        case .denied: return nil
        }
    }
}

/// How agents' requests are read and answered.
struct AgentRequestStore {
    /// The open requests and messages to Astation on the account's hosts, oldest first, each with its kind.
    var read: () async throws -> [AgentRequest]
    /// An approval writes the credential where `request.place(answer)` says, confirmed with one Touch ID that shows
    /// `reason`, and then tells the host. One the owner doesn't confirm throws `CancellationError`. A denial has no
    /// reason and no Touch ID.
    var answer: (_ request: AgentRequest, _ answer: AgentRequest.Answer, _ reason: String?) async throws -> AgentRequest.Outcome
    /// A message back to the session that said what it needs.
    var reply: (_ request: AgentRequest, _ text: String) async throws -> Void
}

/// The open requests, for the two pages that show them and the sidebar's counts.
@MainActor
final class AgentRequests: ObservableObject {
    /// By its Settings pane.
    enum Page: String {
        case connections, credentials
    }

    static let ended = "That request had already ended: another device answered it first, or its agent stopped."

    @Published private(set) var open: [AgentRequest] = []
    @Published private(set) var busy = false
    /// Why the last answer didn't go.
    @Published var failure: String?
    /// Said when the host answers that the request had already ended.
    @Published var notice: String?
    private let store: AgentRequestStore
    /// Credentials' list of what agents have for one session, which an approval for this session adds to.
    private let sessions: SessionAccesses?
    private let now: () -> Date
    /// Requests answered or ended in this run. A read that began before never brings one back.
    private var settled: Set<String> = []
    /// Reads are numbered, so one that answers after a newer one changes nothing.
    private var reads = 0, shown = 0

    init(store: AgentRequestStore, sessions: SessionAccesses? = nil, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.sessions = sessions
        self.now = now
    }

    /// Every request that waits for the owner. One past its end isn't offered.
    var waiting: [AgentRequest] {
        let now = now()
        return open.filter { $0.isOpen(at: now) }
    }

    /// Connections answers the requests for a connection, and Credentials the rest.
    static func page(_ request: AgentRequest) -> Page { request.kind == .connection ? .connections : .credentials }

    func on(_ page: Page) -> [AgentRequest] { waiting.filter { Self.page($0) == page } }

    /// What the sidebar puts on the page's item.
    func count(on page: Page) -> Int { on(page).count }

    /// A list that can't be read stays as it was.
    func read() async {
        reads += 1
        let read = reads
        guard let requests = try? await store.read(), read > shown else { return }
        shown = read
        open = requests.filter { !settled.contains($0.id) }
    }

    /// Approve where `answer` says, or deny. Once an approval for this session went, the list of those is read again.
    func answer(_ request: AgentRequest, _ answer: AgentRequest.Answer, reason: String?) async {
        let outcome = await send(request) { try await self.store.answer(request, answer, reason) }
        if answer == .session, outcome == .recorded { await sessions?.read() }
    }

    func reply(_ request: AgentRequest, _ text: String) async {
        await send(request) {
            try await self.store.reply(request, text)
            return .recorded
        }
    }

    /// The request leaves the list once its answer went, and when the host says it had already ended, which the
    /// owner is told. One the owner doesn't confirm stays open. nil when the answer didn't go.
    @discardableResult
    private func send(_ request: AgentRequest, _ answer: () async throws -> AgentRequest.Outcome) async -> AgentRequest.Outcome? {
        busy = true
        defer { busy = false }
        do {
            let outcome = try await answer()
            settled.insert(request.id)
            open.removeAll { $0.id == request.id }
            if outcome == .ended { notice = Self.ended }
            return outcome
        } catch is CancellationError {} catch {
            failure = error.localizedDescription
        }
        return nil
    }
}

/// Review…: where the access applies, or Deny.
struct AgentRequestReview: Equatable {
    struct Choice: Equatable, Identifiable {
        let answer: AgentRequest.Answer
        let title: String
        let detail: String
        /// What Touch ID shows.
        let reason: String
        var id: AgentRequest.Answer { answer }
    }

    static let label = "Choose the scope"

    let title: String
    /// Who asks. The text starts with it.
    let who: String
    let text: String
    /// Only what the request carries enough for, and what reaches the asking host.
    let choices: [Choice]
    let hint: String

    /// This session is picked first. A request with no session waits for a choice.
    var initial: AgentRequest.Answer? { choices.first { $0.answer == .session }?.answer }

    init(_ request: AgentRequest, groups: [AccountGroup], hosts: [GroupHost]) {
        let who = request.who(hosts: hosts), value = request.kind == .credential
        let group = groups.first { $0.id == request.group }
        title = "Let agents use \(request.name)?"
        self.who = who
        text = who + " asks for it" + (group.map { " while working in \($0.name)" } ?? "") + ". In its words: \(request.quote)"
        hint = (value ? "With access, an agent can also read the value. " : "Agents never see its key. ")
            + (request.isMcpServer ? "Every agent you start there afterwards gets it, until you remove it."
                : "With any other choice than this session, every agent there can use it until you remove it.")
        choices = AgentRequest.Answer.allCases.compactMap { answer in
            guard let place = request.place(answer) else { return nil }
            let name = ScopedList.name(place, groups: groups, hosts: hosts)
            let detail = ScopedList.who(place, kind: .credential, groups: groups, hosts: hosts)
            let reason = "let agents use \(request.name) in \(name)"
            switch answer {
            case .session:
                return Choice(answer: answer, title: "This session", detail: "Only \(who), until it stops",
                    reason: "let \(who) use \(request.name) until it stops")
            case .repo:
                // A repo's key reaches a host only through a live group that holds the repo and that host.
                guard groups.contains(where: { $0.repos.contains(place.id ?? "") && $0.hosts.contains(request.host) })
                else { return nil }
                return Choice(answer: answer, title: "This Git repo: \(name)", detail: detail, reason: reason)
            case .group:
                // A group this Mac doesn't have can't be named.
                return group == nil ? nil : Choice(answer: answer, title: "This group: \(name)", detail: detail, reason: reason)
            case .host: return Choice(answer: answer, title: "This host: \(name)", detail: detail, reason: reason)
            case .global: return Choice(answer: answer, title: "Every host", detail: detail, reason: reason)
            case .denied: return nil
            }
        }
    }
}

/// Reply…, and what Add Credential… says, to an agent that needs something.
enum AgentReply {
    static let placeholder = "e.g. Use the GitHub registry instead"
    static let hint = "It goes to that agent’s chat. Never put a password or key here. Use Add Credential… instead."
    static let empty = "Write a message first."

    /// "Reply to Claude Code on Truck"
    static func title(_ request: AgentRequest, hosts: [GroupHost]) -> String { "Reply to " + request.who(hosts: hosts) }

    /// The message to send. nil when nothing is written.
    static func text(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// What the agent is told once the credential it needed is saved: "DOCKER_HUB_TOKEN was added for the group
    /// truck-genie".
    static func added(_ item: ScopedItem, groups: [AccountGroup], hosts: [GroupHost]) -> String {
        let name = ScopedList.name(item.scope, groups: groups, hosts: hosts)
        switch item.scope {
        case .repo: return "\(item.name) was added for the Git repo \(name)"
        case .group: return "\(item.name) was added for the group \(name)"
        case .host: return "\(item.name) was added for the host \(name)"
        case .global: return "\(item.name) was added for every host"
        }
    }
}

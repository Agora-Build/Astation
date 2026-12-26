import AtemClient
import Foundation

/// Verified `cred_requested` hints for this custodian (credentials.md "Requests"), as the Station serves them while the
/// app is open. A resolved hint dominates its opens whatever order they arrive in.
@MainActor
public final class RemoteCredRequestHints {
    public enum Event: Equatable, Sendable {
        case open(host: String, CredRequest)
        case resolved(host: String, request: String)
    }

    private let book = PushHintBook()
    private let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider

    public init(device: String, encKeyID: String, provider: AppKeyProvider) {
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
    }

    /// Nil for a repeat, an open after its resolved hint, or an open for another device.
    public func receive(_ json: String, log: MembershipLog, now: UInt64) throws -> Event? {
        let hint = try verifyCredRequestHint(hintJson: json, log: log, nowMs: now, verifier: .client)
        let about = hint.request()
        book.prune(nowMs: now)
        switch hint.state() {
        case .open(let recipient, _, _):
            guard recipient == device, try !book.isCredRequestResolved(request: about) else { return nil }
            // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
            let request = try hint.open(provider: provider, encKeyId: encKeyID, deviceId: device)
            return try book.offerCredRequest(hint: hint) == .accepted ? .open(host: about.hostId, request) : nil
        case .resolved:
            return try book.offerCredRequest(hint: hint) == .accepted ? .resolved(host: about.hostId, request: about.requestId) : nil
        }
    }
}

/// What agents on the account's hosts wait for from the owner, as one manager's app holds it: access to a credential
/// (credentials.md "Requests"), and the messages to Astation of agents that need something (messages-and-tasks.md §4.3).
/// With it, what an approval for one session gave, which ends with the session.
@MainActor
public final class RemoteAgentRequests {
    /// The agent of one session its host still has. While Atem restarts, one that goes on is listed as interrupted.
    public struct Agent: Equatable, Sendable {
        /// "Claude Code", "Codex", or the provider as Atem names it.
        public let name: String
        public let process: String
        public let project: String?
        public let isRunning: Bool

        /// Nil for a session that is over.
        public init?(provider: String, process: String, project: String?, state: String) {
            guard !["exited", "closed", "removed"].contains(state) else { return nil }
            name = ["claude": "Claude Code", "codex": "Codex"][provider] ?? provider
            self.process = process
            self.project = project
            isRunning = state == "running"
        }

        /// A host's agents, by session.
        public static func all(_ sessions: [SessionInfo]) -> [String: Agent] {
            Dictionary(sessions.compactMap { row in
                Agent(provider: row.provider, process: row.processGen, project: row.projectId, state: row.state).map { (row.sessionId, $0) }
            }, uniquingKeysWith: { _, new in new })
        }
    }

    public struct Request: Equatable, Sendable {
        public enum Kind: String, Sendable { case credential, connection, need }

        /// The request's id, or the message's.
        public let id: String
        public let kind: Kind
        public let host: String
        /// What it asks for: a reference, or an App ID. A message has none.
        public let reference: String?
        /// The agent's reason, or its message.
        public let why: String
        /// Nil from a terminal.
        public let session: String?
        public let project: String?
        public let repo: String?
        public let createdAt: UInt64
        /// A message has none.
        public let expiresAt: UInt64?

        /// Where an approval puts the credential's row, with the session it is for. Nil for a denial, and for a choice
        /// the request carries nothing for.
        public func place(_ answer: CredAnswer) -> (place: RemoteConnectionPlace, session: String?)? {
            switch answer {
            case .session: return session.map { (RemoteConnectionPlace(scope: "host", id: host), $0) }
            case .repo: return repo.map { (RemoteConnectionPlace(scope: "repo", id: $0), nil) }
            case .project: return project.map { (RemoteConnectionPlace(scope: "project", id: $0), nil) }
            case .host: return (RemoteConnectionPlace(scope: "host", id: host), nil)
            case .global: return (RemoteConnectionPlace(scope: "global", id: nil), nil)
            case .denied: return nil
            }
        }
    }

    public enum Failure: Error, Equatable, LocalizedError {
        /// The agent that sent the message runs no more.
        case agentStopped
        /// The host answered `busy` each time. What was approved is stored.
        case busy

        public var errorDescription: String? {
            switch self {
            case .agentStopped: return "This agent has stopped."
            case .busy: return "The host is busy. Try again in a moment."
            }
        }
    }

    public struct Environment {
        /// The open channel to a host that lists `host.creds`.
        public var items: @MainActor (_ host: String) -> RemoteHostItems?
        /// A host's agents by session, as last read. Nil before that.
        public var agents: @MainActor (_ host: String) -> [String: Agent]?
        public var store: @MainActor () async throws -> RemoteCredentialStore
        /// The services' connections as they are now, and one item's key.
        public var connections: @MainActor () async throws -> [RemoteAccountConnection]
        public var key: @MainActor (_ id: String) async throws -> RemoteAgoraKey
        /// The open requests or the sessions' access changed.
        public var changed: @MainActor () -> Void
        public var pause: @Sendable (TimeInterval) async -> Void
        public var now: () -> UInt64

        public init(items: @escaping @MainActor (String) -> RemoteHostItems?,
            agents: @escaping @MainActor (String) -> [String: Agent]?,
            store: @escaping @MainActor () async throws -> RemoteCredentialStore,
            connections: @escaping @MainActor () async throws -> [RemoteAccountConnection],
            key: @escaping @MainActor (String) async throws -> RemoteAgoraKey,
            changed: @escaping @MainActor () -> Void = {},
            pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            now: @escaping () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }) {
            self.items = items; self.agents = agents; self.store = store; self.connections = connections; self.key = key
            self.changed = changed; self.pause = pause; self.now = now
        }

        /// No channel and no store.
        public static let none = Environment(items: { _ in nil }, agents: { _ in nil },
            store: { throw RemoteChannelError.notReady }, connections: { [] }, key: { _ in throw RemoteChannelError.notReady })
    }

    /// One host's messages to Astation.
    private struct Needs {
        var entries: [String: ActivityEntry] = [:]
        var texts: [String: String] = [:]
        /// The start of a text, from the message's hint: shown until the host gives the whole.
        var starts: [String: String] = [:]
        /// When a person last wrote to a session: what its agent said before that has its reply.
        var replied: [String: UInt64] = [:]
    }

    /// How long a message with no reply is shown, the longest that Atem's own messages last.
    static let messageLife: UInt64 = 86_400_000
    /// How often a `busy` host is told again, a second apart.
    static let tries = 5
    /// How often a reply looks for a host's agents, a fifth of a second apart.
    static let listReads = 25

    private let device: String
    private let env: Environment
    /// Each host's own list of its open requests.
    private var access: [String: [CredRequest]] = [:]
    private var needs: [String: Needs] = [:]
    /// What was answered or ended here. A read that began before never brings it back.
    private var settled: Set<String> = []
    /// The sessions each host's list last had, once what the gone ones held was taken away.
    private var seen: [String: [String: Agent]] = [:]

    public init(device: String, environment: Environment) {
        self.device = device
        env = environment
    }

    // MARK: Reading

    /// Oldest first.
    public var open: [Request] {
        let now = env.now()
        let asked = access.flatMap { host, requests in
            requests.filter { $0.expiresAt > now }.map { request in
                Request(id: request.requestId, kind: Self.isConnection(request.reference) ? .connection : .credential, host: host,
                    reference: request.reference, why: request.why, session: request.sessionId, project: request.projectId,
                    repo: request.repo, createdAt: request.createdAt, expiresAt: request.expiresAt)
            }
        }
        let said = needs.flatMap { host, needs in
            waiting(host, needs).compactMap { entry in
                (needs.texts[entry.id] ?? needs.starts[entry.id]).map {
                    Request(id: entry.id, kind: .need, host: host, reference: nil, why: $0, session: entry.from.session,
                        project: entry.projectId, repo: nil, createdAt: entry.createdAt, expiresAt: nil)
                }
            }
        }
        return (asked + said).filter { !settled.contains($0.id) }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private static func isConnection(_ reference: String) -> Bool {
        reference.contains(":") || RemoteCredentialStore.isAppID(reference)
    }

    /// A channel to `host` is ready, or this began while one was: its open requests, and the messages in its activity list.
    public func channelReady(_ host: String) {
        guard let items = env.items(host) else { return }
        readActivity(host, items, after: 0)
        agentsChanged(host)
        Task { await read(host) }
    }

    /// The channel's owner hands over what changes after it.
    private func readActivity(_ host: String, _ items: RemoteHostItems, after: UInt64) {
        items.list(project: nil, after: after) { [weak self] answer in
            guard let self, case .success(let page) = answer else { return }
            for entry in page.entries { take(entry, host: host) }
            if page.more, page.next > after { readActivity(host, items, after: page.next) }
        }
    }

    /// The host's own list, over the channel open to it. A request it no longer lists is over.
    public func read(_ host: String) async {
        guard let items = env.items(host), let requests = try? await items.credRequests() else { return }
        listed(requests, host: host)
    }

    private func listed(_ requests: [CredRequest], host: String) {
        guard access[host] ?? [] != requests else { return }
        access[host] = requests
        env.changed()
    }

    public func hinted(_ hint: RemoteCredRequestHints.Event) {
        switch hint {
        case .open(let host, let request):
            let held = access[host] ?? []
            if !held.contains(where: { $0.requestId == request.requestId }) { listed(held + [request], host: host) }
            Task { await read(host) }
        case .resolved(let host, let request):
            settled.insert(request)
            listed((access[host] ?? []).filter { $0.requestId != request }, host: host)
        }
    }

    /// An agent's message with no channel to its host. Once the host's activity list has it, what that says counts.
    public func hinted(_ message: RemoteAstationMessage) {
        guard let session = message.fromSession, !message.text.isEmpty, env.now() < message.createdAt + Self.messageLife else { return }
        let host = message.host.atem_device_id
        needs[host, default: Needs()].starts[message.messageID] = message.text
        if needs[host]?.entries[message.messageID] == nil {
            needs[host]?.entries[message.messageID] = ActivityEntry(seq: 0, id: message.messageID, kind: .message, projectId: nil,
                from: ActivityFrom(sender: "host:" + host, session: session), to: .astation, status: .sent, reason: nil, n: 0,
                createdAt: message.createdAt, changedAt: message.createdAt)
        }
        env.changed()
    }

    /// An entry of `host`'s activity list: a message to Astation, or a person's message to a session, which answers it.
    public func take(_ entry: ActivityEntry, host: String) {
        guard entry.kind == .message else { return }
        switch entry.to {
        case .astation:
            // One from the owner's own terminal has nobody to answer.
            guard entry.from.session != nil, env.now() < entry.createdAt + Self.messageLife else { return }
            needs[host, default: Needs()].entries[entry.id] = entry
            guard let held = needs[host], held.texts[entry.id] == nil, waiting(host, held).contains(entry),
                  let items = env.items(host) else { return env.changed() }
            items.message(id: entry.id) { [weak self] answer in
                guard let self, case .success(let item) = answer, let text = item.content?.text else { return }
                needs[host]?.texts[entry.id] = text
                env.changed()
            }
        case .host(_, let sessions):
            guard entry.from.sender.hasPrefix("member:") else { return }
            for session in sessions {
                needs[host, default: Needs()].replied[session] = max(needs[host]?.replied[session] ?? 0, entry.createdAt)
            }
            if needs[host]?.entries.values.contains(where: { sessions.contains($0.from.session ?? "") }) == true { env.changed() }
        }
    }

    private func waiting(_ host: String, _ needs: Needs) -> [ActivityEntry] {
        let now = env.now(), agents = env.agents(host)
        return needs.entries.values.filter { entry in
            guard let session = entry.from.session, entry.status != .cancelled, now < entry.createdAt + Self.messageLife,
                  entry.createdAt > needs.replied[session] ?? 0 else { return false }
            return agents.map { $0[session]?.isRunning == true } ?? true
        }
    }

    // MARK: Answering

    /// The owner's answer to a request for access, over `items`, the channel to its host. An approval's row is at the
    /// Station, confirmed by the owner, before the host hears of it. For a request the host no longer lists nothing is
    /// written. `busy` is told again: the host recorded nothing then.
    public func answer(_ id: String, _ answer: CredAnswer, over items: RemoteHostItems) async throws -> CredAnswerOutcome {
        guard let request = open.first(where: { $0.id == id }), let reference = request.reference else { return .ended }
        listed(try await items.credRequests(), host: request.host)
        guard access[request.host]?.contains(where: { $0.requestId == id }) == true else { return .ended }
        if answer != .denied {
            guard let (place, session) = request.place(answer) else { throw RemoteChannelError.invalidInput }
            try await env.store().approve(reference, in: place, session: session, connections: env.connections, key: env.key)
        }
        for attempt in 1...Self.tries {
            do {
                let outcome = try await items.answer(request: id, answer)
                settle(id)
                return outcome
            } catch RemoteHostReadError.refused("busy") {
                if attempt < Self.tries { await env.pause(1) }
            }
        }
        throw Failure.busy
    }

    /// The owner's words to the session whose agent needs something.
    public func reply(_ id: String, _ text: String, over items: RemoteHostItems) async throws {
        guard let request = open.first(where: { $0.id == id && $0.kind == .need }), let session = request.session else {
            throw Failure.agentStopped
        }
        // A channel opened for this reply lists the host's agents a moment later.
        for _ in 0..<Self.listReads where env.agents(request.host) == nil { await env.pause(0.2) }
        guard let agents = env.agents(request.host) else { throw RemoteChannelError.notReady }
        guard let agent = agents[session], agent.isRunning else { throw Failure.agentStopped }
        _ = try await items.publish(text, session: session, process: agent.process, device: device)
        settle(id)
    }

    private func settle(_ id: String) {
        settled.insert(id)
        env.changed()
    }

    // MARK: Access for one session

    /// `host`'s list of sessions was read, or changed. What a session that is gone held is taken away with nobody asked.
    public func agentsChanged(_ host: String) {
        guard let agents = env.agents(host) else { return }
        guard let before = seen.updateValue(agents, forKey: host) else { return endGone(host) }
        guard before != agents else { return }
        env.changed()
        if before.keys.contains(where: { agents[$0] == nil }) { endGone(host) }
    }

    private func endGone(_ host: String) {
        Task {
            do {
                let store = try await env.store()
                // The list as it is once the rows are read: a session that has just started keeps what it was given.
                let gone = try await store.sessions().filter { access in
                    access.host == host && env.agents(host).map { $0[access.session] == nil } == true
                }
                guard !gone.isEmpty else { return }
                try await store.end(gone)
                env.changed()
            } catch {
                // Tried again when the list next changes, or is read.
                seen[host] = nil
            }
        }
    }
}

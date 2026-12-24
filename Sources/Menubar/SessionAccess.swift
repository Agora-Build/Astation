import Foundation

/// What one running agent has from an approval for "This session": a credential or a connection, until the agent
/// stops.
struct SessionAccess: Equatable, Identifiable {
    static let title = "For one session"
    static let note = "Ends when the agent stops"

    /// What its store names it by.
    let id: String
    /// The credential or the connection, as the agent asked for it.
    let name: String
    /// The host the agent runs on.
    let host: String
    /// The session's agent: "Claude Code".
    var agent: String?
    /// The session's project, when it has one.
    var project: String?
    /// When the owner approved it.
    let since: Date

    /// "Claude Code on Genie"
    func who(hosts: [ProjectHost]) -> String { AgentRequest.who(agent: agent, host: host, hosts: hosts) }

    /// "Claude Code on Genie · truck-genie · since 21:40". A project this Mac doesn't have is left out.
    func detail(projects: [AccountProject], hosts: [ProjectHost], style: Date.FormatStyle = Date.FormatStyle()) -> String {
        [who(hosts: hosts), projects.first { $0.id == project }?.name, "since " + since.formatted(style.hour().minute())]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// What Remove says once it went.
    func removed(hosts: [ProjectHost]) -> String { "\(who(hosts: hosts)) can’t use \(name) any more" }
}

/// How what agents have for one session is read and removed.
struct SessionAccessStore {
    /// What the running agents on the account's hosts have for their session alone, oldest first.
    var read: () async throws -> [SessionAccess]
    /// Ends it now, as when its agent stops. Nothing is confirmed, and there is no Touch ID.
    var remove: (_ access: SessionAccess) async throws -> Void
}

/// What agents have for one session, for the account's list of credentials.
@MainActor
final class SessionAccesses: ObservableObject {
    @Published private(set) var list: [SessionAccess] = []
    @Published private(set) var busy = false
    /// What the last Remove did.
    @Published var message: String?
    /// Why the last Remove didn't go.
    @Published var failure: String?
    private let store: SessionAccessStore
    /// Reads are numbered, so one that answers after a newer one, or that began before a removal, changes nothing.
    private var reads = 0, shown = 0

    init(store: SessionAccessStore) {
        self.store = store
    }

    /// A list that can't be read stays as it was.
    func read() async {
        reads += 1
        let read = reads
        guard let list = try? await store.read(), read > shown else { return }
        shown = read
        self.list = list
    }

    /// The row goes once the removal went, and the list is read again. One that doesn't go stays.
    func remove(_ access: SessionAccess, hosts: [ProjectHost]) async {
        busy = true
        defer { busy = false }
        do {
            try await store.remove(access)
            list.removeAll { $0.id == access.id }
            message = access.removed(hosts: hosts)
            shown = reads
            await read()
        } catch is CancellationError {} catch {
            failure = error.localizedDescription
        }
    }
}

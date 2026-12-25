import AtemClient
import Foundation

/// The tasks of one host's agents as a phone's chats list them: what the host lists, or on a phone that can't read
/// that list, what the phone sent in this run. An entry has no text, so a task's words are those this phone sent it
/// with, and they are never saved.
@MainActor
public final class RemoteAgentTasks {
    /// A conversation shows at most this many.
    private static let shown = 32

    private let host: String
    private let hiddenKey: String
    private let defaults: UserDefaults
    private var entries: [String: ActivityEntry] = [:]
    private var words: [String: String] = [:]
    /// The tasks deleted on this phone, by ID: their host still lists them.
    private var hidden: Set<String> { didSet { defaults.set(hidden.sorted(), forKey: hiddenKey) } }

    public init(host: RemoteWorkHost, defaults: UserDefaults = .standard) {
        self.host = host.atem_device_id
        self.defaults = defaults
        hiddenKey = "mobile.hidden-tasks." + host.account_id + "." + host.atem_device_id
        hidden = Set(defaults.stringArray(forKey: hiddenKey) ?? [])
    }

    public func lists(_ id: String) -> Bool { entries[id] != nil }

    /// The tasks sent from here that aren't over.
    public var unfinished: [String] {
        words.keys.filter { id in entries[id].map { !itemFinished(kind: .task, status: $0.status) } ?? false }.sorted()
    }

    /// A task this phone just gave an agent. Its host's entry replaces this one.
    public func sent(_ entry: ActivityEntry, words: String) {
        self.words[entry.id] = words
        take(entry)
    }

    /// An entry of the host's activity list. A message, or a task for another host, is not an agent's task here.
    public func take(_ entry: ActivityEntry) {
        guard entry.kind == .task, case .host(let target, _) = entry.to, target == host else { return }
        var entry = entry
        if let held = entries[entry.id] {
            guard entry.status.replaces(held.status, n: entry.n, heldN: held.n) ?? (entry.seq > held.seq) else { return }
            // A host may name no agent for a task none took.
            if entry.sessions.isEmpty { entry.to = held.to }
        }
        entries[entry.id] = entry
    }

    /// The host's answer to a request about one of its tasks.
    public func take(_ item: ItemInfo) {
        guard var entry = entries[item.id] else { return }
        (entry.status, entry.reason, entry.n) = (item.status, item.reason, item.n)
        take(entry)
    }

    /// The host's whole list was read, so an ID it no longer lists needs no hiding.
    public func readAll() {
        hidden.formIntersection(entries.keys)
    }

    /// Delete: this phone stops showing the task. False for one that isn't over.
    public func hide(_ id: String) -> Bool {
        guard let entry = entries[id], itemFinished(kind: .task, status: entry.status) else { return false }
        hidden.insert(id)
        words[id] = nil
        return true
    }

    /// The tasks of one agent for the Flutter bridge, newest first. `device` is this phone's ID.
    public func presentation(session: String, device: String) -> [[String: Any]] {
        entries.values.filter { !hidden.contains($0.id) && $0.sessions.contains(session) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id < $1.id }
            .prefix(Self.shown).map { entry in
                var row = entry.presentation
                row["prompt"] = words[entry.id]
                if entry.from.sender == "member:" + device { row["mine"] = true }
                return row
            }
    }
}

private extension ActivityEntry {
    var sessions: [String] {
        if case .host(_, let sessions) = to { return sessions }
        return []
    }
}

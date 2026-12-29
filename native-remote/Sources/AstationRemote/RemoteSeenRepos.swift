/// The Git repos seen on the account's hosts: a host's workspace listing says which it has, as Git spells them.
public struct RemoteSeenRepos: Equatable, Sendable {
    /// Each host's repos by key, by its newest listing. A host that hasn't answered isn't here.
    public private(set) var byHost: [String: [String: String]] = [:]

    public init() {}

    /// Takes a host's `workspace_list` answer.
    public mutating func read(_ listing: [String: Any], from host: String) {
        guard let workspaces = listing["workspaces"] as? [[String: Any]] else { return }
        // A folder with no remote has a name too, but no group can hold it.
        let labels = workspaces.compactMap { $0["repo"] as? String }.compactMap { label in
            RemoteGroupRepo.key(label).map { ($0, label) }
        }
        byHost[host] = Dictionary(labels, uniquingKeysWith: RemoteGroupRepo.spelling)
    }

    /// Every repo's name as Git spells it, by its key.
    public var names: [String: String] {
        byHost.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: RemoteGroupRepo.spelling) }
    }

    /// Their keys, sorted.
    public var repos: [String] { names.keys.sorted() }

    /// Which of `hosts` have the repo, in their order.
    public func hosts(with repo: String, of hosts: [String]) -> [String] { hosts.filter { byHost[$0]?[repo] != nil } }
}

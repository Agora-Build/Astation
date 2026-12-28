/// The Git repos seen on the account's hosts, for the pages that suggest them. A host's workspace listing says which it
/// has; the account's directory of repos names more, without saying where they are.
public struct RemoteSeenRepos: Equatable, Sendable {
    /// Each host's repos, by its newest listing. A host that hasn't answered isn't here.
    public private(set) var byHost: [String: Set<String>] = [:]
    /// The repos hosts have written memory or vaults for, from `RemoteRowsStore.repoLabels`.
    public var named: Set<String> = []

    public init() {}

    /// Takes a host's `workspace_list` answer.
    public mutating func read(_ listing: [String: Any], from host: String) {
        guard let workspaces = listing["workspaces"] as? [[String: Any]] else { return }
        // A folder with no remote has a key too, but no project can hold it.
        byHost[host] = Set(workspaces.compactMap { $0["project"] as? String }.filter { RemoteProjectRepo.key($0) == $0 })
    }

    /// Every repo a project can hold, sorted.
    public var repos: [String] { byHost.values.reduce(named) { $0.union($1) }.sorted() }

    /// Which of `hosts` have the repo, in their order.
    public func hosts(with repo: String, of hosts: [String]) -> [String] { hosts.filter { byHost[$0]?.contains(repo) == true } }}

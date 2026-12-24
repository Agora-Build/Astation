import AstationRemote
import AtemClient
import Foundation

/// A project on the account: one signed `project_set` entry in the device list. Its repos come from the
/// project's sealed repo document, so Station sees only their digest.
struct AccountProject: Equatable, Identifiable {
    static let reservedAddress = "astation"

    /// A UUID that never changes. A `project_set` with a live ID replaces that project, a rename included.
    let id: String
    /// 1 to 64 characters, under the core's display-name rule.
    var name: String
    /// What senders type in `--to`, made from the name.
    var address: String
    /// Up to 64 paired hosts.
    var hosts: [String]
    var messaging: Bool
    /// Up to 256 remotes in their lowercase form (`github.com/org/repo`), sorted.
    var repos: [String]

    /// "2 hosts · Messaging on"
    var summary: String { "\(Self.counted(hosts.count, "host")) · Messaging \(messaging ? "on" : "off")" }

    /// "2 hosts · 1 repo"
    var detail: String { "\(Self.counted(hosts.count, "host")) · \(Self.counted(repos.count, "repo"))" }

    static func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }

    /// The address a name gives: its ASCII letters and digits, with one hyphen for each run of anything else,
    /// at most 32 characters. nil when nothing is left, or it is the reserved one.
    static func address(from name: String) -> String? {
        let parts = name.unicodeScalars.split { !($0.isASCII && $0.properties.isAlphabetic) && !("0"..."9").contains($0) }
        let joined = String(parts.map { String(String.UnicodeScalarView($0)) }.joined(separator: "-").prefix(32))
        let address = joined.hasSuffix("-") ? String(joined.dropLast()) : joined
        return address.isEmpty || address.lowercased() == reservedAddress ? nil : address
    }

    /// A remote as the repo list keeps it: no scheme, no `.git`, lowercase. nil when nothing is left.
    static func repo(_ input: String) -> String? {
        var repo = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where repo.hasPrefix(scheme) { repo.removeFirst(scheme.count) }
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        return repo.isEmpty ? nil : repo
    }

    /// "agora-build/astation" for a GitHub remote; any other remote in full.
    static func shortName(repo: String) -> String {
        repo.hasPrefix("github.com/") ? String(repo.dropFirst("github.com/".count)) : repo
    }
}

/// How a project is saved: each call is one signed device-list change, confirmed with one Touch ID that
/// shows `reason`. A call the owner doesn't confirm throws `CancellationError`.
struct ProjectSaving {
    /// `project_set`: a new project, or the live one with the same ID replaced. The hosts' missing
    /// messaging keys go into the same change when messaging is on.
    var set: (_ project: AccountProject, _ reason: String) async throws -> Void
    /// `project_remove`.
    var remove: (_ project: String, _ reason: String) async throws -> Void
}

/// A paired host as the Projects page shows it.
struct ProjectHost: Equatable, Identifiable {
    static let cannotJoin = "Connect it once to add it to a project"

    let id: String
    /// The host's own name, else its ID. Sentences use it.
    let name: String
    /// The row's title, as every host list writes it.
    let label: String
    /// "Paired on …"
    let pairing: String
    let status: RemoteHostStatus?
    /// Its messaging key is on the device list.
    let hasKey: Bool

    /// A host this Mac or Station reaches can give a missing messaging key.
    var canJoin: Bool { hasKey || (status != nil && status != .offline) }

    var detail: String { canJoin ? pairing : "\(pairing) · \(Self.cannotJoin)" }

    /// The device list's hosts among the host list's rows, in their order.
    static func hosts(_ rows: [AtemClientListModel.HostRow], name: (String) -> String?, keys: Set<String>) -> [ProjectHost] {
        rows.compactMap { row in
            row.pairing.map { ProjectHost(id: row.atemId, name: HostDisplayName.read(name(row.atemId)) ?? row.atemId,
                label: row.label, pairing: $0, status: row.status, hasKey: keys.contains(row.atemId)) }
        }
    }
}

/// The hosts and repos ticked on a project's page, until they're saved.
struct ProjectDraft: Equatable {
    var hosts: [String]
    var repos: [String]

    init(_ project: AccountProject) {
        hosts = project.hosts
        repos = project.repos
    }

    init(hosts: [String], repos: [String]) {
        self.hosts = hosts
        self.repos = repos
    }

    /// Whether saving it changes the project's hosts or repos. Their order isn't a change.
    func changes(_ project: AccountProject) -> Bool {
        Set(hosts) != Set(project.hosts) || Set(repos) != Set(project.repos)
    }

    mutating func tick(_ host: String, _ on: Bool) {
        hosts.removeAll { $0 == host }
        if on { hosts.append(host) }
    }

    mutating func add(repo: String) {
        if !repos.contains(repo) { repos = (repos + [repo]).sorted() }
    }
}

/// What a sheet's field gives: a change to save with its Touch ID reason, or why not.
enum ProjectEdit: Equatable {
    case save(AccountProject, reason: String)
    case refused(String)
}

enum ProjectPage {
    static let noProjects = "No projects yet."
    static let empty = "Add a project to group hosts and repos, and let those hosts message each other."
    static let noName = "Give the project a name."
    static let nameTaken = "A project with that name already exists."
    static let noAddress = "Senders type the name in --to, so it needs letters or digits from A to Z and 0 to 9, and it can’t be “astation”."
    static let needsTwoHosts = "Pick at least two hosts to turn on messaging, or untick it."
    static let renameText = "Senders use this name in --to. Nothing else changes."
    static let deleteText = "Its hosts stay paired and its repos aren’t touched."

    /// "Truck", "Truck and Genie", "Truck, Genie and Mac mini"
    static func names(_ names: [String]) -> String {
        names.count <= 2 ? names.joined(separator: " and ") : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    static func names(_ ids: [String], in hosts: [ProjectHost]) -> String {
        names(ids.map { id in hosts.first { $0.id == id }?.name ?? id })
    }

    /// Every paired host, with an offline one only once asked for or when it's ticked.
    static func shown(_ hosts: [ProjectHost], draft: ProjectDraft, showOffline: Bool) -> [ProjectHost] {
        hosts.filter { showOffline || $0.status != .offline || draft.hosts.contains($0.id) }
    }

    /// Hosts the Add Project sheet offers: an offline one only with its messaging key on file.
    static func offered(_ hosts: [ProjectHost]) -> [ProjectHost] {
        hosts.filter { $0.status != .offline || $0.hasKey }
    }

    /// "Unsaved: Adding Genie, removing 1 repo." nil when the draft is the project.
    static func unsaved(_ project: AccountProject, draft: ProjectDraft, hosts: [ProjectHost]) -> String? {
        let addedHosts = draft.hosts.filter { !project.hosts.contains($0) }
        let removedHosts = project.hosts.filter { !draft.hosts.contains($0) }
        let addedRepos = draft.repos.filter { !project.repos.contains($0) }.count
        let removedRepos = project.repos.filter { !draft.repos.contains($0) }.count
        var parts: [String] = []
        if !addedHosts.isEmpty { parts.append("adding " + names(addedHosts, in: hosts)) }
        if !removedHosts.isEmpty { parts.append("removing " + names(removedHosts, in: hosts)) }
        if addedRepos > 0 { parts.append("adding " + AccountProject.counted(addedRepos, "repo")) }
        if removedRepos > 0 { parts.append("removing " + AccountProject.counted(removedRepos, "repo")) }
        let text = parts.joined(separator: ", ")
        return text.isEmpty ? nil : "Unsaved: " + text.prefix(1).uppercased() + text.dropFirst() + "."
    }

    /// The Messaging section's sentence.
    static func messaging(_ project: AccountProject, draft: ProjectDraft, hosts: [ProjectHost]) -> String {
        if project.messaging {
            return names(project.hosts, in: hosts) + " can send each other messages and tasks. Controlled here, with nothing "
                + "to set on the hosts. Encrypted to the receiving host; Station only relays it."
        }
        return draft.hosts.count < 2 ? "Tick at least two hosts above, then enable messaging."
            : "Let \(names(draft.hosts, in: hosts)) send each other messages and tasks."
    }

    /// "github.com/agora-build/astation · checked out on Truck, Genie". The hosts are left out until any repo report exists.
    static func repoDetail(_ repo: String, draft: ProjectDraft, hosts: [ProjectHost], seen: [String: [String]]) -> String {
        guard !seen.isEmpty else { return repo }
        let on = (seen[repo] ?? []).filter(draft.hosts.contains)
        return repo + " · " + (on.isEmpty ? "not checked out on these hosts yet"
            : "checked out on " + on.map { id in hosts.first { $0.id == id }?.name ?? id }.joined(separator: ", "))
    }

    /// `truck-genie/Genie-1a2b/astation`: the project, a host in it and a repo, as a sender types them.
    static func example(_ project: AccountProject, draft: ProjectDraft) -> String? {
        guard let host = draft.hosts.dropFirst().first ?? draft.hosts.first, let repo = draft.repos.first else { return nil }
        return [project.address, host, repo.split(separator: "/").last.map(String.init) ?? repo].joined(separator: "/")
    }

    /// The Add Project sheet's Create with Touch ID.
    static func create(name: String, hosts: [String], repos: [String], messaging: Bool, existing: [AccountProject],
        id: String = UUID().uuidString.lowercased()) -> ProjectEdit {
        switch named(name, existing: existing) {
        case .failure(let refusal): return .refused(refusal.text)
        case .success(let (name, address)):
            if messaging, hosts.count < 2 { return .refused(needsTwoHosts) }
            return .save(AccountProject(id: id, name: name, address: address, hosts: hosts, messaging: messaging,
                repos: repos.sorted()), reason: "create the project “\(name)”")
        }
    }

    /// Rename Project…: the address follows the name.
    static func rename(_ project: AccountProject, to name: String, existing: [AccountProject]) -> ProjectEdit {
        switch named(name, existing: existing.filter { $0.id != project.id }) {
        case .failure(let refusal): return .refused(refusal.text)
        case .success(let (name, address)):
            var renamed = project
            renamed.name = name
            renamed.address = address
            return .save(renamed, reason: "rename \(project.name) to \(name)")
        }
    }

    static func deleteReason(_ project: AccountProject) -> String { "delete \(project.name)" }

    private struct Refusal: Error { let text: String }

    private static func named(_ input: String, existing: [AccountProject]) -> Result<(name: String, address: String), Refusal> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(Refusal(text: noName)) }
        guard let name = displayNameCheck(input: trimmed).displayName else { return .failure(Refusal(text: MacDeviceName.refusal)) }
        guard let address = AccountProject.address(from: name) else { return .failure(Refusal(text: noAddress)) }
        // The device list compares addresses ignoring ASCII case.
        guard !existing.contains(where: { $0.name.lowercased() == name.lowercased() || $0.address.lowercased() == address.lowercased() })
        else { return .failure(Refusal(text: nameTaken)) }
        return .success((name, address))
    }
}

/// One signed change to a project's hosts, repos or messaging, as its sheet states it.
struct ProjectSave: Equatable, Identifiable {
    enum Mode: Equatable { case changes, enable, turnOff }

    struct Line: Equatable, Identifiable {
        enum Mark: Equatable { case kept, added, removed }
        let mark: Mark
        let title: String
        var note: String? = nil
        var status: RemoteHostStatus? = nil
        var id: String { title }
    }

    static let note = "One Touch ID signs everything as one change."
    static let keyOnFile = "Messaging key on file"
    static let keyFetched = "Key fetched from the host over its verified link"
    static let leaves = "Leaves the project. It stays paired."

    let mode: Mode
    let title: String
    let text: String
    let lines: [Line]
    let button: String
    let reason: String
    /// What the change saves.
    let project: AccountProject
    var id: String { title }

    init(_ project: AccountProject, draft: ProjectDraft, mode: Mode, hosts: [ProjectHost]) {
        // Messaging needs two hosts, so fewer turns it off.
        let messaging = (mode == .enable || (mode == .changes && project.messaging)) && draft.hosts.count >= 2
        var saved = project
        saved.hosts = draft.hosts
        saved.repos = draft.repos
        saved.messaging = messaging
        self.mode = mode
        self.project = saved
        let names = ProjectPage.names(draft.hosts, in: hosts)
        switch mode {
        case .enable:
            title = "Enable messaging in \(project.name)"
            reason = "turn on messaging in \(project.name)"
        case .turnOff:
            title = "Turn off messaging in \(project.name)"
            reason = "turn off messaging in \(project.name)"
        case .changes:
            title = "Save changes to \(project.name)"
            reason = "update \(project.name)"
        }
        if mode == .turnOff {
            text = ProjectPage.names(project.hosts, in: hosts)
                + " will stop accepting messages and tasks from each other. The project and its hosts stay."
        } else if project.messaging, !messaging {
            text = "Messaging turns off, because it needs at least two hosts."
        } else if messaging {
            text = names + " will be able to send each other messages and tasks. Each host gets the others’ public keys "
                + "from your signed device list."
        } else {
            text = "These hosts and repos will make up the project."
        }
        button = mode == .turnOff ? "Turn Off with Touch ID" : "Continue with Touch ID"
        func host(_ id: String) -> ProjectHost? { hosts.first { $0.id == id } }
        var lines: [Line] = []
        if mode != .turnOff {
            lines += draft.hosts.map { id in
                Line(mark: project.hosts.contains(id) ? .kept : .added, title: host(id)?.label ?? id,
                    note: messaging ? (host(id)?.hasKey == true ? Self.keyOnFile : Self.keyFetched) : nil, status: host(id)?.status)
            }
        }
        lines += project.hosts.filter { !draft.hosts.contains($0) }.map {
            Line(mark: .removed, title: host($0)?.label ?? $0, note: Self.leaves)
        }
        lines += draft.repos.filter { !project.repos.contains($0) }.map { Line(mark: .added, title: $0) }
        lines += project.repos.filter { !draft.repos.contains($0) }.map { Line(mark: .removed, title: $0) }
        self.lines = lines
    }
}

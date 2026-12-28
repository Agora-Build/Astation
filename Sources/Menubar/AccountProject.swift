import AstationRemote
import AtemClient
import Foundation
import Observation

/// A project on the account: one signed `project_set` entry in the device list. Its repos come from the
/// project's sealed repo document, so Station sees only their digest.
struct AccountProject: Equatable, Identifiable {
    static let reservedAddress = "astation"
    /// The device list's bounds: hosts in a project, live projects on an account, and repos in a project's document.
    static let maxHosts = 64, maxProjects = 64, maxRepos = 256

    /// A UUID that never changes. A `project_set` with a live ID replaces that project, a rename included.
    let id: String
    /// 1 to 64 characters, under the core's display-name rule.
    var name: String
    /// What senders type in `--to`, made from the name.
    var address: String
    /// Up to 64 paired hosts.
    var hosts: [String]
    var messaging: Bool
    /// Up to 256 repo keys (`github.com/org/repo`), sorted.
    var repos: [String]
    /// What its store read it at, passed back with a change so that one made elsewhere since isn't overwritten.
    /// nil for a project that isn't saved yet.
    var revision: String?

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

    /// A Git remote's repo key, as the shared core makes it: `<host>/<path>` in lowercase, without credentials, port
    /// or `.git`. nil for an input the core gives no key for, and for a `local:` key, which names a folder with no
    /// remote.
    static func repo(_ input: String) -> String? { RemoteProjectRepo.key(input) }

    /// A repo's name as Git spells it, "github.com/Agora-Build/Astation". Its key until that is read, or when neither its
    /// project nor the account's directory has it.
    static func label(repo: String) -> String { RepoLabels.shared.byKey[repo] ?? repo }

    /// "Agora-Build/Astation" for a GitHub remote; any other remote in full.
    static func shortName(repo: String) -> String {
        repo.hasPrefix("github.com/") ? String(label(repo: repo).dropFirst("github.com/".count)) : label(repo: repo)
    }
}

/// The repos' names as Git spells them, by key, from the projects' documents and the account's directory of repos. For
/// showing, and for a project's next document: a view that uses one follows it.
@Observable
final class RepoLabels {
    static let shared = RepoLabels()
    var byKey: [String: String] = [:]

    func add(_ names: [String: String]) {
        let all = byKey.merging(names, uniquingKeysWith: RemoteProjectRepo.spelling)
        if all != byKey { byKey = all }
    }
}

/// What a save throws when the `revision` it was given is no longer the newest: another device changed it first.
struct StaleRevision: Error {
    static let text = "This changed on another device. Check it and try again."
}

/// What becomes of a deleted project's memory and vaults. Its credentials are always deleted.
enum ProjectMemory: Equatable, CaseIterable {
    case moveToGlobal, delete

    var label: String {
        switch self {
        case .moveToGlobal: return "Move its memory and vaults to Global"
        case .delete: return "Delete its memory and vaults too"
        }
    }
}

/// How a project is saved: each call is a signed device-list change, confirmed with one Touch ID that shows
/// `reason`. A call the owner doesn't confirm throws `CancellationError`, and one whose project changed
/// since its `revision` throws `StaleRevision`.
struct ProjectSaving {
    /// `project_set`: a new project, or the live one with the same ID replaced. When messaging is on, each
    /// host's missing messaging key is signed before it, as an entry of its own under the same confirmation.
    var set: (_ project: AccountProject, _ reason: String) async throws -> Void
    /// `project_remove`. Memory and vaults to keep are moved to Global before it is signed.
    var remove: (_ project: AccountProject, _ memory: ProjectMemory, _ reason: String) async throws -> Void
    /// Reads the projects again.
    var refresh: () async throws -> Void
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

/// What the owner did on a project's page, until it's saved: the hosts and repos added and removed. It is applied
/// to the project as it now is, so a change made on another device meanwhile isn't undone.
struct ProjectDraft: Equatable {
    private(set) var addedHosts: [String] = []
    private(set) var removedHosts: [String] = []
    private(set) var addedRepos: [String] = []
    private(set) var removedRepos: [String] = []

    var isEmpty: Bool { addedHosts.isEmpty && removedHosts.isEmpty && addedRepos.isEmpty && removedRepos.isEmpty }

    /// The draft as it applies now: without a host added that is no longer paired or is already in the project,
    /// or one removed that is already gone, and the same for repos.
    func current(for project: AccountProject, paired: [String]) -> ProjectDraft {
        var draft = self
        draft.addedHosts.removeAll { !paired.contains($0) || project.hosts.contains($0) }
        draft.removedHosts.removeAll { !project.hosts.contains($0) }
        draft.addedRepos.removeAll { project.repos.contains($0) }
        draft.removedRepos.removeAll { !project.repos.contains($0) }
        return draft
    }

    /// The project's hosts that stay, then the ones added.
    func hosts(in project: AccountProject) -> [String] {
        project.hosts.filter { !removedHosts.contains($0) } + addedHosts.filter { !project.hosts.contains($0) }
    }

    func repos(in project: AccountProject) -> [String] {
        Set(project.repos).subtracting(removedRepos).union(addedRepos).sorted()
    }

    /// Ticking a host back to what the project has leaves nothing to save.
    mutating func tick(_ host: String, _ on: Bool, in project: AccountProject) {
        addedHosts.removeAll { $0 == host }
        removedHosts.removeAll { $0 == host }
        guard on != project.hosts.contains(host) else { return }
        if on { addedHosts.append(host) } else { removedHosts.append(host) }
    }

    mutating func keep(repo: String, _ on: Bool, in project: AccountProject) {
        addedRepos.removeAll { $0 == repo }
        removedRepos.removeAll { $0 == repo }
        guard on != project.repos.contains(repo) else { return }
        if on { addedRepos.append(repo) } else { removedRepos.append(repo) }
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
    static let badRepo = "Enter a Git remote such as github.com/owner/repo."
    static let tooManyProjects = "An account can have 64 projects. Delete one before you add another."
    static let tooManyHosts = "A project can have 64 hosts at most."
    static let tooManyRepos = "A project can have 256 repos at most."

    /// What Delete Project… says. `credentials` is how many the project has, nil when they couldn't be read.
    static func deleteText(credentials: Int?) -> String {
        "Its hosts stay paired and its repos aren’t touched. " + (credentials.map {
            "Its \(AccountProject.counted($0, "credential")) \($0 == 1 ? "is" : "are") deleted."
        } ?? "Its credentials are deleted.")
    }

    /// Why a project can't have this many hosts or repos. nil when it can.
    static func overLimit(hosts: Int, repos: Int) -> String? {
        hosts > AccountProject.maxHosts ? tooManyHosts : repos > AccountProject.maxRepos ? tooManyRepos : nil
    }

    /// "Truck", "Truck and Genie", "Truck, Genie and Mac mini"
    static func names(_ names: [String]) -> String {
        names.count <= 2 ? names.joined(separator: " and ") : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    static func names(_ ids: [String], in hosts: [ProjectHost]) -> String {
        names(ids.map { id in hosts.first { $0.id == id }?.name ?? id })
    }

    /// Every paired host, with an offline one only once asked for or when it's ticked.
    static func shown(_ hosts: [ProjectHost], ticked: [String], showOffline: Bool) -> [ProjectHost] {
        hosts.filter { showOffline || $0.status != .offline || ticked.contains($0.id) }
    }

    /// Hosts the Add Project sheet offers: an offline one only with its messaging key on file.
    static func offered(_ hosts: [ProjectHost]) -> [ProjectHost] {
        hosts.filter { $0.status != .offline || $0.hasKey }
    }

    /// "Unsaved: Adding Genie, removing 1 repo." nil when the draft changes nothing.
    static func unsaved(_ draft: ProjectDraft, hosts: [ProjectHost]) -> String? {
        var parts: [String] = []
        if !draft.addedHosts.isEmpty { parts.append("adding " + names(draft.addedHosts, in: hosts)) }
        if !draft.removedHosts.isEmpty { parts.append("removing " + names(draft.removedHosts, in: hosts)) }
        if !draft.addedRepos.isEmpty { parts.append("adding " + AccountProject.counted(draft.addedRepos.count, "repo")) }
        if !draft.removedRepos.isEmpty { parts.append("removing " + AccountProject.counted(draft.removedRepos.count, "repo")) }
        let text = parts.joined(separator: ", ")
        return text.isEmpty ? nil : "Unsaved: " + text.prefix(1).uppercased() + text.dropFirst() + "."
    }

    /// The Messaging section's sentence.
    static func messaging(_ project: AccountProject, ticked: [String], hosts: [ProjectHost]) -> String {
        if project.messaging {
            return names(project.hosts, in: hosts) + " can send each other messages and tasks. Controlled here, with nothing "
                + "to set on the hosts. Encrypted to the receiving host; Station only relays it."
        }
        return ticked.count < 2 ? "Tick at least two hosts above, then enable messaging."
            : "Let \(names(ticked, in: hosts)) send each other messages and tasks."
    }

    /// "github.com/Agora-Build/Astation · checked out on Truck, Genie". That it is on none is said once they all reported.
    static func repoDetail(_ repo: String, ticked: [String], hosts: [ProjectHost], seen: RemoteSeenRepos) -> String {
        let on = seen.hosts(with: repo, of: ticked), label = AccountProject.label(repo: repo)
        if !on.isEmpty { return label + " · checked out on " + list(on, in: hosts) }
        let reported = !ticked.isEmpty && ticked.allSatisfy { seen.byHost[$0] != nil }
        return reported ? label + " · not checked out on these hosts yet" : label
    }

    /// Under a repo that Add Project offers. The account's directory names some without saying where they are.
    static func seenOn(_ repo: String, hosts: [ProjectHost], seen: RemoteSeenRepos) -> String {
        let on = seen.hosts(with: repo, of: hosts.map(\.id))
        return on.isEmpty ? "Used on your hosts" : "Seen on " + list(on, in: hosts)
    }

    private static func list(_ ids: [String], in hosts: [ProjectHost]) -> String {
        ids.map { id in hosts.first { $0.id == id }?.name ?? id }.joined(separator: ", ")
    }

    /// `truck-genie/Genie-1a2b/Astation`: the project, a host in it and a repo, as a sender types them.
    static func example(_ project: AccountProject, ticked: [String], repos: [String]) -> String? {
        guard let host = ticked.dropFirst().first ?? ticked.first,
              let repo = repos.first.map(AccountProject.label(repo:)) else { return nil }
        return [project.address, host, repo.split(separator: "/").last.map(String.init) ?? repo].joined(separator: "/")
    }

    /// The Add Project sheet's Create with Touch ID.
    static func create(name: String, hosts: [String], repos: [String], messaging: Bool, existing: [AccountProject],
        id: String = UUID().uuidString.lowercased()) -> ProjectEdit {
        guard existing.count < AccountProject.maxProjects else { return .refused(tooManyProjects) }
        switch named(name, existing: existing) {
        case .failure(let refusal): return .refused(refusal.text)
        case .success(let (name, address)):
            if messaging, hosts.count < 2 { return .refused(needsTwoHosts) }
            if let refusal = overLimit(hosts: hosts.count, repos: repos.count) { return .refused(refusal) }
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

    /// What says that a host was paired and the project chosen with it wasn't fully saved.
    @MainActor static func notAdded(_ host: String, to project: String, _ error: Error) -> (title: String, text: String) {
        if error as? AccountProjectsError == .credentialsNotUpdated {
            return (AtemCredentialService.notUpdatedTitle, error.localizedDescription)
        }
        let text = "\(host) is paired, but it wasn’t added to \(project)."
        let reason: String?
        switch error {
        case is CancellationError: reason = nil
        case is StaleRevision: reason = StaleRevision.text
        default: reason = error.localizedDescription
        }
        return ("Couldn’t Add \(host) to \(project)", [text, reason].compactMap { $0 }.joined(separator: " "))
    }

    static func deleteReason(_ project: AccountProject, memory: ProjectMemory) -> String {
        "delete \(project.name) " + (memory == .moveToGlobal ? "and move its memory and vaults to Global" : "with its memory and vaults")
    }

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

    static let note = "One Touch ID signs everything."
    static let offlineDevice = "Offline · catches up later"
    static let keyOnFile = "Messaging key on file"
    static let keyFetched = "Key fetched from the host over its verified link"
    static let leaves = "Leaves the project. It stays paired."

    /// What an added host gets. nil: the project's credentials couldn't be read.
    static func joins(getting credentials: Int?) -> String {
        guard let credentials else { return "Gets the project’s credentials, memory and vaults" }
        return credentials == 0 ? "Gets the project’s memory and vaults"
            : "Gets \(credentials) project credential\(credentials == 1 ? "" : "s"), and the project’s memory and vaults"
    }

    /// What a leaving host's line says, with the project's credentials it could read.
    static func leaves(reading credentials: [String]) -> String {
        credentials.isEmpty ? leaves : "\(leaves) It could read \(credentials.joined(separator: ", ")): change "
            + "\(credentials.count == 1 ? "it" : "them") at the provider if you don’t trust this host."
    }

    let mode: Mode
    let title: String
    let text: String
    let lines: [Line]
    let button: String
    let reason: String
    /// What the change saves.
    let project: AccountProject
    /// Why it can't be saved. nil when it can.
    let refusal: String?
    var id: String { title }

    /// Save Changes… and Enable Messaging… sign the draft, and their sheet lists it. Turn Off… lists nothing, so
    /// it changes messaging on the project as it is saved and leaves the draft alone. `credentials` are the names
    /// of the project's own, or nil when they couldn't be read.
    init(_ project: AccountProject, draft: ProjectDraft = ProjectDraft(), mode: Mode, hosts: [ProjectHost],
        credentials: [String]? = []) {
        let draft = mode == .turnOff ? ProjectDraft() : draft.current(for: project, paired: hosts.map(\.id))
        let members = draft.hosts(in: project)
        // Messaging needs two hosts, so fewer turns it off.
        let messaging = (mode == .enable || (mode == .changes && project.messaging)) && members.count >= 2
        var saved = project
        saved.hosts = members
        saved.repos = draft.repos(in: project)
        saved.messaging = messaging
        self.mode = mode
        self.project = saved
        refusal = ProjectPage.overLimit(hosts: members.count, repos: saved.repos.count)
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
            text = ProjectPage.names(members, in: hosts) + " will be able to send each other messages and tasks. Each host "
                + "gets the others’ public keys from your signed device list."
        } else {
            text = "These hosts and repos will make up the project."
        }
        button = mode == .turnOff ? "Turn Off with Touch ID" : "Continue with Touch ID"
        func host(_ id: String) -> ProjectHost? { hosts.first { $0.id == id } }
        var lines: [Line] = []
        if mode != .turnOff {
            lines += members.map { id in
                let kept = project.hosts.contains(id)
                let notes = [messaging ? (host(id)?.hasKey == true ? Self.keyOnFile : Self.keyFetched) : nil,
                    kept ? nil : Self.joins(getting: credentials?.count)].compactMap { $0 }
                return Line(mark: kept ? .kept : .added, title: host(id)?.label ?? id,
                    note: notes.isEmpty ? nil : notes.joined(separator: "\n"), status: host(id)?.status)
            }
        }
        lines += draft.removedHosts.map {
            Line(mark: .removed, title: host($0)?.label ?? $0, note: Self.leaves(reading: credentials ?? []))
        }
        lines += draft.addedRepos.sorted().map { Line(mark: .added, title: $0) }
        lines += draft.removedRepos.sorted().map { Line(mark: .removed, title: $0) }
        self.lines = lines
    }
}

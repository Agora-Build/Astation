import AstationRemote
import AtemClient
import Foundation

/// A credential, a fact or a vault. Each is in exactly one of Atem's four scopes.
struct ScopedItem: Equatable, Identifiable {
    enum Kind: Equatable, CaseIterable {
        case credential, fact, vault

        var addButton: String {
            switch self {
            case .credential: return "Add Credential…"
            case .fact: return "Add Fact…"
            case .vault: return "New Vault…"
            }
        }

        var deleteButton: String {
            switch self {
            case .credential: return "Delete Credential…"
            case .fact: return "Delete Fact…"
            case .vault: return "Delete Vault…"
            }
        }

        /// What a group's tab says of its list.
        func lead(group: String) -> String {
            switch self {
            case .credential:
                return "Keys and passwords agents in \(group) can use. The closest scope wins: Git repo, group, host, then Global."
            case .fact: return "Facts agents in \(group) are told. They see every scope that applies to them."
            case .vault:
                return "Shared notes agents in \(group) can read and add to. They see every scope that applies to them."
            }
        }
    }

    /// What its store names it by. Empty until it is saved.
    var id = ""
    let kind: Kind
    /// A credential's name, a fact's text, or what a vault is for.
    var name: String
    /// What agents should use a credential for. Every host reads it.
    var description = ""
    /// What its store knows of it: "Version 2 · last used by Genie at 21:40".
    var detail = ""
    var scope: ConnectionPlace
    /// Groups a credential with the other keys for one service.
    var service: String?
    /// Agents that ask for its service without a name get this one.
    var isDefault = false
}

extension ConnectionPlace {
    /// Whether a group's agents get what is kept here.
    func applies(to group: AccountGroup) -> Bool {
        switch self {
        case .global: return true
        case .group(let id): return id == group.id
        case .host(let id): return group.hosts.contains(id)
        case .repo(let repo): return group.repos.contains(repo)
        }
    }
}

/// One change to the scoped lists.
enum ScopedChange: Equatable {
    /// A new item, with a credential's value.
    case add(ScopedItem, value: String?)
    /// Change Value…: the credential's new value takes the place of the old one. Everything else about it stays.
    case changeValue(ScopedItem, value: String)
    /// Change Scope…: the item leaves its scope for another.
    case move(ScopedItem, to: ConnectionPlace)
    /// Copy To…: a separate item in another scope. A credential's copy is no service's default.
    case copy(ScopedItem, to: ConnectionPlace)
    /// The credential becomes its service's default, in place of any other.
    case makeDefault(ScopedItem)
    case delete(ScopedItem)

    var item: ScopedItem {
        switch self {
        case .add(let item, _), .changeValue(let item, _), .move(let item, _), .copy(let item, _), .makeDefault(let item), .delete(let item):
            return item
        }
    }
}

/// How the scoped lists are read and saved. A credential change is confirmed with one Touch ID that shows `reason`,
/// and one the owner doesn't confirm throws `CancellationError`. A fact or a vault has no reason and is saved at once.
/// One that is gone since the read throws `StaleRevision`.
struct ScopedItemStore {
    /// Every item of a kind on the account, in every scope.
    var read: (_ kind: ScopedItem.Kind) async throws -> [ScopedItem]
    var save: (_ change: ScopedChange, _ reason: String?) async throws -> Void
    /// Whether the account's credentials weren't fully updated after a change to its hosts or groups. `finish`
    /// updates them, once the owner confirms it.
    var unfinished: () async throws -> Bool = { false }
    var finish: () async throws -> Void = {}
    /// Deletes the account's credentials, once the owner confirms it, when no device can open them any more
    /// (`RemoteCredentialError.takeoverRequired`), and gives the hosts new keys.
    var startOver: () async throws -> Void = {}
}

/// What a sheet gives: a change to save, with a credential's Touch ID reason, or why not.
enum ScopedEdit: Equatable {
    case save(ScopedChange, reason: String?)
    case refused(String)
}

enum ScopedList {
    static let unfinished = "Credentials weren’t fully updated after a change to your hosts or groups."
    static let allCredentials = "Everything agents can ask to use. Every host sees the names and descriptions. "
        + "Values go only where you give access."
    static let nothing = "Nothing in this scope."
    static let fromConnections = "From connections"
    static let connectionsNote = "Agents use these and never see the key"
    static let named = "Named by you"
    static let noAccess = "No access yet"
    static let everyHost = "Every paired host"

    /// Whether a list that couldn't be read offers Start Over…: no device can open the credentials any more. It deletes
    /// those of every scope, so a group's tab only says why there are none.
    static func startsOver(_ error: Error, in group: AccountGroup? = nil) -> Bool {
        guard case RemoteCredentialError.takeoverRequired = error else { return false }
        return group == nil
    }

    /// Why the list couldn't be read. A group's tab names the page that offers Start Over….
    static func unread(_ error: Error, in group: AccountGroup?) -> String {
        guard group != nil, startsOver(error) else { return error.localizedDescription }
        return "The devices that could open this account’s saved credentials are gone. Start over in Settings › Credentials."
    }

    /// The scope filter: All, then each scope as Atem writes it, in the list's order.
    static let filters: [(scope: String?, label: String)] = [(nil, "All"), ("repo", "Git repo"), ("group", "Group"),
        ("host", "Host"), ("global", "Global")]

    /// "Git repo", "Group", "Host" or "Global".
    static func label(_ scope: ConnectionPlace) -> String {
        filters.first { $0.scope == scope.scope }?.label ?? ""
    }

    /// A scope as sentences name it: "Global", the group's or the host's name, or the repo's short name.
    static func name(_ scope: ConnectionPlace, groups: [AccountGroup], hosts: [GroupHost]) -> String {
        switch scope {
        case .global: return "Global"
        case .group(let id): return groups.first { $0.id == id }?.name ?? id
        case .host(let id): return hosts.first { $0.id == id }?.name ?? id
        case .repo(let repo): return AccountGroup.shortName(repo: repo)
        }
    }

    /// The hosts whose agents get what a scope holds. A repo's credentials go to the hosts of every group that has
    /// the repo; its facts and vaults to any agent working in it.
    static func who(_ scope: ConnectionPlace, kind: ScopedItem.Kind, groups: [AccountGroup], hosts: [GroupHost]) -> String {
        switch scope {
        case .global: return everyHost
        case .host: return "Only " + name(scope, groups: groups, hosts: hosts)
        case .group(let id):
            return groups.first { $0.id == id }.map { ConnectionPage.who(group: $0, hosts: hosts) } ?? ConnectionPage.noHosts
        case .repo(let repo):
            return kind == .credential ? ConnectionPage.who(repo: repo, groups: groups, hosts: hosts) : "Agents working in this repo"
        }
    }

    struct Row: Equatable, Identifiable {
        let item: ScopedItem
        /// Its description and detail, or what a closer scope does to it.
        let detail: String
        /// A closer scope has its own, so the group's agents never get this one.
        let unused: Bool
        var id: String { item.id }
    }

    struct Part: Equatable, Identifiable {
        let scope: ConnectionPlace
        /// "Everywhere" for Global, else the scope's name.
        let title: String
        let who: String
        let rows: [Row]
        var id: ConnectionPlace { scope }
    }

    /// The items by scope: Git repos, groups, hosts, then Global. A group's list has only what applies to its
    /// agents. A repo or a host with nothing is left out until the filter asks for its scope.
    static func parts(_ kind: ScopedItem.Kind, _ items: [ScopedItem], in group: AccountGroup?, groups: [AccountGroup],
        hosts: [GroupHost], filter: String? = nil) -> [Part] {
        let all = items.filter { item in !isRepoDirectory(item) && (group.map { item.scope.applies(to: $0) } ?? true) }
        var repos = group?.repos ?? []
        if group == nil {
            for case .repo(let repo) in all.map(\.scope) where !repos.contains(repo) { repos.append(repo) }
        }
        let scopes: [ConnectionPlace] = repos.map { .repo($0) } + (group.map { [$0] } ?? groups).map { .group($0.id) }
            + hosts.filter { group?.hosts.contains($0.id) ?? true }.map { .host($0.id) } + [.global]
        return scopes.filter { filter == nil || filter == $0.scope }.compactMap { scope in
            let rows = all.filter { $0.scope == scope }
            if rows.isEmpty, filter == nil, scope.scope == "repo" || scope.scope == "host" { return nil }
            return Part(scope: scope, title: scope == .global ? "Everywhere" : name(scope, groups: groups, hosts: hosts),
                who: who(scope, kind: kind, groups: groups, hosts: hosts),
                rows: rows.map { item in
                    let hidden = group.flatMap { self.hidden(item, among: all, in: $0, hosts: hosts) }
                    return Row(item: item, detail: hidden ?? [item.description, item.detail].filter { !$0.isEmpty }.joined(separator: " · "),
                        unused: hidden?.hasPrefix("Not used") ?? false)
                })
        }
    }

    /// The vault Atem keeps its directory of repo names in. The apps read it for the names and never list it.
    static func isRepoDirectory(_ item: ScopedItem) -> Bool { item.kind == .vault && item.name == ScopePick.reservedVault }

    /// What closer scopes do to a credential in a group, where one of the same name is used instead: every
    /// scope that has its own, in the lookup's order (Git repo, group, host). nil when the group's agents
    /// always get this one.
    static func hidden(_ item: ScopedItem, among items: [ScopedItem], in group: AccountGroup, hosts: [GroupHost]) -> String? {
        guard item.kind == .credential else { return nil }
        let order = ["repo", "group", "host", "global"]
        func own(_ scope: String) -> [String] {
            // Only a scope the lookup reaches before the item's has its own instead.
            guard let rank = order.firstIndex(of: scope), rank < order.firstIndex(of: item.scope.scope) ?? 0 else { return [] }
            return items.filter {
                $0.id != item.id && $0.kind == .credential && sameName($0.name, item.name) && $0.scope.scope == scope
                    && $0.scope.applies(to: group)
            }.compactMap(\.scope.id)
        }
        let repos = own("repo").map { AccountGroup.shortName(repo: $0) }
        let onHosts = own("host").map { id in hosts.first { $0.id == id }?.name ?? id }
        // The group's own goes to every agent in the group, so this one is never used here.
        if !own("group").isEmpty {
            let names = repos + [group.name] + onHosts
            return "Not used here: \(GroupPage.names(names)) \(names.count == 1 ? "has its" : "have their") own"
        }
        switch (repos.isEmpty, onHosts.isEmpty) {
        case (true, true): return nil
        case (false, true): return "Except in \(repos.joined(separator: " and ")): the repo has its own"
        case (true, false): return "Except on \(GroupPage.names(onHosts)): the host has its own"
        case (false, false):
            return "Except in \(repos.joined(separator: " and ")) and on \(GroupPage.names(onHosts)): each has its own"
        }
    }

    /// Atem compares credential names ignoring ASCII case.
    static func sameName(_ one: String, _ other: String) -> Bool { one.lowercased() == other.lowercased() }

    /// A connection's item at the top of Credentials. Its connection decides where it works.
    struct Connected: Equatable, Identifiable {
        let id: String
        /// "Agora: Astation dev"
        let title: String
        /// "Default", "Default in truck-genie"
        let pills: [String]
        /// "truck-genie, Genie", "Every host", or that it has no access yet.
        let detail: String
    }

    /// What Atem sees of the connections, and in a group only what its agents can use.
    static func connected(_ connections: [AccountConnection], in group: AccountGroup?, groups: [AccountGroup],
        hosts: [GroupHost]) -> [Connected] {
        connections.flatMap { connection in
            connection.shown.filter { item in group.map { group in item.places.contains { $0.applies(to: group) } } ?? true }
                .map { item in
                    let places = ConnectionPage.chips(item, groups: groups, hosts: hosts).map(\.name)
                    return Connected(id: connection.id + " " + item.id, title: connection.fullName(item),
                        pills: ConnectionPage.pills(item, groups: groups, hosts: hosts),
                        detail: places.isEmpty ? noAccess : places.joined(separator: ", "))
                }
        }
    }

    /// What Touch ID shows for Delete Credential…. A fact or a vault is deleted at once.
    static func deleteReason(_ item: ScopedItem, groups: [AccountGroup], hosts: [GroupHost]) -> String? {
        item.kind == .credential ? "delete \(item.name) from \(name(item.scope, groups: groups, hosts: hosts))" : nil
    }

    static func defaultReason(_ item: ScopedItem) -> String { "make \(item.name) the default for \(item.service ?? "")" }
}

/// The sheet that Add, Change Scope… and Copy To… share: what it says, and the scopes it offers.
struct ScopePick: Equatable, Identifiable {
    enum Mode: Equatable {
        case add(ScopedItem.Kind)
        case move(ScopedItem)
        case copy(ScopedItem)
    }

    struct Choice: Equatable, Identifiable {
        let place: ConnectionPlace
        let name: String
        /// The hosts whose agents get it there.
        let who: String
        var id: ConnectionPlace { place }
    }

    struct Row: Equatable, Identifiable {
        /// The scope, as Atem writes it.
        let scope: String
        let title: String
        /// With none, the row can't be picked.
        let choices: [Choice]
        /// Said in place of `who` when there is nothing to choose.
        let empty: String
        /// A menu picks among the choices. Without one, the title names the only choice.
        let menu: Bool
        /// The menu's choice when the sheet opens: the item's own, else the first.
        let initial: ConnectionPlace?
        var id: String { scope }
    }

    static let noName = "Give it a name."
    static let noText = "Write something first."
    static let nameTaken = "That name is already in this scope."
    static let sameScope = "It’s already in this scope. Pick another."
    static let reservedName = "atem.names"
    static let nameReserved = "Atem keeps its list of names under that name. Pick another."
    static let reservedVault = "atem.repos"
    static let vaultReserved = "Atem keeps its list of repo names under that name. Pick another."
    /// Atem's bound for a credential as it is sealed.
    static let sealedBytes = 65_536
    static let valueTooLong = "That value is too long. Atem keeps at most 65,536 bytes, counting what it adds to store it."
    static let valueShown = "This value has several lines, so it is shown while you edit it."
    static let badService = "Use a service name of 1 to 32 letters, digits, spaces, '.', '_' or '-', starting and ending "
        + "with a letter or digit."
    static let serviceHint = "Groups several keys for one service, so you can pick between them, for example in a voice "
        + "agent’s settings."

    let mode: Mode
    let title: String
    let text: String
    let note: String
    let button: String
    let rows: [Row]
    /// The row picked when the sheet opens: the item's own, or for a new item the group, else the host. Never
    /// Global, and none for a copy.
    let initial: String?
    var id: String { title }

    var kind: ScopedItem.Kind {
        switch mode {
        case .add(let kind): return kind
        case .move(let item), .copy(let item): return item.kind
        }
    }

    /// `group` is the page's own. A copy may go to any group, host or repo.
    init(_ mode: Mode, in group: AccountGroup?, groups: [AccountGroup], hosts: [GroupHost]) {
        self.mode = mode
        var item: ScopedItem?, group = group
        let kind: ScopedItem.Kind
        switch mode {
        case .add(let added):
            kind = added
            title = String(added.addButton.dropLast())
            text = "Pick where agents should find it."
        case .move(let moved):
            (kind, item) = (moved.kind, moved)
            title = "Change scope of \(moved.name)"
            text = "Now: \(ScopedList.name(moved.scope, groups: groups, hosts: hosts)). Pick where agents should find it."
        case .copy(let copied):
            (kind, item, group) = (copied.kind, copied, nil)
            title = "Copy \(copied.name) to"
            text = "From: \(ScopedList.name(copied.scope, groups: groups, hosts: hosts)), where it stays. The copy is "
                + "separate, so changing one later doesn’t change the other."
        }
        note = kind == .credential ? "Atem puts it into commands that need it." : "Agents can add these too."
        if case .copy = mode { button = kind == .credential ? "Copy with Touch ID" : "Copy" }
        else { button = kind == .credential ? "Save with Touch ID" : "Save" }

        var repos = group?.repos ?? Set(groups.flatMap(\.repos)).sorted()
        if case .repo(let own)? = item?.scope, !repos.contains(own) { repos.append(own) }
        func choice(_ place: ConnectionPlace) -> Choice {
            Choice(place: place, name: ScopedList.name(place, groups: groups, hosts: hosts),
                who: ScopedList.who(place, kind: kind, groups: groups, hosts: hosts))
        }
        func row(_ scope: String, _ title: String, _ places: [ConnectionPlace], empty: String, menu: Bool) -> Row {
            Row(scope: scope, title: title, choices: places.map(choice), empty: empty, menu: menu,
                initial: item.flatMap { places.contains($0.scope) ? $0.scope : nil } ?? places.first)
        }
        let rows = [
            row("repo", "One Git repo", repos.map { .repo($0) },
                empty: group == nil ? "Add a repo to a group first" : "Add a repo to this group first", menu: true),
            row("group", group.map { "This group: \($0.name)" } ?? "One group",
                (group.map { [$0] } ?? groups).map { .group($0.id) }, empty: ConnectionPage.noHosts, menu: group == nil),
            row("host", "One host", hosts.filter { group?.hosts.contains($0.id) ?? true }.map { .host($0.id) },
                empty: ConnectionPage.noHosts, menu: true),
            row("global", "Global", [.global], empty: "", menu: false),
        ]
        self.rows = rows
        switch mode {
        case .add: initial = ["group", "host"].first { scope in rows.contains { $0.scope == scope && !$0.choices.isEmpty } }
        case .move(let moved): initial = moved.scope.scope
        case .copy: initial = nil
        }
    }

    /// A named value as Atem seals it: `{"v":1,"kind":"value","value":"…"}` in canonical JSON. The bound is on
    /// this, not on the value.
    static func sealed(value: String) -> String? {
        (try? JSONSerialization.data(withJSONObject: ["v": 1, "kind": "value", "value": value]))
            .flatMap { String(data: $0, encoding: .utf8) }.flatMap { try? canonicalJson(json: $0) }
    }

    /// Whether a value has a line break, as a PEM key or a JSON key file has.
    static func severalLines(_ value: String) -> Bool { value.contains(where: \.isNewline) }

    /// Why a credential's value can't be saved, or nil when it can. `holds` says whether its scope has a name already.
    static func refusal(value: String, of name: String, holds: (String) -> Bool) -> String? {
        // A value is saved as typed, line breaks included.
        guard !value.isEmpty, !value.utf8.contains(0) else { return RemoteCredentialError.invalidValue.errorDescription ?? "" }
        guard let sealed = sealed(value: value), sealed.utf8.count <= sealedBytes else { return valueTooLong }
        return RemoteCredentialStore.refusal(name: name, value: value, holds: holds)?.errorDescription
    }

    /// Save or Copy, with what the sheet's fields hold for a new item. `items` are the account's, of the same kind,
    /// and `connections` the account's, whose keys count towards a service's.
    func edit(name: String = "", value: String = "", description: String = "", service: String = "", to place: ConnectionPlace,
        among items: [ScopedItem], connections: [AccountConnection] = []) -> ScopedEdit {
        let scope = rows.flatMap(\.choices).first { $0.place == place }?.name ?? ""
        func taken(_ name: String, except id: String?) -> Bool {
            items.contains { $0.kind == .credential && $0.id != id && $0.scope == place && ScopedList.sameName($0.name, name) }
        }
        switch mode {
        case .add(let kind):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return .refused(kind == .credential ? Self.noName : Self.noText) }
            guard kind == .credential else {
                guard kind != .vault || name.lowercased() != Self.reservedVault else { return .refused(Self.vaultReserved) }
                return .save(.add(ScopedItem(kind: kind, name: name, scope: place), value: nil), reason: nil)
            }
            guard credNameValid(name: name) else { return .refused(RemoteCredentialError.invalidName.errorDescription ?? "") }
            guard name.lowercased() != Self.reservedName else { return .refused(Self.nameReserved) }
            if let refusal = Self.refusal(value: value, of: name, holds: { taken($0, except: nil) }) { return .refused(refusal) }
            let service = service.trimmingCharacters(in: .whitespacesAndNewlines)
            guard service.isEmpty || AccountConnection.isService(service) else { return .refused(Self.badService) }
            guard !taken(name, except: nil) else { return .refused(Self.nameTaken) }
            // The first key saved for a service is its default: a service has one for the account, whether its
            // keys were added by hand or come from a connection Atem sees.
            let first = !items.contains { $0.service.map { AccountConnection.sameService($0, service) } ?? false }
                && !connections.contains { AccountConnection.sameService($0.service, service) && !$0.shown.isEmpty }
            let item = ScopedItem(kind: kind, name: name, description: ConnectionDescription.saved(description), scope: place,
                service: service.isEmpty ? nil : service, isDefault: !service.isEmpty && first)
            return .save(.add(item, value: value), reason: "save \(name) for \(scope)")
        case .move(let item):
            guard !taken(item.name, except: item.id) else { return .refused(Self.nameTaken) }
            return .save(.move(item, to: place), reason: item.kind == .credential ? "save \(item.name) for \(scope)" : nil)
        case .copy(let item):
            guard !taken(item.name, except: nil) else { return .refused(Self.nameTaken) }
            guard item.scope != place else { return .refused(Self.sameScope) }
            return .save(.copy(item, to: place), reason: item.kind == .credential ? "copy \(item.name) to \(scope)" : nil)
        }
    }
}

/// Change Value…: a credential's new value, saved where the credential is.
struct ValueChange: Equatable, Identifiable {
    let item: ScopedItem
    let title: String
    let text: String
    /// What Touch ID shows.
    let reason: String
    var id: String { item.id }

    init(_ item: ScopedItem, groups: [AccountGroup], hosts: [GroupHost]) {
        let scope = ScopedList.name(item.scope, groups: groups, hosts: hosts)
        self.item = item
        title = "Change value of \(item.name)"
        text = "In \(scope). The new value takes the place of the old one."
        reason = "change the value of \(item.name) in \(scope)"
    }

    /// Save, with what the field holds. It refuses what Add refuses for a value. `items` are the account's credentials.
    func edit(value: String, among items: [ScopedItem]) -> ScopedEdit {
        let refusal = ScopePick.refusal(value: value, of: item.name) { name in
            items.contains { $0.kind == .credential && $0.scope == item.scope && ScopedList.sameName($0.name, name) }
        }
        return refusal.map { .refused($0) } ?? .save(.changeValue(item, value: value), reason: reason)
    }
}

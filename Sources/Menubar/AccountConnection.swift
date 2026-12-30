import AstationRemote
import AtemClient
import Foundation

/// One of Atem's four scopes. What a connection brings can be used in several; a credential, a fact or a vault is in one.
enum ConnectionPlace: Hashable {
    /// A repo key.
    case repo(String)
    /// A group's id.
    case group(String)
    /// A host's id.
    case host(String)
    /// Every host.
    case global

    /// The scope's kind, as Atem writes it.
    var scope: String {
        switch self {
        case .repo: return "repo"
        case .group: return "group"
        case .host: return "host"
        case .global: return "global"
        }
    }

    var id: String? {
        switch self {
        case .repo(let id), .group(let id), .host(let id): return id
        case .global: return nil
        }
    }

    /// Whether the place still exists: a current group, a paired host, a repo of a live group, or global. A
    /// repo reaches hosts only through a group that holds it.
    func isLive(groups: [AccountGroup], hosts: [GroupHost]) -> Bool {
        switch self {
        case .repo(let repo): return groups.contains { $0.repos.contains(repo) }
        case .group(let id): return groups.contains { $0.id == id }
        case .host(let id): return hosts.contains { $0.id == id }
        case .global: return true
        }
    }
}

/// A service you sign in to on Agora.Build, whose API hands over the key, with what it brings: for Agora Console,
/// the Agora projects. A host learns of an item only once Atem can see it, and seeing one never gives its key.
struct AccountConnection: Equatable, Identifiable {
    struct Item: Equatable, Identifiable {
        let id: String
        let name: String
        var description = ""
        var places: [ConnectionPlace] = []
        /// Its service's default for the account.
        var isDefault = false
        /// Groups where it is the default instead.
        var defaultIn: [String] = []
        /// Where a host set it as its own default. Only shown: it is changed on the host.
        var hostDefaults: [HostDefault] = []
    }

    /// A default set on a host with `atem cred default`: for a group's agents there, or with none for the host itself.
    struct HostDefault: Equatable {
        let host: String
        let group: String?
    }

    let id: String
    /// Where you sign in: "Agora Console".
    let source: String
    /// What agents ask for: "Agora".
    let service: String
    /// The account signed in there, when it gives a name.
    var account: String?
    /// The sign-in ended. The items are what was saved, each by its reference, and nothing about them can change.
    var needsSignIn = false
    /// The items ticked for Atem to see. One the connection gains later isn't among them, so it stays hidden. A new
    /// connection starts with none.
    var only: Set<String> = []
    var items: [Item]
    /// What its store read the saved choices at, passed back with a change so that one made elsewhere since isn't
    /// overwritten. nil until something is saved.
    var revision: String?

    /// Atem's rule for a service's name: 1 to 32 letters, digits, spaces, `.`, `_` or `-`, with a letter or digit at each end.
    static func isService(_ name: String) -> Bool { RemoteAccountConnection.isService(name) }

    /// Service names that differ only in ASCII case are one to Atem, as references are.
    static func sameService(_ one: String, _ other: String) -> Bool { RemoteAccountConnection.sameService(one, other) }

    /// Atem's reference to an item, `Service:name`. nil when the service or the item's name can't be part of one.
    func ref(_ item: Item) -> String? { RemoteAccountConnection.reference(service: service, name: item.name) }

    /// The items Atem can refer to. References that differ only in ASCII case are one to Atem, so the first keeps it.
    var nameable: Set<String> { RemoteAccountConnection.nameable(service: service, items: items.map { ($0.id, $0.name) }) }

    /// What Atem can see: what is ticked, of the items it can refer to.
    private var visible: Set<String> { nameable.intersection(only) }

    func sees(_ item: Item) -> Bool { visible.contains(item.id) }

    var shown: [Item] {
        let ids = visible
        return items.filter { ids.contains($0.id) }
    }

    var hidden: [Item] {
        let ids = visible
        return items.filter { !ids.contains($0.id) }
    }

    /// "Agora: Astation dev"
    func fullName(_ item: Item) -> String { "\(service): \(item.name)" }

    /// "Signed in to Agora Console · Example Inc", or "Agora Console · Needs sign-in"
    var signedIn: String {
        needsSignIn ? "\(source) · Needs sign-in" : "Signed in to \(source)" + (account.map { " · \($0)" } ?? "")
    }

    /// "Hidden from Atem: Billing, Sandbox", when something is.
    var hiddenLine: String? {
        hidden.isEmpty ? nil : "Hidden from Atem: " + hidden.map(\.name).joined(separator: ", ")
    }

    /// Choose What Atem Sees…: an item that becomes hidden loses its access and its defaults.
    mutating func see(_ only: Set<String>) {
        self.only = only
        let ids = visible
        for index in items.indices where !ids.contains(items[index].id) {
            items[index].places = []
            items[index].isDefault = false
            items[index].defaultIn = []
        }
    }

    /// Make Default…: the service has one default everywhere, and one in each group.
    mutating func makeDefault(_ id: String, in group: String?) {
        for index in items.indices {
            let chosen = items[index].id == id
            if let group {
                items[index].defaultIn.removeAll { $0 == group }
                if chosen { items[index].defaultIn.append(group) }
            } else {
                items[index].isDefault = chosen
            }
        }
    }

    mutating func update(_ id: String, _ change: (inout Item) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
    }

    /// The connection with the defaults its hosts report. Atem compares references ignoring ASCII case.
    func with(hostDefaults: [(host: String, set: AtemClient.HostDefault)]) -> AccountConnection {
        var connection = self
        for index in items.indices {
            guard let ref = ref(items[index]) else { continue }
            connection.items[index].hostDefaults = hostDefaults.filter { $0.set.reference.lowercased() == ref.lowercased() }
                .map { HostDefault(host: $0.host, group: $0.set.group) }
        }
        return connection
    }

    /// Agora Console's connection: every Agora project is an item, carrying what was saved for it. A project that
    /// is new since then starts unticked, with no description, access or default.
    static func agora(projects: [AgoraProject], account: String?, saved: AccountConnection?) -> AccountConnection {
        // What was kept without the sign-in has no project's id.
        let saved = saved?.needsSignIn == true ? nil : saved
        return AccountConnection(id: "agora", source: "Agora Console", service: "Agora", account: account,
            only: saved?.only ?? [],
            items: projects.map { project in
                let old = saved?.items.first { $0.id == project.id }
                return Item(id: project.id, name: project.name, description: old?.description ?? "", places: old?.places ?? [],
                    isDefault: old?.isDefault ?? false, defaultIn: old?.defaultIn ?? [])
            }, revision: saved?.revision)
    }

    /// The same connection once its sign-in ended. nil when nothing was saved for it.
    var signedOut: AccountConnection? {
        guard !shown.isEmpty else { return nil }
        var connection = self
        connection.needsSignIn = true
        return connection
    }
}

/// What hosts read of the connections, in the shape of Atem's list of names: an entry for each item Atem can see,
/// and the defaults. An item Atem can't see has no entry. A place or a group that this Mac doesn't list stays named:
/// the change that takes it off the account takes it out.
struct ConnectionNames: Equatable {
    struct Entry: Equatable {
        let ref: String
        let description: String
        /// Where agents can use it: one row of its key for each.
        let scopes: [ConnectionPlace]
    }

    struct Default: Equatable {
        let service: String
        let ref: String
        /// nil for everywhere.
        let groupID: String?
    }

    let entries: [Entry]
    let defaults: [Default]

    init(_ connections: [AccountConnection]) {
        var entries: [Entry] = [], defaults: [Default] = []
        for connection in connections {
            for item in connection.shown {
                guard let ref = connection.ref(item) else { continue }
                // A description may come from the service as it is, so it is cleaned here too.
                entries.append(Entry(ref: ref, description: ConnectionDescription.listed(item.description), scopes: item.places))
                if item.isDefault { defaults.append(Default(service: connection.service, ref: ref, groupID: nil)) }
                defaults += item.defaultIn.map { Default(service: connection.service, ref: ref, groupID: $0) }
            }
        }
        self.entries = entries
        self.defaults = defaults
    }
}

/// How a change is saved: every key row and the list of names in one write, confirmed with one Touch ID that shows
/// `reason`. One the owner doesn't confirm throws `CancellationError`, and one whose connection changed since its
/// `revision` throws `StaleRevision`.
struct ConnectionSaving {
    /// `connections` are the choices to keep, each item's `id` finding its key. `names` is what hosts read of them.
    var save: (_ connections: [AccountConnection], _ names: ConnectionNames, _ reason: String) async throws -> Void
    /// Reads what was saved again.
    var refresh: () async throws -> Void
}

enum ConnectionPage {
    static let lead = "Services you sign in to on Agora.Build. Each one brings its own keys and keeps them up to date. "
        + "Atem sees only what you tick, and never a key."
    static let empty = "No connections yet."
    static let signInEnded = "Hosts keep using what you saved. Updates and changes wait until you sign in again."
    static let noDescription = "No description. Agents see only the name."
    static let noAccess = "No access yet. Agents see it and can ask."
    static let noHosts = "No hosts yet"
    static let everyScope = "Global"

    /// A place as the page writes it: "Group" and "truck-genie".
    struct Chip: Equatable, Identifiable {
        let scope: String
        let name: String
        var id: String { scope + " " + name }
    }

    /// "Default", "Default in truck-genie", and for one a host set itself "Default in truck-genie, on Genie" or "Default on Genie".
    static func pills(_ item: AccountConnection.Item, groups: [AccountGroup], hosts: [GroupHost]) -> [String] {
        func group(_ id: String) -> String? { groups.first { $0.id == id }.map { "Default in \($0.name)" } }
        return (item.isDefault ? ["Default"] : []) + item.defaultIn.compactMap(group)
            + item.hostDefaults.compactMap { set in
                guard let host = hosts.first(where: { $0.id == set.host })?.name else { return nil }
                guard let id = set.group else { return "Default on \(host)" }
                return group(id).map { "\($0), on \(host)" }
            }.sorted()
    }

    static func chips(_ item: AccountConnection.Item, groups: [AccountGroup], hosts: [GroupHost]) -> [Chip] {
        chips(item.places, groups: groups, hosts: hosts)
    }

    /// Places by scope: Git repos, groups, hosts, then every host. One that is gone is left out.
    static func chips(_ places: [ConnectionPlace], groups: [AccountGroup], hosts: [GroupHost]) -> [Chip] {
        func chip(_ place: ConnectionPlace) -> (rank: Int, chip: Chip)? {
            switch place {
            case .repo(let repo): return (0, Chip(scope: "Git repo", name: AccountGroup.shortName(repo: repo)))
            case .group(let id): return groups.first { $0.id == id }.map { (1, Chip(scope: "Group", name: $0.name)) }
            case .host(let id): return hosts.first { $0.id == id }.map { (2, Chip(scope: "Host", name: $0.name)) }
            case .global: return (3, Chip(scope: everyScope, name: "Every host"))
            }
        }
        let chips = places.filter { $0.isLive(groups: groups, hosts: hosts) }.compactMap(chip)
        return (0...3).flatMap { rank in chips.filter { $0.rank == rank }.map(\.chip) }
    }

    /// The hosts a group's agents run on: "Truck and Genie".
    static func who(group: AccountGroup, hosts: [GroupHost]) -> String {
        group.hosts.isEmpty ? noHosts : GroupPage.names(group.hosts, in: hosts)
    }

    /// The hosts of every group that has the repo.
    static func who(repo: String, groups: [AccountGroup], hosts: [GroupHost]) -> String {
        let ids = hosts.map(\.id).filter { id in groups.contains { $0.repos.contains(repo) && $0.hosts.contains(id) } }
        return ids.isEmpty ? "\(noHosts): add the repo to a group" : GroupPage.names(ids, in: hosts)
    }

    /// The repos an item can be given to: every group's.
    static func repos(groups: [AccountGroup]) -> [String] {
        Set(groups.flatMap(\.repos)).sorted()
    }
}

/// Choose What Atem Sees…: every connection with what it brings, ticked or not, saved with one Touch ID.
struct ConnectionPick: Equatable {
    static let title = "Choose what Atem can see"
    static let text = "Every host sees the name and description of what you tick, never the value. Anything else stays in "
        + "Astation, and hosts don’t know it exists."
    static let reason = "change what Atem can see"

    struct Tick: Equatable, Identifiable {
        let id: String
        var on: Bool
    }

    struct Part: Equatable, Identifiable {
        let id: String
        var ticks: [Tick]
    }

    var parts: [Part]

    init(_ connections: [AccountConnection]) {
        parts = connections.map { connection in
            Part(id: connection.id, ticks: connection.items.map { Tick(id: $0.id, on: connection.sees($0)) })
        }
    }

    /// A tick counts only on an item Atem can refer to.
    private func ticked(_ connection: AccountConnection) -> Set<String> {
        connection.nameable.intersection(parts.first { $0.id == connection.id }?.ticks.filter(\.on).map(\.id) ?? [])
    }

    /// How many of the connection's items are ticked. Ticking a whole connection ticks what it has now.
    func say(_ connection: AccountConnection) -> String {
        let count = ticked(connection).count, has = connection.items.count
        if count == 0 { return "Hidden from Atem" }
        return (count == has ? "All \(has)" : "\(count) of \(has)") + ". New ones stay hidden"
    }

    /// "Used in truck-genie, every host", else its description.
    static func detail(_ item: AccountConnection.Item, groups: [AccountGroup], hosts: [GroupHost]) -> String {
        let chips = ConnectionPage.chips(item, groups: groups, hosts: hosts)
        if chips.isEmpty { return item.description.isEmpty ? "No description" : item.description }
        return "Used in " + chips.map { $0.scope == ConnectionPage.everyScope ? "every host" : $0.name }.joined(separator: ", ")
    }

    /// What unticking takes away: "Agents lose Agora: Playground. Agora will have no default."
    func note(_ connections: [AccountConnection], groups: [AccountGroup], hosts: [GroupHost]) -> String {
        var lines: [String] = []
        for connection in connections {
            let kept = ticked(connection)
            let lost = connection.shown.filter { !kept.contains($0.id) }
            lines += lost.filter { !ConnectionPage.chips($0, groups: groups, hosts: hosts).isEmpty }
                .map { "Agents lose \(connection.fullName($0))." }
            if !kept.isEmpty, lost.contains(where: \.isDefault) { lines.append("\(connection.service) will have no default.") }
        }
        return lines.joined(separator: " ")
    }

    /// What to save for each connection: the items ticked. One whose ticks are as they were, or with nothing to
    /// tick yet, keeps what it had.
    func only(_ connections: [AccountConnection]) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: connections.map { connection in
            let kept = ticked(connection)
            let same = connection.nameable.isEmpty || kept == Set(connection.shown.map(\.id))
            return (connection.id, same ? connection.only : kept)
        })
    }
}

/// Change Access…: one list to tick, with every host, the groups, the hosts and the Git repos.
struct ConnectionAccess: Equatable {
    static let text = "Tick every place where agents can use it."
    static let nowhere = "No agent will be able to use it."
    static let everywhere = "Every host already covers the rest."
    /// Atem's bound for the scopes of one entry in the list of names.
    static let maxPlaces = 64
    static let tooMany = "Tick 64 places at most, or tick Every host."
    static let tooFew = "Tick at least one place."

    struct Row: Equatable, Identifiable {
        let place: ConnectionPlace
        let title: String
        let detail: String
        var id: ConnectionPlace { place }
    }

    struct Part: Equatable, Identifiable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }

    let title: String
    let reason: String
    let button: String
    /// It can't be saved with nothing ticked.
    let needsPlace: Bool
    let parts: [Part]
    /// Where it can be used that the list doesn't offer: a group, a host or a repo this Mac doesn't know of.
    private let unlisted: [ConnectionPlace]

    init(_ item: AccountConnection.Item, of connection: AccountConnection, groups: [AccountGroup], hosts: [GroupHost]) {
        self.init(connection.fullName(item), places: item.places, reason: "change where agents can use \(connection.service)",
            groups: groups, hosts: hosts)
    }

    init(_ name: String, places: [ConnectionPlace], reason: String = "", button: String = "Save with Touch ID", needsPlace: Bool = false,
        groups: [AccountGroup], hosts: [GroupHost]) {
        title = "Access for \(name)"
        self.reason = reason
        self.button = button
        self.needsPlace = needsPlace
        let parts = [
            Part(title: "Global", rows: [Row(place: .global, title: "Every host", detail: "All agents on your account")]),
            Part(title: "Groups", rows: groups.map {
                Row(place: .group($0.id), title: $0.name, detail: ConnectionPage.who(group: $0, hosts: hosts))
            }),
            Part(title: "Hosts", rows: hosts.map { Row(place: .host($0.id), title: $0.label, detail: "All agents on this host") }),
            Part(title: "Git repos", rows: ConnectionPage.repos(groups: groups).map {
                Row(place: .repo($0), title: AccountGroup.shortName(repo: $0),
                    detail: ConnectionPage.who(repo: $0, groups: groups, hosts: hosts))
            }),
        ].filter { !$0.rows.isEmpty }
        self.parts = parts
        unlisted = places.filter { place in !parts.contains { $0.rows.contains { $0.place == place } } }
    }

    /// The places ticked that the list still offers.
    func ticked(_ places: [ConnectionPlace]) -> Set<ConnectionPlace> {
        Set(places).intersection(parts.flatMap(\.rows).map(\.place))
    }

    func note(_ ticked: Set<ConnectionPlace>) -> String {
        places(ticked).isEmpty ? Self.nowhere : ticked.contains(.global) ? Self.everywhere : ""
    }

    /// Why the ticks can't be saved. nil when they can.
    func refusal(_ ticked: Set<ConnectionPlace>) -> String? {
        let count = places(ticked).count
        return count > Self.maxPlaces ? Self.tooMany : needsPlace && count == 0 ? Self.tooFew : nil
    }

    /// What to save, in the list's order, then what the list doesn't offer. Every host covers the rest, so it is saved
    /// alone.
    func places(_ ticked: Set<ConnectionPlace>) -> [ConnectionPlace] {
        ticked.contains(.global) ? [.global] : parts.flatMap(\.rows).map(\.place).filter(ticked.contains) + unlisted
    }
}

/// Make Default…: everywhere, or only in one group.
struct ConnectionDefault: Equatable {
    struct Row: Equatable, Identifiable {
        /// nil for everywhere.
        let group: String?
        let title: String
        let detail: String
        /// What Touch ID shows.
        let reason: String
        var id: String { group ?? "" }
    }

    let title: String
    let text: String
    let rows: [Row]

    init(_ item: AccountConnection.Item, of connection: AccountConnection, groups: [AccountGroup], hosts: [GroupHost]) {
        title = "Make \(item.name) the default \(connection.service)?"
        text = "Agents that ask for \(connection.service) without a name get the default. They still need access to it."
        let reason = "make \(item.name) the default \(connection.service)"
        rows = [Row(group: nil, title: "Everywhere", detail: "Unless a group has its own", reason: reason)] + groups.map {
            Row(group: $0.id, title: "Only in \($0.name)", detail: ConnectionPage.who(group: $0, hosts: hosts),
                reason: "\(reason) in \($0.name)")
        }
    }
}

/// Edit Description…
enum ConnectionDescription {
    static let text = "Agents read this to pick the right one."
    static let placeholder = "What agents should use it for"
    static let hint = "Don’t put a password or key here. Every host can read it."
    static let limit = 120
    /// Atem's bound for a description in the list of names, in UTF-8.
    static let bytes = 256

    static func title(_ item: AccountConnection.Item, of connection: AccountConnection) -> String {
        "Describe \(connection.fullName(item))"
    }

    static func reason(_ item: AccountConnection.Item, of connection: AccountConnection) -> String {
        "change the description of \(connection.fullName(item))"
    }

    /// What the sheet saves: one line of at most 120 characters and 256 bytes, with no control or format character.
    static func saved(_ input: String) -> String { cut(String(line(input).prefix(limit))) }

    /// A description as the list of names takes it, wherever it came from: one line of at most 256 bytes, with no
    /// control or format character.
    static func listed(_ input: String) -> String { cut(line(input)) }

    private static func line(_ input: String) -> String {
        let line = input.split { $0.isNewline || $0 == "\t" }.joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        })).trimmingCharacters(in: .whitespaces)
    }

    private static func cut(_ line: String) -> String {
        var text = line
        while text.utf8.count > bytes { text.removeLast() }
        return text
    }
}

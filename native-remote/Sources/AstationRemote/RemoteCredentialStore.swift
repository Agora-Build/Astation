import AtemClient
import Foundation

// The Credentials and Connections pages' store, kept in Atem's credentials, for the Mac and the phones. Its values
// are the pages' own, in the JSON the phones' pages write. A save is one commit of the rows and the list of names
// that describes them. The signer shows its own summary of the commit, so a page's `reason` isn't passed.

/// One of Atem's four scopes.
public struct RemoteConnectionPlace: Codable, Hashable, Sendable {
    /// The scope's kind, as Atem writes it: "repo", "group", "host" or "global".
    public var scope: String
    /// A repo key, a group's id or a host's id. nil for every host.
    public var id: String?

    public init(scope: String, id: String?) {
        self.scope = scope
        self.id = id
    }

    init?(_ scope: CredScope) {
        switch (scope.kind, scope.id) {
        case (.global, _): self.init(scope: scope.kindName, id: nil)
        case (_, let id?): self.init(scope: scope.kindName, id: id)
        default: return nil
        }
    }
}

/// A credential, a fact or a vault. Each is in exactly one scope.
public struct RemoteScopedItem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case credential, fact, vault
    }

    /// What the store names it by. Empty until it is saved.
    public var id: String
    public var kind: Kind
    /// A credential's name, a fact's text, or what a vault is for.
    public var name: String
    /// What agents should use a credential for. Every host reads it.
    public var description: String
    /// What the store knows of it: "Version 2 · last used by dev-1 at 21:40".
    public var detail: String
    public var scope: RemoteConnectionPlace
    /// Groups a credential with the other keys for one service.
    public var service: String?
    /// Agents that ask for its service without a name get this one.
    public var isDefault: Bool

    public init(id: String = "", kind: Kind, name: String, description: String = "", detail: String = "",
        scope: RemoteConnectionPlace, service: String? = nil, isDefault: Bool = false) {
        self.id = id
        self.kind = kind
        self.name = name
        self.description = description
        self.detail = detail
        self.scope = scope
        self.service = service
        self.isDefault = isDefault
    }
}

/// One change to the scoped lists.
public struct RemoteScopedChange: Codable, Equatable, Sendable {
    public enum Op: String, Codable, Sendable {
        /// A new item, with a credential's `value`.
        case add
        /// The credential's `value` takes the place of the old one, where the credential is.
        case changeValue
        /// The item leaves its scope for `to`.
        case move
        /// A separate item in `to`. A credential's copy is no service's default.
        case copy
        /// The credential becomes its service's default, in place of any other.
        case makeDefault
        case delete
    }

    public var op: Op
    public var item: RemoteScopedItem
    public var to: RemoteConnectionPlace?
    public var value: String?

    public init(op: Op, item: RemoteScopedItem, to: RemoteConnectionPlace? = nil, value: String? = nil) {
        self.op = op
        self.item = item
        self.to = to
        self.value = value
    }
}

/// A service you sign in to, whose API hands over the key, with what it brings: for Agora Console, the Agora projects.
public struct RemoteAccountConnection: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        /// Atem's reference to it, which the store gives when it reads. A save works it out again.
        public var ref: String?
        public var description: String
        public var places: [RemoteConnectionPlace]
        /// Its service's default for the account.
        public var isDefault: Bool
        /// Groups where it is the default instead.
        public var defaultIn: [String]

        public init(id: String, name: String, ref: String? = nil, description: String = "", places: [RemoteConnectionPlace] = [],
            isDefault: Bool = false, defaultIn: [String] = []) {
            self.id = id
            self.name = name
            self.ref = ref
            self.description = description
            self.places = places
            self.isDefault = isDefault
            self.defaultIn = defaultIn
        }
    }

    public var id: String
    /// Where you sign in: "Agora Console".
    public var source: String
    /// What agents ask for: "Agora".
    public var service: String
    /// What agents do with it.
    public var does: String
    /// The items ticked for Atem to see. One the connection gains later isn't among them, so it stays hidden.
    public var only: Set<String>
    public var items: [Item]

    public init(id: String, source: String, service: String, does: String = "", only: Set<String> = [], items: [Item]) {
        self.id = id
        self.source = source
        self.service = service
        self.does = does
        self.only = only
        self.items = items
    }

    /// Atem's rule for a service's name: 1 to 32 letters, digits, spaces, `.`, `_` or `-`, with a letter or digit at each end.
    public static func isService(_ name: String) -> Bool {
        name.wholeMatch(of: #/[A-Za-z0-9]([A-Za-z0-9 ._\-]{0,30}[A-Za-z0-9])?/#) != nil
    }

    /// Service names that differ only in ASCII case are one to Atem, as references are.
    public static func sameService(_ one: String, _ other: String) -> Bool { one.lowercased() == other.lowercased() }

    /// Atem's reference to an item, `Service:name`. nil when the service or the item's name can't be part of one.
    public static func reference(service: String, name: String) -> String? {
        guard isService(service),
              let name = displayNameCheck(input: name.trimmingCharacters(in: .whitespacesAndNewlines)).displayName
        else { return nil }
        return "\(service):\(name)"
    }

    /// The ids of the items Atem can refer to. References that differ only in ASCII case are one to Atem, so the
    /// first keeps it.
    public static func nameable(service: String, items: [(id: String, name: String)]) -> Set<String> {
        var taken: Set<String> = []
        return Set(items.filter { item in
            reference(service: service, name: item.name)
                .map { taken.insert(String($0.map { $0.isASCII ? Character($0.lowercased()) : $0 })).inserted } ?? false
        }.map(\.id))
    }

    func ref(_ item: Item) -> String? { Self.reference(service: service, name: item.name) }

    var nameable: Set<String> { Self.nameable(service: service, items: items.map { ($0.id, $0.name) }) }

    /// What Atem sees: what is ticked, of the items it can refer to.
    var shown: [Item] {
        let ids = nameable.intersection(only)
        return items.filter { ids.contains($0.id) }
    }
}

/// What hosts read of the connections, in the shape of Atem's list of names: an entry for each item Atem can see,
/// and the defaults.
public struct RemoteConnectionNames: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var ref: String
        public var description: String
        /// Where agents can use it: one row of its key for each.
        public var scopes: [RemoteConnectionPlace]

        public init(ref: String, description: String, scopes: [RemoteConnectionPlace]) {
            self.ref = ref
            self.description = description
            self.scopes = scopes
        }
    }

    public struct Default: Codable, Equatable, Sendable {
        public var service: String
        public var ref: String
        /// nil for everywhere.
        public var groupID: String?

        enum CodingKeys: String, CodingKey {
            case service, ref
            case groupID = "group_id"
        }

        public init(service: String, ref: String, groupID: String?) {
            self.service = service
            self.ref = ref
            self.groupID = groupID
        }
    }

    public var entries: [Entry]
    public var defaults: [Default]

    public init(entries: [Entry], defaults: [Default]) {
        self.entries = entries
        self.defaults = defaults
    }
}

/// An Agora project's key, as Agora Console gives it. A project with no certificate has an empty one.
public struct RemoteAgoraKey: Sendable {
    public let appID: String
    public let certificate: String

    public init(appID: String, certificate: String) {
        self.appID = appID
        self.certificate = certificate
    }
}

/// What one session's agent has from an approval for this session: an id in the `sessions` of a row in its host's scope.
public struct RemoteSessionAccess: Hashable, Sendable {
    public let reference: String
    public let host: String
    public let session: String

    public init(reference: String, host: String, session: String) {
        self.reference = reference
        self.host = host
        self.session = session
    }

    /// What a page names it by.
    public var id: String { [host, session, key(reference)].joined(separator: " ") }
}

public enum RemoteCredentialStoreError: Error, Equatable {
    /// What a save is based on changed since: the account's credentials after its `revision`, or a fact or a vault that
    /// is gone.
    case stale
}

/// A reference as Atem compares it: two that differ only in ASCII case are one.
func key(_ reference: String) -> String { (try? credReference(reference: reference))?.key ?? reference }

/// A `:` makes a reference a connection's.
func isConnection(_ reference: String) -> Bool { reference.contains(":") }

/// A connection of a service you sign in to: every one but an MCP server, which the owner typed.
func isServiceConnection(_ reference: String) -> Bool { isConnection(reference) && RemoteMcpServer.name(in: reference) == nil }

/// A place as the scope of a row. One that names no scope is refused.
func scope(_ place: RemoteConnectionPlace?) throws -> CredScope {
    guard let place, let scope = CredScope(kindName: place.scope, id: place.id) else { throw RemoteCredentialError.noScope }
    return scope
}

/// An Agora project's key as a row's content: every host that sees it reads the App ID, and the certificate is secret.
private func content(_ agora: RemoteAgoraKey, sessions: [String] = []) -> CredContent {
    .connection(publicFields: [CredField(name: "app_id", value: agora.appID)],
        secretFields: agora.certificate.isEmpty ? [] : [CredField(name: "certificate", value: agora.certificate)], sessions: sessions)
}

extension CredContent {
    /// The sessions a row is for; none for everyone who reads its scope.
    var sessions: [String] {
        switch self {
        case .value(_, let sessions), .connection(_, _, let sessions): return sessions
        default: return []
        }
    }

    func with(sessions: [String]) -> CredContent {
        switch self {
        case .value(let value, _): return .value(value: value, sessions: sessions)
        case .connection(let shown, let secret, _): return .connection(publicFields: shown, secretFields: secret, sessions: sessions)
        default: return self
        }
    }
}

extension RemoteCredentialCustodian {
    /// What this device can read. Credentials whose keys it doesn't hold can't be read here: it waits for another
    /// manager to hand them over, or only starting over replaces them.
    func readable() async throws -> RemoteCredentialOverview {
        let overview = try await overview()
        if case .takeoverRequired(let signer) = overview.status {
            throw overview.waitingForKeys ? RemoteCredentialError.waitingForKeys(signer: signer) : .takeoverRequired(signer: signer)
        }
        return overview
    }

    /// One commit, made from what was read at the directory's `counter`. The core says whether the owner confirms it,
    /// and one they don't confirm throws `CancellationError`.
    func commit(_ changes: [RemoteCredentialChange], readAt counter: UInt64) async throws {
        do { try await apply(changes, readAt: counter) } catch RemoteCredentialError.cancelled { throw CancellationError() }
    }
}

private extension RemoteConnectionNames {
    /// The names without the scopes that went.
    func without(_ gone: [CredScope]) -> Self {
        let gone = Set(gone.compactMap { RemoteConnectionPlace($0) })
        return Self(entries: entries.map { entry in
            Entry(ref: entry.ref, description: entry.description, scopes: entry.scopes.filter { !gone.contains($0) })
        }, defaults: defaults.filter { !gone.contains(RemoteConnectionPlace(scope: "group", id: $0.groupID)) })
    }
}

private extension CredNamesList {
    /// A service has one default with no group.
    mutating func makeDefault(_ reference: String, of service: String) {
        defaults.removeAll { $0.groupId == nil && RemoteAccountConnection.sameService($0.service, service) }
        defaults.append(CredListDefault(service: service, reference: reference, groupId: nil))
    }
}

public struct RemoteCredentialStore: RemoteScopedStore, Sendable {
    let custodian: RemoteCredentialCustodian

    public init(_ custodian: RemoteCredentialCustodian) { self.custodian = custodian }

    // MARK: - A change to the device list that the credentials missed

    /// Whether the credentials weren't fully updated after a change to the hosts or groups made on this device.
    public func unfinished() async throws -> Bool { try await custodian.unfinished() }

    /// Updates them. Every save does it first, so a value is never sealed to a host that lost its access. One the
    /// owner doesn't confirm throws `CancellationError`. The answer is the scopes that went.
    @discardableResult
    public func finish() async throws -> [CredScope]? {
        do { return try await custodian.finish()?.deleted } catch RemoteCredentialError.cancelled { throw CancellationError() }
    }

    /// Deletes credentials that no device can open any more, and gives the hosts new keys. One the owner doesn't confirm
    /// throws `CancellationError`.
    public func startOver() async throws {
        do { try await custodian.startOver() } catch RemoteCredentialError.cancelled { throw CancellationError() }
    }

    // MARK: - Credentials

    /// The account's named values. Facts and vaults are in `RemoteRowsStore`.
    public func items(_ kind: RemoteScopedItem.Kind, when: (Date) -> String) async throws -> [RemoteScopedItem] {
        guard kind == .credential else { throw RemoteChannelError.invalidInput }
        let overview = try await custodian.readable()
        let list = overview.names
        return list.entries.compactMap { entry in
            // A named value is in one scope.
            guard !isConnection(entry.reference), let scope = entry.scopes.first, let place = RemoteConnectionPlace(scope) else {
                return nil
            }
            let row = overview.scopes.first { $0.scope == scope }?.rows.first { key($0.reference) == key(entry.reference) }
            var detail = row.map { "Version \($0.version)" } ?? ""
            if let row, !overview.fetchLogUnavailable {
                detail += " · " + (row.lastFetch.map { "last used by \($0.host) \(when($0.at))" } ?? "never fetched")
            }
            // A default names a reference, so the same name with the same service in another scope is that default there.
            let isDefault = entry.service.map { service in
                list.defaults.contains {
                    $0.groupId == nil && RemoteAccountConnection.sameService($0.service, service)
                        && key($0.reference) == key(entry.reference)
                }
            } ?? false
            return RemoteScopedItem(id: [place.scope, place.id ?? "", key(entry.reference)].joined(separator: " "),
                kind: .credential, name: entry.reference, description: entry.description, detail: detail, scope: place,
                service: entry.service, isDefault: isDefault)
        }
    }

    /// One change, as one commit.
    public func save(_ change: RemoteScopedChange) async throws {
        do { try await finish() }
        // Deleting makes the room that replacing the keys waits for.
        catch RemoteCredentialError.tooMuchToReplace where change.op == .delete {}
        let (list, counter) = try await custodian.namesRead()
        try await custodian.commit(changes(change, list), readAt: counter)
    }

    /// What a host's `credentials` launch mode refuses, refused before it is saved: a base URL or a key that it
    /// can't use, and both keys in one scope. `holds` says whether the value's scope has a name already.
    public static func refusal(name: String, value: String, holds: (String) -> Bool) -> RemoteCredentialError? {
        if name == "ANTHROPIC_BASE_URL", !credBaseUrlValid(value: value) { return .invalidURL }
        let keys = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        guard keys.contains(name) else { return nil }
        guard credKeyValid(value: value) else { return .refused("\(name) must be 1 to 4,096 bytes of visible ASCII.") }
        if let other = keys.first(where: { $0 != name && holds($0) }) {
            return .refused("This scope already holds \(other). Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.")
        }
        return nil
    }

    /// One change as the rows it writes and the list of names that describes them.
    private func changes(_ change: RemoteScopedChange, _ stored: CredNamesList) async throws -> [RemoteCredentialChange] {
        let item = change.item
        guard item.kind == .credential else { throw RemoteChannelError.invalidInput }
        let own = try scope(item.scope)
        var list = stored
        /// Where the item's entry is in the list: a named value's one scope finds it.
        func index() throws -> Int {
            guard let index = list.entries.firstIndex(where: { key($0.reference) == key(item.name) && $0.scopes == [own] }) else {
                throw RemoteCredentialError.notFound
            }
            return index
        }
        /// A value's row in a scope. What a sheet refuses isn't written, whoever asks.
        func put(_ value: String, in scope: CredScope) throws -> RemoteCredentialChange {
            if let refusal = Self.refusal(name: item.name, value: value, holds: { other in
                list.entries.contains { key($0.reference) == key(other) && $0.scopes.contains(scope) }
            }) { throw refusal }
            return .put(scope: scope, reference: item.name, content: .value(value: value, sessions: []))
        }
        /// The item's value as a row of another scope.
        func put(in scope: CredScope) async throws -> RemoteCredentialChange {
            guard case .value(let value, _) = try await custodian.content(scope: own, reference: item.name) else {
                throw RemoteCredentialError.notFound
            }
            return try put(value, in: scope)
        }
        var rows: [RemoteCredentialChange] = []
        switch change.op {
        case .add:
            guard let value = change.value else { throw RemoteCredentialError.invalidValue }
            rows = [try put(value, in: own)]
            list.entries.append(CredListEntry(reference: item.name, service: item.service, description: item.description, scopes: [own]))
            if item.isDefault, let service = item.service { list.makeDefault(item.name, of: service) }
        case .changeValue:
            guard let value = change.value else { throw RemoteCredentialError.invalidValue }
            _ = try index()
            // Only the row changes, so the list of names isn't written again.
            return [try put(value, in: own)]
        case .move:
            let place = try scope(change.to), index = try index()
            rows = [try await put(in: place), .delete(scope: own, reference: item.name)]
            list.entries[index].scopes = [place]
        case .copy:
            let place = try scope(change.to)
            var copy = list.entries[try index()]
            copy.scopes = [place]
            rows = [try await put(in: place)]
            list.entries.append(copy)
        case .makeDefault:
            let entry = list.entries[try index()]
            guard let service = entry.service else { throw RemoteCredentialError.notFound }
            list.makeDefault(entry.reference, of: service)
        case .delete:
            let gone = list.entries.remove(at: try index())
            rows = [.delete(scope: own, reference: item.name)]
            // A default names a reference, so it stays while another scope has the name.
            if !list.entries.contains(where: { key($0.reference) == key(gone.reference) }) {
                list.defaults.removeAll { key($0.reference) == key(gone.reference) }
            }
        }
        return rows + [.names(list)]
    }

    // MARK: - An agent's request

    /// Gives an agent what it asked for, as one commit: a row in `place`, with its entry in the list of names. For one
    /// `session` the row is in that host's scope and names it, and the list stays as it is. `reference` may be an App ID,
    /// which `connections` finds the connection of. A credential that has a row already is copied from it, and a named
    /// value that differs between scopes is refused; only a connection with no row asks `fetch` for its key. What was
    /// given before isn't written again, so an approval whose answer didn't reach the host can be tried again.
    public func approve(_ reference: String, in place: RemoteConnectionPlace, session: String?,
        connections: () async throws -> [RemoteAccountConnection],
        key fetch: (_ id: String) async throws -> RemoteAgoraKey) async throws {
        try await finish()
        let overview = try await custodian.readable(), scope = try scope(place)
        var list = overview.names
        func entry(_ reference: String) -> Int? { list.entries.firstIndex { key($0.reference) == key(reference) } }
        var index = entry(reference)
        if index == nil, Self.isAppID(reference), let found = try await connections().lazy.compactMap({ connection in
            connection.items.first { $0.id == reference }.flatMap(connection.ref)
        }).first { index = entry(found) }
        guard let index else { throw RemoteCredentialError.notFound }
        let asked = list.entries[index]
        let entries = list.entries.filter { key($0.reference) == key(asked.reference) }
        guard !entries.contains(where: { $0.scopes.contains(scope) }) else { return }
        // The host's row that the list doesn't name is the one for some sessions there.
        var held: CredContent?
        if overview.scopes.first(where: { $0.scope == scope })?.rows.contains(where: { key($0.reference) == key(asked.reference) }) == true {
            held = try await custodian.content(scope: scope, reference: asked.reference)
        }
        if let session, held?.sessions.contains(session) == true { return }
        let source: CredContent
        let kept = entries.flatMap { entry in entry.scopes.map { (scope: $0, reference: entry.reference) } }
        if let first = kept.first {
            source = try await custodian.content(scope: first.scope, reference: first.reference)
            // A named value can differ by scope, and the request doesn't say which one its agent needs.
            for other in isConnection(asked.reference) ? [] : kept.dropFirst() {
                guard try await custodian.content(scope: other.scope, reference: other.reference) == source else {
                    throw RemoteCredentialError.refused("\(asked.reference) has different values in different scopes. "
                        + "In Credentials, copy the one the agent needs.")
                }
            }
        } else if let held {
            source = held
        } else if let id = try await connections().lazy.compactMap({ connection in
            connection.items.first { item in connection.ref(item).map(key) == key(asked.reference) }?.id
        }).first {
            source = content(try await fetch(id))
        } else {
            throw RemoteCredentialError.notFound
        }
        if case .value(let value, _) = source, let refusal = Self.refusal(name: asked.reference, value: value, holds: { other in
            list.entries.contains { key($0.reference) == key(other) && $0.scopes.contains(scope) }
        }) { throw refusal }
        let sessions = session.map { (held?.sessions ?? []) + [$0] } ?? []
        var rows: [RemoteCredentialChange] = [.put(scope: scope, reference: asked.reference, content: source.with(sessions: sessions))]
        if session == nil {
            if isConnection(asked.reference) {
                // A connection's rows are written together.
                rows += asked.scopes.map { .put(scope: $0, reference: asked.reference, content: source) }
                list.entries[index].scopes.append(scope)
            } else {
                var copy = asked
                copy.scopes = [scope]
                list.entries.append(copy)
            }
            rows.append(.names(list))
        }
        try await custodian.commit(rows, readAt: overview.directoryCounter ?? 0)
    }

    /// What agents have for one session: the `sessions` of every host row that the list of names doesn't give the host.
    public func sessions() async throws -> [RemoteSessionAccess] { try await sessions(custodian.readable()) }

    private func sessions(_ overview: RemoteCredentialOverview) async throws -> [RemoteSessionAccess] {
        var list: [RemoteSessionAccess] = []
        for held in overview.scopes where held.scope.kind == .host {
            guard let host = held.scope.id else { continue }
            for row in held.rows where !overview.names.entries.contains(where: {
                key($0.reference) == key(row.reference) && $0.scopes.contains(held.scope)
            }) {
                list += try await custodian.content(scope: held.scope, reference: row.reference).sessions
                    .map { RemoteSessionAccess(reference: row.reference, host: host, session: $0) }
            }
        }
        return list
    }

    /// Takes these sessions' access away with nobody asked: the core finds that commit routine. One that is gone
    /// already is no failure.
    public func end(_ gone: [RemoteSessionAccess]) async throws {
        let overview = try await custodian.readable()
        let held = try await sessions(overview).filter(gone.contains)
        let rows = Dictionary(grouping: held, by: { [$0.host, $0.reference] }).map { row, list in
            RemoteCredentialChange.removeSessions(scope: .host(row[0]), reference: row[1], sessions: list.map(\.session))
        }
        guard !rows.isEmpty else { return }
        try await custodian.apply(rows, readAt: overview.directoryCounter ?? 0, routineOnly: true)
    }

    /// Whether a name is one of Atem's own lists, which no credential can have.
    public static func isReserved(_ name: String) -> Bool {
        (try? credReference(reference: name)).map { $0.kind == .names || $0.kind == .tools } ?? false
    }

    /// Whether an agent's request names an App ID, as a locked host's does when it can't tell which connection has it.
    public static func isAppID(_ reference: String) -> Bool { reference.wholeMatch(of: #/[0-9a-f]{32}/#) != nil }

    // MARK: - Connections

    /// What the list of names holds of a connection, for a page to carry into its next change. `connection` is the
    /// service's as it is now: its items by id and name. The list has only what is ticked. `revision` is the directory's counter, which every commit to
    /// the account's credentials raises, and nil while there is none.
    public func read(_ connection: RemoteAccountConnection) async throws -> (connection: RemoteAccountConnection, revision: String?) {
        let overview = try await custodian.readable()
        return (Self.read(connection, overview), Self.revision(overview))
    }

    /// What is saved of a connection whose sign-in ended, so its service can't say what it has: the list of names'
    /// entries stand in for its items, each by its reference. Only for showing: an item's `id` finds no key, and there
    /// is no revision to save on.
    public func kept(_ connection: RemoteAccountConnection) async throws -> RemoteAccountConnection {
        let overview = try await custodian.readable()
        var kept = connection
        kept.items = overview.names.entries.compactMap { entry in
            guard isConnection(entry.reference), let colon = entry.reference.firstIndex(of: ":"),
                  RemoteAccountConnection.sameService(String(entry.reference[..<colon]), connection.service) else { return nil }
            return .init(id: entry.reference, name: String(entry.reference[entry.reference.index(after: colon)...]))
        }
        return Self.read(kept, overview)
    }

    /// The connections whose keys a host that reads `places` holds, its MCP servers included, by reference and sorted:
    /// what an approval for one session gave it too.
    public func connections(in places: [RemoteConnectionPlace]) async throws -> [String] {
        let scopes = Set(try places.map { try scope($0) }), overview = try await custodian.readable()
        let held = overview.scopes.filter { scopes.contains($0.scope) }.flatMap(\.rows).map(\.reference).filter(isConnection)
        return Dictionary(held.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first }).values.sorted()
    }

    private static func read(_ connection: RemoteAccountConnection, _ overview: RemoteCredentialOverview) -> RemoteAccountConnection {
        let nameable = connection.nameable
        var ticked: Set<String> = []
        let items = connection.items.map { item in
            var read = RemoteAccountConnection.Item(id: item.id, name: item.name, ref: connection.ref(item))
            guard nameable.contains(item.id), let ref = read.ref,
                  let entry = overview.names.entries.first(where: { key($0.reference) == key(ref) }) else { return read }
            let defaults = overview.names.defaults.filter { key($0.reference) == key(ref) }
            ticked.insert(item.id)
            read.description = entry.description
            read.places = entry.scopes.compactMap { RemoteConnectionPlace($0) }
            read.isDefault = defaults.contains { $0.groupId == nil }
            read.defaultIn = defaults.compactMap(\.groupId)
            return read
        }
        var saved = connection
        saved.only = ticked
        saved.items = items
        return saved
    }

    /// The connections' choices as one commit: a row of an Agora project's key in every place it is ticked for,
    /// and its entry and defaults in the list of names. `connections` are the choices to keep, each item's `id`
    /// finding its key; `names` is what hosts read of them, and `key` fetches one project's App ID and certificate.
    /// `revision` is the read that the save is based on: when the account's credentials changed since, it throws
    /// `RemoteCredentialStoreError.stale` and writes nothing.
    public func save(_ connections: [RemoteAccountConnection], names: RemoteConnectionNames, revision: String?,
        key fetch: (_ id: String) async throws -> RemoteAgoraKey) async throws {
        var overview = try await custodian.readable(), names = names
        guard revision == Self.revision(overview) else { throw RemoteCredentialStoreError.stale }
        if let gone = try await finish() {
            overview = try await custodian.readable()
            names = names.without(gone)
        }
        try await custodian.commit(changes(connections, names, stored: overview.names, key: fetch),
            readAt: overview.directoryCounter ?? 0)
    }

    /// Brings the stored keys up to date with nobody asked, because who can use them doesn't change. `connections`
    /// are the services' as they are now, and `key` fetches one project's App ID and certificate. Each entry that
    /// has a place and whose item is still there is fetched, and one whose fetch fails is skipped. The keys that
    /// changed are written in one commit, the list of names untouched, and it answers how many entries that is.
    /// A commit that the core says the owner confirms throws, and nothing is written.
    @discardableResult
    public func update(_ connections: [RemoteAccountConnection],
        key fetch: (_ id: String) async throws -> RemoteAgoraKey) async throws -> Int {
        let overview = try await custodian.readable()
        let ids = Dictionary(connections.flatMap { connection in
            let nameable = connection.nameable
            return connection.items.filter { nameable.contains($0.id) }
                .compactMap { item in connection.ref(item).map { (key($0), item.id) } }
        }, uniquingKeysWith: { first, _ in first })
        var rows: [RemoteCredentialChange] = []
        var updated = 0
        for entry in overview.names.entries {
            guard isConnection(entry.reference), let first = entry.scopes.first, let id = ids[key(entry.reference)],
                  let agora = try? await fetch(id),
                  try await custodian.content(scope: first, reference: entry.reference) != content(agora) else { continue }
            rows += entry.scopes.map { .put(scope: $0, reference: entry.reference, content: content(agora)) }
            // The key for some sessions there, which it keeps.
            for scope in Self.sessionScopes(of: entry, in: overview) {
                guard case .connection(_, _, let sessions) = try await custodian.content(scope: scope,
                    reference: entry.reference) else { continue }
                rows.append(.put(scope: scope, reference: entry.reference, content: content(agora, sessions: sessions)))
            }
            updated += 1
        }
        if !rows.isEmpty { try await custodian.apply(rows, readAt: overview.directoryCounter ?? 0, routineOnly: true) }
        return updated
    }

    /// The hosts where only some sessions have an entry's credential: a host's row that the entry doesn't name.
    static func sessionScopes(of entry: CredListEntry, in overview: RemoteCredentialOverview) -> [CredScope] {
        overview.scopes.filter { held in
            held.scope.kind == .host && !entry.scopes.contains(held.scope)
                && held.rows.contains { key($0.reference) == key(entry.reference) }
        }.map(\.scope)
    }

    static func revision(_ overview: RemoteCredentialOverview) -> String? { revision(overview.directoryCounter) }

    static func revision(_ counter: UInt64?) -> String? { counter.map { String($0) } }

    /// The rows and the list for the choices to keep. The connections' entries and defaults become `names`'; the
    /// named values' and the MCP servers' stay as they are stored.
    private func changes(_ connections: [RemoteAccountConnection], _ names: RemoteConnectionNames, stored: CredNamesList,
        key fetch: (String) async throws -> RemoteAgoraKey) async throws -> [RemoteCredentialChange] {
        let ids = Dictionary(connections.flatMap { connection in
            connection.shown.compactMap { item in connection.ref(item).map { ($0, item.id) } }
        }, uniquingKeysWith: { first, _ in first })
        let before = stored.entries.filter { isServiceConnection($0.reference) }
        var rows: [RemoteCredentialChange] = []
        var entries: [CredListEntry] = []
        for entry in names.entries {
            let scopes = try entry.scopes.map { try scope($0) }
            let had = before.first { key($0.reference) == key(entry.ref) }?.scopes ?? []
            entries.append(CredListEntry(reference: entry.ref, service: nil, description: entry.description, scopes: scopes))
            // A connection's rows are written together with one content, so one that gains a place is put in all
            // of its places. Only then is its certificate fetched.
            guard scopes.contains(where: { !had.contains($0) }) else { continue }
            guard let id = ids[entry.ref] else { throw RemoteCredentialError.notFound }
            let agora = content(try await fetch(id))
            rows += scopes.map { .put(scope: $0, reference: entry.ref, content: agora) }
        }
        // A place that was unticked, or a connection that Atem no longer sees, loses its row.
        for old in before {
            let kept = entries.first { key($0.reference) == key(old.reference) }?.scopes ?? []
            rows += old.scopes.filter { !kept.contains($0) }.map { .delete(scope: $0, reference: old.reference) }
        }
        let defaults = names.defaults.map { CredListDefault(service: $0.service, reference: $0.ref, groupId: $0.groupID) }
        // A service has one default in each group and one with none, so a named value keeps its own only where
        // no connection has it now.
        let others = stored.defaults.filter { other in
            !isServiceConnection(other.reference) && !defaults.contains {
                $0.groupId == other.groupId && RemoteAccountConnection.sameService($0.service, other.service)
            }
        }
        return rows + [.names(CredNamesList(entries: entries + stored.entries.filter { !isServiceConnection($0.reference) },
            defaults: defaults + others))]
    }
}

import AstationRemote
import AtemClient
import Foundation

// The Credentials and Connections pages' stores, kept in Atem's credentials. A save is one commit of the rows and
// the list of names that describes them. The shared client's signer shows its own summary of the commit at Touch
// ID, so the pages' `reason` isn't shown.

extension CredScope {
    init(_ place: ConnectionPlace) {
        switch place {
        case .global: self = .global
        case .host(let id): self = .host(id)
        case .project(let id): self = .project(id)
        case .repo(let key): self = .repo(key)
        }
    }
}

extension ConnectionPlace {
    init?(_ scope: CredScope) {
        switch (scope.kind, scope.id) {
        case (.global, _): self = .global
        case (.host, let id?): self = .host(id)
        case (.project, let id?): self = .project(id)
        case (.repo, let key?): self = .repo(key)
        default: return nil
        }
    }
}

/// A reference as Atem compares it: two that differ only in ASCII case are one.
private func key(_ reference: String) -> String { (try? credReference(reference: reference))?.key ?? reference }

/// A `:` makes a reference a connection's.
private func isConnection(_ reference: String) -> Bool { reference.contains(":") }

private extension RemoteCredentialCustodian {
    /// What this Mac can read. Credentials that another manager wrote can't be read here.
    func readable() async throws -> RemoteCredentialOverview {
        let overview = try await overview()
        if case .takeoverRequired(let signer) = overview.status { throw RemoteCredentialError.takeoverRequired(signer: signer) }
        return overview
    }

    /// One commit. The core says whether the owner confirms it, and one they don't confirm throws `CancellationError`.
    func commit(_ changes: [RemoteCredentialChange]) async throws {
        do { try await apply(changes) } catch RemoteCredentialError.cancelled { throw CancellationError() }
    }
}

private extension CredNamesList {
    /// A service has one default with no project.
    mutating func makeDefault(_ reference: String, of service: String) {
        defaults.removeAll { $0.projectId == nil && AccountConnection.sameService($0.service, service) }
        defaults.append(CredListDefault(service: service, reference: reference, projectId: nil))
    }
}

extension ScopedItemStore {
    static let notYet = "Memory and vaults can’t be saved from this Mac yet."

    /// The account's named values, kept in Atem's credentials. Facts and vaults wait for Atem's rows: there are
    /// none to read yet, and a change to one is refused.
    static func credentials(_ custodian: RemoteCredentialCustodian) -> ScopedItemStore {
        ScopedItemStore(read: { kind in
            guard kind == .credential else { return [] }
            return namedValues(try await custodian.readable())
        }, save: { change, _ in
            try await custodian.commit(changes(change, on: custodian))
        })
    }

    /// Every named value in the list of names, with what the overview knows of its row.
    private static func namedValues(_ overview: RemoteCredentialOverview) -> [ScopedItem] {
        let list = overview.names
        return list.entries.compactMap { entry in
            // A named value is in one scope.
            guard !isConnection(entry.reference), let scope = entry.scopes.first, let place = ConnectionPlace(scope) else { return nil }
            let row = overview.scopes.first { $0.scope == scope }?.rows.first { key($0.reference) == key(entry.reference) }
            var detail = row.map { "Version \($0.version)" } ?? ""
            if let row, !overview.fetchLogUnavailable {
                detail += " · " + (row.lastFetch.map { "last used by \($0.host) \(HostLockTimes().when($0.at))" } ?? "never fetched")
            }
            // A default names a reference, so the same name with the same service in another scope is that default there.
            let isDefault = entry.service.map { service in
                list.defaults.contains {
                    $0.projectId == nil && AccountConnection.sameService($0.service, service) && key($0.reference) == key(entry.reference)
                }
            } ?? false
            return ScopedItem(id: [place.scope, place.id ?? "", key(entry.reference)].joined(separator: " "), kind: .credential,
                name: entry.reference, description: entry.description, detail: detail, scope: place, service: entry.service,
                isDefault: isDefault)
        }
    }

    /// One change as the rows it writes and the list of names that describes them.
    private static func changes(_ change: ScopedChange, on custodian: RemoteCredentialCustodian) async throws -> [RemoteCredentialChange] {
        switch change {
        case .add(let item, _), .move(let item, _), .copy(let item, _), .makeDefault(let item), .delete(let item):
            guard item.kind == .credential else { throw AtemCredentialServiceError.unavailable(notYet) }
        }
        var list = try await custodian.names()
        /// Where the item's entry is in the list: a named value's one scope finds it.
        func index(_ item: ScopedItem) throws -> Int {
            guard let index = list.entries.firstIndex(where: {
                key($0.reference) == key(item.name) && $0.scopes == [CredScope(item.scope)]
            }) else { throw RemoteCredentialError.notFound }
            return index
        }
        /// A value's row in a scope. What the sheet refuses isn't written, whoever asks.
        func put(_ name: String, _ value: String, in scope: CredScope) throws -> RemoteCredentialChange {
            if let refusal = ScopePick.refusal(name: name, value: value, holds: { other in
                list.entries.contains { key($0.reference) == key(other) && $0.scopes.contains(scope) }
            }) { throw refusal }
            return .put(scope: scope, reference: name, content: .value(value: value, sessions: []))
        }
        /// The item's value as a row of another scope.
        func put(_ item: ScopedItem, in place: ConnectionPlace) async throws -> RemoteCredentialChange {
            guard case .value(let value, _) = try await custodian.content(scope: CredScope(item.scope), reference: item.name) else {
                throw RemoteCredentialError.notFound
            }
            return try put(item.name, value, in: CredScope(place))
        }
        var rows: [RemoteCredentialChange] = []
        switch change {
        case .add(let item, let value):
            guard let value else { throw RemoteCredentialError.invalidValue }
            let scope = CredScope(item.scope)
            rows = [try put(item.name, value, in: scope)]
            list.entries.append(CredListEntry(reference: item.name, service: item.service, description: item.description, scopes: [scope]))
            if item.isDefault, let service = item.service { list.makeDefault(item.name, of: service) }
        case .move(let item, let place):
            let index = try index(item)
            rows = [try await put(item, in: place), .delete(scope: CredScope(item.scope), reference: item.name)]
            list.entries[index].scopes = [CredScope(place)]
        case .copy(let item, let place):
            var copy = list.entries[try index(item)]
            copy.scopes = [CredScope(place)]
            rows = [try await put(item, in: place)]
            list.entries.append(copy)
        case .makeDefault(let item):
            let entry = list.entries[try index(item)]
            guard let service = entry.service else { throw RemoteCredentialError.notFound }
            list.makeDefault(entry.reference, of: service)
        case .delete(let item):
            let index = try index(item)
            let gone = list.entries.remove(at: index)
            rows = [.delete(scope: CredScope(item.scope), reference: item.name)]
            // A default names a reference, so it stays while another scope has the name.
            if !list.entries.contains(where: { key($0.reference) == key(gone.reference) }) {
                list.defaults.removeAll { key($0.reference) == key(gone.reference) }
            }
        }
        return rows + [.names(list)]
    }
}

extension ConnectionSaving {
    /// Agora Console's connection, kept in Atem's credentials: a row of a project's key in every place it is ticked
    /// for, and its entry and defaults in the list of names. `projects` are Agora Console's now, `key` fetches one's
    /// App ID and certificate, and `read` gets what the list holds after every save and refresh.
    static func agora(_ custodian: RemoteCredentialCustodian, projects: @escaping () async -> [AgoraProject],
        key fetch: @escaping (_ id: String) async throws -> AgoraProject,
        read: @escaping (AccountConnection) async -> Void) -> ConnectionSaving {
        let refresh: () async throws -> Void = { await read(saved(try await custodian.readable(), projects: await projects())) }
        return ConnectionSaving(save: { connections, names, _ in
            let overview = try await custodian.readable()
            guard connections.allSatisfy({ $0.revision == revision(overview) }) else { throw StaleRevision() }
            try await custodian.commit(changes(connections, names, stored: overview.names, key: fetch))
            try await refresh()
        }, refresh: refresh)
    }

    /// The directory's counter, which every commit to the account's credentials raises. nil while there is none.
    private static func revision(_ overview: RemoteCredentialOverview) -> String? { overview.directoryCounter.map { String($0) } }

    /// What the list of names holds of Agora Console's projects, for the page to carry into its next change. The
    /// list has only what is ticked, so a whole connection ticked reads back as each of its projects ticked.
    private static func saved(_ overview: RemoteCredentialOverview, projects: [AgoraProject]) -> AccountConnection {
        var connection = AccountConnection.agora(projects: projects, account: nil, saved: nil)
        connection.seen = .all
        var ticked: Set<String> = []
        for item in connection.shown {
            guard let ref = connection.ref(item),
                  let entry = overview.names.entries.first(where: { key($0.reference) == key(ref) }) else { continue }
            let defaults = overview.names.defaults.filter { key($0.reference) == key(ref) }
            ticked.insert(item.id)
            connection.update(item.id) {
                $0.description = entry.description
                $0.places = entry.scopes.compactMap { ConnectionPlace($0) }
                $0.isDefault = defaults.contains { $0.projectId == nil }
                $0.defaultIn = defaults.compactMap(\.projectId)
            }
        }
        connection.seen = .only(ticked)
        connection.revision = revision(overview)
        return connection
    }

    /// The rows and the list for the choices to keep. The connections' entries and defaults become `names`'; the
    /// named values' stay as they are stored.
    private static func changes(_ connections: [AccountConnection], _ names: ConnectionNames, stored: CredNamesList,
        key fetch: (String) async throws -> AgoraProject) async throws -> [RemoteCredentialChange] {
        let ids = Dictionary(connections.flatMap { connection in
            connection.shown.compactMap { item in connection.ref(item).map { ($0, item.id) } }
        }, uniquingKeysWith: { first, _ in first })
        let before = stored.entries.filter { isConnection($0.reference) }
        var rows: [RemoteCredentialChange] = []
        var entries: [CredListEntry] = []
        for entry in names.entries {
            let scopes = entry.scopes.map { CredScope($0) }
            let had = before.first { key($0.reference) == key(entry.ref) }?.scopes ?? []
            entries.append(CredListEntry(reference: entry.ref, service: nil, description: entry.description, scopes: scopes))
            // A connection's rows are written together with one content, so one that gains a place is put in all
            // of its places. Only then is its certificate fetched.
            guard scopes.contains(where: { !had.contains($0) }) else { continue }
            guard let id = ids[entry.ref] else { throw RemoteCredentialError.notFound }
            let project = try await fetch(id)
            let content = CredContent.connection(publicFields: [CredField(name: "app_id", value: project.vendorKey)],
                secretFields: project.signKey.isEmpty ? [] : [CredField(name: "certificate", value: project.signKey)], sessions: [])
            rows += scopes.map { .put(scope: $0, reference: entry.ref, content: content) }
        }
        // A place that was unticked, or a connection that Atem no longer sees, loses its row.
        for old in before {
            let kept = entries.first { key($0.reference) == key(old.reference) }?.scopes ?? []
            rows += old.scopes.filter { !kept.contains($0) }.map { .delete(scope: $0, reference: old.reference) }
        }
        let defaults = names.defaults.map { CredListDefault(service: $0.service, reference: $0.ref, projectId: $0.projectID) }
        // A service has one default in each project and one with none, so a named value keeps its own only where
        // no connection has it now.
        let others = stored.defaults.filter { other in
            !isConnection(other.reference) && !defaults.contains {
                $0.projectId == other.projectId && AccountConnection.sameService($0.service, other.service)
            }
        }
        return rows + [.names(CredNamesList(entries: entries + stored.entries.filter { !isConnection($0.reference) },
            defaults: defaults + others))]
    }
}

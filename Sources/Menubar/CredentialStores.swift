import AstationRemote
import Foundation

// The Credentials and Connections pages' stores, kept in Atem's credentials: the Mac's models over the store that
// the Mac and the phones share. The shared client's signer shows its own summary of a commit at Touch ID, so the
// pages' `reason` isn't shown.

extension RemoteConnectionPlace {
    init(_ place: ConnectionPlace) { self.init(scope: place.scope, id: place.id) }
}

extension ConnectionPlace {
    init?(_ place: RemoteConnectionPlace) {
        switch (place.scope, place.id) {
        case ("global", _): self = .global
        case ("host", let id?): self = .host(id)
        case ("project", let id?): self = .project(id)
        case ("repo", let key?): self = .repo(key)
        default: return nil
        }
    }
}

extension RemoteScopedItem.Kind {
    init(_ kind: ScopedItem.Kind) {
        switch kind {
        case .credential: self = .credential
        case .fact: self = .fact
        case .vault: self = .vault
        }
    }
}

extension RemoteScopedItem {
    init(_ item: ScopedItem) {
        self.init(id: item.id, kind: Kind(item.kind), name: item.name, description: item.description, detail: item.detail,
            scope: RemoteConnectionPlace(item.scope), service: item.service, isDefault: item.isDefault)
    }
}

extension ScopedItem {
    init?(_ item: RemoteScopedItem) {
        guard let scope = ConnectionPlace(item.scope) else { return nil }
        let kind: Kind
        switch item.kind {
        case .credential: kind = .credential
        case .fact: kind = .fact
        case .vault: kind = .vault
        }
        self.init(id: item.id, kind: kind, name: item.name, description: item.description, detail: item.detail, scope: scope,
            service: item.service, isDefault: item.isDefault)
    }
}

extension RemoteScopedChange {
    init(_ change: ScopedChange) {
        switch change {
        case .add(let item, let value): self.init(op: .add, item: RemoteScopedItem(item), value: value)
        case .move(let item, let place): self.init(op: .move, item: RemoteScopedItem(item), to: RemoteConnectionPlace(place))
        case .copy(let item, let place): self.init(op: .copy, item: RemoteScopedItem(item), to: RemoteConnectionPlace(place))
        case .makeDefault(let item): self.init(op: .makeDefault, item: RemoteScopedItem(item))
        case .delete(let item): self.init(op: .delete, item: RemoteScopedItem(item))
        }
    }
}

extension RemoteAccountConnection {
    init(_ connection: AccountConnection) {
        // A whole connection is each item it has now: one it gains later stays hidden.
        var only = Set(connection.items.map(\.id))
        if case .only(let ids) = connection.seen { only = ids }
        self.init(id: connection.id, source: connection.source, service: connection.service, only: only,
            items: connection.items.map {
                Item(id: $0.id, name: $0.name, description: $0.description, places: $0.places.map { RemoteConnectionPlace($0) },
                    isDefault: $0.isDefault, defaultIn: $0.defaultIn)
            })
    }
}

extension AccountConnection {
    /// What the store read of a connection, at `revision`.
    init(_ connection: RemoteAccountConnection, revision: String?) {
        self.init(id: connection.id, source: connection.source, service: connection.service, account: nil,
            seen: .only(connection.only),
            items: connection.items.map {
                Item(id: $0.id, name: $0.name, description: $0.description, places: $0.places.compactMap { ConnectionPlace($0) },
                    isDefault: $0.isDefault, defaultIn: $0.defaultIn)
            }, revision: revision)
    }
}

extension RemoteConnectionNames {
    init(_ names: ConnectionNames) {
        self.init(entries: names.entries.map {
            Entry(ref: $0.ref, description: $0.description, scopes: $0.scopes.map { RemoteConnectionPlace($0) })
        }, defaults: names.defaults.map { Default(service: $0.service, ref: $0.ref, projectID: $0.projectID) })
    }
}

extension ScopedItemStore {
    static let notYet = "Memory and vaults can’t be saved from this Mac yet."

    /// The account's named values, kept in Atem's credentials. Facts and vaults wait for Atem's rows: there are
    /// none to read yet, and a change to one is refused.
    static func credentials(_ custodian: RemoteCredentialCustodian) -> ScopedItemStore {
        let store = RemoteCredentialStore(custodian)
        return ScopedItemStore(read: { kind in
            try await store.items(RemoteScopedItem.Kind(kind), when: { HostLockTimes().when($0) }).compactMap { ScopedItem($0) }
        }, save: { change, _ in
            do { try await store.save(RemoteScopedChange(change)) } catch RemoteCredentialStoreError.notYet {
                throw AtemCredentialServiceError.unavailable(notYet)
            }
        })
    }
}

extension ConnectionSaving {
    /// Agora Console's connection, kept in Atem's credentials: a row of a project's key in every place it is ticked
    /// for, and its entry and defaults in the list of names. `projects` are Agora Console's now, `key` fetches one's
    /// App ID and certificate, and `read` gets what the list holds after every save and refresh.
    static func agora(_ custodian: RemoteCredentialCustodian, projects: @escaping () async -> [AgoraProject],
        key fetch: @escaping (_ id: String) async throws -> AgoraProject,
        read: @escaping (AccountConnection) async -> Void) -> ConnectionSaving {
        let store = RemoteCredentialStore(custodian)
        let refresh: () async throws -> Void = {
            let saved = try await store.read(RemoteAccountConnection(.agora(projects: await projects(), account: nil, saved: nil)))
            await read(AccountConnection(saved.connection, revision: saved.revision))
        }
        return ConnectionSaving(save: { connections, names, _ in
            // The page's connections come from one read, so they carry its one revision.
            let revisions = Set(connections.map(\.revision))
            guard revisions.count == 1, let revision = revisions.first else { throw StaleRevision() }
            do {
                try await store.save(connections.map { RemoteAccountConnection($0) }, names: RemoteConnectionNames(names),
                    revision: revision) { id in
                    let project = try await fetch(id)
                    return RemoteAgoraKey(appID: project.vendorKey, certificate: project.signKey)
                }
            } catch RemoteCredentialStoreError.stale { throw StaleRevision() }
            try await refresh()
        }, refresh: refresh)
    }
}

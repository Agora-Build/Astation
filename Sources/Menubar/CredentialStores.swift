import AstationRemote
import AtemClient
import Foundation

// The Credentials and Connections pages' stores, kept in Atem's credentials, and the memory and vaults pages', kept in
// Atem's rows: the Mac's models over the stores that the Mac and the phones share. The shared client's signer shows its
// own summary of a commit at Touch ID, so the pages' `reason` isn't shown.

extension RemoteConnectionPlace {
    init(_ place: ConnectionPlace) { self.init(scope: place.scope, id: place.id) }
}

extension ConnectionPlace {
    init?(_ place: RemoteConnectionPlace) {
        switch (place.scope, place.id) {
        case ("global", _): self = .global
        case ("host", let id?): self = .host(id)
        case ("group", let id?): self = .group(id)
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
        case .changeValue(let item, let value): self.init(op: .changeValue, item: RemoteScopedItem(item), value: value)
        case .move(let item, let place): self.init(op: .move, item: RemoteScopedItem(item), to: RemoteConnectionPlace(place))
        case .copy(let item, let place): self.init(op: .copy, item: RemoteScopedItem(item), to: RemoteConnectionPlace(place))
        case .makeDefault(let item): self.init(op: .makeDefault, item: RemoteScopedItem(item))
        case .delete(let item): self.init(op: .delete, item: RemoteScopedItem(item))
        }
    }
}

extension RemoteAccountConnection {
    init(_ connection: AccountConnection) {
        self.init(id: connection.id, source: connection.source, service: connection.service, only: connection.only,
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
            only: connection.only,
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
        }, defaults: names.defaults.map { Default(service: $0.service, ref: $0.ref, groupID: $0.groupID) })
    }
}

extension ScopedItemStore {
    /// The account's named values.
    static func credentials(_ custodian: RemoteCredentialCustodian) -> ScopedItemStore {
        let credentials = RemoteCredentialStore(custodian)
        var store = ScopedItemStore(credentials)
        store.unfinished = { try await credentials.unfinished() }
        // One answer covers it, whether it takes one commit or two.
        store.finish = {
            try await AtemCredentialSigner.$entry.withValue(OwnerConfirmation()) { _ = try await credentials.finish() }
        }
        // The same for the commit and the hosts' new keys.
        store.startOver = {
            do { try await AtemCredentialSigner.$entry.withValue(OwnerConfirmation()) { try await credentials.startOver() } }
            catch RemoteCredentialStoreError.stale { throw StaleRevision() }
        }
        return store
    }

    init(_ store: some RemoteScopedStore) {
        self.init(read: { kind in
            try await store.items(RemoteScopedItem.Kind(kind), when: { HostLockTimes().when($0) }).compactMap { ScopedItem($0) }
        }, save: { change, _ in
            do { try await store.save(RemoteScopedChange(change)) } catch RemoteCredentialStoreError.stale { throw StaleRevision() }
        })
    }
}

extension RemoteRowsStore {
    /// The memory and vaults of the account signed in to, as its device list is now.
    @MainActor init(hub: AstationHubManager) throws {
        guard !hub.needsAccountSignIn else { throw AtemCredentialServiceError.signedOut }
        let coordinator = try hub.recoveryCoordinator(), relay = coordinator.relayURL
        let identity = hub.atemE2EIdentity, auth = hub.accountAuth
        let list: MembershipLog
        do { list = try coordinator.custodyMembership() }
        catch RemoteRecoveryError.notCommitted { throw AtemCredentialServiceError.noDeviceList }
        let signing = try identity.remotePublicKeys(create: false).signing
        self.init(try RemoteRowsHTTP(relayURL: relay, device: coordinator.managerID, genesis: list.genesisHash(),
            sign: { try identity.signRowsRequest($0, expectedPublicKey: signing) },
            accessToken: { try await auth.accessToken(relayURL: relay) }),
            keys: try DataEncryptionKeyManager.shared.recoveryKeys(dataAccount: coordinator.accountID).map { AccountKey(kid: $0.kid, k: $0.key) },
            kid: keyCurrentKid(log: list), repos: { [weak hub] in
                guard let hub else { throw CancellationError() }
                return try await hub.accountGroups.repos(in: list) + hub.seenRepos.names.values
            }, name: { [weak hub] id in
                // Its ID stands in for a name it doesn't have.
                hub.map { $0.name(of: id) }.flatMap { $0 == id ? nil : $0 }
            }, log: { Log.info("[Memory] \($0)") })
    }
}

extension ConnectionSaving {
    /// Agora Console's connection, kept in Atem's credentials: a row of a project's key in every place it is ticked
    /// for, and its entry and defaults in the list of names. `projects` are Agora Console's now, nil once its sign-in
    /// ended. `key` fetches one's App ID and certificate, and `read` gets what the list holds after every save and refresh.
    static func agora(_ custodian: RemoteCredentialCustodian, projects: @escaping () async -> [AgoraProject]?,
        key fetch: @escaping (_ id: String) async throws -> AgoraProject,
        read: @escaping (AccountConnection) async -> Void) -> ConnectionSaving {
        let store = RemoteCredentialStore(custodian)
        let refresh: () async throws -> Void = {
            guard let projects = await projects() else {
                var kept = AccountConnection(try await store.kept(RemoteAccountConnection(.agora(projects: [], account: nil, saved: nil))),
                    revision: nil)
                kept.needsSignIn = true
                return await read(kept)
            }
            let saved = try await store.read(RemoteAccountConnection(.agora(projects: projects, account: nil, saved: nil)))
            await read(AccountConnection(saved.connection, revision: saved.revision))
        }
        return ConnectionSaving(save: { connections, names, _ in
            guard !connections.contains(where: \.needsSignIn) else { throw PortalAPIError.connectAgora }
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

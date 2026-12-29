import AstationRemote
import AtemClient
import Foundation

enum AccountGroupsError: LocalizedError, Equatable {
    /// The host, by name: its messaging key isn't on the list, and it has no verified link to this Mac to give it over.
    case hostNotConnected(String)
    /// The group is on the list, or off it, and a credentials change that calls for failed.
    case credentialsNotUpdated, deletedCredentialsNotUpdated

    var errorDescription: String? {
        switch self {
        case .hostNotConnected(let name):
            return "\(name) isn’t connected to this Mac, so its messaging key can’t be added. Connect it and try again."
        case .credentialsNotUpdated:
            return "The group is saved, but its hosts’ access to credentials wasn’t fully updated. " + AtemCredentialService.finish
        case .deletedCredentialsNotUpdated:
            return "The group is deleted, but its hosts’ access to credentials wasn’t fully updated. " + AtemCredentialService.finish
        }
    }
}

/// Settings › Groups on the account's device list: its groups, each with the repos of its sealed document,
/// and a save as the entries it signs.
@MainActor
final class AccountGroups: ObservableObject {
    /// What the store reaches, on the account and Station signed in to at each call.
    struct Access {
        /// The device list this Mac last committed, read without the account lock.
        var list: @MainActor () throws -> MembershipLog
        /// The repos of a group's document as Git spells them, by key; nil when the Station keeps no copy of it.
        var readRepos: @MainActor (_ groupID: String, _ reposHash: String, MembershipLog) async throws -> [String: String]?
        /// Stores the document of `labels`, repos as Git spells them, and gives its `repos_hash`.
        var saveRepos: @MainActor (_ groupID: String, _ labels: [String], MembershipLog) async throws -> String
        /// Asks a host for its messaging key over its verified link at `head`.
        var hostKey: @MainActor (_ host: String, _ head: LogHead) async throws -> RemotePairingHostKey
        /// Asks the owner with `reason`, for an answer that `owner` then holds. False when they didn't confirm.
        var confirm: @MainActor (_ reason: String, _ owner: OwnerConfirmation) async -> Bool
        /// Moves a group's memory, skills and vaults to Global.
        var moveToGlobal: @MainActor (_ groupID: String) async throws -> Void
        /// Signs the hosts' missing keys and then the group change, from `head`, once the owner confirms `reason`,
        /// and gives the list the group's own entry follows. `owner` holds an answer that counts for it already.
        var sign: @MainActor (RemoteMessagingGroupChange, _ keys: [RemotePairingHostKey], _ head: LogHead, _ reason: String,
            _ owner: OwnerConfirmation) async throws -> MembershipLog
        /// Waits for the credentials to follow the entries this Mac applied. False when they didn't follow one it
        /// signed after `list`.
        var followed: @MainActor (_ list: MembershipLog) async -> Bool
    }

    @Published private(set) var groups: [AccountGroup] = []
    /// When each group was first saved, by its ID.
    @Published private(set) var created: [String: Date] = [:]
    /// Hosts whose messaging key is on the device list.
    @Published private(set) var hostKeys: Set<String> = []
    /// Why the groups can't be read, in place of the ones shown.
    @Published private(set) var unread: String?
    private let access: Access
    /// The head of the list shown, which a new group's save is checked against. nil while none could be read.
    private(set) var revision: String?
    /// By `repos_hash`: a document never changes under its hash.
    private var documents: [String: [String: String]] = [:]
    private var shows = 0

    init(access: Access) { self.access = access }

    /// A group's name, for an agent that runs in it.
    func name(_ id: String?) -> String? { groups.first { $0.id == id }?.name }

    var saving: GroupSaving {
        GroupSaving(set: { try await self.set($0, reason: $1, owner: OwnerConfirmation()) },
            remove: { try await self.remove($0, memory: $1, reason: $2, owner: OwnerConfirmation()) },
            refresh: { try await self.read(self.nextTurn()) })
    }

    /// A page appeared. Groups of another account, or ones that can't be read now, aren't shown.
    func refresh() async {
        let turn = nextTurn()
        do { try await read(turn) } catch {
            guard turn == shows else { return }
            groups = []
            hostKeys = []
            revision = nil
            unread = error.localizedDescription
            Log.info("[Groups] The groups couldn't be read: \(error.localizedDescription)")
        }
    }

    private func nextTurn() -> Int {
        shows += 1
        return shows
    }

    /// A group whose repos can't be read fails the read: shown without them, its next save would drop them.
    private func read(_ turn: Int) async throws {
        let log = try access.list()
        var shown: [AccountGroup] = []
        for group in log.groups() { shown.append(try await self.group(group, in: log)) }
        // A newer read started while the documents were fetched: its list is the one to show.
        guard turn == shows else { return }
        groups = shown.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        created = Self.created(in: log)
        hostKeys = Set(RemoteCredentialHostCheck.hosts(log).filter { RemoteMessagingGroupChange.eligible($0, in: log) })
        revision = log.head().hash
        unread = nil
    }

    /// The scopes a host reads by the list as it is now. The pages keep what they show.
    func places(readBy host: String) async throws -> [RemoteConnectionPlace] {
        let log = try access.list()
        var own: [AccountGroup] = []
        for group in log.groups() where group.hosts.contains(host) { own.append(try await self.group(group, in: log)) }
        return RemoteConnectionPlace.read(by: host, groups: own.map(\.id), repos: Set(own.flatMap(\.repos)).sorted())
    }

    private func group(_ group: GroupInfo, in log: MembershipLog) async throws -> AccountGroup {
        var repos: [String: String] = [:]
        if let hash = group.reposHash { repos = try await document(hash, of: group.id, in: log) }
        return AccountGroup(id: group.id, name: group.name, address: group.address, hosts: group.hosts,
            messaging: group.messaging, repos: repos.keys.sorted(), revision: log.head().hash,
            savedNames: repos.filter { $0.key != $0.value })
    }

    /// The time on the first `group_set` of each group. A later one, such as a rename, keeps the group's ID.
    private static func created(in log: MembershipLog) -> [String: Date] {
        var created: [String: Date] = [:]
        for entry in log.entries() {
            guard let json = try? signedObjectInfo(json: entry).bodyJcs,
                  let body = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  body["action"] as? String == "group_set", let signedAt = (body["signed_at"] as? NSNumber)?.doubleValue,
                  let id = (body["group"] as? [String: Any])?["id"] as? String, created[id] == nil else { continue }
            created[id] = Date(timeIntervalSince1970: signedAt / 1_000)
        }
        return created
    }

    /// A group's repos as Git spells them, by key. Pages then show them by those names.
    func document(_ hash: String, of group: String, in log: MembershipLog) async throws -> [String: String] {
        var repos = documents[hash]
        if repos == nil { repos = try await access.readRepos(group, hash, log) }
        guard let repos else { throw RemoteGroupReposError.refused(404) }
        documents[hash] = repos
        RepoLabels.shared.add(repos)
        return repos
    }

    /// The repos of every group in `log`, as Git spells them.
    func repos(in log: MembershipLog) async throws -> [String] {
        var repos: [String] = []
        for group in log.groups() {
            if let hash = group.reposHash { repos += try await document(hash, of: group.id, in: log).values }
        }
        return repos
    }

    /// Adds a host just paired to the group as it now is. `owner` holds the pairing's answer.
    func add(_ host: String, to id: String, reason: String, owner: OwnerConfirmation) async throws {
        // The credentials follow the pairing's own entries first: they read the list under the account lock.
        _ = await access.followed(try access.list())
        let log = try access.list()
        guard let saved = log.group(groupId: id) else { throw StaleRevision() }
        var group = try await group(saved, in: log)
        guard !group.hosts.contains(host) else { return }
        group.hosts.append(host)
        try await set(group, reason: reason, owner: owner)
    }

    /// `group_set`, after a `host_enc_key` for each of its hosts whose messaging key the list lacks.
    private func set(_ group: AccountGroup, reason: String, owner: OwnerConfirmation) async throws {
        let log = try access.list()
        guard log.head().hash == (group.revision ?? revision) else { throw StaleRevision() }
        let hosts = Array(Set(group.hosts)).sorted()
        let labels = group.repos.map(AccountGroup.label(repo:))
        var reposHash: String?
        if let hash = log.group(groupId: group.id)?.reposHash {
            // The same repos, spelled the same, keep their document, since a new one has a new hash.
            if Set(try await document(hash, of: group.id, in: log).values) == Set(labels) { reposHash = hash }
        }
        if reposHash == nil, !labels.isEmpty {
            let hash = try await access.saveRepos(group.id, labels, log)
            documents[hash] = RemoteGroupRepo.names(labels)
            reposHash = hash
        }
        var keys: [RemotePairingHostKey] = []
        if group.messaging {
            for host in hosts where !RemoteMessagingGroupChange.eligible(host, in: log) {
                keys.append(try await access.hostKey(host, log.head()))
            }
        }
        let saved = GroupInfo(id: group.id, name: group.name, address: group.address, hosts: hosts,
            messaging: group.messaging, reposHash: reposHash)
        let before: MembershipLog
        do { before = try await access.sign(.set(saved), keys, log.head(), reason, owner) } catch {
            // A key signed before the failure stays on the list.
            await refresh()
            throw error
        }
        await refresh()
        // What the credentials miss of a key's entry, the group's own makes up for.
        guard await access.followed(before) else { throw AccountGroupsError.credentialsNotUpdated }
    }

    /// `group_remove`, once the owner confirmed and what they keep moved to Global. The Station erases what is still in
    /// the group when it stores the entry.
    private func remove(_ group: AccountGroup, memory: GroupMemory, reason: String, owner: OwnerConfirmation) async throws {
        let head = try access.list().head()
        guard head.hash == (group.revision ?? revision) else { throw StaleRevision() }
        guard await access.confirm(reason, owner) else { throw CancellationError() }
        if memory == .moveToGlobal { try await access.moveToGlobal(group.id) }
        let before = try await access.sign(.remove(groupID: group.id), [], head, reason, owner)
        await refresh()
        guard await access.followed(before) else { throw AccountGroupsError.deletedCredentialsNotUpdated }
    }
}

extension AccountGroups {
    convenience init(hub: AstationHubManager) {
        unowned let hub = hub // The hub keeps this store.
        func coordinator() throws -> AstationRecoveryCoordinator {
            guard !hub.needsAccountSignIn else { throw AtemCredentialServiceError.signedOut }
            return try hub.recoveryCoordinator()
        }
        func documents(_ coordinator: AstationRecoveryCoordinator) throws -> RemoteGroupReposHTTP {
            let relay = coordinator.relayURL, auth = hub.accountAuth
            return try RemoteGroupReposHTTP(relayURL: relay, accessToken: { try await auth.accessToken(relayURL: relay) })
        }
        func keys(_ coordinator: AstationRecoveryCoordinator) throws -> [AccountKey] {
            try DataEncryptionKeyManager.shared.recoveryKeys(dataAccount: coordinator.accountID).map { AccountKey(kid: $0.kid, k: $0.key) }
        }
        self.init(access: Access(
            list: {
                do { return try coordinator().custodyMembership() }
                catch RemoteRecoveryError.notCommitted { throw AtemCredentialServiceError.noDeviceList }
            },
            readRepos: { group, hash, log in
                let coordinator = try coordinator()
                return try await documents(coordinator).read(groupID: group, reposHash: hash, keys: keys(coordinator),
                    genesis: log.genesisHash(), device: coordinator.managerID)
            },
            saveRepos: { group, labels, log in
                let coordinator = try coordinator(), identity = hub.atemE2EIdentity
                // Sealed under the account key the list has now.
                let kid = keyCurrentKid(log: log) ?? ""
                guard let key = try keys(coordinator).first(where: { $0.kid == kid }) else {
                    throw RemoteGroupReposError.missingKey(kid)
                }
                let signing = try identity.remotePublicKeys(create: false).signing
                return try await documents(coordinator).save(groupID: group, labels: labels, key: key,
                    genesis: log.genesisHash(), device: coordinator.managerID, time: RemoteSystemClock.now().wallMs,
                    sign: { try identity.signRowsRequest($0, expectedPublicKey: signing) })
            },
            hostKey: { host, head in
                guard let link = hub.messagingLink(for: host, head: head) else {
                    let name = hub.supportedAtemClients.first { $0.atemId == host }?.displayName ?? hub.stationHostName(host)
                    throw AccountGroupsError.hostNotConnected(HostDisplayName.read(name) ?? host)
                }
                return try await link.requestMessagingKey()
            },
            confirm: { reason, owner in await owner.answer(reason: reason) != nil },
            moveToGlobal: { try await RemoteRowsStore(hub: hub).moveToGlobal(group: $0) },
            sign: { change, keys, head, reason, owner in
                let coordinator = try coordinator()
                let origin = hub.stationRelayUrl, epoch = hub.integrationAccountGeneration
                let current = { hub.stationRelayUrl == origin && hub.integrationAccountGeneration == epoch && !hub.needsAccountSignIn }
                // One answer covers connecting to the hosts the device check reaches and every entry.
                do {
                    return try await hub.withListedHostChannels(for: coordinator, current: current,
                        confirm: { await owner.answer(reason: reason) != nil }) { reach in
                        try await coordinator.signGroup(change, adding: keys, expected: head, reach: reach, current: current,
                            confirm: { await owner.answer(reason: reason) })
                    }
                } catch { throw hub.named(error) }
            },
            followed: { await hub.atemCredentials.followed(since: $0) }))
    }
}

import AstationRemote
import AtemClient
import Foundation

enum AccountProjectsError: LocalizedError, Equatable {
    /// The host, by name: its messaging key isn't on the list, and it has no verified link to this Mac to give it over.
    case hostNotConnected(String)
    case cannotDelete

    var errorDescription: String? {
        switch self {
        case .hostNotConnected(let name):
            return "\(name) isn’t connected to this Mac, so its messaging key can’t be added. Connect it and try again."
        case .cannotDelete: return "Deleting a project isn’t available yet."
        }
    }
}

/// Settings › Projects on the account's device list: its projects, each with the repos of its sealed document,
/// and a save as the entries it signs.
@MainActor
final class AccountProjects: ObservableObject {
    /// What the store reaches, on the account and Station signed in to at each call.
    struct Access {
        /// The device list this Mac last committed, read without the account lock.
        var list: @MainActor () throws -> MembershipLog
        /// The repos of a project's document; nil when the Station keeps no copy of it.
        var readRepos: @MainActor (_ projectID: String, _ reposHash: String, MembershipLog) async throws -> [String]?
        /// Stores the document of `repos` and gives its `repos_hash`.
        var saveRepos: @MainActor (_ projectID: String, _ repos: [String], MembershipLog) async throws -> String
        /// Asks a host for its messaging key over its verified link at `head`.
        var hostKey: @MainActor (_ host: String, _ head: LogHead) async throws -> RemotePairingHostKey
        /// Signs one entry at `head` once the owner confirms `reason`, and gives the list with it.
        var sign: @MainActor (AstationRecoveryCoordinator.HostMessagingChange, _ head: LogHead, _ reason: String) async throws
            -> MembershipLog
        /// Waits for the credentials to follow the entries this Mac applied.
        var settled: @MainActor () async -> Void
    }

    @Published private(set) var projects: [AccountProject] = []
    /// Hosts whose messaging key is on the device list.
    @Published private(set) var hostKeys: Set<String> = []
    private let access: Access
    /// The head of the list shown, which a new project's save is checked against.
    private var revision: String?
    /// By `repos_hash`: a document never changes under its hash.
    private var documents: [String: [String]] = [:]
    private var shows = 0

    init(access: Access) { self.access = access }

    var saving: ProjectSaving {
        ProjectSaving(set: { try await self.set($0, reason: $1) },
            remove: { _, _, _ in throw AccountProjectsError.cannotDelete },
            refresh: { try await self.read() })
    }

    /// A page appeared. Projects of another account, or ones that can't be read now, aren't shown.
    func refresh() async {
        do { try await read() } catch {
            projects = []
            hostKeys = []
            revision = nil
            Log.info("[Projects] The projects couldn't be read: \(error.localizedDescription)")
        }
    }

    private func read() async throws { await show(try access.list()) }

    /// A project whose repos can't be read now is shown without them. Saving it reads them again first.
    private func show(_ log: MembershipLog) async {
        shows += 1
        let turn = shows
        var shown: [AccountProject] = []
        for project in log.projects() {
            var repos: [String] = []
            if let hash = project.reposHash {
                do { repos = try await document(hash, of: project.id, in: log) ?? [] }
                catch { Log.info("[Projects] The repos of \(project.name) couldn't be read: \(error.localizedDescription)") }
            }
            shown.append(AccountProject(id: project.id, name: project.name, address: project.address, hosts: project.hosts,
                messaging: project.messaging, repos: repos.sorted(), revision: log.head().hash))
        }
        // A newer read started while the documents were fetched: its list is the one to show.
        guard turn == shows else { return }
        projects = shown.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        hostKeys = Set(RemoteCredentialHostCheck.hosts(log).filter { RemoteMessagingProjectChange.eligible($0, in: log) })
        revision = log.head().hash
    }

    private func document(_ hash: String, of project: String, in log: MembershipLog) async throws -> [String]? {
        if let known = documents[hash] { return known }
        let repos = try await access.readRepos(project, hash, log)
        if let repos { documents[hash] = repos }
        return repos
    }

    /// `project_set`, after a `host_enc_key` for each of its hosts whose messaging key the list lacks. The signer
    /// confirms one exact entry, and the project's can only be drafted once the keys are on the list, so the owner
    /// confirms `reason` once per entry.
    private func set(_ project: AccountProject, reason: String) async throws {
        var log = try access.list()
        guard log.head().hash == (project.revision ?? revision) else { throw StaleRevision() }
        let hosts = Array(Set(project.hosts)).sorted()
        var reposHash: String?
        if let hash = log.project(projectId: project.id)?.reposHash {
            // Read before anything is signed: a document that can't be read can't be kept, and the save would
            // drop the project's repos. The same repos keep their document, since a new one has a new hash.
            if try await document(hash, of: project.id, in: log).map(Set.init) == Set(project.repos) { reposHash = hash }
        }
        if reposHash == nil, !project.repos.isEmpty {
            let hash = try await access.saveRepos(project.id, project.repos, log)
            documents[hash] = project.repos
            reposHash = hash
        }
        var keys: [(host: String, key: RemotePairingHostKey)] = []
        if project.messaging {
            for host in hosts where !RemoteMessagingProjectChange.eligible(host, in: log) {
                keys.append((host, try await access.hostKey(host, log.head())))
            }
        }
        let saved = ProjectInfo(id: project.id, name: project.name, address: project.address, hosts: hosts,
            messaging: project.messaging, reposHash: reposHash)
        do {
            for (host, key) in keys { log = try await access.sign(.enrollKey(host: host, key: key), log.head(), reason) }
            log = try await access.sign(.project(.set(saved)), log.head(), reason)
        } catch {
            // A key signed before the failure stays on the list.
            if let now = try? access.list() { await show(now) }
            throw error
        }
        await show(log)
        await access.settled()
    }
}

extension AstationRecoveryCoordinator {
    /// Signs one entry of a project's save at `head` once `ask` has the owner's confirmation, and gives the list
    /// with it. The owner declining throws `CancellationError`, and a list that moved since `head` `StaleRevision`.
    func signProjectEntry(_ change: HostMessagingChange, at head: LogHead, collect: CollectMembershipCheck,
        current: @escaping () -> Bool, ask: @escaping () async -> Bool) async throws -> MembershipLog {
        var declined = false
        do {
            try await approveHostMessaging(change, expected: head, collect: collect, review: { _ in true }, current: current,
                confirm: { _ in
                    declined = !(await ask())
                    return !declined
                })
        } catch {
            if declined { throw CancellationError() }
            if committedHead != head { throw StaleRevision() }
            throw error
        }
        return try custodyMembership()
    }
}

extension AccountProjects {
    convenience init(hub: AstationHubManager) {
        func coordinator() throws -> AstationRecoveryCoordinator {
            guard !hub.needsAccountSignIn else { throw AtemCredentialServiceError.signedOut }
            return try hub.recoveryCoordinator()
        }
        func documents(_ coordinator: AstationRecoveryCoordinator) throws -> RemoteProjectReposHTTP {
            let relay = coordinator.relayURL, auth = hub.accountAuth
            return try RemoteProjectReposHTTP(relayURL: relay, accessToken: { try await auth.accessToken(relayURL: relay) })
        }
        func keys(_ coordinator: AstationRecoveryCoordinator) throws -> [AccountKey] {
            try DataEncryptionKeyManager.shared.recoveryKeys(dataAccount: coordinator.accountID).map { AccountKey(kid: $0.kid, k: $0.key) }
        }
        self.init(access: Access(
            list: {
                do { return try coordinator().custodyMembership() }
                catch RemoteRecoveryError.notCommitted { throw AtemCredentialServiceError.noDeviceList }
            },
            readRepos: { project, hash, log in
                let coordinator = try coordinator()
                return try await documents(coordinator).read(projectID: project, reposHash: hash, keys: keys(coordinator),
                    genesis: log.genesisHash(), device: coordinator.managerID)
            },
            saveRepos: { project, repos, log in
                let coordinator = try coordinator(), identity = hub.atemE2EIdentity
                // Sealed under the account key the list has now.
                let kid = keyCurrentKid(log: log) ?? ""
                guard let key = try keys(coordinator).first(where: { $0.kid == kid }) else {
                    throw RemoteProjectReposError.missingKey(kid)
                }
                let signing = try identity.remotePublicKeys(create: false).signing
                return try await documents(coordinator).save(projectID: project, repos: repos, key: key,
                    genesis: log.genesisHash(), device: coordinator.managerID, time: RemoteSystemClock.now().wallMs,
                    sign: { try identity.signRowsRequest($0, expectedPublicKey: signing) })
            },
            hostKey: { host, head in
                guard let link = hub.messagingLink(for: host, head: head) else {
                    let name = hub.supportedAtemClients.first { $0.atemId == host }?.displayName ?? hub.stationHostName(host)
                    throw AccountProjectsError.hostNotConnected(HostDisplayName.read(name) ?? host)
                }
                return try await link.requestMessagingKey()
            },
            sign: { change, head, reason in
                let coordinator = try coordinator()
                let origin = hub.stationRelayUrl, epoch = hub.integrationAccountGeneration
                let current = { hub.stationRelayUrl == origin && hub.integrationAccountGeneration == epoch && !hub.needsAccountSignIn }
                return try await hub.withHostMembershipCollector(for: coordinator, current: current) { collect in
                    try await coordinator.signProjectEntry(change, at: head, collect: collect, current: current) {
                        await withCheckedContinuation { done in
                            DeviceOwnerAuth.authenticate(reason: reason) { done.resume(returning: $0) }
                        }
                    }
                }
            },
            settled: { await hub.atemCredentials.listSettled() }))
    }
}

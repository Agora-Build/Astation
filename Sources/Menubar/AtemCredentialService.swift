import AstationRemote
import AtemClient
import Foundation
import LocalAuthentication
import Security

enum LocalCredentialError: LocalizedError {
    case corrupt, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .corrupt: return "The credential store is unreadable."
        case .keychain(errSecMissingEntitlement): return "Run a provisioned Astation build to use protected credential storage."
        case .keychain: return "Protected credential storage is unavailable. Unlock this Mac and retry."
        }
    }
}

/// One protected Keychain item (data-protection Keychain, this device only, never synced).
struct AtemCredentialKeychainItem: RemoteCredentialKeystoreStorage {
    let service: String
    let account: String

    private func query(interactive: Bool = false) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return query
    }

    func read() throws -> Data? {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw LocalCredentialError.keychain(status) }
        guard let data = result as? Data else { throw LocalCredentialError.corrupt }
        return data
    }

    func write(_ data: Data) throws {
        var status = SecItemUpdate(query() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var request = query(interactive: true)
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            request[kSecValueData as String] = data
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LocalCredentialError.keychain(status) }
    }

    func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true] as CFDictionary)
    }
}

/// Each host's `atem-device-verified-v1` and ceremony values, kept from `atem pair verify`
/// so the Station can be given them (now, or again after it lost them).
final class AtemHostCeremonyStore {
    static let service = "build.agora.astation.atem-host-ceremonies-v1"
    private let storage: RemoteCredentialKeystoreStorage
    private let lock = NSLock()

    private struct Record: Codable {
        var format = 1
        /// genesis → host → certificate.
        var hosts: [String: [String: RemoteCredentialCertificate]] = [:]
    }

    init(account: String, storage: RemoteCredentialKeystoreStorage? = nil) {
        self.storage = storage ?? AtemCredentialKeychainItem(service: Self.service, account: account)
    }

    func record(genesis: String, host: String, certificate: RemoteCredentialCertificate) throws {
        lock.lock(); defer { lock.unlock() }
        var record = try read()
        record.hosts[genesis, default: [:]][host] = certificate
        try storage.write(JSONEncoder().encode(record))
    }

    func certificates(genesis: String) throws -> [String: RemoteCredentialCertificate] {
        lock.lock(); defer { lock.unlock() }
        return try read().hosts[genesis] ?? [:]
    }

    private func read() throws -> Record {
        guard let data = try storage.read() else { return Record() }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.format == 1 else {
            throw LocalCredentialError.corrupt
        }
        return record
    }
}

/// Signs each write's statements: after one Touch ID or login-password confirmation that names the
/// change, or with none for a commit the shared core calls routine.
final class AtemCredentialSigner: RemoteCredentialSigning, @unchecked Sendable {
    /// Set while the credentials follow a device-list entry, and while a request is answered over a channel opened for it:
    /// the one answer covers all of it.
    @TaskLocal static var entry: OwnerConfirmation?

    private let identity: AtemE2EIdentity
    private let keyID: String
    private let publicKey: Data
    private let authenticate: LocalCredentialActions.Authenticate

    init(identity: AtemE2EIdentity, keyID: String, publicKey: Data, authenticate: @escaping LocalCredentialActions.Authenticate) {
        self.identity = identity
        self.keyID = keyID
        self.publicKey = publicKey
        self.authenticate = authenticate
    }

    func sign(_ requests: [SignRequest], summary: RemoteCredentialSummary) async throws -> [Data] {
        let reason = "sign this change to Atem credentials: " + summary.text
        var owner = Self.entry
        if owner == nil { owner = await OwnerConfirmation() }
        let confirmedAt = await owner?.answer {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                DispatchQueue.main.async { _ = self.authenticate(reason) { done.resume(returning: $0) } }
            }
        }
        guard confirmedAt != nil else { throw RemoteCredentialError.cancelled }
        return try requests.map { try identity.signCredentialStatement($0, keyID: keyID, expectedPublicKey: publicKey) }
    }

    func signRoutine(_ requests: [SignRequest]) async throws -> [Data] {
        // Only what the core marked routine goes unconfirmed.
        guard requests.allSatisfy({ $0.purpose == .credentialsRoutine }) else {
            throw RemoteCredentialError.refused("A credential change that needs your confirmation was sent without one.")
        }
        return try requests.map { try identity.signCredentialStatement($0, keyID: keyID, expectedPublicKey: publicKey) }
    }
}

enum AtemCredentialServiceError: LocalizedError, Equatable {
    case signedOut, noDeviceList, notManager, unavailable(String)

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to your Agora.Build account (Settings, Account) to use Atem credentials."
        case .noDeviceList: return "This account has no device list on this Mac yet. Pair a host or set up account recovery first."
        case .notManager: return "This Mac isn't a P-256 manager of this account's device list, so it can't sign Atem credentials."
        case .unavailable(let detail): return detail
        }
    }
}

@MainActor
final class AtemCredentialService {
    struct Context: Equatable {
        let account: String
        let genesis: String
        let relayURL: String
    }

    /// The repos of the document `hash` names, of a project in the list. Throws when it can't be read.
    typealias Repos = @MainActor (_ project: String, _ hash: String, MembershipLog) async throws -> [String]

    /// The title over what says a change signed on this Mac was saved and its credentials change failed.
    nonisolated static let notUpdatedTitle = "Credentials Weren’t Fully Updated"
    /// What the owner does about it: the page says so too, and has the button.
    nonisolated static let finish = "Open Credentials to finish."
    /// After a sentence that says what changed on the device list.
    nonisolated static let keysNotChanged = "The change to your credentials’ keys didn’t finish. " + finish

    nonisolated static let keystoreService = "build.agora.astation.atem-credentials-v2"

    private let identity: AtemE2EIdentity
    private let managerID: String
    private let context: @MainActor () throws -> (Context, AstationRecoveryCoordinator)
    private let accessToken: @MainActor (String) -> @Sendable () async throws -> String
    private let repos: Repos
    /// A host's name, else its ID.
    private let hostName: @MainActor (String) -> String
    private let storage: (String) -> RemoteCredentialKeystoreStorage
    private let ceremonies: (_ account: String) -> AtemHostCeremonyStore
    private let authenticate: LocalCredentialActions.Authenticate
    private var cached: (context: Context, custodian: RemoteCredentialCustodian)?
    private var listWork: Task<Void, Never>?
    /// The last entry signed on this Mac that the credentials didn't follow: its list, and its place there.
    private var missed: (genesis: String, seq: UInt64)?

    init(identity: AtemE2EIdentity, managerID: String,
        context: @escaping @MainActor () throws -> (Context, AstationRecoveryCoordinator),
        accessToken: @escaping @MainActor (String) -> @Sendable () async throws -> String, repos: @escaping Repos,
        hostName: @escaping @MainActor (String) -> String = { $0 },
        storage: @escaping (_ account: String) -> RemoteCredentialKeystoreStorage = {
            AtemCredentialKeychainItem(service: AtemCredentialService.keystoreService, account: $0)
        },
        ceremonies: @escaping (_ account: String) -> AtemHostCeremonyStore = { AtemHostCeremonyStore(account: $0) },
        authenticate: @escaping LocalCredentialActions.Authenticate = LocalCredentialActions.deviceOwner) {
        self.identity = identity
        self.managerID = managerID
        self.context = context
        self.accessToken = accessToken
        self.repos = repos
        self.hostName = hostName
        self.storage = storage
        self.ceremonies = ceremonies
        self.authenticate = authenticate
    }

    /// The shared client for the account and Station signed in to now.
    func custodian() throws -> RemoteCredentialCustodian { try client().1 }

    private func client() throws -> (Context, RemoteCredentialCustodian) {
        let (context, _) = try self.context()
        if let cached, cached.context == context { return (context, cached.custodian) }
        guard let publicKey = try? identity.remotePublicKeys(create: false).signing else { throw AtemCredentialServiceError.notManager }
        let station = try RemoteCredentialHTTP(relayURL: context.relayURL, accessToken: accessToken(context.relayURL))
        let custodian = RemoteCredentialCustodian(account: context.account, genesis: context.genesis, signer: managerID,
            keyID: managerID, station: station,
            storage: storage(context.account + "/" + context.genesis),
            membership: { @MainActor [weak self] in
                try await self?.listTurn()
                guard let self, let current = try? self.context(), current.0 == context else {
                    throw AtemCredentialServiceError.unavailable("The account or Station changed. Try again.")
                }
                do { return try await current.1.credentialLog() }
                catch RemoteRecoveryError.requiresReview { throw AtemCredentialServiceError.notManager }
                catch RemoteRecoveryError.enrollmentPending { throw AtemCredentialServiceError.notManager }
                catch RemoteRecoveryError.notCommitted { throw AtemCredentialServiceError.noDeviceList }
            },
            listView: { @MainActor [weak self] log in
                guard let self, let current = try? self.context(), current.0 == context else {
                    throw AtemCredentialServiceError.unavailable("The account or Station changed. Try again.")
                }
                return try await Self.listView(log, repos: self.repos)
            },
            signing: AtemCredentialSigner(identity: identity, keyID: managerID, publicKey: publicKey, authenticate: authenticate),
            handedKeys: { @MainActor [weak self] log in
                guard let self, let current = try? self.context(), current.0 == context else {
                    throw AtemCredentialServiceError.unavailable("The account or Station changed. Try again.")
                }
                return try await current.1.handedCredentialKeys(in: log)
            },
            keysChanged: { [weak self] in
                // Called inside a custodian operation: only marks the handoffs out of date, for the key round to send.
                Task { @MainActor [weak self] in
                    guard let self, let current = try? self.context(), current.0 == context else { return }
                    current.1.credentialKeysChanged()
                }
            },
            certificates: { @MainActor [ceremonies] in try ceremonies(context.account).certificates(genesis: context.genesis) },
            hostName: { @MainActor [hostName] in hostName($0) })
        cached = (context, custodian)
        return (context, custodian)
    }

    /// This Mac's credential keys for a handoff sealed at `log`: nil when it holds none, or they aren't that list's.
    /// A handoff that holds the account lock takes the saved ones, since what reads the list waits for that lock.
    func keysToHand(at log: MembershipLog) async -> RemoteCredentialKeySet? {
        guard let (context, custodian) = try? client(), context.account == log.accountId(),
              context.genesis == log.genesisHash() else { return nil }
        if (try? self.context())?.1.isBusy == true { return await custodian.savedKeys() }
        return await custodian.handing()?.keys
    }

    /// Waits while another change holds the account lock the list is read under, as the account key's rotation does
    /// after a revoke.
    private func listTurn() async throws {
        let deadline = AstationRecoveryCoordinator.clock().monoMs + 30_000
        while AstationRecoveryCoordinator.clock().monoMs < deadline, try context().1.isBusy {
            // It would wait for the turn on the credentials that this use has.
            guard try !context().1.signingCredentialsAgain else { throw RemoteRecoveryError.busy }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Who holds which key, by the device list: its hosts, and its projects with their hosts and the repos of their
    /// documents.
    static func listView(_ log: MembershipLog, repos: Repos) async throws -> CredListView {
        var projects: [CredLiveProject] = []
        for project in log.projects() {
            var held: [String] = []
            if let hash = project.reposHash { held = try await repos(project.id, hash, log) }
            projects.append(CredLiveProject(projectId: project.id, hosts: project.hosts, repos: held))
        }
        return CredListView(hosts: RemoteCredentialHostCheck.hosts(log), projects: projects)
    }

    /// Whether this manager signed the entry `log` ends with: the owner confirmed that one on this Mac. Not a
    /// `k_backup`, which a rotation by rule signs with nobody asked and which changes no host's keys.
    nonisolated static func signedHere(_ log: MembershipLog, manager: String) -> Bool {
        guard let entry = log.entries().last, let fields = body(entry) else { return false }
        return fields["signer"] as? String == manager && fields["action"] as? String != "k_backup"
    }

    private nonisolated static func body(_ entry: String) -> [String: Any]? {
        guard let body = try? signedObjectInfo(json: entry).bodyJcs else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
    }

    /// The host that a pairing's `add_host` lists.
    private nonisolated static func paired(_ entry: String) -> String? {
        guard let fields = body(entry), fields["action"] as? String == "add_host" else { return nil }
        return (fields["host"] as? [String: Any])?["host_id"] as? String
    }

    /// Gives the credentials client one device-list entry this Mac applied, in the order they were applied: a
    /// host that left gets no further key, and a grant that is due is sent. For an entry the owner confirmed on
    /// this Mac that is under the same answer, and asks them again once it is old. A host paired on this Mac waits for
    /// `hostVerified`. An entry signed on another device is applied with nobody asked: what needs the owner is left
    /// out.
    func listEntryApplied(before: MembershipLog, after: MembershipLog, confirmedAt: UInt64? = nil) {
        guard let (context, custodian) = try? client(), context.account == after.accountId(),
              context.genesis == after.genesisHash() else { return }
        let entries = after.entries()
        if Self.signedHere(after, manager: managerID), entries.last.flatMap(Self.paired) != nil { return }
        follow(after, confirmedAt: confirmedAt) { quiet in
            if quiet { try await custodian.listChanged(before: before, after: after, routineOnly: true) }
            else { try await custodian.listChanged(signedAt: entries.count - 1, in: after) }
        }
    }

    /// `RemoteCredentialCustodian.signAgain` for the list change that holds the account lock, under its owner's answer.
    func signAgain(before manager: String, leaves log: MembershipLog, under owner: OwnerConfirmation) async throws {
        guard let (context, custodian) = try? client(), context.account == log.accountId(),
              context.genesis == log.genesisHash() else { return }
        try await AtemCredentialSigner.$entry.withValue(owner) {
            try await custodian.signAgain(before: manager, leaves: log)
        }
    }

    /// Runs `change`, the credentials change of the entry `list` ends with, after the ones before it. `quiet`: nobody
    /// is asked. `confirmedAt`: the owner's answer the entry was signed under.
    func follow(_ list: MembershipLog, confirmedAt: UInt64? = nil, change: @escaping @MainActor (_ quiet: Bool) async throws -> Void) {
        let quiet = !Self.signedHere(list, manager: managerID)
        let entry = (genesis: list.genesisHash(), seq: list.head().seq)
        let earlier = listWork
        listWork = Task { @MainActor in
            await earlier?.value
            do {
                try await AtemCredentialSigner.$entry.withValue(OwnerConfirmation(at: confirmedAt)) { try await change(quiet) }
                // It made up for the entries missed before it.
                if !quiet { missed = nil }
            } catch where quiet {
                Log.info("[Credentials] A device-list change signed on another device wasn't applied to the credentials here: \(error.localizedDescription)")
            } catch {
                missed = entry
                Log.warn("[Credentials] A device-list change wasn't applied to the credentials: \(error.localizedDescription)")
            }
        }
    }

    /// Waits for the credentials changes of the entries applied so far, and says whether they followed each entry
    /// signed on this Mac after `list`.
    func followed(since list: MembershipLog) async -> Bool {
        await listWork?.value
        guard let missed, missed.genesis == list.genesisHash() else { return true }
        return missed.seq <= list.head().seq
    }

    /// Gives the Station the certificates this Mac keeps that it lacks, as the Credentials and Connections pages ask
    /// when they appear. A page says itself why the credentials can't be read.
    func offerCertificates() async {
        guard let (context, custodian) = try? client(),
              let held = try? ceremonies(context.account).certificates(genesis: context.genesis) else { return }
        try? await custodian.offer(held) { _, error in
            Log.warn("[Credentials] The Station refused a host certificate: \(error.localizedDescription)")
        }
    }

    /// Keeps the certificate of a host just paired and gives the host its keys, under the pairing's own answer. The
    /// Station gets the certificate first.
    func hostVerified(account: String, genesis: String, host: String, certificate: RemoteCredentialCertificate,
        confirmedAt: UInt64) {
        let kept = Result { try ceremonies(account).record(genesis: genesis, host: host, certificate: certificate) }
        do {
            let (context, custodian) = try client(), log = try self.context().1.custodyMembership(), entries = log.entries()
            guard context.account == account, context.genesis == genesis,
                  let place = entries.lastIndex(where: { Self.paired($0) == host }) else { return }
            let list = try MembershipLog.verify(accountId: account, genesisHash: genesis,
                entries: Array(entries.prefix(place + 1)), now: AstationRecoveryCoordinator.clock())
            follow(list, confirmedAt: confirmedAt) { _ in
                try kept.get()
                try await custodian.listChanged(signedAt: place, in: list)
            }
        } catch {
            Log.warn("[Credentials] The credentials of a paired host wait for Credentials or Connections to open: \(error.localizedDescription)")
        }
    }
}

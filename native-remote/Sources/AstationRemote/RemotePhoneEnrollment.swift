import AtemClient
import CryptoKit
import Foundation
import Security
import os

/// The applicant retains its signed request across disconnects and commits the verified
/// device and account keys together before reporting enrollment.
@MainActor
public final class RemotePhoneEnrollment {
    public enum SetupState: String { case notEnrolled, pending, enrolled }
    public enum HomeApproval { case setup, backup, owner }
    public enum RestoreStatus { case waitingForHost, retryChangedList, awaitingApproval, active }

    private enum Checkpoint: Codable {
        case idle
        case pending(RemoteDeviceEnrollmentInvitation, RemoteDeviceEnrollmentRequest)
        case enrolled(Data)
        case home(Home)
        case replacement(Replacement)
        /// The verified list removed this device; its identity is being replaced before setup starts over.
        case forgetting(String)
    }

    private struct Home: Codable {
        let account: String
        var bootstrap: Data
        var membership: String?
        var kitSaved: Bool
        var offBackup: RemotePhoneAccountBackup?
    }

    private struct Replacement: Codable {
        let kitText: String
        let member: String
        var operation: Data?
        // Set only after the exact recovery_add is acknowledged by the Station.
        var membership: String?
        var active = false

        func log(now: HostClock) throws -> MembershipLog {
            guard let membership else { throw RemoteRecoveryError.enrollmentPending }
            let kit = try RemoteRecoveryKit(text: kitText)
            return try MembershipLog.fromStored(accountId: kit.accountID, genesisHash: kit.genesisHash,
                storedJson: membership, now: now)
        }
    }

    private let issuer: String
    private let owner: String
    public let station: String
    private let identity: RemoteAppleDeviceIdentity
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let now: () -> HostClock
    private let transport: RemoteRecoveryHTTP
    private let custodyPortal: PortalIntegrationHTTP?
    private var busy = false
    private var membershipRefresh: DispatchGroup?
    private weak var activeHostPairing: RemotePhonePairing?
    private var hostAuthority: RemotePhoneHostAuthority?
    private var invitations: RemotePhoneDeviceInvitations?
    /// Held for the enrollment's lifetime, as its store's lock is.
    private var offerMaker: (genesis: String, offers: RemotePhoneManagerOffers)?
    private weak var homeLink: RemotePhoneHomeLink?
    private var homeConnectionID: UUID?
    /// The custodian a home link hands its `unlockRequest`s to.
    public weak var custody: RemotePhoneCustody?
    /// This phone's credential keys (`RemoteCredentialCustodian.handing`), sealed into every manager handoff it
    /// sends; a handoff is sealed again once they change. Nil, or a nil answer, hands none.
    public var credentialKeys: (@MainActor (MembershipLog) async throws -> RemoteCredentialHanding?)?
    /// What the app gives this phone's credentials client (`useCredentials`), and the client: one for a list while
    /// this enrollment lives, as its keystore has one.
    private var credentialApp: (current: @MainActor @Sendable () -> Bool, confirm: @MainActor @Sendable (String) async -> Bool,
        pairedWithout: @MainActor @Sendable (String) -> Void)?
    private var credentialClient: (genesis: String, custodian: RemoteCredentialCustodian)?
    /// The sign-in Station records as the hosts' owner.
    var accountSession: (@MainActor () async throws -> AccountLoginSession)?
    var ownershipHTTP: AccountOIDCHTTP = AccountURLSessionHTTP(maximumResponseBytes: 8192)
    /// The list whose owner Station has recorded, read once.
    private var ownerRecorded: String?
    /// The credentials are signed again under a list change that holds the list's turn.
    private var signingAgain = false
    /// Opened repos documents by group and digest: a digest never names another text.
    private var openedRepos: [String: [String: String]] = [:]
    /// The repos the account's hosts have said they have.
    var seenRepos: @MainActor () -> RemoteSeenRepos = { RemoteSeenRepos() }
    private var lastCustodyScope: RemotePhoneCustody.Scope?
    /// Shared by the agent and unlock channels' signers, so the owner's confirmation for either lets a key need
    /// be answered quietly.
    var channelConfirmation = RemoteRoutineConfirmation(onPhone: true)
    /// The device check of the list this phone is on, and its background round.
    private var deviceCheck: RemoteDeviceCheck?
    private(set) var deviceRound: Task<Void, Never>?
    /// The list head the other managers last got their keys at, and the round that gives them (`handOnKeys`).
    private var keysHandedHead: String?
    private(set) var keysRound: Task<Void, Never>?

    public convenience init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP, existingOnly: Bool = false,
        custodyPortal: PortalIntegrationHTTP? = nil) throws {
        guard PortalIntegrationRecord.validOrigin(issuer), PortalIntegrationRecord.validOrigin(station),
              RemoteRecoveryKit.validID(owner), transport.controlStationOrigin == station,
              custodyPortal.map({ $0.ownerAccount == owner && $0.configuration.issuer == issuer }) != false else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let store = try Self.store(issuer: issuer, owner: owner, station: station)
        let identity = try existingOnly ? RemoteAppleDeviceIdentity.loadExisting(issuer: issuer, accountID: owner)
            : RemoteAppleDeviceIdentity(issuer: issuer, accountID: owner)
        self.init(issuer: issuer, owner: owner, station: station, transport: transport, identity: identity,
            read: store.read, write: store.write, now: RemoteSystemClock.now, custodyPortal: custodyPortal)
    }

    init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP,
        identity: RemoteAppleDeviceIdentity, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        now: @escaping () -> HostClock, custodyPortal: PortalIntegrationHTTP? = nil) {
        self.issuer = issuer
        self.owner = owner
        self.station = station
        self.transport = transport
        self.custodyPortal = custodyPortal
        self.identity = identity
        self.read = read
        self.write = write
        self.now = now
    }

    private static func store(issuer: String, owner: String, station: String) throws -> RemoteRecoveryStore {
        let namespace = try JSONEncoder().encode([issuer, owner, station])
        let scope = SHA256.hash(data: namespace).map { String(format: "%02x", $0) }.joined()
        return try RemoteRecoveryStore(accountID: scope, operation: "phone-enrollment-v1")
    }

    // Presentation only. Opening a host still checks the current signed membership.
    public static func setupState(issuer: String, owner: String, station: String) throws -> SetupState {
        let store = try store(issuer: issuer, owner: owner, station: station)
        let checkpoint = try store.read().map { try PropertyListDecoder().decode(Checkpoint.self, from: $0) }
        return setupState(checkpoint, now: RemoteSystemClock.now())
    }

    public func setupState() throws -> SetupState { Self.setupState(try saved(), now: now()) }

    private static func setupState(_ checkpoint: Checkpoint?, now: HostClock) -> SetupState {
        switch checkpoint {
        // Still the removed device until forgetting finishes: its list reads say so.
        case .enrolled, .forgetting: return .enrolled
        case .home(let home): return home.kitSaved ? .enrolled : .pending
        case .replacement(let recovery): return recovery.active ? .enrolled : .pending
        case .pending(let invitation, _) where now.wallMs < invitation.expires: return .pending
        default: return .notEnrolled
        }
    }

    private func saved() throws -> Checkpoint? {
        guard let bytes = try read() else { return nil }
        let checkpoint = try PropertyListDecoder().decode(Checkpoint.self, from: bytes)
        if case .idle = checkpoint { return nil }
        return checkpoint
    }

    private func save(_ checkpoint: Checkpoint) throws {
        try write(PropertyListEncoder().encode(checkpoint))
    }

    public func invitation(scannedJSON: String) throws -> RemoteDeviceEnrollmentInvitation {
        try RemoteDeviceEnrollmentInvitation(scannedJSON: scannedJSON, issuer: issuer, owner: owner,
            station: station, now: now())
    }

    public func pendingRequest() throws -> RemoteDeviceEnrollmentRequest? {
        guard case .pending(let invitation, let request) = try saved() else { return nil }
        guard now().wallMs < invitation.expires else { return nil }
        try validate(invitation, request)
        return request
    }

    public func pendingCode() throws -> String? {
        try pendingRequest()?.safetyCode
    }

    /// Discard only this phone's unfinished request. The manager owns the signed device list.
    public func discardPendingRequest(_ reviewed: RemoteDeviceEnrollmentRequest) throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        guard case .pending(_, let request) = try saved(), request == reviewed else {
            throw RemoteRecoveryError.requiresReview
        }
        try save(.idle)
    }

    public func enrolledDevice() throws -> RemoteEnrolledDevice? {
        guard case .enrolled(let bytes) = try saved() else { return nil }
        return try RemoteEnrolledDevice(checkpoint: bytes, issuer: issuer, owner: owner, station: station,
            identity: identity.publicIdentity, now: now())
    }

    public func hasEnrollmentCheckpoint() throws -> Bool {
        try setupState() == .enrolled
    }

    public func hasHomeSetup() throws -> Bool {
        if case .home = try saved() { return true }
        return false
    }

    public func hasReplacementRequest() throws -> Bool {
        if case .replacement = try saved() { return true }
        return false
    }

    public func canExportRecoveryKit(in log: MembershipLog) throws -> Bool {
        guard (try? requireHomeManager(in: log)) != nil else { return false }
        switch try saved() {
        case .home(let home): return home.kitSaved
        case .replacement(let recovery): return recovery.active
        default: return false
        }
    }

    public func exportedRecoveryKit(genesis: String, current: () -> Bool, confirm: () async -> Bool) async throws -> RemoteRecoveryKit {
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func verify(_ log: MembershipLog) throws {
            try Task.checkCancellation()
            guard current(), log.genesisHash() == genesis, try canExportRecoveryKit(in: log) else {
                throw RemoteDeviceEnrollmentError.wrongContext
            }
        }
        let reviewed = try await refreshMembership(current: current)
        try verify(reviewed)
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        try verify(reviewed)
        let log = try await refreshMembership(current: current)
        try verify(log)
        let (kit, _) = try await recoveryKitAndKeys(for: log, checkpoint: saved())
        let latest = try await refreshMembership(current: current)
        try verify(latest)
        guard latest.kBackup() == log.kBackup(), latest.recoveryKey() == kit.recoveryKey,
              latest.kBackup() != nil || latest.head().seq == 1 else { throw RemoteRecoveryError.kitNotCurrent }
        return try kit.replacingRelayURL(station)
    }

    private func recoveryKitAndKeys(for log: MembershipLog, checkpoint: Checkpoint?) async throws -> (RemoteRecoveryKit, [AccountKey]) {
        let kit: RemoteRecoveryKit
        let retained: [AccountKey]
        var retainedListed = false
        switch checkpoint {
        case .home(let home):
            let bootstrap = try homeBootstrap(home)
            guard home.kitSaved, bootstrap.recoveryIsSaved else { throw RemoteRecoveryError.notCommitted }
            kit = try bootstrap.kit(now: now())
            retained = home.offBackup.map { [$0.accountKey] } ?? []
            retainedListed = true
        case .replacement(let recovery):
            guard recovery.active else { throw RemoteRecoveryError.enrollmentPending }
            kit = try RemoteRecoveryKit(text: recovery.kitText)
            retained = try RemoteRecoveryRestore.publishedKeys(kit: kit, checkpoint: recovery.operation)
        default: throw RemoteRecoveryError.notCommitted
        }
        if log.kBackup() == nil {
            guard case .home = checkpoint, retained.isEmpty, log.head().seq == 1, kit.accountID == log.accountId(),
                  kit.genesisHash == log.genesisHash(), kit.recoveryKey == log.recoveryKey() else { throw RemoteRecoveryError.kitNotCurrent }
            return (kit, [])
        }
        let envelope = try await transport.backup(log: log)
        // After a rotation the setup's first key may no longer be listed; what this phone holds that is must open.
        let listed = Set(log.kBackup()?.kids ?? [])
        let kept = (retained + (retainedListed ? heldKeys(in: log) : [])).filter { listed.contains($0.kid) }
        return (kit, try kit.currentBackupKeys(envelope, in: log,
            retaining: Array(Dictionary(kept.map { ($0.kid, $0) }, uniquingKeysWith: { first, _ in first }).values)))
    }

    private func managerRequestStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-request-v1")
    }

    private func managerOfferStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-offer-v1")
    }

    private func managerOffers(for log: MembershipLog) throws -> RemotePhoneManagerOffers {
        if let offerMaker, offerMaker.genesis == log.genesisHash() { return offerMaker.offers }
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-offers-made-v1")
        let offers = RemotePhoneManagerOffers(identity: identity, transport: transport, now: now, read: store.read,
            write: store.write, append: transport.append(genesisHash:request:))
        offerMaker = (log.genesisHash(), offers)
        return offers
    }

    /// Refuses a list change while this phone's own manager offer could still land.
    private func requireNoOpenOffer(_ log: MembershipLog) throws {
        if try managerOffers(for: log).blocks(log) { throw RemoteManagerOfferError.offerWaiting }
    }

    public func managerRequestApproved(in log: MembershipLog) throws -> Bool {
        try RemoteManagerAccessRequest.isApproved(checkpoint: managerRequestStore(for: log).read(), head: log.head().hash)
    }

    private func managerAuthorityStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-authority-v2")
    }

    /// A device that became a manager after joining relies on another manager's sealed handoff.
    private func promotedCheckpoint() throws -> Bool {
        switch try saved() {
        case .enrolled: return true
        case .replacement(let recovery): return recovery.active
        default: return false
        }
    }

    /// A device restored from the Recovery Kit: its Kit opens the current account keys, so it needs no handoff.
    private func restoredCheckpoint() throws -> Bool {
        if case .replacement(let recovery) = try saved() { return recovery.active }
        return false
    }

    private func promotedAuthority(in log: MembershipLog) throws -> RemoteManagerAuthority? {
        guard try promotedCheckpoint(), let bytes = try managerAuthorityStore(for: log).read() else { return nil }
        return try PropertyListDecoder().decode(RemoteManagerAuthority.self, from: bytes)
    }

    private func managerKitStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-kit-v1")
    }

    private func kitAuthority(in log: MembershipLog) throws -> RemoteKitManagerAuthority? {
        guard try restoredCheckpoint(), let bytes = try managerKitStore(for: log).read() else { return nil }
        return try PropertyListDecoder().decode(RemoteKitManagerAuthority.self, from: bytes)
    }

    // MARK: Account keys (K rotation v2)

    /// The keys a rotation this phone committed left listed, and a rotation's new key until its `k_backup` commits.
    /// The setup's first key stays in the home checkpoint; a promoted or restored phone's in its handoff and Kit stores.
    private struct KeyRing: Codable {
        struct Key: Codable { let kid: String; let k: Data }
        struct Pending: Codable {
            let key: Data
            let kids: [String]
            /// The newest `k_backup`'s kids when the rotation began: another manager's newer one stops it.
            let replaces: [String]
            var publication: Data?
        }
        var keys: [Key] = []
        var pending: Pending?
    }

    private static func keyStore(_ fields: [String], _ operation: String) throws -> RemoteRecoveryStore {
        try RemoteRecoveryStore(journalScope: hashFields(fields: fields.map { Data($0.utf8) }), relatedOperation: operation)
    }

    // Opened per call: a store holds its lock while open, and the custodian reads these between other operations.
    private func keyFields(_ genesis: String) -> [String] { [issuer, owner, station, genesis, deviceID] }

    private func keyRing(genesis: String) throws -> KeyRing {
        try Self.keyStore(keyFields(genesis), "account-keys-v2").read()
            .map { try PropertyListDecoder().decode(KeyRing.self, from: $0) } ?? KeyRing()
    }

    private func saveKeyRing(_ ring: KeyRing, genesis: String) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try Self.keyStore(keyFields(genesis), "account-keys-v2").write(encoder.encode(ring))
    }

    private func ringKeys(genesis: String) -> [AccountKey] {
        ((try? keyRing(genesis: genesis))?.keys ?? []).map { AccountKey(kid: $0.kid, k: $0.k) }
    }

    /// Every key of `log`'s newest `k_backup` this phone holds: its ring, its setup's first key, the ones it joined
    /// with, a handoff or its Kit.
    private func heldKeys(in log: MembershipLog) -> [AccountKey] {
        let listed = Set(keyListedKids(log: log))
        var found = ringKeys(genesis: log.genesisHash())
        if case .home(let home)? = try? saved(), let first = home.offBackup { found.append(first.accountKey) }
        if let handed = try? promotedAuthority(in: log) { found += RemoteManagerAuthority.accountKeys(handed.keys) }
        else if let device = try? enrolledDevice() { found += device.accountKeys }
        if let kit = try? kitAuthority(in: log) { found += RemoteManagerAuthority.accountKeys(kit.keys) }
        var seen = Set<String>()
        return found.filter { key in
            listed.contains(key.kid) && key.k.count == 32 && RemoteManagerAuthority.kid(of: key.k) == key.kid
                && seen.insert(key.kid).inserted
        }
    }

    private func keyBook(genesis: String) throws -> RemoteKeyBook? {
        guard let bytes = try Self.keyStore(keyFields(genesis), "account-key-book-v2").read() else { return nil }
        let book = try PropertyListDecoder().decode(RemoteKeyBook.self, from: bytes)
        return book.genesis == genesis ? book : nil
    }

    private func requireScope(_ scope: RemotePhoneCustody.Scope) throws {
        guard let log = try? localMembership(), scope.account == log.accountId(), scope.genesis == log.genesisHash(),
              scope.device == deviceID, scope.station == station else { throw AccountLoginError.changed }
    }

    /// The account keys this phone holds for the custodian's scope, by kid.
    public func custodyAccountKeys(_ scope: RemotePhoneCustody.Scope) throws -> [String: Data] {
        try requireScope(scope)
        return Dictionary(heldKeys(in: try localMembership()).map { ($0.kid, $0.k) }, uniquingKeysWith: { first, _ in first })
    }

    /// The custodian's key book, kept beside the ring.
    public func custodyKeyBook(_ scope: RemotePhoneCustody.Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void) {
        try requireScope(scope)
        let fields = keyFields(scope.genesis)
        return (read: { try Self.keyStore(fields, "account-key-book-v2").read() },
            write: { try Self.keyStore(fields, "account-key-book-v2").write($0) })
    }

    /// Routine: KeyState and KeyGrant signing needs no Face ID (owner decision).
    public func custodyKeySigner(_ scope: RemotePhoneCustody.Scope) throws -> RemoteKeySigner {
        try requireScope(scope)
        return identity.keySigner()
    }

    public func custodyKeyStation() throws -> RemoteKeyStation { try transport.custodyStation() }

    /// `RemoteKeyController.Environment.reseal`.
    public func custodyReseal(_ scope: RemotePhoneCustody.Scope, in log: MembershipLog, under kid: String, retired: Set<String>,
        deleting count: Int) async throws -> Int {
        try await reseal(scope, in: log, under: kid, retired: retired, deleting: count, repos: transport.groupRepos())
    }

    func reseal(_ scope: RemotePhoneCustody.Scope, in log: MembershipLog, under kid: String, retired: Set<String> = [],
        deleting count: Int = 0, repos: @autoclosure () throws -> RemoteGroupReposHTTP, rows http: RemoteRowsHTTP? = nil)
        async throws -> Int {
        try requireScope(scope)
        try await repos().resealAll(in: log, keys: heldKeys(in: log), under: kid, device: deviceID,
            time: { [now] in now().wallMs }, sign: rowsSigner())
        return try await rows(in: log, http, documents: repos()) { _ in nil }.sealAgain(listed: keyListedKids(log: log), retired: retired, deleting: count)
    }

    /// Signs a manager's write of an account row. A Station call signs off the main actor; the identity lives on it.
    private func rowsSigner() -> (Data) throws -> Data {
        { [identity] input in
            let signature: @MainActor () throws -> Data = { try identity.signRowsRequest(input) }
            return try Thread.isMainThread ? MainActor.assumeIsolated(signature)
                : DispatchQueue.main.sync { try MainActor.assumeIsolated(signature) }
        }
    }

    /// What a pairing at `log` (after the new host's `add_host`) hands `host`: v2 grants of every listed key, and
    /// this phone's stored `on` when the newest `k_backup` names one kid.
    private func pairingKeyItems(log: MembershipLog, host: KeyHost) throws -> (state: KeySignedState?, grants: [KeyGrantWire]) {
        let book = try keyBook(genesis: log.genesisHash())
        let on = keyCurrentKid(log: log).flatMap { kid in
            book.flatMap { book in
                book.own(.on, kid: kid, device: deviceID).flatMap { book.stored.contains($0.stateHash) ? $0.wire : nil }
            }
        }
        let keys = Dictionary(heldKeys(in: log).map { ($0.kid, $0.k) }, uniquingKeysWith: { first, _ in first })
        return try RemotePairingKeyItems.build(log: log, host: host, keys: keys, retired: book?.retired ?? [], on: on,
            signer: identity.keySigner())
    }

    /// This phone committed a `k_backup` naming `kid` first: only now may it sign `enabling` for it (`on` for a
    /// one-kid list). The book keeps that until the state is announced, which each custody poll retries.
    private func markCommitted(_ kid: String, genesis: String) throws {
        var book = try keyBook(genesis: genesis) ?? RemoteKeyBook(genesis: genesis)
        guard book.committed != kid || book.failure != nil || book.waitingForKeys else { return }
        book.committed = kid
        book.failure = nil
        book.waitingForKeys = false
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try Self.keyStore(keyFields(genesis), "account-key-book-v2").write(encoder.encode(book))
    }

    /// The Account screen's key status, for a manager.
    public func keyStatus() -> RemoteKeyStatus? {
        guard let log = try? localMembership(), (try? requireHomeManager(in: log)) != nil else { return nil }
        let hosts = ((try? RemoteMembershipCheckpoint.hosts(in: log)) ?? []).map(\.hostId)
        return RemoteKeyStatus.read(log: log, book: try? keyBook(genesis: log.genesisHash()), hosts: hosts,
            due: RemoteKeyRotation.due(log, now: now()))
    }

    /// The newest `k_backup`'s first kid: the one the encryption recovery key shows.
    public func currentKeyID() -> String? { (try? localMembership()).flatMap { keyCurrentKid(log: $0) } }

    private var keyRotation: Task<Void, Never>?
    private var keyRotationTriedAt: UInt64 = 0
    /// A rotation that found keys missing waits this long on every path; it isn't a failure.
    private var keysMissingUntil: UInt64 = 0

    /// A rotation runs by rule when it is due or when a saved one is unfinished (due or not).
    private func rotationWanted(_ log: MembershipLog) -> Bool {
        RemoteKeyRotation.due(log, now: now()) || (try? keyRing(genesis: log.genesisHash()))?.pending != nil
    }

    /// Each foreground custody poll: a phone with its own Recovery Kit that lacks a listed key, as after another
    /// manager's rotation, opens the newest `k_backup` with it; then a rotation that is due or unfinished runs by
    /// rule and silently. An attempt that didn't rotate waits `retryDelay` before the next.
    public func rotateKeyIfDue(current: @escaping () -> Bool) {
        let time = now().wallMs
        guard keyRotation == nil, time >= keyRotationTriedAt + RemoteKeyController.retryDelay,
              let log = try? localMembership(), custodyStanding(log: log, deviceId: deviceID) == .custodian else { return }
        let lacking = log.kBackup().map { RemoteManagerAuthority.currentKeys(kids: $0.kids, in: heldKeys(in: log)) == nil } ?? false
        guard lacking || rotationWanted(log) else { return }
        keyRotationTriedAt = time
        keyRotation = Task { @MainActor [weak self] in
            if lacking { _ = try? await self?.openKeysWithKit(current: current) }
            if await self?.rotateKey(current: current) == true { self?.keyRotationTriedAt = 0 }
            self?.keyRotation = nil
        }
    }

    /// Opens the newest `k_backup` with this phone's own Recovery Kit and keeps its keys in the ring. False when the
    /// phone already holds them or has no Kit.
    func openKeysWithKit(current: () -> Bool) async throws -> Bool {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        guard let backup = log.kBackup(), RemoteManagerAuthority.currentKeys(kids: backup.kids, in: heldKeys(in: log)) == nil
        else { return false }
        let checkpoint = try saved()
        switch checkpoint {
        case .home(let home) where home.kitSaved: break
        case .replacement(let recovery) where recovery.active: break
        default: return false
        }
        let keys = try await recoveryKitAndKeys(for: log, checkpoint: checkpoint).1
        try Task.checkCancellation()
        guard current(), try localMembership().kBackup() == backup,
              RemoteManagerAuthority.currentKeys(kids: backup.kids, in: keys) != nil else { throw AccountLoginError.changed }
        var ring = try keyRing(genesis: log.genesisHash())
        ring.keys = keys.map { KeyRing.Key(kid: $0.kid, k: $0.k) }
        try saveKeyRing(ring, genesis: log.genesisHash())
        return true
    }

    /// Rotates when wanted, then hands the new keys to the other managers. A stop shows on the Account screen while the
    /// rotation stays due; it is tried again at a later poll. True when the next ask may try at once: the rotation
    /// committed, or another account operation held the lock.
    @discardableResult
    private func rotateKey(current: () -> Bool) async -> Bool {
        guard now().wallMs >= keysMissingUntil else { return false }
        let on = await custody?.keys.onKids() ?? []
        do {
            guard try await rotateKey(on: on, current: current) != nil else { return false }
            _ = try? await handOffMissing(to: nil, current: current)
            return true
        } catch RemoteRecoveryError.busy {
            return true
        } catch RemoteKeyRotationError.superseded {
        } catch is CancellationError {
        } catch AccountLoginError.changed {
        } catch {
            if error as? RemoteKeyRotationError == .keysMissing {
                keysMissingUntil = now().wallMs + RemoteKeyController.retryDelay
            }
            custody?.keys.rotationStopped(error)
        }
        return false
    }

    /// The owner's own key change from Devices and Security: the rotation a removal starts, due or not, once they
    /// `confirm`. The new keys then go to the other managers.
    public func changeKey(current: () -> Bool, confirm: @escaping () async -> Bool) async throws {
        let on = await custody?.keys.onKids() ?? []
        guard try await rotateKey(on: on, current: current, confirm: confirm) != nil else { throw RemoteRecoveryError.notCommitted }
        _ = try? await handOffMissing(to: nil, current: current)
    }

    /// Changes the account key by rule, with no prompt, when a removal, a host's removal or a demotion follows the
    /// newest `k_backup`; or whenever the owner asks, once they `confirm`. The next `k_backup` lists the new key, then
    /// the listed kids up to the newest one in `on` (kids with a verified `on`), at most 8. A saved rotation is
    /// finished whatever the rule says. The new kid, or nil when nothing was wanted.
    func rotateKey(on: Set<String>, current: () -> Bool, confirm: (() async -> Bool)? = nil) async throws -> String? {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        let log = try await refreshMembership(current: current)
        try check()
        try requireHomeManager(in: log)
        let genesis = log.genesisHash()
        var ring = try keyRing(genesis: genesis)
        if ring.pending == nil {
            guard confirm != nil || rotationWanted(log), let backup = log.kBackup(), !backup.kids.isEmpty else { return nil }
            guard backup.recoveryKey == log.recoveryKey(),
                  case .ready = RemoteManagerAuthority.readiness(in: log, keys: heldKeys(in: log)) else {
                throw RemoteKeyRotationError.keysMissing
            }
            if let confirm {
                guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
                try check()
            }
            let key = try RemotePhoneHostAuthority.nonce()
            let kid = RemoteManagerAuthority.kid(of: key)
            guard !backup.kids.contains(kid) else { throw RemoteRecoveryError.requiresReview }
            // Saved before anything is signed, so a restart finishes or drops this exact key.
            ring.pending = .init(key: key, kids: RemoteKeyRotation.kids(new: kid, listed: backup.kids, on: on),
                replaces: backup.kids)
            try saveKeyRing(ring, genesis: genesis)
        }
        guard let pending = ring.pending else { return nil }
        let kid = RemoteManagerAuthority.kid(of: pending.key)
        // The rotation can't commit any more (a newer k_backup, or its writer failed). A key the newest k_backup lists
        // committed here first and joins the ring with this phone's other listed keys; any other was never used.
        func settle() throws {
            let listed = log.kBackup()?.kids ?? []
            var saved = try keyRing(genesis: genesis)
            saved.pending = nil
            if listed.contains(kid) {
                if listed.first == kid { try markCommitted(kid, genesis: genesis) }
                saved.keys = ([AccountKey(kid: kid, k: pending.key)] + heldKeys(in: log).filter { $0.kid != kid })
                    .map { KeyRing.Key(kid: $0.kid, k: $0.k) }
            }
            try saveKeyRing(saved, genesis: genesis)
            if listed.first == kid { custody?.keys.committed(kid: kid) }
        }
        let newest = log.kBackup()?.kids ?? []
        if newest != pending.replaces, newest != pending.kids {
            try settle()
            throw RemoteKeyRotationError.superseded
        }
        let held = heldKeys(in: log)
        let keys = try [AccountKey(kid: kid, k: pending.key)] + pending.kids.dropFirst().map { listed in
            guard let key = held.first(where: { $0.kid == listed }) else { throw RemoteKeyRotationError.keysMissing }
            return key
        }
        let kids = keys.map(\.kid)
        let persist: (Data) throws -> Void = { [unowned self] bytes in
            var saved = try self.keyRing(genesis: genesis)
            guard saved.pending?.key == pending.key else { throw RemoteRecoveryError.invalidCheckpoint }
            saved.pending?.publication = bytes
            try self.saveKeyRing(saved, genesis: genesis)
        }
        let writer = try pending.publication.map {
            try RemoteRecoveryBackup(checkpoint: $0, accountID: log.accountId(), genesisHash: genesis, now: now(), persist: persist)
        } ?? RemoteRecoveryBackup(log: log, kids: kids, pruned: RemoteKeyRotation.pruned(listed: pending.replaces, kids: kids),
            signer: deviceID, persist: persist)
        if case .failed = writer.step {
            try settle()
            throw RemoteRecoveryError.requiresReview
        }
        let committed: MembershipLog
        do {
            committed = try await writer.publish(keys: keys, managerID: deviceID, transport: transport, now: now,
                check: check) { signing, request in
                    try self.requireHomeManager(in: signing)
                    // A newer k_backup landed first (another manager's rotation): this one stops.
                    guard signing.kBackup()?.kids ?? [] == pending.replaces else { throw RemoteKeyRotationError.superseded }
                    return try self.identity.signRotationBackup(request, log: signing, kids: kids, check: check)
                }
        } catch {
            if error as? RemoteKeyRotationError == .superseded { try settle() }
            else if case .failed = writer.step {
                try settle()
                // The writer re-bases on another manager's newer k_backup and stops when it lacks that one's key.
                if let newest = try? writer.committedLog().kBackup()?.kids, newest != pending.replaces {
                    throw RemoteKeyRotationError.superseded
                }
            }
            throw error
        }
        guard committed.kBackup()?.kids == kids else { throw RemoteRecoveryError.requiresReview }
        // The book's marker is on disk before the saved rotation is cleared, so its announcement is never lost.
        try markCommitted(kid, genesis: genesis)
        var installed = try keyRing(genesis: genesis)
        installed.keys = keys.map { KeyRing.Key(kid: $0.kid, k: $0.k) }
        installed.pending = nil
        try saveKeyRing(installed, genesis: genesis)
        _ = try await refreshMembership(current: current)
        custody?.keys.committed(kid: kid)
        return kid
    }

    /// The bridge in this device's saved handoff: its signer and the copies it handed on. The custodian takes them
    /// (`RemoteCustodian.receive`) after `activateManager` and when it starts, then calls `custodyBridgeTaken`.
    public func custodyBridge(in log: MembershipLog) throws -> (handing: String, bridges: [RemoteCustodyBridge])? {
        guard let authority = try promotedAuthority(in: log), !authority.custody.isEmpty else { return nil }
        return (authority.handoff.signer, authority.custody)
    }

    /// The credential keys in this device's saved handoff: what `RemoteCredentialCustodian`'s `handedKeys` asks for.
    public func handedCredentialKeys(in log: MembershipLog) throws -> [RemoteCredentialKeySet] {
        try promotedAuthority(in: log)?.credentials.map { [$0] } ?? []
    }

    /// The credential keys handed to this phone. One that became a manager later reads its saved handoff. One that
    /// set up the account keeps none, and one its Recovery Kit restored may not have taken one yet, so those open the
    /// one the Station holds for them now, as the Mac does.
    func credentialKeysHanded(in log: MembershipLog) async throws -> [RemoteCredentialKeySet] {
        let keepsNone = try !promotedCheckpoint() || (restoredCheckpoint() && promotedAuthority(in: log) == nil)
        guard keepsNone else { return try handedCredentialKeys(in: log) }
        return try await Self.stationCredentialKeys(in: log, identity: identity.publicIdentity,
            read: { try await self.transport.managerHandoff(log: log, target: self.deviceID) },
            decrypt: { try self.identity.open(enc: $0, ciphertext: $1, info: $2, aad: $3) })
    }

    /// The credential keys in the handoff `read` answers, sealed to `identity`. One that doesn't verify or open
    /// gives none, so the phone goes on waiting.
    static func stationCredentialKeys(in log: MembershipLog, identity: RemoteDevicePublicIdentity,
        read: () async throws -> RemoteManagerHandoff?,
        decrypt: (Data, Data, Data, Data) throws -> Data) async throws -> [RemoteCredentialKeySet] {
        guard let handoff = try await read() else { return [] }
        let keys = try? handoff.credentials(log: log, device: identity.deviceID, authKey: identity.authKey,
            encryptionKey: identity.encryptionKey, decrypt: decrypt)
        return (keys ?? nil).map { [$0] } ?? []
    }

    /// The custodian took the saved handoff's copies: they are dropped from it, so each handoff's copies (and
    /// their plain keys) are taken once. A newer handoff brings its own.
    public func custodyBridgeTaken(in log: MembershipLog) throws {
        guard let authority = try promotedAuthority(in: log), !authority.custody.isEmpty else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try managerAuthorityStore(for: log).write(encoder.encode(RemoteManagerAuthority(handoff: authority.handoff,
            keys: authority.keys, custody: [], credentials: authority.credentials)))
    }

    /// What a promoted or restored device's saved handoff, Kit keys and own key ring allow. Nil when it holds neither a
    /// handoff nor Kit keys.
    private func promotedReadiness(in log: MembershipLog) throws -> RemoteManagerReadiness? {
        guard (try? requireHomeManager(in: log)) != nil else { return nil }
        let handed = try promotedAuthority(in: log), kit = try kitAuthority(in: log)
        guard handed != nil || kit != nil else { return nil }
        let ring = ringKeys(genesis: log.genesisHash())
        return RemoteManagerReadiness.best([handed?.readiness(in: log, identity: identity.publicIdentity, held: ring),
            kit?.readiness(in: log, identity: identity.publicIdentity, held: ring)])
    }

    /// Presentation only: what a device holding `manage` still needs before it can pair hosts.
    public func managerActivation(in log: MembershipLog) throws -> RemoteManagerActivation? {
        guard try promotedCheckpoint(), (try? requireHomeManager(in: log)) != nil else { return nil }
        guard let readiness = try promotedReadiness(in: log) else { return .waitingForHandoff }
        return RemoteManagerActivation(readiness)
    }

    /// Whether this phone was restored from the Recovery Kit, whose waiting texts differ from a promoted phone's.
    public func isRestoredManager() throws -> Bool { try restoredCheckpoint() }

    /// Reads this device's latest sealed handoff, verifies it against the signed list and saves it. A device restored
    /// from the Recovery Kit also opens the current keys with its Kit. Once ready, its key custodian reads the other
    /// managers' v2 states from the Station. `confirm` runs once, before this device first accepts a handoff.
    public func activateManager(current: () -> Bool, confirm: (String) async -> Bool) async throws -> RemoteManagerActivation {
        guard try promotedCheckpoint() else { throw RemoteRecoveryError.notCommitted }
        let log = try await currentMembership(current: current)
        func check() throws {
            try Task.checkCancellation()
            guard current(), try localMembership().head() == log.head() else { throw AccountLoginError.changed }
        }
        try check()
        guard try activeMemberRoles(in: log).contains("manage") else { return .notManager }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        // The Kit's reads and the handoff each can make the phone ready without the other, so a failure to read,
        // verify or open one shows only when nothing does. Cancellation and a changed context end activation at once.
        func kept<T>(_ read: () async throws -> T) async throws -> (T?, Error?) {
            do { return (try await read(), nil) }
            catch let error where !(error is CancellationError) && error as? AccountLoginError != .changed { return (nil, error) }
        }
        var kitFailure: Error?
        if try restoredCheckpoint() {
            let (kit, failure) = try await kept { try await readKitAuthority(for: log) }
            kitFailure = failure
            try check()
            if let kit { try managerKitStore(for: log).write(encoder.encode(kit)) }
        }
        var handoffFailure: Error?
        // The store holds its lock while open, so it closes before the readiness check opens it again.
        do {
            let store = try managerAuthorityStore(for: log)
            let saved = try store.read().map { try PropertyListDecoder().decode(RemoteManagerAuthority.self, from: $0) }
            let (read, failure) = try await kept { try await transport.managerHandoff(log: log, target: deviceID) }
            handoffFailure = failure
            let latest = read ?? nil
            try check()
            if let latest, latest != saved?.handoff, latest.seq >= saved?.handoff.seq ?? 0 {
                // One that doesn't verify or open is kept like a failed read; declining its signer still ends here.
                handoffFailure = try await kept { try latest.verify(in: log) }.1
                if handoffFailure == nil {
                    if saved == nil {
                        guard await confirm(latest.signer) else { throw RemoteRecoveryError.confirmationRequired }
                        try check()
                    }
                    let (authority, unopened) = try await kept {
                        try latest.open(log: log, identity: identity.publicIdentity) {
                            try identity.open(enc: $0, ciphertext: $1, info: $2, aad: $3)
                        }
                    }
                    handoffFailure = unopened
                    if let authority { try store.write(encoder.encode(authority)) }
                }
            }
        }
        let found = try promotedReadiness(in: log)
        if let failure = handoffFailure ?? kitFailure {
            guard case .ready? = found else { throw failure }
        }
        guard let readiness = found else { return .waitingForHandoff }
        if case .ready = readiness { custody?.keys.resync() }
        return RemoteManagerActivation(readiness)
    }

    /// The current keys this restored phone's Kit opens.
    private func readKitAuthority(for log: MembershipLog) async throws -> RemoteKitManagerAuthority {
        RemoteKitManagerAuthority(keys: try await recoveryKitAndKeys(for: log, checkpoint: saved()).1)
    }

    public func hasManagerSetup() throws -> Bool {
        if case .home = try saved() { return true }
        return try promotedReadiness(in: localMembership()) != nil
    }

    public func managerAccess(_ action: RemoteManagerAccessAction, name: String, current: () -> Bool,
        confirm: () async -> Bool) async throws -> RemoteManagerAccessState {
        let log = try await currentMembership(current: current)
        func check() throws {
            try Task.checkCancellation()
            guard current(), try localMembership().head() == log.head() else { throw AccountLoginError.changed }
        }
        try check()
        // The signed role is published. Activation continues from the manager's sealed handoff.
        if try activeMemberRoles(in: log).contains("manage") { return .approved }
        let store = try managerRequestStore(for: log)
        return try await RemoteManagerAccessRequest.update(action, name: name, station: station, identity: identity,
            log: log, transport: transport, store: store, now: { self.now().wallMs }, check: check, confirm: confirm)
    }

    /// A manager's offer of manager access to this device. `confirm` gets the offering manager's name and runs only
    /// to accept.
    public func managerOffer(_ action: RemoteManagerOfferAction, current: () -> Bool,
        confirm: (String) async -> Bool) async throws -> RemoteManagerOfferState {
        let log = try await currentMembership(current: current)
        func check() throws {
            try Task.checkCancellation()
            guard current(), try localMembership().head() == log.head() else { throw AccountLoginError.changed }
        }
        try check()
        if try activeMemberRoles(in: log).contains("manage") { return .none }
        return try await RemoteManagerOfferAnswer.update(action, station: station, identity: identity, log: log,
            transport: transport, store: managerOfferStore(for: log), now: { self.now().wallMs }, check: check,
            confirm: confirm)
    }

    /// Whether a manager has an open offer to this phone that verifies against the saved list. Nothing is answered here.
    public func hasManagerOffer(current: () -> Bool) async throws -> Bool {
        let log = try localMembership()
        guard try !activeMemberRoles(in: log).contains("manage") else { return false }
        let (stationNow, offers) = try await transport.managerOffers(log: log)
        guard current() else { throw AccountLoginError.changed }
        return offers.contains { $0.body.target == deviceID && (try? $0.verify(station: station, log: log, now: stationNow)) != nil }
    }

    /// The offer this manager phone made that is still open, or accepted and not yet finished, from its saved state.
    public func openManagerOffer() throws -> (device: String, expires: UInt64, accepted: Bool)? {
        let log = try localMembership()
        guard (try? requireHomeManager(in: log)) != nil else { return nil }
        let offers = try managerOffers(for: log)
        guard let journal = try offers.saved(), try journal.accepted || offers.blocks(log) else { return nil }
        return (journal.offer.target, journal.offer.expires, journal.accepted)
    }

    /// Offers `device` manager access after `confirm`, as the Mac does: one confirmation signs the offer and the
    /// device's role entry, which is sent only after the device accepts. The other devices this phone can offer to are
    /// `RemoteManagerOffer.candidates`.
    public func offerManagerAccess(to device: String, name: String, current: () -> Bool,
        confirm: () async -> Bool) async throws -> RemotePhoneManagerOfferStatus {
        try await sendSavedDecision(current: current)
        let (offers, genesis) = try await beginManagerOffers(current: current)
        let status: RemotePhoneManagerOfferStatus
        do {
            defer { busy = false }
            status = try await offers.offer(to: device, name: name, membership: {
                try await self.offerMembership(genesis: genesis, current: current)
            }, canSign: { log in
                guard try !self.makeInvitations(for: log).hasOutstanding(in: log),
                      try !self.authority(for: log).hasOutstanding(in: log),
                      try !self.decisionPublisher(genesis: log.genesisHash()).hasOutstanding(in: log) else {
                    throw RemoteRecoveryError.busy
                }
            }, check: {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }, confirm: confirm)
        }
        return try await handedOff(status, current: current)
    }

    /// Where this phone's offer stands, finishing an accepted one without a new confirmation. With `withdraw`, an open
    /// offer is withdrawn; an acceptance that won first still finishes.
    public func managerOfferStatus(withdraw: Bool = false, current: () -> Bool) async throws -> RemotePhoneManagerOfferStatus {
        let (offers, genesis) = try await beginManagerOffers(current: current)
        let status: RemotePhoneManagerOfferStatus
        do {
            defer { busy = false }
            status = try await offers.settle(withdraw: withdraw, membership: {
                try await self.offerMembership(genesis: genesis, current: current)
            }, check: {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            })
        }
        return try await handedOff(status, current: current)
    }

    /// Marks this enrollment busy for one offer step; the caller clears it.
    private func beginManagerOffers(current: () -> Bool) async throws -> (RemotePhoneManagerOffers, String) {
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        let local = try localMembership()
        try requireHomeManager(in: local)
        let offers = try managerOffers(for: local)
        busy = true
        return (offers, local.genesisHash())
    }

    private func offerMembership(genesis: String, current: () -> Bool) async throws -> MembershipLog {
        let log = try await refreshMembership(current: current)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis else { throw RemoteRecoveryError.requiresReview }
        return log
    }

    /// A device the list now names a manager gets the account keys, as after an approved request.
    private func handedOff(_ status: RemotePhoneManagerOfferStatus, current: () -> Bool) async throws
        -> RemotePhoneManagerOfferStatus {
        guard case .added(let device) = status else { return status }
        // Sent, already at Station, or only another manager can send it: the offer is done. A failed send keeps it, so
        // checking the offer again, also after a restart, finishes it. The phone sends the keys by itself.
        func finish() throws { try managerOffers(for: localMembership()).finish(device) }
        do { _ = try await handOffMissing(to: [device], current: current) }
        catch RemotePhoneManagerHandoffError.keysNotHeld {
            try finish()
            throw RemoteManagerReviewError.keysNotHeld(name: device)
        }
        catch let error where error is CancellationError || error as? AccountLoginError == .changed { throw error }
        catch { throw RemoteManagerReviewError.keysNotSent(name: device) }
        try finish()
        return status
    }

    /// Other devices' open manager requests, each verified against the refreshed list this phone manages.
    public func managerRequestInbox(current: () -> Bool) async throws -> RemoteManagerInbox {
        let log = try await currentMembership(current: current)
        return try await managerRequestInbox(log: log, current: current)
    }

    /// The notice poller's read. A request made at the saved list's head verifies against it, so only one made at
    /// another head refreshes the list, and polling seldom holds the list while the owner acts.
    public func managerRequestNotices(current: () -> Bool) async throws -> RemoteManagerInbox {
        do { return try await managerRequestInbox(log: localMembership(), current: current) }
        catch RemoteRecoveryError.requiresReview { return try await managerRequestInbox(current: current) }
    }

    private func managerRequestInbox(log: MembershipLog, current: () -> Bool) async throws -> RemoteManagerInbox {
        try requireHomeManager(in: log)
        return try await transport.managerAccessInbox(log: log, manager: deviceID) {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
    }

    /// Approves `review` with the code shown on the requesting device, or denies it when `code` is nil, after
    /// `confirm`. An approval also publishes the device's manager roles, then hands it the account keys unless the
    /// Station already holds a handoff for it. Throws `RemoteManagerReviewError.keysNotSent` or `.keysNotHeld` when the
    /// device became a manager without one.
    public func decideManagerRequest(_ review: RemoteManagerAccessReview, code: String?, current: () -> Bool,
        confirm: () async -> Bool) async throws -> RemoteManagerAccessState {
        // An open offer's entry is sent only on that offer's own acceptance, so an approval couldn't add its role.
        if code != nil { try requireNoOpenOffer(localMembership()) }
        let result = try await RemotePhoneManagerReview(identity: identity, transport: transport, now: now).decide(review,
            code: code, current: current, confirm: confirm, membership: {
                let log = try await currentMembership(current: current)
                try requireHomeManager(in: log)
                return log
            }, publish: { change, reviewed, confirmation in
                // The approval is already recorded, so a background list refresh mustn't make this fail as busy.
                try await waitForMembershipRefresh(current: current)
                try await publishDecision(change, genesis: reviewed.genesisHash(), head: reviewed.head().hash,
                    current: current, reusing: confirmation) { _ in await confirm() }
            })
        guard result == .approved, code != nil else { return result }
        do { _ = try await handOffMissing(to: [review.target], current: current) }
        catch RemotePhoneManagerHandoffError.keysNotHeld { throw RemoteManagerReviewError.keysNotHeld(name: review.name) }
        catch let error where error is CancellationError || error as? AccountLoginError == .changed { throw error }
        catch { throw RemoteManagerReviewError.keysNotSent(name: review.name) }
        return result
    }

    /// Hands the account keys to every other current manager the Station holds no handoff for, as after a lost reply,
    /// and seals this phone's own again once its keys or state changed, as after turning on encryption. Returns the
    /// managers handed to.
    public func sendMissingManagerHandoffs(current: () -> Bool) async throws -> [String] {
        try await handOffMissing(to: nil, current: current)
    }

    /// Gives the other managers the keys they lack: once at each `head` of the list this phone reads, and after its
    /// credential keys changed. Quiet when it fails: the next read of the list tries again.
    private func handOnKeys(at head: String, current: @escaping () -> Bool) {
        // Only a phone that holds the account keys can seal a handoff.
        guard head != keysHandedHead, (try? hasManagerSetup()) == true else { return }
        keysRound?.cancel()
        keysRound = Task { [weak self] in
            guard (try? await self?.sendMissingManagerHandoffs(current: current)) != nil else { return }
            self?.keysHandedHead = head
        }
    }

    private func managerHandoffStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-handoffs-v1")
    }

    private func handOffMissing(to targets: [String]?, current: () -> Bool) async throws -> [String] {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let store = try managerHandoffStore(for: log)
        func markers() throws -> [String: String] {
            try store.read().map { try PropertyListDecoder().decode([String: String].self, from: $0) } ?? [:]
        }
        let handoffs = RemotePhoneManagerHandoffs(identity: identity, transport: transport,
            keys: { [weak self] log in
                guard let self else { throw AccountLoginError.changed }
                return try await self.handoffKeys(for: log)
            }, handover: { [weak self] log in try await self?.custody?.handover(log: log) },
            credentials: { [weak self] log in try await self?.credentialKeys?(log) },
            sealed: { try markers()[$0] },
            record: { target, marker in
                var saved = try markers()
                saved[target] = marker
                try store.write(PropertyListEncoder().encode(saved))
            })
        return try await handoffs.handOff(to: targets ?? log.members().map(\.deviceId), log: log) {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
    }

    /// Every key of `log`'s newest `k_backup`, its first kid first; none when there is no `k_backup`. Nil when this
    /// phone doesn't hold them all and has no Kit to open them with, so another manager must hand them off.
    private func handoffKeys(for log: MembershipLog) async throws -> [AccountKey]? {
        guard let backup = log.kBackup() else { return [] }
        guard backup.recoveryKey == log.recoveryKey() else { return nil }
        if case .ready(let keys) = RemoteManagerAuthority.readiness(in: log, keys: heldKeys(in: log)) { return keys }
        let checkpoint = try saved()
        switch checkpoint {
        case .home, .replacement:
            let opened = try await recoveryKitAndKeys(for: log, checkpoint: checkpoint).1
            if case .ready(let keys) = RemoteManagerAuthority.readiness(in: log, keys: opened) { return keys }
        default: break
        }
        return nil
    }

    /// This manager showed `review` to its owner in the unlocked foreground app.
    public func reportManagerRequestSeen(_ review: RemoteManagerAccessReview, current: () -> Bool) async throws {
        let log = try localMembership()
        try requireHomeManager(in: log)
        guard review.manager == deviceID, current() else { throw AccountLoginError.changed }
        try await transport.reportManagerSeen(review, log: log, at: now().wallMs, sign: identity.signManagerReport)
    }

    public func canPairHost() throws -> Bool {
        let log = try localMembership()
        if try promotedCheckpoint() {
            guard case .ready = try promotedReadiness(in: log) else { return false }
            return true
        }
        guard case .home(let home) = try saved(), home.kitSaved, (try? requireHomeManager(in: log)) != nil else { return false }
        if log.kBackup() == nil { return home.offBackup == nil }
        guard case .ready = RemoteManagerAuthority.readiness(in: log, keys: heldKeys(in: log)) else { return false }
        return true
    }

    /// The AEK1 encryption recovery key of the current kid, after the owner's confirmation.
    public func encryptionRecoveryKey(genesis: String, kid: String, current: () -> Bool,
        confirm: () async -> Bool) async throws -> String {
        let reviewed = try await currentMembership(current: current)
        guard reviewed.genesisHash() == genesis, keyCurrentKid(log: reviewed) == kid else { throw RemoteRecoveryError.requiresReview }
        try requireHomeManager(in: reviewed)
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let latest = try localMembership()
        guard current(), keyCurrentKid(log: latest) == kid,
              let key = heldKeys(in: latest).first(where: { $0.kid == kid }) else { throw RemoteRecoveryError.requiresReview }
        return try AtemE2ECrypto.encryptionRecoveryKey(key.k, kid: kid)
    }

    private func homeBootstrap(_ home: Home, savingKit: Bool = false) throws -> RemoteRecoveryBootstrap {
        try RemoteRecoveryBootstrap(checkpoint: home.bootstrap, accountID: home.account, now: now()) { bytes in
            var updated = home
            updated.bootstrap = bytes
            updated.kitSaved = savingKit || home.kitSaved
            try self.save(.home(updated))
        }
    }

    /// Explicitly creates a separate signed device list, or resumes this phone's exact saved genesis.
    public func prepareHomeManager(name: String, current: @escaping () -> Bool,
        confirm: (HomeApproval) async -> Bool) async throws -> RemoteRecoveryKit {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        try check()
        let previous = try saved()
        switch previous {
        case .enrolled, .replacement: throw RemoteDeviceEnrollmentError.alreadyUsed
        case .pending(let invitation, _) where now().wallMs < invitation.expires: throw RemoteDeviceEnrollmentError.alreadyUsed
        case .home(let home) where home.kitSaved:
            try requireHomeManager(in: try await refreshHome(home, check: check))
        default: break
        }
        let requiresInitialOff: Bool
        if case .home(let home) = previous { requiresInitialOff = home.offBackup?.verifiedHash == nil }
        else { requiresInitialOff = true }
        let account = try await transport.registerManager(identity, label: name, requireInitialEncryptionOff: requiresInitialOff, check: check)
        try check()
        let operation: RemoteRecoveryBootstrap
        if case .home(let home) = previous {
            guard home.account == account else { throw RemoteDeviceEnrollmentError.wrongContext }
            operation = try homeBootstrap(home)
        } else {
            let device = identity.publicIdentity
            var secret = Data(count: 32)
            let status = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
            guard status == errSecSuccess else { throw RemoteDeviceIdentityError.invalidIdentity }
            operation = try RemoteRecoveryBootstrap(accountID: account, managerID: device.deviceID, keyID: device.deviceID,
                authKey: device.authKey, encryptionKey: device.encryptionKey, recoverySecret: secret, relayURL: station,
                signedAt: now().wallMs) { bytes in
                    try self.save(.home(Home(account: account, bootstrap: bytes, membership: nil, kitSaved: false)))
                }
        }
        // Even a resumed append or export reveals the recovery secret, so require presence again.
        if (try? operation.committedLog(now: now())) == nil {
            let request: AppendRequest
            if let outstanding = try operation.outstanding() {
                guard await confirm(.setup) else { throw RemoteRecoveryError.confirmationRequired }
                try check()
                request = outstanding
            } else {
                request = try await identity.confirmGenesis(operation, dataAccount: account, now: now,
                    current: current, confirm: { await confirm(.setup) })
            }
            let reply: RemoteRecoveryAppendReply
            do { reply = try await transport.append(genesisHash: operation.genesisHash, request: request) }
            catch let refused as RemoteRecoveryTransportError where refused.refusesNewList {
                try save(.idle)
                throw refused
            }
            try check()
            guard case .stored = reply else { throw RemoteRecoveryError.requiresReview }
            try operation.relayStored(now: now())
        } else {
            guard await confirm(.setup) else { throw RemoteRecoveryError.confirmationRequired }
            try check()
        }
        guard case .home(let home) = try saved() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshHome(home, check: check)
        try requireHomeManager(in: log)
        let kit = try operation.kit(now: now())
        guard case .home(var updated) = try saved() else { throw RemoteRecoveryError.notCommitted }
        var backedUpAt: UInt64?
        try await RemotePhoneAccountBackup.prepare(saved: updated.offBackup, log: log, kit: kit,
            identity: identity, transport: transport, now: now, check: check, confirm: {
                guard await confirm(.backup) else { return false }
                backedUpAt = now().monoMs
                return true
            }) { backup in
                updated.offBackup = backup
                try self.save(.home(updated))
            }
        let currentLog = try await refreshHome(updated, check: check)
        try requireHomeManager(in: currentLog)
        guard let first = updated.offBackup, first.matches(currentLog) else { throw RemoteRecoveryError.requiresReview }
        // The first key goes straight to `on`, stored at the Station.
        try markCommitted(first.accountKey.kid, genesis: currentLog.genesisHash())
        custody?.keys.committed(kid: first.accountKey.kid)
        if RemoteStationBindingApproval.serves(station) {
            // The answer for the backup covers this too, while it's fresh.
            await tryRecordingOwner(log: currentLog, current: current) {
                if let backedUpAt, now().monoMs - backedUpAt < 25_000 { return true }
                return await confirm(.owner)
            }
        }
        return kit
    }

    public func confirmHomeKitSaved(_ kit: RemoteRecoveryKit) throws {
        guard !busy, case .home(let home) = try saved(), let membership = home.membership else {
            throw RemoteRecoveryError.notCommitted
        }
        let operation = try homeBootstrap(home, savingKit: true)
        let log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
            storedJson: membership, now: now())
        try requireHomeManager(in: log)
        guard log.recoveryKey() == kit.recoveryKey, home.offBackup?.matches(log) == true else {
            throw RemoteRecoveryError.kitNotCurrent
        }
        try operation.markKitSaved(kit, now: now())
    }

    /// A kit supplies the original root. Its relay hint never selects the destination for the login token.
    public func restoreManager(kit input: RemoteRecoveryKit?, current: () -> Bool,
        confirm: (String) async -> Bool) async throws -> RestoreStatus {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current(), station == transport.controlStationOrigin else { throw AccountLoginError.changed }
        }
        try check()
        var replacement: Replacement
        let kit: RemoteRecoveryKit
        let member = try identity.recoveryMember()
        switch try saved() {
        case .replacement(let saved):
            kit = try RemoteRecoveryKit(text: saved.kitText)
            guard input == nil || input == kit else { throw RemoteRecoveryError.kitNotCurrent }
            guard saved.member == member else { throw RemoteDeviceIdentityError.invalidIdentity }
            replacement = saved
        case nil:
            guard let input else { throw RemoteRecoveryError.invalidKit }
            kit = input
            replacement = Replacement(kitText: kit.text(), member: member)
        case .pending(let invitation, _) where invitation.expires <= now().wallMs:
            guard let input else { throw RemoteRecoveryError.invalidKit }
            kit = input
            replacement = Replacement(kitText: kit.text(), member: member)
        default: throw RemoteDeviceEnrollmentError.alreadyUsed
        }
        if replacement.membership == nil {
            let operation = try RemoteRecoveryRestore(kit: kit, checkpoint: replacement.operation, now: now()) { bytes in
                replacement.operation = bytes
                try self.save(.replacement(replacement))
            }
            try await operation.confirmCurrentHead(on: transport, replacementDeviceID: deviceID, now: now, check: check)
            if case .waitingForHost = operation.phase { return .waitingForHost }
            if operation.phase != .published {
                let request: AppendRequest
                if let outstanding = try operation.outstanding() { request = outstanding }
                else {
                    guard await confirm(kit.accountID) else { throw RemoteRecoveryError.confirmationRequired }
                    try check()
                    guard try identity.recoveryMember() == member else { throw RemoteDeviceIdentityError.invalidIdentity }
                    request = try operation.enroll(confirmedMemberJSON: member, signedAt: now().wallMs)
                }
                let reply = try await transport.append(genesisHash: kit.genesisHash, request: request)
                try check()
                switch reply {
                case .stored:
                    _ = try operation.relayStored(now: now())
                case .conflict(let page):
                    let outcome = try operation.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                    if case .stopped = outcome { throw RemoteRecoveryError.requiresReview }
                    return .retryChangedList
                }
            }
            guard operation.phase == .published else { throw RemoteRecoveryError.notCommitted }
            replacement.membership = try operation.verifiedLog().storedJson()
            try save(.replacement(replacement))
        }
        let log = try await refreshReplacement(replacement, check: check)
        switch log.member(deviceId: deviceID)?.status {
        case .pending: return .awaitingApproval
        case .active:
            _ = try activeMemberRoles(in: log)
            return .active
        default: throw RemoteRecoveryError.requiresReview
        }
    }

    private func refreshReplacement(_ saved: Replacement, check: () throws -> Void) async throws -> MembershipLog {
        let log = try saved.log(now: now())
        var updated = saved
        func commit(_ log: MembershipLog, refreshed: Bool) throws {
            let membership = try log.storedJson()
            let active = (refreshed || updated.active) && (try? activeMemberRoles(in: log)) != nil
            if updated.membership != membership || updated.active != active {
                updated.membership = membership
                updated.active = active
                try save(.replacement(updated))
            }
        }
        try await RemoteMembershipCheckpoint.refresh(log, from: transport, now: now, check: check) {
            try commit($0, refreshed: false)
        }
        try commit(log, refreshed: true)
        return log
    }

    /// Refresh an already published replacement without starting or signing a recovery request.
    public func refreshPublishedReplacement(current: () -> Bool) async throws {
        guard case .replacement(let recovery) = try saved(), recovery.membership != nil else { return }
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        _ = try await refreshReplacement(recovery) {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
    }

    private func activeMemberRoles(in log: MembershipLog) throws -> [String] {
        let device = identity.publicIdentity
        guard log.frozen() == nil, let member = log.member(deviceId: device.deviceID),
              member.kind == "native", member.status == .active,
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteDeviceEnrollmentError.removedOrWrongContext(log, device: device.deviceID, auth: device.authKey)
        }
        return member.roles
    }

    /// The verified list this phone last saw removed it: it stays signed in, but can't act or connect.
    public func wasRemoved() -> Bool {
        do { _ = try localMembership(); return false }
        catch { return error as? RemoteDeviceEnrollmentError == .removed }
    }

    /// Once removed, forget this phone's enrollment and device identity so setup starts over as a new device:
    /// ids are never reused, so a manager must add it again. An interrupted forget stays removed and is retried.
    public func forgetRemovedDevice() throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        let removed: String
        if case .forgetting(let device) = try saved() { removed = device }
        else {
            guard wasRemoved() else { throw RemoteRecoveryError.requiresReview }
            removed = identity.publicIdentity.deviceID
            try save(.forgetting(removed))
        }
        try identity.replaceStoredIdentity(removed: removed)
        try save(.idle)
    }

    private func requireHomeManager(in log: MembershipLog) throws {
        guard try activeMemberRoles(in: log).contains("manage") else { throw RemoteDeviceEnrollmentError.notManager }
    }

    private func refreshHome(_ home: Home, check: () throws -> Void) async throws -> MembershipLog {
        let operation = try homeBootstrap(home)
        let log: MembershipLog
        if let saved = home.membership {
            log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
                storedJson: saved, now: now())
        } else { log = try operation.committedLog(now: now()) }
        var updated = home
        try await RemoteMembershipCheckpoint.refresh(log, from: transport, now: now, check: check) { log in
            let state = try log.storedJson()
            if state != updated.membership {
                updated.membership = state
                try self.save(.home(updated))
            }
        }
        _ = try activeMemberRoles(in: log)
        return log
    }

    private func waitForMembershipRefresh(current: () -> Bool) async throws {
        while let previous = membershipRefresh {
            await withCheckedContinuation { done in previous.notify(queue: .main) { done.resume() } }
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
    }

    func currentMembership(current: () -> Bool) async throws -> MembershipLog {
        // A background read, as when a host just paired reconnects, doesn't fail this one.
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        let refresh = DispatchGroup()
        refresh.enter()
        membershipRefresh = refresh
        defer {
            membershipRefresh = nil
            busy = false
            refresh.leave()
        }
        return try await refreshMembership(current: current)
    }

    private func refreshMembership(current: () -> Bool) async throws -> MembershipLog {
        let checkpoint = try saved()
        if case .forgetting = checkpoint { throw RemoteDeviceEnrollmentError.removed }
        if case .replacement(let recovery) = checkpoint {
            let log = try await refreshReplacement(recovery) {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }
            _ = try activeMemberRoles(in: log)
            return log
        }
        if case .home(let home) = checkpoint, home.kitSaved {
            return try await refreshHome(home) {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }
        }
        guard case .enrolled(let bytes) = checkpoint else { throw RemoteRecoveryError.notCommitted }
        return try await RemoteEnrolledDevice.refresh(checkpoint: bytes, issuer: issuer, owner: owner,
            station: station, identity: identity.publicIdentity, transport: transport, now: now, check: {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }, persist: { try self.save(.enrolled($0)) })
    }

    public func ownedIntegrations(current: () -> Bool) async throws -> [PortalIntegrationRecord] {
        try await readIntegrations(current: current) { try await $0.owned(stationOrigin: station) }
    }

    public func integrationOverview(current: () -> Bool) async throws
        -> (selected: [PortalIntegrationRecord], pendingElsewhere: [PortalIntegrationRecord]) {
        try await readIntegrations(current: current) { try await $0.accessOverview(stationOrigin: station) }
    }

    private func readIntegrations<T>(current: () -> Bool, read: (PortalIntegrationHTTP) async throws -> T) async throws -> T {
        guard let custodyPortal else { throw AccountLoginError.signInRequired }
        let membership = try await currentMembership(current: current)
        try requireHomeManager(in: membership)
        let records = try await read(custodyPortal)
        let latest = try await currentMembership(current: current)
        try requireHomeManager(in: latest)
        guard current(), latest.genesisHash() == membership.genesisHash(), latest.head() == membership.head() else {
            throw AccountLoginError.changed
        }
        return records
    }

    public func enrolledHosts(current: () -> Bool) async throws -> [RemoteWorkHost] {
        let log = try await currentMembership(current: current)
        return try Self.hosts(in: log)
    }

    public func reviewIntegration(_ id: String, genesis: String, head: String, hosts: [String], sessions: [String]?,
        groups: [String]?, markTasks: Bool, change: RemoteIntegrationChange = .approve, sdkPublicKey: String? = nil,
        enrollmentStation: String? = nil, on api: StationIntegrationHTTP, current: () -> Bool) async throws
        -> (PortalIntegrationRecord, RemoteServiceApproval) {
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        guard let portal = custodyPortal else { throw AccountLoginError.signInRequired }
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis, log.head().hash == head, (change == .enrollSDK) == (sdkPublicKey != nil),
              [sessions, groups].compactMap({ $0 }).allSatisfy({ (1...64).contains($0.count) && Set($0).count == $0.count })
        else { throw AccountLoginError.changed }
        let records = try await portal.owned(stationOrigin: station)
        guard current(), let record = records.first(where: { $0.id == id }),
              let expiry = record.expiry, expiry.timeIntervalSince1970 > Double(now().wallMs) / 1000 else { throw AccountLoginError.changed }
        let stamp = now()
        let approval: RemoteServiceApproval
        switch change {
        case .enrollSDK:
            guard enrollmentStation == station else { throw StationIntegrationError.hostWorkNotEnabled }
            guard let sdkPublicKey, !markTasks else { throw AccountLoginError.changed }
            approval = try RemoteServiceApproval(sdkPublicKeyJSON: sdkPublicKey, record: record, issuer: issuer,
                ownerAccount: owner, hosts: hosts, sessions: sessions, groups: groups, log: log, managerID: deviceID, now: stamp)
        case .approve:
            guard record.canReviewAccess, (1...64).contains(hosts.count), hosts.allSatisfy({ log.host(hostId: $0) != nil })
            else { throw AccountLoginError.changed }
            let draft = try await api.prepare(record: record, ownerAccount: owner, issuer: issuer, log: log, managerID: deviceID,
                hosts: hosts, sessions: sessions, groups: groups, signedAt: stamp.wallMs, markTasks: markTasks)
            approval = try RemoteServiceApproval(stationDraft: draft, record: record, issuer: issuer, owner: owner,
                log: log, manager: deviceID, hosts: hosts, sessions: sessions, groups: groups, markTasks: markTasks,
                signedAt: stamp.wallMs, now: now())
        case .renew:
            guard hosts.isEmpty, sessions == nil, groups == nil, !markTasks else { throw AccountLoginError.changed }
            let draft = try await api.prepareRenewal(record: record, ownerAccount: owner, issuer: issuer, log: log,
                managerID: deviceID, signedAt: stamp.wallMs)
            approval = try RemoteServiceApproval(operationID: UUID().uuidString, integrationID: id, issuer: issuer,
                ownerAccount: owner, stationOrigin: station, bodyJSON: draft.bodyJSON, log: log, managerID: deviceID,
                now: now(), renewing: record)
            guard approval.fingerprint == draft.fingerprint else { throw AccountLoginError.changed }
        case .restrictSessions:
            guard hosts.isEmpty, groups == nil, !markTasks, let sessions,
                  try PortalIntegrationRecord.approvedGrants(for: [record], in: log, now: stamp)[id] != nil
            else { throw AccountLoginError.changed }
            approval = try RemoteServiceApproval(restrictingSessions: sessions, record: record, issuer: issuer,
                ownerAccount: owner, log: log, managerID: deviceID, now: stamp)
        }
        guard current() else { throw AccountLoginError.changed }
        let confirmed = try await portal.owned(stationOrigin: station)
        guard current(), confirmed.contains(record) else { throw AccountLoginError.changed }
        let latest = try await refreshMembership(current: current)
        try requireHomeManager(in: latest)
        guard current(), latest.genesisHash() == genesis, latest.head() == log.head() else { throw AccountLoginError.changed }
        _ = try approval.checkedAction(log: latest, managerID: deviceID, now: now())
        return (record, approval)
    }

    public func pendingIntegration(in records: [PortalIntegrationRecord]) throws -> (id: String, operation: String, change: RemoteIntegrationChange)? {
        let log = try localMembership()
        try requireHomeManager(in: log)
        let publisher = try decisionPublisher(genesis: log.genesisHash())
        guard let grant = try publisher.pendingService(in: log) else { return nil }
        let approval = grant.approval
        guard approval.stationOrigin == station, approval.issuer == issuer, approval.ownerAccount == owner,
              approval.genesisHash == log.genesisHash() else { throw RemoteRecoveryError.invalidCheckpoint }
        let review = try RemoteServiceReview(approval: approval)
        if log.head().hash != review.predecessor {
            let record = records.first { $0.id == approval.integrationID }
            let date = Date(timeIntervalSince1970: Double(now().wallMs) / 1000)
            guard let record, record.stationRemoved != true, !["revoked", "expired"].contains(record.state) else {
                try publisher.finishReceipt(grant)
                return nil
            }
            do {
                try grant.checkCommitted(in: log, now: date)
            } catch AccountLoginError.changed {
                try publisher.finishReceipt(grant)
                return nil
            }
        }
        return (approval.integrationID, approval.operationID, approval.change)
    }

    public func approveIntegration(_ id: String, operation: String, genesis: String,
        reviewed: (PortalIntegrationRecord, RemoteServiceApproval)?, enrollmentStation: String?,
        current: @escaping () -> Bool, confirmConnections: @escaping () async -> Bool,
        confirm: @escaping (String) async -> Bool) async throws {
        guard !busy, let portal = custodyPortal else { throw RemoteRecoveryError.requiresReview }
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis, current() else { throw AccountLoginError.changed }
        let grant: RemotePhoneIntegrationGrant
        if let saved = try decisionPublisher(genesis: genesis).pendingService(in: log) { grant = saved }
        else if let reviewed { grant = RemotePhoneIntegrationGrant(approval: reviewed.1, record: reviewed.0) }
        else { throw RemoteRecoveryError.requiresReview }
        let approval = grant.approval
        guard approval.operationID == operation, approval.integrationID == id, approval.genesisHash == genesis,
              approval.ownerAccount == owner, approval.issuer == issuer, approval.stationOrigin == station,
              portal.ownerAccount == owner, portal.configuration.issuer == issuer else { throw AccountLoginError.changed }
        if approval.change == .enrollSDK, enrollmentStation != station { throw StationIntegrationError.hostWorkNotEnabled }
        let review = try RemoteServiceReview(approval: approval)
        var links: [String: RemoteRelayClient] = [:]
        defer { for link in links.values { link.disconnect() } }
        let check = deviceCheck(current: current, confirmConnections: confirmConnections, live: Set(review.hosts)) { links = $0 }
        // Each host of the grant shows the features the grant needs on a live control channel, up to the signature.
        let requireFeatures: (MembershipLog) throws -> Void = { [self] log in
            guard review.hosts.allSatisfy({ host in
                guard let welcome = links[host]?.welcome(for: deviceID, in: log) else { return false }
                return welcome.permissions.contains("control") && review.requiredHostFeatures.isSubset(of: welcome.features)
            }) else { throw StationIntegrationError.hostUpgradeRequired }
        }
        try await publishDecision(.service(grant), genesis: genesis, head: review.predecessor, current: current,
            deviceCheck: { need, pinned in
                let authorize = try await check(need, pinned)
                try requireFeatures(pinned)
                return { try requireFeatures($0); try authorize($0) }
            }, confirm: { _ in
                let message: String
                switch approval.change {
                case .approve: message = "Approve the reviewed hosts and permissions"
                case .enrollSDK: message = "Grant view access to the SDK key with fingerprint " + approval.fingerprint
                case .renew: message = "Renew the reviewed grant until " + review.expiresAt.formatted()
                case .restrictSessions: message = "Restrict access to these sessions: " + (review.sessions ?? []).joined(separator: ", ")
                }
                return await confirm(message + "\n" + grant.record.name + " on " + self.station)
            })
    }

    /// This phone's remembered device-check answers for `log`'s account and list (designs/groups §5.2).
    private func deviceCheck(for log: MembershipLog) -> RemoteDeviceCheck {
        let account = log.accountId(), genesis = log.genesisHash()
        if let deviceCheck, deviceCheck.account == account, deviceCheck.genesis == genesis { return deviceCheck }
        let scope = hashFields(fields: [issuer, owner, account, genesis, deviceID, "device-check"].map { Data($0.utf8) })
        // The store is opened for each read and write, so nothing holds its lock in between.
        let check = RemoteDeviceCheck(account: account, genesis: genesis,
            read: { try RemoteRecoveryStore(accountID: scope, operation: "phone-device-check").read() },
            write: { try RemoteRecoveryStore(accountID: scope, operation: "phone-device-check").write($0) },
            wall: { [now] in now().wallMs })
        deviceCheck = check
        return check
    }

    /// The device check of one entry this phone signs. `confirmConnections` asks the owner before this phone
    /// reaches the hosts that have no confirming answer and those in `live`. `keep` takes their channels.
    private func deviceCheck(current: @escaping () -> Bool, confirmConnections: @escaping () async -> Bool,
        live: Set<String> = [], keep: (([String: RemoteRelayClient]) -> Void)? = nil) -> RemotePhoneDecisionPublisher.DeviceCheck {
        var earlier: RemoteDeviceCheck.Pass?
        return { [self] need, log in
            let pass = try await deviceCheck(for: log).pass(need, in: log, device: deviceID, earlier: earlier, live: live,
                station: transport, origin: transport.controlStationOrigin, reach: { hosts in
                    try await withHostLinks(current: current, confirm: confirmConnections, targets: hosts, keep: keep) { latest, _ in
                        guard latest.head() == log.head() else { throw RemoteVerifierGateError.staleMembership }
                    }
                }, current: {
                    try Task.checkCancellation()
                    guard current() else { throw AccountLoginError.changed }
                })
            earlier = pass
            return pass.require
        }
    }

    /// Connects to `targets` and waits, up to 15 s, until each is welcomed or closed. Every channel is closed
    /// before this returns, or handed to `keep`.
    private func withHostLinks<T>(current: @escaping () -> Bool, confirm: @escaping () async -> Bool, targets: Set<String>,
        keep: (([String: RemoteRelayClient]) -> Void)? = nil,
        use: (MembershipLog, [String: RemoteRelayClient]) async throws -> T) async throws -> T {
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        let hosts = try Self.hosts(in: log).map(\.atem_device_id).filter(targets.contains).sorted()
        guard !hosts.isEmpty else { return try await use(log, [:]) }
        let head = log.head(), genesis = log.genesisHash()
        func check(_ latest: MembershipLog) throws {
            try Task.checkCancellation()
            try requireHomeManager(in: latest)
            guard current(), latest.accountId() == log.accountId(), latest.genesisHash() == genesis,
                  latest.head() == head else { throw RemoteVerifierGateError.staleMembership }
        }
        let signer = identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds,
            active: current, confirm: confirm)
        defer { signer.invalidate() }
        try await signer.prepare(isCurrent: current)
        try check(try await refreshMembership(current: current))
        let open = try await transport.memberRelayFactory(genesis: genesis)
        try check(localMembership())
        let member = deviceID, answers = deviceCheck(for: log)
        let (events, continuation) = AsyncStream<String>.makeStream()
        var links: [String: RemoteRelayClient] = [:]
        defer {
            continuation.finish()
            for link in links.values { link.disconnect() }
        }
        for host in hosts {
            do {
                let link = try open(host) { event in
                    switch event {
                    case .ready, .closed: continuation.yield(host)
                    default: break
                    }
                }
                links[host] = link
                try link.connect(identity: ClientIdentity(kind: .native, deviceId: member, keyId: member, grantJson: nil),
                    log: log, deviceCheck: answers) { request in
                        try check(self.localMembership())
                        return try await signer.sign(request, isCurrent: current)
                    }
            } catch { links[host]?.disconnect(); continuation.yield(host) }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            continuation.finish()
        }
        defer { timeout.cancel() }
        var waiting = Set(hosts)
        for await host in events {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
            waiting.remove(host)
            if waiting.isEmpty { break }
        }
        let latest = try await refreshMembership(current: current)
        try check(latest)
        let result = try await use(latest, links)
        if let keep {
            keep(links)
            links.removeAll()
        }
        return result
    }

    /// Asks `host` for its messaging key over the verified channel and signs it onto the list at `head`: the
    /// host's first `host_enc_key`. `confirm` asks the owner before this phone reaches the host and, unless
    /// `reusing` still covers it, before the signature.
    func confirmHostMessagingKey(host: String, genesis: String, head: String, current: @escaping () -> Bool,
        reusing confirmation: @autoclosure () -> HostClock?, credentials: RemotePhoneCredentialFollow,
        confirm: @escaping () async -> Bool) async throws {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis else { throw RemoteRecoveryError.requiresReview }
        if let saved = try decisionPublisher(genesis: genesis).savedHostKey(host: host, head: head, in: log) {
            try await publishDecision(.hostKey(saved), genesis: genesis, head: head, current: current,
                credentials: credentials) { _ in false }
            return
        }
        guard log.head().hash == head, log.host(hostId: host) != nil, log.hostEncKey(hostId: host) == nil,
              try !decisionPublisher(genesis: genesis).hasOutstanding(in: log),
              try await transport.offersHostMessagingEnrollment() else { throw RemoteRecoveryError.requiresReview }
        try requireNoOpenOffer(log)
        try await withHostLinks(current: current, confirm: confirm, targets: [host]) { latest, links in
            guard latest.head() == log.head(), latest.genesisHash() == genesis, let target = links[host],
                  target.welcome(for: deviceID, in: latest) != nil else { throw RemoteChannelError.staleLink }
            let key = try await target.messagingKey()
            guard key.hostID == host else { throw RemoteRecoveryError.requiresReview }
            try await publishDecision(.hostKey(key), genesis: genesis, head: head, current: current,
                reusing: confirmation(), credentials: credentials, confirm: { _ in await confirm() })
        }
    }

    /// Account › Groups, in the page's JSON: the list's live groups with their repos, the hosts whose
    /// messaging key is on the list, the repos seen on the hosts, the repos' names, and the head the read was made at.
    public func accountGroups(current: () -> Bool) async throws -> [String: Any] {
        try await accountGroups(station: transport.groupRepos(), current: current)
    }

    func accountGroups(station: @autoclosure () throws -> RemoteGroupReposHTTP, current: () -> Bool) async throws -> [String: Any] {
        // The page opens while the phone still settles its hosts and keys: it waits for them, and doesn't fail.
        try await waitForListTurn(current: current)
        let log = try await currentMembership(current: current), station = try station()
        // Any active device reads them.
        return try await RemotePhoneGroupPage.read(log, manages: activeMemberRoles(in: log).contains("manage"),
            seen: seenRepos().names) { group, hash in
            // The Station keeps a document while a live group names it. A missing one fails the read: shown as
            // "no repos", the next save would sign the group without them.
            guard let repos = try await liveRepos(group, hash, in: log, from: station) else { throw RemoteGroupReposError.refused(404) }
            return repos
        }
    }

    /// Account › Groups' save of the page's `group`, based on its read at `revision` (designs/groups §4.1):
    /// the messaging key of each of the group's hosts that has none on the list, then the group with its
    /// repos. `confirm` asks the owner once: it covers the save's host channels and each entry signed within 25
    /// seconds of it, and is asked again only for one signed later. `credentials` follow the entries.
    public func setAccountGroup(_ group: Any?, revision: String, current: @escaping () -> Bool,
        credentials: RemotePhoneCredentialFollow, confirm: @escaping () async -> Bool) async throws {
        try await setAccountGroup(group, revision: revision, station: transport.groupRepos(), current: current,
            credentials: credentials, confirm: confirm)
    }

    func setAccountGroup(_ group: Any?, revision: String, station: @autoclosure () throws -> RemoteGroupReposHTTP,
        current: @escaping () -> Bool, credentials: RemotePhoneCredentialFollow, confirm: @escaping () async -> Bool) async throws {
        let (group, repos) = try RemotePhoneGroupPage.group(group)
        let genesis = try localMembership().genesisHash(), station = try station(), device = deviceID, sign = rowsSigner()
        var confirmed: HostClock?
        let ask: () async -> Bool = { [self] in
            if let confirmed, RemotePhoneDecisionPublisher.covers(confirmed, now: now()) { return true }
            guard await confirm() else { return false }
            confirmed = now()
            return true
        }
        // An earlier change goes first; this same one, or a host's key it needs, goes again as it is.
        let revision = try await sendSavedDecision(reviewed: revision, current: current, credentials: credentials) { saved in
            switch saved {
            case .group(.set(var held)):
                held.reposHash = group.reposHash
                return held == group
            case .hostKey(let key): return group.messaging && group.hosts.contains(key.hostID)
            default: return false
            }
        }
        try await RemotePhoneGroupPage.save(group, repos: repos, revision: revision, membership: { [self] in
            let log = try await currentMembership(current: current)
            try requireHomeManager(in: log)
            return log
        }, hostKey: { [self] host, head in
            try await confirmHostMessagingKey(host: host, genesis: genesis, head: head, current: current,
                reusing: confirmed, credentials: credentials, confirm: ask)
        }, document: { [self] group, log in
            let keys = heldKeys(in: log)
            let signed = try decisionPublisher(genesis: genesis).pendingGroup(in: log)
            return try await RemotePhoneGroupPage.reposHash(group, repos: repos,
                signed: signed?.head == log.head().hash ? signed?.change : nil, read: { hash in
                    try await station.read(groupID: group.id, reposHash: hash, keys: keys, genesis: genesis, device: device)
                }, store: { [self] in
                    let kid = keyCurrentKid(log: log) ?? ""
                    guard let key = keys.first(where: { $0.kid == kid }) else { throw RemoteGroupReposError.missingKey(kid) }
                    return try await station.save(groupID: group.id, labels: repos, key: key, genesis: genesis,
                        device: device, time: now().wallMs, sign: sign)
                })
        }, set: { [self] group, head in
            try await publishGroup(.set(group), genesis: genesis, head: head, current: current, reusing: confirmed,
                credentials: credentials, ask: ask)
        })
    }

    private func publishGroup(_ change: RemoteMessagingGroupChange, genesis: String, head: String,
        current: @escaping () -> Bool, reusing confirmed: @autoclosure () -> HostClock?, credentials: RemotePhoneCredentialFollow,
        ask: @escaping () async -> Bool) async throws {
        let check = deviceCheck(current: current, confirmConnections: ask)
        // A lost append is replayed from its signed journal: only a new entry meets the device check.
        try await publishDecision(.group(change), genesis: genesis, head: head, current: current,
            deviceCheck: { [self] need, log in
                guard try await transport.offersHostMessagingEnrollment() else { throw StationIntegrationError.hostWorkNotEnabled }
                return try await check(need, log)
            }, reusing: confirmed(), credentials: credentials, confirm: { _ in await ask() })
    }

    /// Account › Groups' Delete Group, based on its read at `revision`: once the owner confirms, everything in the
    /// group moves to Global when they chose that, and then the group's removal is signed. The Station erases what
    /// is still in the group when it stores the entry.
    public func removeAccountGroup(_ group: String, revision: String, moveToGlobal: Bool, current: @escaping () -> Bool,
        credentials: RemotePhoneCredentialFollow, confirm: @escaping () async -> Bool) async throws {
        try await removeAccountGroup(group, revision: revision, moveToGlobal: moveToGlobal,
            rows: { [self] in try rows(in: $0, name: { _ in nil }) }, current: current, credentials: credentials, confirm: confirm)
    }

    func removeAccountGroup(_ group: String, revision: String, moveToGlobal: Bool, rows: (MembershipLog) throws -> RemoteRowsStore,
        current: @escaping () -> Bool, credentials: RemotePhoneCredentialFollow, confirm: @escaping () async -> Bool) async throws {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        guard log.head().hash == revision else { throw RemotePhoneGroupPage.Stale() }
        var confirmed: HostClock?
        let ask: () async -> Bool = { [self] in
            if let confirmed, RemotePhoneDecisionPublisher.covers(confirmed, now: now()) { return true }
            guard await confirm() else { return false }
            confirmed = now()
            return true
        }
        guard await ask() else { throw RemoteRecoveryError.confirmationRequired }
        if moveToGlobal { try await rows(log).moveToGlobal(group: group) }
        try await publishGroup(.remove(groupID: group), genesis: log.genesisHash(), head: revision, current: current,
            reusing: confirmed, credentials: credentials, ask: ask)
    }

    /// The account's memory and vaults, for one read or save of their pages. `name` is a host's or a device's, by its id.
    public func rows(current: () -> Bool, name: @escaping @MainActor (String) -> String?) async throws -> RemoteRowsStore {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        return try rows(in: log, name: name)
    }

    private func rows(in log: MembershipLog, _ http: RemoteRowsHTTP? = nil, documents: RemoteGroupReposHTTP? = nil,
        name: @escaping @MainActor (String) -> String?) throws -> RemoteRowsStore {
        let documents = try documents ?? transport.groupRepos()
        return RemoteRowsStore(try http ?? transport.rows(device: deviceID, genesis: log.genesisHash(), time: { [now] in now().wallMs },
            sign: rowsSigner()), keys: heldKeys(in: log), kid: keyCurrentKid(log: log),
            repos: { [self] in try await knownRepos(in: log, from: documents) }, name: name,
            log: { Logger(subsystem: "build.agora.astation.ios", category: "memory").notice("\($0, privacy: .public)") })
    }

    private func ownership(genesis: String, account: String) throws -> RemotePhoneStationOwnership {
        let fields = [issuer, owner, station, account, genesis, deviceID]
        let store = try RemoteRecoveryStore(accountID: hashFields(fields: fields.map { Data($0.utf8) }), operation: "phone-station-binding")
        return try RemotePhoneStationOwnership(identity: identity,
            client: RemoteStationBindingApproval(origin: station, http: ownershipHTTP), read: store.read, write: store.write, now: now)
    }

    /// This phone started the account's device list and manages it, and Station has no record yet of which account owns
    /// its hosts. Until it does, hosts can't message each other.
    public func setupUnfinished(in log: MembershipLog) throws -> Bool {
        guard case .home(let home) = try saved(), home.kitSaved,
              try activeMemberRoles(in: log).contains("manage") else { return false }
        return try ownerState(genesis: homeBootstrap(home).genesisHash, account: home.account) == .missing
    }

    private func ownerState(genesis: String, account: String) throws -> RemotePhoneStationOwnership.State {
        guard RemoteStationBindingApproval.serves(station), ownerRecorded != genesis else { return .recorded }
        let state = try ownership(genesis: genesis, account: account).state
        if state == .recorded { ownerRecorded = genesis }
        return state
    }

    /// Finish Setup: records the owner, which the setup couldn't.
    public func finishSetup(current: () -> Bool, confirm: () async -> Bool) async throws {
        let log = try await currentMembership(current: current)
        guard try setupUnfinished(in: log) else { return }
        try await recordOwner(log: log, current: current, confirm: confirm)
    }

    private func recordOwner(log: MembershipLog, current: () -> Bool, confirm: () async -> Bool) async throws {
        try requireHomeManager(in: log)
        guard let accountSession else { throw AccountLoginError.signInRequired }
        let session = try await accountSession()
        guard current(), session.subject == owner, session.configuration.issuer == issuer else { throw AccountLoginError.changed }
        try await ownership(genesis: log.genesisHash(), account: log.accountId())
            .record(log: log, session: session, current: current, confirm: confirm)
    }

    /// The record is never why a setup or a connection fails: it's sent again, or Account offers Finish Setup.
    private func tryRecordingOwner(log: MembershipLog, current: () -> Bool, confirm: () async -> Bool) async {
        do { try await recordOwner(log: log, current: current, confirm: confirm) } catch {
            Logger(subsystem: "build.agora.astation.ios", category: "setup")
                .notice("The owner isn't recorded at Station: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func recoveryRequests() throws -> [RemotePhoneRecoveryRequest] {
        let log = try localMembership()
        guard (try? requireHomeManager(in: log)) != nil else { return [] }
        return try RemotePhoneRecoveryRequest.pending(in: log, now: now())
    }

    public func canInviteDevice() throws -> Bool {
        let log = try localMembership()
        guard (try? requireHomeManager(in: log)) != nil else { return false }
        return log.kBackup() != nil
    }

    private func invitationKeys(for log: MembershipLog) async throws -> [AccountKey] {
        try requireHomeManager(in: log)
        guard let keys = try await handoffKeys(for: log), !keys.isEmpty else { throw RemoteRecoveryError.requiresReview }
        return keys
    }

    public func deviceInvitations() throws -> RemotePhoneDeviceInvitations {
        try makeInvitations(for: localMembership())
    }

    private func makeInvitations(for log: MembershipLog) throws -> RemotePhoneDeviceInvitations {
        if let invitations { return invitations }
        let scope = hashFields(fields: [issuer, owner, station, log.accountId(), log.genesisHash(), deviceID, "device-invitations"].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "phone-device-invitations")
        let manager = try RemotePhoneDeviceInvitations(identity: identity, issuer: issuer, owner: owner, station: station,
            mailbox: transport, append: transport.append(genesisHash:request:), now: now, read: store.read, write: store.write,
            membership: { [weak self] current in
                guard let self else { throw AccountLoginError.changed }
                try await self.sendSavedDecision(current: current)
                let latest = try await self.currentMembership(current: current)
                try self.requireHomeManager(in: latest)
                return latest
            }, accountKeys: { [weak self] log in
                guard let self else { throw AccountLoginError.changed }
                return try await self.invitationKeys(for: log)
            }, canSign: { [weak self] log in
                guard let self else { throw AccountLoginError.changed }
                guard try !self.authority(for: log).hasOutstanding(in: log),
                      try !self.decisionPublisher(genesis: log.genesisHash()).hasOutstanding(in: log) else {
                    throw RemoteRecoveryError.busy
                }
                try self.requireNoOpenOffer(log)
            })
        invitations = manager
        return manager
    }

    private func decisionPublisher(genesis: String) throws -> RemotePhoneDecisionPublisher {
        let scope = hashFields(fields: [issuer, owner, station, genesis, deviceID, "recovery-decisions"].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "phone-recovery-decisions")
        let receipt = try RemoteRecoveryStore(journalScope: scope, relatedOperation: "phone-integration-receipt")
        return RemotePhoneDecisionPublisher(identity: identity, appendEntry: transport.append(genesisHash:request:), now: now,
            read: store.read, write: store.write, readServiceReceipt: receipt.read, writeServiceReceipt: receipt.write)
    }

    public func decideRecovery(genesis: String, head: String, target: String, allow: Bool,
        current: () -> Bool, credentials: RemotePhoneCredentialFollow? = nil,
        confirm: (RemotePhoneRecoveryRequest) async -> Bool) async throws {
        try await publishDecision(.recovery(target: target, allow: allow), genesis: genesis, head: head, current: current,
            credentials: credentials) { log in
            guard let row = try RemotePhoneRecoveryRequest.pending(in: log, now: self.now()).first(where: { $0.target == target }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return await confirm(row)
        }
    }

    /// Starts this phone answering other devices' checks. It runs at app start, on return to the foreground and
    /// after each list change, which is also when a manager phone asks the member devices it has no answer from, and
    /// gives the other managers the keys they lack.
    public func beginVerifierCheck(current: @escaping () -> Bool) async throws -> RemotePhoneVerifierCheck {
        let log = try await currentMembership(current: current)
        guard current() else { throw AccountLoginError.changed }
        let run = try RemotePhoneVerifierCheck(log: log, origin: station, identity: identity.publicIdentity)
        if (try? requireHomeManager(in: log)) != nil {
            let check = deviceCheck(for: log), device = deviceID
            deviceRound?.cancel()
            deviceRound = Task { [transport] in
                try? await check.askSilent(in: log, device: device, station: transport, origin: transport.controlStationOrigin) {
                    try Task.checkCancellation()
                    guard current() else { throw AccountLoginError.changed }
                }
            }
            handOnKeys(at: log.head().hash, current: current)
        }
        return run
    }

    public func answerVerifierCheck(_ run: RemotePhoneVerifierCheck, current: () -> Bool) async throws -> Int {
        // `beginVerifierCheck` can leave a round reading the list.
        let log = try await currentMembership(current: current)
        func check() throws {
            try Task.checkCancellation()
            guard current(), run.member == deviceID, run.origin == transport.controlStationOrigin else { throw AccountLoginError.changed }
            let local = try localMembership()
            try run.anchor.require(local)
            guard local.head() == run.head else { throw RemoteVerifierGateError.staleMembership }
        }
        return try await run.answer(log: log, transport: transport, now: { self.now().wallMs },
            current: check, sign: { challenge, wall in
                try self.identity.verifierReport(log: log, anchor: run.anchor, challengeJSON: challenge,
                    slot: RemotePhoneVerifierCheck.slot, origin: self.transport.controlStationOrigin, wallMs: wall, current: current)
            })
    }

    public func trustedDevices() throws -> [RemotePhoneTrustedDevice]? {
        let log = try localMembership()
        guard (try? requireHomeManager(in: log)) != nil else { return nil }
        return RemotePhoneTrustedDevice.active(in: log, excluding: deviceID)
    }

    /// Leaves the device viewing agents, and with `control` controlling them. It takes manage away: a device becomes a
    /// manager only by accepting an offer (`offerManagerAccess`) or through its own approved request.
    public func changeDeviceRole(on row: RemotePhoneTrustedDevice, control: Bool,
        current: () -> Bool, credentials: RemotePhoneCredentialFollow? = nil, confirm: () async -> Bool) async throws {
        let roles = control ? ["control", "view"] : ["view"]
        guard row.roles != roles else { throw RemoteRecoveryError.requiresReview }
        let role: RemotePhoneTrustedDevice.Role = row.roles.contains("manage") ? .manage : .control
        try await publishDecision(.setRoles(device: row.device, roles: roles, changing: role), genesis: row.genesis,
            head: row.head, current: current, credentials: credentials) { _ in await confirm() }
        if role == .manage { await rotateAfterCredentials(current: current) }
    }

    public func removeRevokedIntegration(_ id: String, genesis: String, head: String, device: String, fingerprint: String,
        current: () -> Bool, confirm: (String) async -> Bool) async throws {
        let records = try await ownedIntegrations(current: current)
        let removal = RemoteServiceRemoval(integration: id, device: device, fingerprint: fingerprint)
        guard current(), let record = records.first(where: removal.matches) else { throw AccountLoginError.changed }
        try await publishDecision(.removeService(removal), genesis: genesis, head: head, current: current) { _ in
            await confirm("Remove revoked access for \(record.name) on \(self.station)?\nService: \(device)\nKey: \(fingerprint)")
        }
        await rotateKey(current: current)
    }

    public func removeTrustedDevice(genesis: String, head: String, device: String,
        current: () -> Bool, credentials: RemotePhoneCredentialFollow? = nil, confirm: () async -> Bool) async throws {
        try await publishDecision(.removeDevice(device), genesis: genesis, head: head,
            current: current, credentials: credentials) { _ in await confirm() }
        await rotateAfterCredentials(current: current)
    }

    public func removeHost(genesis: String, head: String, host: String, generation: UInt64,
        current: () -> Bool, credentials: RemotePhoneCredentialFollow, confirm: () async -> Bool) async throws {
        try await publishDecision(.removeHost(host), genesis: genesis, head: head, current: current,
            credentials: credentials) { log in
            guard log.host(hostId: host)?.hostTrustGen == generation else { throw RemoteRecoveryError.requiresReview }
            return await confirm()
        }
        await rotateAfterCredentials(current: current)
    }

    private func rotateAfterCredentials(current: () -> Bool) async {
        // New credential keys are being handed to the other managers.
        try? await waitForListTurn(current: current)
        await rotateKey(current: current)
    }

    private func decisionMembership(genesis: String, current: () -> Bool) async throws -> MembershipLog {
        let log = try await refreshMembership(current: current)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis else { throw RemoteRecoveryError.requiresReview }
        guard try !makeInvitations(for: log).hasOutstanding(in: log),
              try !authority(for: log).hasOutstanding(in: log) else { throw RemoteRecoveryError.busy }
        try requireNoOpenOffer(log)
        return log
    }

    private func publishDecision(_ change: RemotePhoneMemberDecision, genesis: String, head: String,
        current: () -> Bool, deviceCheck: RemotePhoneDecisionPublisher.DeviceCheck? = nil,
        reusing confirmation: @autoclosure () -> HostClock? = nil, credentials: RemotePhoneCredentialFollow? = nil,
        confirm: (MembershipLog) async throws -> Bool) async throws {
        let head = try await sendSavedPairing(reviewed: head, current: current)
        // An earlier decision sent first can be one the credentials follow.
        let credentials = credentials ?? RemotePhoneCredentialFollow(current: credentialApp?.current ?? { false })
        try await appendDecision(change, genesis: genesis, head: head, current: current, deviceCheck: deviceCheck,
            reusing: confirmation(), credentials: credentials, confirm: confirm)
        await follow(credentials)
    }

    /// Sends a decision the owner confirmed earlier that never reached the Station: nothing else can be signed before
    /// it. Returns the head at which what was reviewed at `head` holds then. `unless`: it is the caller's own to publish.
    @discardableResult
    private func sendSavedDecision(reviewed head: String = "", current: () -> Bool, credentials: RemotePhoneCredentialFollow? = nil,
        unless own: (RemotePhoneMemberDecision) -> Bool = { _ in false }) async throws -> String {
        let head = try await sendSavedPairing(reviewed: head, current: current)
        let pinned = try localMembership(), genesis = pinned.genesisHash(), decisions = try decisionPublisher(genesis: genesis)
        guard try decisions.hasOutstanding(in: pinned) else { return head }
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        let credentials = credentials ?? RemotePhoneCredentialFollow(current: credentialApp?.current ?? { false })
        busy = true
        let holds: String
        do {
            defer { busy = false }
            func verified() async throws -> MembershipLog { try await decisionMembership(genesis: genesis, current: current) }
            holds = try await decisions.sendSaved(in: verified(), reviewed: head, unless: own, verified: verified, check: {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }, validate: { try await self.checkWithPortal($0, current: current) }, credentials: credentials).head
        }
        await follow(credentials)
        return holds
    }

    /// The same for a pairing whose entry never arrived.
    private func sendSavedPairing(reviewed head: String, current: () -> Bool) async throws -> String {
        let pinned = try localMembership(), authority = try authority(for: pinned)
        guard try authority.hasOutstanding(in: pinned) else { return head }
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func latest() async throws -> MembershipLog {
            let log = try await refreshMembership(current: current)
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
            return log
        }
        let log = try await latest()
        try requireHomeManager(in: log)
        guard let sent = try await authority.sendSaved(in: log) else { return head }
        let holds = try await latest().head().hash == sent && log.head().hash == head
        return holds ? sent : head
    }

    /// The integration's record on Portal now.
    private func portalRecord(_ approval: RemoteServiceApproval, current: () -> Bool) async throws -> PortalIntegrationRecord {
        guard let portal = custodyPortal else { throw AccountLoginError.signInRequired }
        let records = try await portal.owned(stationOrigin: station)
        try Task.checkCancellation()
        guard current(), let record = records.first(where: { $0.id == approval.integrationID }) else { throw AccountLoginError.changed }
        return record
    }

    /// Whether Portal's record is still what a service's entry was reviewed for, and an approval's time hasn't run out.
    private func checkWithPortal(_ decision: RemotePhoneMemberDecision, current: () -> Bool) async throws {
        switch decision {
        case .service(let grant):
            let approval = grant.approval, record = try await portalRecord(approval, current: current)
            guard record == grant.record else { throw AccountLoginError.changed }
            if approval.change == .enrollSDK { try approval.checkSDKEnrollment(record: record, now: now().wallMs) }
            else if approval.previousExpiry != nil { try approval.checkExistingGrant(record: record, now: now().wallMs) }
            else {
                guard try RemoteServiceReview(approval: approval).expiresAt
                    > Date(timeIntervalSince1970: Double(now().wallMs) / 1000) else { throw AccountLoginError.changed }
            }
        case .removeService(let removal):
            guard let portal = custodyPortal, portal.ownerAccount == owner, portal.configuration.issuer == issuer
            else { throw AccountLoginError.signInRequired }
            let records = try await portal.owned(stationOrigin: station)
            try Task.checkCancellation()
            guard current(), records.contains(where: removal.matches) else { throw AccountLoginError.changed }
        default: break
        }
    }

    private func appendDecision(_ change: RemotePhoneMemberDecision, genesis: String, head: String,
        current: () -> Bool, deviceCheck: RemotePhoneDecisionPublisher.DeviceCheck?,
        reusing confirmation: @autoclosure () -> HostClock?, credentials: RemotePhoneCredentialFollow?,
        confirm: (MembershipLog) async throws -> Bool) async throws {
        // A background read of the list doesn't fail the owner's change.
        try await waitForMembershipRefresh(current: current)
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        func verified() async throws -> MembershipLog {
            try check()
            return try await decisionMembership(genesis: genesis, current: current)
        }
        let decision = try decisionPublisher(genesis: genesis)
        func validate(_ decision: RemotePhoneMemberDecision) async throws { try await checkWithPortal(decision, current: current) }
        if case .service(let grant) = change {
            guard let portal = custodyPortal else { throw AccountLoginError.signInRequired }
            let approval = grant.approval
            func date() -> Date { Date(timeIntervalSince1970: Double(now().wallMs) / 1000) }
            try await decision.publish(head: head, decision: change, verified: verified, check: check,
                deviceCheck: deviceCheck, validate: validate, credentials: credentials, confirm: confirm)
            let record = try await portalRecord(approval, current: current)
            let latest = try await verified()
            try await grant.finish(record, in: latest, now: date()) {
                _ = try await portal.approve(approval, committedLog: latest, current: current, now: date())
            }
            let final = try await verified()
            try grant.checkCommitted(in: final, now: date())
            try decision.finishReceipt(grant)
        } else if case .removeService(let removal) = change {
            try await decision.publish(head: head, decision: change, verified: verified, check: check, validate: validate,
                credentials: credentials, confirm: confirm)
            let latest = try await verified()
            guard let member = latest.member(deviceId: removal.device), member.kind == "service", member.status == .removed,
                  try RemoteServiceKeyFingerprint.compute(member.authKey) == removal.fingerprint else {
                throw RemoteRecoveryError.notCommitted
            }
        } else {
            try await decision.publish(head: head, decision: change, verified: verified, check: check,
                deviceCheck: deviceCheck, validate: validate, reusing: confirmation(), credentials: credentials,
                signAgain: { try await self.signCredentialsAgain(before: $0, leaves: $1, credentials) }, confirm: confirm)
        }
    }

    public func savedHosts() throws -> [RemoteWorkHost] {
        try Self.hosts(in: localMembership())
    }

    public static func hosts(in log: MembershipLog) throws -> [RemoteWorkHost] {
        return try RemoteMembershipCheckpoint.hosts(in: log).map {
            RemoteWorkHost(account: log.accountId(), device: $0.hostId, trust: $0.hostTrustGen)
        }
    }

    func authority(for pinned: MembershipLog) throws -> RemotePhoneHostAuthority {
        if let hostAuthority { return hostAuthority }
        let account = pinned.accountId(), genesis = pinned.genesisHash()
        let scope = hashFields(fields: ["astation-phone-host-authority-v1", issuer, owner, station, account,
            genesis, deviceID].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "phone-hosts")
        let authority = RemotePhoneHostAuthority(identity: identity, account: account, genesis: genesis,
            append: transport.append(genesisHash:request:), now: now, read: store.read, write: store.write,
            keyItems: { [weak self] log, host in
                guard let self else { throw AccountLoginError.changed }
                return try self.pairingKeyItems(log: log, host: host)
            }, canSignMembership: { [weak self] log in
                guard let self else { throw AccountLoginError.changed }
                guard try !self.makeInvitations(for: log).hasOutstanding(in: log),
                      try !self.decisionPublisher(genesis: log.genesisHash()).hasOutstanding(in: log) else {
                    throw RemoteRecoveryError.busy
                }
                try self.requireNoOpenOffer(log)
            }, localMembership: { [weak self] in
                guard let self else { throw AccountLoginError.changed }
                return try self.localMembership()
            }, refresh: { [weak self] current in
                guard let self else { throw AccountLoginError.changed }
                return try await self.currentMembership(current: current)
            }, verified: { [weak self] host, certificate, confirmed in
                self?.hostVerified(host, certificate, confirmed: confirmed, account: account, genesis: genesis)
            })
        hostAuthority = authority
        return authority
    }

    public func beginHostPairing(code: String, label: String, current: @escaping () -> Bool,
        observe: @escaping (NativePairingState) -> Void, review: @escaping (RemotePhonePairing.Request) -> Void,
        compare: @escaping (RemotePhonePairing.SafetyCode) -> Void
    ) throws -> RemotePhonePairing {
        guard current() else { throw AccountLoginError.changed }
        let pinned = try localMembership()
        try requireHomeManager(in: pinned)
        guard try canPairHost() else { throw RemotePhonePairingError.accountKeysRequired }
        activeHostPairing?.cancel()
        let context = NativePairingContext(accountGeneration: UUID(), account: pinned.accountId(),
            station: station, astationID: identity.publicIdentity.deviceID)
        let authority = try authority(for: pinned)
        let pairing = RemotePhonePairing(context: context, transport: transport, authority: authority, register: { [self] in
            try await sendSavedDecision(current: current)
            let log = try await currentMembership(current: current)
            try requireHomeManager(in: log)
            guard current(), log.accountId() == context.account, log.genesisHash() == pinned.genesisHash() else {
                throw RemoteDeviceEnrollmentError.wrongContext
            }
            let (account, socket, _) = try await transport.openManagerRoom(identity, label: label) {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }
            guard account == context.account else {
                socket.cancel(with: .goingAway, reason: nil)
                throw RemoteDeviceEnrollmentError.wrongContext
            }
            return socket
        }, current: current, observe: observe, review: review, compare: compare)
        activeHostPairing = pairing
        pairing.start(code: code)
        return pairing
    }

    /// Holds the home manager's foreground connection until cancelled or the Station disconnects.
    /// `hostAuthenticated` names each host this link has authenticated. A host
    /// ends its agent channels when it answers, so open those after.
    /// `accountDevices` gets Station's word on the account's devices, by device ID, to show only.
    public func serveHome(label: String, current: @escaping () -> Bool,
        accountDevices: ([String: RemoteStationDevice]) -> Void = { _ in },
        hostAuthenticated: @escaping (String) -> Void = { _ in }) async throws {
        guard try hasManagerSetup() else { throw RemoteRecoveryError.notCommitted }
        let membership = try await currentMembership(current: current)
        try requireHomeManager(in: membership)
        if (try? ownerState(genesis: membership.genesisHash(), account: membership.accountId())) == .waiting {
            await tryRecordingOwner(log: membership, current: current) { false }
        }
        let authority = try authority(for: membership)
        let (account, socket, waiting) = try await transport.openManagerRoom(identity, label: label,
            knownHost: authority.hasPin(host:), accountDevices: accountDevices) {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        defer { socket.cancel(with: .goingAway, reason: nil) }
        guard account == membership.accountId() else { throw RemoteDeviceEnrollmentError.wrongContext }
        // Sessions bound before the Station took hosts gain theirs here; the acks are ignored.
        for session in try authority.liveSessions() {
            try await socket.send(.string(authority.relayBind(session)))
        }
        let connectionID = UUID()
        homeConnectionID = connectionID
        let context = NativePairingContext(accountGeneration: connectionID, account: account, station: station, astationID: deviceID)
        let link = RemotePhoneHomeLink(authority: authority, context: context,
            current: { current() && self.homeConnectionID == connectionID }, room: { socket },
            authenticated: hostAuthenticated, custody: custody)
        homeLink = link
        defer {
            if homeConnectionID == connectionID { homeConnectionID = nil }
            link.close()
        }
        func receive(_ text: String) async throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
            let frame = try RawFields.read(Data(text.utf8))
            if let host = frame.string("atem_id"), let connection = frame.string("connection_id") {
                try await link.receive(frame, host: host, connection: connection)
            }
        }
        try await withTaskCancellationHandler {
            for frame in waiting { try await receive(frame) }
            while !Task.isCancelled {
                guard case .string(let text) = try await socket.receive() else { throw RemoteRecoveryTransportError.invalidResponse }
                try await receive(text)
            }
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }

    /// Open the phone's own Station socket after checking the selected host against the current signed list. `quietly`: only
    /// under a confirmation that is still live, and never asking.
    public func connect(to host: RemoteWorkHost, current: @escaping () -> Bool, quietly: Bool = false, confirm: @escaping () async -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        let pinned = try localMembership()
        guard current(), pinned.accountId() == host.account_id,
              pinned.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let signer = agentSigner(current: current, confirm: confirm)
        try await signer.prepare(isCurrent: current, quietly: quietly)
        let log = try await currentMembership(current: current)
        guard log.accountId() == host.account_id, log.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let relay = try await transport.memberRelay(genesis: log.genesisHash(), host: host.atem_device_id, observe: observe)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        let id = identity.publicIdentity.deviceID
        try relay.connect(identity: ClientIdentity(kind: .native, deviceId: id, keyId: id, grantJson: nil), log: log,
            deviceCheck: deviceCheck(for: log)) { request in
            try await signer.sign(request, isCurrent: current, quietly: quietly)
        }
        return relay
    }

    /// The owner's Face ID for agent channels, before anything that waits for the network.
    public func confirmAgents(current: @escaping () -> Bool, quietly: Bool = false, confirm: @escaping () async -> Bool) async throws {
        try await agentSigner(current: current, confirm: confirm).prepare(isCurrent: current, quietly: quietly)
    }

    func agentSigner(current: @escaping () -> Bool, confirm: @escaping () async -> Bool) -> RemoteRoutineChannelSigner {
        identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds, active: current,
            confirmation: channelConfirmation, confirm: confirm)
    }

    public var deviceID: String { identity.publicIdentity.deviceID }

    /// A shell command for a host, or the switch that allows them, which the owner has just confirmed.
    public func signCommand(_ request: SignRequest) throws -> Data {
        try identity.signCommand(request, keyID: deviceID, confirmed: true)
    }

    // MARK: Unlock custody

    /// Where this phone keeps custody: the committed list it reads requests at. A list that doesn't read for a
    /// moment (the phone locked, say) keeps the last scope: only a list of another account or genesis changes it.
    public func custodyScope() -> RemotePhoneCustody.Scope? {
        guard let log = try? localMembership() else { return lastCustodyScope }
        let scope = RemotePhoneCustody.Scope(account: log.accountId(), genesis: log.genesisHash(), device: deviceID,
            station: station)
        lastCustodyScope = scope
        return scope
    }

    public func custodyMembership() throws -> MembershipLog { try localMembership() }

    public func refreshCustodyMembership(current: () -> Bool) async throws -> MembershipLog {
        try await currentMembership(current: current)
    }

    public func custodyKeys() -> RemotePhoneCustodyKeys { RemotePhoneCustodyKeyProvider(identity: identity) }

    public func custodyStation() throws -> RemoteHostLockStation { try transport.custodyStation() }

    /// Answers an unlock on the home link it came on; false once that link is gone.
    public func sendCustodyAnswer(link: String, unlockID: String, body: UnlockAnswerBody) -> Bool {
        homeLink?.sendCustody(link: link, unlockID: unlockID, body: body) ?? false
    }

    /// A routine channel signer for the custodian's own channels. One owner confirmation covers them and the
    /// agent channels.
    public func custodySigner(active: @escaping () -> Bool, confirm: @escaping () async -> Bool) -> RemoteRoutineChannelSigner {
        identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds, active: active,
            confirmation: channelConfirmation, confirm: confirm)
    }

    /// This phone's own channel to `host`, for what the owner asked for. `quietly` for a key need: only under a live
    /// routine confirmation, never asking the owner.
    public func openUnlockChannel(host: String, signer: RemoteRoutineChannelSigner, current: @escaping () -> Bool,
        quietly: Bool = false, observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        guard current(), try localMembership().host(hostId: host) != nil else { throw RemoteDeviceEnrollmentError.wrongContext }
        try await signer.prepare(isCurrent: current, quietly: quietly)
        let log = try await currentMembership(current: current)
        guard log.host(hostId: host) != nil else { throw RemoteDeviceEnrollmentError.wrongContext }
        let relay = try await transport.memberRelay(genesis: log.genesisHash(), host: host, observe: observe)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        let id = identity.publicIdentity.deviceID
        try relay.connect(identity: ClientIdentity(kind: .native, deviceId: id, keyId: id, grantJson: nil), log: log,
            deviceCheck: deviceCheck(for: log)) { request in
            try await signer.sign(request, isCurrent: current, quietly: quietly)
        }
        return relay
    }

    /// This phone's own channel to `host` for an unlock that waits there and nothing else, with the owner not asked.
    public func openForUnlock(host: String, signer: RemoteRoutineChannelSigner, current: @escaping () -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try await transport.openForUnlock(host: host, device: deviceID, signer: signer,
            log: { try await currentMembership(current: current) }, isCurrent: current, observe: observe)
    }

    /// Deny and Revoke: `remove_host` for `host` at `generation`, after the owner's own confirmation. True once
    /// the list no longer holds the host; false when it was paired again.
    public func revokeHost(_ host: String, generation: UInt64, current: () -> Bool, credentials: RemotePhoneCredentialFollow,
        confirm: () async -> Bool) async throws -> Bool {
        let log = try await currentMembership(current: current)
        guard let listed = log.host(hostId: host) else {
            // Gone by this phone's own entry whose answer was lost: the credentials still follow it.
            await credentials.attempt {
                if let own = try decisionPublisher(genesis: log.genesisHash()).landedEarlier(in: log) {
                    credentials.landed(own.entry, own.decision, in: log)
                }
            }
            await follow(credentials)
            return true
        }
        guard listed.hostTrustGen == generation else { return false }
        try await removeHost(genesis: log.genesisHash(), head: log.head().hash, host: host, generation: generation,
            current: current, credentials: credentials, confirm: confirm)
        return try localMembership().host(hostId: host) == nil
    }

    /// A Deny and Revoke removal a failure left signed and saved.
    public func pendingHostRemoval() -> (host: String, generation: UInt64)? {
        guard let log = try? localMembership(), let host = try? decisionPublisher(genesis: log.genesisHash()).pendingHostRemoval(in: log),
              let listed = log.host(hostId: host) else { return nil }
        return (host, listed.hostTrustGen)
    }

    public func cancelHostRemoval(_ host: String) throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        let log = try localMembership()
        try decisionPublisher(genesis: log.genesisHash()).cancelHostRemoval(host, in: log)
    }

    // MARK: Atem credentials

    /// Lets this phone, while it is a manager, keep the account's Atem credentials: its credential keys go into
    /// every manager handoff it sends. `confirm` is the owner's device check for a change, shown the change's summary.
    /// `pairedWithout` hears of a host this phone paired whose credentials weren't changed.
    public func useCredentials(current: @escaping @MainActor @Sendable () -> Bool,
        confirm: @escaping @MainActor @Sendable (String) async -> Bool,
        pairedWithout: @escaping @MainActor @Sendable (_ host: String) -> Void = { _ in }) {
        credentialApp = (current, confirm, pairedWithout)
        credentialKeys = { [weak self] _ in await (try? self?.credentials())?.handing() }
    }

    /// This manager phone's client for the account's Atem credentials. A phone that isn't a manager of its list
    /// gets none.
    public func credentials() throws -> RemoteCredentialCustodian {
        try credentials(station: transport.credentialStation())
    }

    func credentials(station: @autoclosure () throws -> RemoteCredentialStation, repos: RemoteGroupReposHTTP? = nil) throws
        -> RemoteCredentialCustodian {
        let log = try localMembership()
        try requireHomeManager(in: log)
        let account = log.accountId(), genesis = log.genesisHash(), device = deviceID
        if let held = credentialClient, held.genesis == genesis { return held.custodian }
        guard let app = credentialApp else { throw RemoteDeviceEnrollmentError.wrongContext }
        let documents = try repos ?? transport.groupRepos()
        let signer = RemotePhoneCredentialSigner(confirm: { [weak self] summary in
            guard let self, let change = RemotePhoneCredentialFollow.running else { return await app.confirm(summary) }
            return await change.confirm(summary, now: self.now, ask: app.confirm)
        }) { [weak self] request in
            guard let self, app.current() else { throw AccountLoginError.changed }
            return try self.identity.signCredentialStatement(request, log: self.localMembership())
        }
        let custodian = RemoteCredentialCustodian(account: account, genesis: genesis, signer: device, keyID: device,
            station: try station(),
            storage: try RemotePhoneCredentialKeychain(account: account, genesis: genesis, device: device),
            membership: { @MainActor [weak self] in
                guard let self, app.current() else { throw AccountLoginError.changed }
                try await self.waitForListTurn(current: app.current)
                let log = try await self.currentMembership(current: app.current)
                guard log.accountId() == account, log.genesisHash() == genesis else { throw AccountLoginError.changed }
                try self.requireHomeManager(in: log)
                return log.snapshot()
            }, listView: { @MainActor [weak self] log in
                guard let self, app.current() else { throw AccountLoginError.changed }
                return try await RemotePhoneCredentialFollow.view(log) {
                    try await self.liveRepos($0, $1, in: log, from: documents)?.keys.sorted()
                }
            }, signing: signer,
            handedKeys: { @MainActor [weak self] log in try await self?.credentialKeysHanded(in: log) ?? [] },
            keysChanged: { [weak self] in
                Task { @MainActor in
                    guard let self, let head = try? self.localMembership().head().hash else { return }
                    self.keysHandedHead = nil
                    self.handOnKeys(at: head, current: app.current)
                }
            }, certificates: { @MainActor in
                try RemotePhoneHostCertificates(account: account, genesis: genesis, device: device).kept()
            }, nameOf: { @MainActor [weak self] id in
                if let label = self?.repoNames[id] { return label }
                return HostNameCache().name(for: id).map(HostDisplayName.isolated) ?? id
            })
        credentialClient = (genesis, custodian)
        return custodian
    }

    /// One read or save of the Credentials page. A phone that waits for another manager's credential keys first
    /// reads the handoff the Station holds for it now, then tries once more. A first handoff isn't accepted here:
    /// the owner confirms its signer where manager access is taken.
    public func withCredentials<T>(current: () -> Bool,
        _ work: (RemoteCredentialStore) async throws -> T) async throws -> T {
        let store = RemoteCredentialStore(try credentials())
        do { return try await work(store) }
        catch RemoteCredentialError.waitingForKeys {
            if (try? await activateManager(current: current) { _ in false }) == .ready { custody?.receiveBridge() }
            return try await work(store)
        }
    }

    /// Makes up for the changes the credentials missed. One device check covers it, whether it takes one commit or two.
    public func finishCredentials(current: @escaping () -> Bool) async throws {
        try await RemotePhoneCredentialFollow.$running.withValue(RemotePhoneCredentialFollow(current: current)) {
            try await withCredentials(current: current) { _ = try await $0.finish() }
        }
    }

    /// Deletes credentials that no device can open any more, and gives the hosts new keys, under one device check.
    public func startCredentialsOver(current: @escaping () -> Bool) async throws {
        try await RemotePhoneCredentialFollow.$running.withValue(RemotePhoneCredentialFollow(current: current)) {
            try await withCredentials(current: current) { try await $0.startOver() }
        }
    }

    /// Waits for another use of this phone's list to end, a key rotation after a removal say.
    private func waitForListTurn(current: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while busy, ContinuousClock.now < deadline {
            // It would wait for the turn on the credentials that this use has.
            guard !signingAgain else { throw RemoteRecoveryError.busy }
            try await Task.sleep(for: .milliseconds(100))
            guard current() else { throw AccountLoginError.changed }
        }
    }

    /// The repos of a group's document at `hash`, as Git spells them by their keys; nil when the Station keeps no copy.
    private func liveRepos(_ group: String, _ hash: String, in log: MembershipLog, from station: RemoteGroupReposHTTP) async throws
        -> [String: String]? {
        let id = group + "/" + hash
        if let opened = openedRepos[id] { return opened }
        let repos = try await station.read(groupID: group, reposHash: hash, keys: heldKeys(in: log),
            genesis: log.genesisHash(), device: deviceID)
        openedRepos[id] = repos
        return repos
    }

    /// Every repo this phone knows, as Git spells it: those of the groups in `log`, and those seen on the hosts.
    private func knownRepos(in log: MembershipLog, from station: RemoteGroupReposHTTP) async throws -> [String] {
        for group in log.groups() {
            guard let hash = group.reposHash else { continue }
            guard try await liveRepos(group.id, hash, in: log, from: station) != nil else { throw RemoteGroupReposError.refused(404) }
        }
        return Array(repoNames.values)
    }

    /// The names it has read so far, by key.
    private var repoNames: [String: String] {
        openedRepos.values.reduce(into: seenRepos().names) { $0.merge($1, uniquingKeysWith: RemoteGroupRepo.spelling) }
    }

    /// `RemoteCredentialCustodian.signAgain` under the answer of `credentials`, on the list whose turn this phone holds.
    private func signCredentialsAgain(before manager: String, leaves log: MembershipLog,
        _ credentials: RemotePhoneCredentialFollow?) async throws {
        guard let custodian = try? self.credentials() else { return }
        signingAgain = true
        defer { signingAgain = false }
        try await RemotePhoneCredentialFollow.$running.withValue(credentials) {
            try await custodian.signAgain(before: manager, leaves: log)
        }
    }

    /// Makes the credentials change each entry of `credentials` calls for (`RemoteCredentialCustodian.listChanged`),
    /// under the confirmation the entry was signed with while that covers it. One that fails is made up for by the next,
    /// or by the Credentials page.
    private func follow(_ credentials: RemotePhoneCredentialFollow) async {
        for entry in credentials.takeLanded() {
            await credentials.attempt { try await follow(credentials, from: Int(entry.expected.seq)) }
        }
    }

    /// The change that the one entry after the list's first `count` calls for.
    private func follow(_ credentials: RemotePhoneCredentialFollow, from count: Int) async throws {
        let log = try localMembership()
        let after = try MembershipLog.verify(accountId: log.accountId(), genesisHash: log.genesisHash(),
            entries: Array(log.entries().prefix(count + 1)), now: now())
        guard after.head().seq == UInt64(count + 1) else { throw RemoteRecoveryError.requiresReview }
        let custodian = try self.credentials()
        try await RemotePhoneCredentialFollow.$running.withValue(credentials) {
            _ = try await withCredentials(current: credentials.current) { _ in
                try await custodian.listChanged(signedAt: count, in: after)
            }
        }
    }

    /// Keeps a newly paired host's certificate, then makes the credentials change its pairing calls for under the
    /// pairing's own confirmation, which first gives the Station the certificate its keys are sealed to. None of it
    /// undoes the pairing.
    @discardableResult
    func hostVerified(_ host: String, _ certificate: RemoteCredentialCertificate, confirmed: HostClock, account: String,
        genesis: String) -> Task<Void, Never> {
        let kept = Result {
            try RemotePhoneHostCertificates(account: account, genesis: genesis, device: deviceID).keep(certificate, host: host)
        }
        custody?.paired(host, account: account, genesis: genesis)
        return Task {
            guard let app = self.credentialApp, let custodian = try? self.credentials(), custodian.account == account,
                  custodian.genesis == genesis else { return }
            let credentials = RemotePhoneCredentialFollow(current: app.current)
            credentials.confirmed(at: confirmed)
            await credentials.attempt {
                try kept.get()
                let added = try self.localMembership().entries().lastIndex { try Self.adds(host, entry: $0) }
                guard let added else { throw RemoteRecoveryError.notCommitted }
                try await self.follow(credentials, from: added)
            }
            if credentials.missed { app.pairedWithout(host) }
        }
    }

    private static func adds(_ host: String, entry: String) throws -> Bool {
        let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
        return body?["action"] as? String == "add_host" && (body?["host"] as? [String: Any])?["host_id"] as? String == host
    }

    /// Gives the Station the certificate of each host this phone paired that it lacks: for the Credentials page,
    /// before it reads. The page says itself why the credentials can't be read.
    public func offerHostCertificates() async {
        guard let custodian = try? credentials(), let kept = try? RemotePhoneHostCertificates(account: custodian.account,
            genesis: custodian.genesis, device: deviceID).kept() else { return }
        try? await custodian.offer(kept)
    }

    public func localMembership() throws -> MembershipLog {
        let checkpoint = try saved()
        if case .forgetting = checkpoint { throw RemoteDeviceEnrollmentError.removed }
        if case .replacement(let replacement) = checkpoint {
            guard replacement.active else { throw RemoteRecoveryError.enrollmentPending }
            let log = try replacement.log(now: now())
            _ = try activeMemberRoles(in: log)
            return log
        }
        if case .home(let home) = checkpoint, home.kitSaved, let membership = home.membership {
            let operation = try homeBootstrap(home)
            guard operation.recoveryIsSaved else { throw RemoteRecoveryError.notCommitted }
            let log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
                storedJson: membership, now: now())
            _ = try activeMemberRoles(in: log)
            return log
        }
        guard let device = try enrolledDevice() else { throw RemoteRecoveryError.notCommitted }
        return try device.membership(now: now())
    }

    private func validate(_ invitation: RemoteDeviceEnrollmentInvitation, _ request: RemoteDeviceEnrollmentRequest) throws {
        let now = now()
        try invitation.validate(issuer: issuer, owner: owner, station: station, now: now)
        try request.validate(invitation: invitation, now: now)
        guard request.deviceID == identity.publicIdentity.deviceID,
              try request.authKey == identity.publicIdentity.authKey,
              try request.encryptionKey == identity.publicIdentity.encryptionKey else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
    }

    public func apply(_ invitation: RemoteDeviceEnrollmentInvitation, name: String,
        current: () -> Bool, confirm: () async -> Bool) async throws -> String {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try invitation.validate(issuer: issuer, owner: owner, station: station, now: now())
        if let existing = try saved() {
            guard case .pending(let previous, let request) = existing else {
                throw RemoteDeviceEnrollmentError.alreadyUsed
            }
            if now().wallMs < previous.expires {
                guard previous == invitation else { throw RemoteDeviceEnrollmentError.alreadyUsed }
                try validate(previous, request)
                return try request.safetyCode
            }
        }
        let request = try await identity.enrollmentRequest(invitation: invitation, station: station,
            deviceName: name, now: now, current: current, confirm: confirm) { signed in
            try self.save(.pending(invitation, signed))
        }
        return try request.safetyCode
    }

    /// Polling retries the exact saved request if its first submission was lost.
    public func refresh(current: () -> Bool) async throws -> RemoteEnrolledDevice? {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        try check()
        guard case .pending(let invitation, let request) = try saved() else { return try enrolledDevice() }
        try validate(invitation, request)
        var mailbox = try await transport.readEnrollment(invitation, now: now().wallMs)
        try check()
        if mailbox.request == nil {
            mailbox = try await transport.submitEnrollment(request, invitation: invitation, now: now().wallMs)
            try check()
        }
        guard mailbox.request == request else { throw RemoteDeviceEnrollmentTransportError.conflict }
        guard let response = mailbox.response else { return nil }
        let log = try await Self.membership(for: invitation, transport: transport, now: now, check: check)
        try check()
        return try RemoteEnrolledDevice(handoff: response, invitation: invitation, request: request, identity: identity,
            log: log, now: now()) { bytes in try self.save(.enrolled(bytes)) }
    }

    static func membership(for invitation: RemoteDeviceEnrollmentInvitation, transport: RemoteRecoveryTransport,
        now: () -> HostClock, check: () throws -> Void) async throws -> MembershipLog {
        let log = try await RemoteMembershipCheckpoint.fetch(accountID: invitation.account, genesisHash: invitation.genesis,
            from: transport, now: now, check: check)
        try invitation.checkManager(log: log, now: now())
        return log
    }
}

import AtemClient
import CryptoKit
import Foundation
import Security

/// The applicant retains its signed request across disconnects and commits the verified
/// device and account keys together before reporting enrollment.
@MainActor
public final class RemotePhoneEnrollment {
    public enum SetupState: String { case notEnrolled, pending, enrolled }
    public enum HomeApproval { case setup, backup }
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
    private let stationTransport: (String) throws -> RemoteRecoveryHTTP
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
    private var credentialApp: (current: @MainActor @Sendable () -> Bool, confirm: @MainActor @Sendable (String) async -> Bool)?
    private var credentialClient: (genesis: String, custodian: RemoteCredentialCustodian)?
    private var lastCustodyScope: RemotePhoneCustody.Scope?
    /// Shared by the agent and unlock channels' signers, so the owner's confirmation for either lets a key need
    /// be answered quietly.
    private let channelConfirmation = RemoteRoutineConfirmation()

    public convenience init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP, existingOnly: Bool = false,
        stationTransport: ((String) throws -> RemoteRecoveryHTTP)? = nil, custodyPortal: PortalIntegrationHTTP? = nil) throws {
        guard PortalIntegrationRecord.validOrigin(issuer), PortalIntegrationRecord.validOrigin(station),
              RemoteRecoveryKit.validID(owner), transport.controlStationOrigin == station,
              custodyPortal.map({ $0.ownerAccount == owner && $0.configuration.issuer == issuer }) != false else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let store = try Self.store(issuer: issuer, owner: owner, station: station)
        let identity = try existingOnly ? RemoteAppleDeviceIdentity.loadExisting(issuer: issuer, accountID: owner)
            : RemoteAppleDeviceIdentity(issuer: issuer, accountID: owner)
        self.init(issuer: issuer, owner: owner, station: station, transport: transport, identity: identity,
            read: store.read, write: store.write, now: RemoteSystemClock.now,
            stationTransport: stationTransport, custodyPortal: custodyPortal)
    }

    init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP,
        identity: RemoteAppleDeviceIdentity, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        now: @escaping () -> HostClock, stationTransport: ((String) throws -> RemoteRecoveryHTTP)? = nil,
        custodyPortal: PortalIntegrationHTTP? = nil) {
        self.issuer = issuer
        self.owner = owner
        self.station = station
        self.transport = transport
        self.stationTransport = { origin in
            if origin == station { return transport }
            guard let stationTransport else { throw AccountLoginError.signInRequired }
            let other = try stationTransport(origin)
            guard other.controlStationOrigin == origin else { throw AccountLoginError.invalidTarget }
            return other
        }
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

    /// Every key of `log`'s newest `k_backup` this phone holds: its ring, its setup's first key, a handoff or its Kit.
    private func heldKeys(in log: MembershipLog) -> [AccountKey] {
        let listed = Set(keyListedKids(log: log))
        var found = ringKeys(genesis: log.genesisHash())
        if case .home(let home)? = try? saved(), let first = home.offBackup { found.append(first.accountKey) }
        if let handed = try? promotedAuthority(in: log) { found += RemoteManagerAuthority.accountKeys(handed.keys) }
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
    /// set up the account keeps none, so it opens the one the Station holds for it now, as the Mac does.
    func credentialKeysHanded(in log: MembershipLog) async throws -> [RemoteCredentialKeySet] {
        guard try !promotedCheckpoint() else { return try handedCredentialKeys(in: log) }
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
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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
        // checking the offer again, also after a restart, sends the keys; so does Review Manager Requests.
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
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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
                let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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

    private func managerHandoffStore(for log: MembershipLog) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, station, log.genesisHash(), deviceID].map { Data($0.utf8) })
        return try RemoteRecoveryStore(journalScope: scope, relatedOperation: "manager-handoffs-v1")
    }

    private func handOffMissing(to targets: [String]?, current: () -> Bool) async throws -> [String] {
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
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
            let reply = try await transport.append(genesisHash: operation.genesisHash, request: request)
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
        try await RemotePhoneAccountBackup.prepare(saved: updated.offBackup, log: log, kit: kit,
            identity: identity, transport: transport, now: now, check: check, confirm: { await confirm(.backup) }) { backup in
                updated.offBackup = backup
                try self.save(.home(updated))
            }
        let currentLog = try await refreshHome(updated, check: check)
        try requireHomeManager(in: currentLog)
        guard let first = updated.offBackup, first.matches(currentLog) else { throw RemoteRecoveryError.requiresReview }
        // The first key goes straight to `on`, stored at the Station.
        try markCommitted(first.accountKey.kid, genesis: currentLog.genesisHash())
        custody?.keys.committed(kid: first.accountKey.kid)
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

    func currentMembership(current: () -> Bool, waitForPreviousRefresh: Bool = false) async throws -> MembershipLog {
        // A newly paired host can reconnect and refresh its list as the owner opens Agents.
        if waitForPreviousRefresh { try await waitForMembershipRefresh(current: current) }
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
        projects: [String]?, markTasks: Bool, change: RemoteIntegrationChange = .approve, sdkPublicKey: String? = nil,
        enrollmentStation: String? = nil, on api: StationIntegrationHTTP, current: () -> Bool) async throws
        -> (PortalIntegrationRecord, RemoteServiceApproval) {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        guard let portal = custodyPortal else { throw AccountLoginError.signInRequired }
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis, log.head().hash == head, (change == .enrollSDK) == (sdkPublicKey != nil),
              [sessions, projects].compactMap({ $0 }).allSatisfy({ (1...64).contains($0.count) && Set($0).count == $0.count })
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
                ownerAccount: owner, hosts: hosts, sessions: sessions, projects: projects, log: log, managerID: deviceID, now: stamp)
        case .approve:
            guard record.canReviewAccess, (1...64).contains(hosts.count), hosts.allSatisfy({ log.host(hostId: $0) != nil })
            else { throw AccountLoginError.changed }
            let draft = try await api.prepare(record: record, ownerAccount: owner, issuer: issuer, log: log, managerID: deviceID,
                hosts: hosts, sessions: sessions, projects: projects, signedAt: stamp.wallMs, markTasks: markTasks)
            approval = try RemoteServiceApproval(stationDraft: draft, record: record, issuer: issuer, owner: owner,
                log: log, manager: deviceID, hosts: hosts, sessions: sessions, projects: projects, markTasks: markTasks,
                signedAt: stamp.wallMs, now: now())
        case .renew:
            guard hosts.isEmpty, sessions == nil, projects == nil, !markTasks else { throw AccountLoginError.changed }
            let draft = try await api.prepareRenewal(record: record, ownerAccount: owner, issuer: issuer, log: log,
                managerID: deviceID, signedAt: stamp.wallMs)
            approval = try RemoteServiceApproval(operationID: UUID().uuidString, integrationID: id, issuer: issuer,
                ownerAccount: owner, stationOrigin: station, bodyJSON: draft.bodyJSON, log: log, managerID: deviceID,
                now: now(), renewing: record)
            guard approval.fingerprint == draft.fingerprint else { throw AccountLoginError.changed }
        case .restrictSessions:
            guard hosts.isEmpty, projects == nil, !markTasks, let sessions,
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
        reviewParticipants: @escaping ([String]) async -> Bool, confirm: @escaping (String) async -> Bool) async throws {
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
        var retained: [String: RemoteRelayClient] = [:]
        defer { for link in retained.values { link.disconnect() } }
        try await publishDecision(.service(grant), genesis: genesis, head: review.predecessor, current: current,
            collect: { [self] request, pinned in
                guard enrollmentStation == station else { throw StationIntegrationError.hostWorkNotEnabled }
                return try await withHostVerifierLinks(current: current, confirm: confirmConnections, keep: { retained = $0 }) { latest, links in
                    guard latest.head() == pinned.head() else { throw RemoteVerifierGateError.staleMembership }
                    return try await hostGrantEvidence(request, log: latest, links: links, service: approval,
                        reviewParticipants: reviewParticipants, current: current)
                }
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

    /// The result describes this inspection. Every member channel is closed before it returns.
    public func inspectHostVerifiers(current: @escaping () -> Bool, confirm: @escaping () async -> Bool) async throws
        -> [RemotePhoneHostVerifier] {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        return try await withHostVerifierLinks(current: current, confirm: confirm) { log, links in
            try Self.hosts(in: log).map(\.atem_device_id).sorted().map { id in
                RemotePhoneHostVerifier(host: id, inventory: links[id]?.hostVerifierInventory(member: self.deviceID, log: log))
            }
        }
    }

    private func withHostVerifierLinks<T>(current: @escaping () -> Bool, confirm: @escaping () async -> Bool,
        targets: Set<String>? = nil, reviewedHead: String? = nil,
        keep: (([String: RemoteRelayClient]) -> Void)? = nil,
        use: (MembershipLog, [String: RemoteRelayClient]) async throws -> T) async throws -> T {
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        if let reviewedHead, log.head().hash != reviewedHead { throw RemoteVerifierGateError.staleMembership }
        let hosts = try Self.hosts(in: log).map(\.atem_device_id).filter { targets?.contains($0) ?? true }.sorted()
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
        let member = deviceID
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
                    log: log) { request in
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

    public func hostSenders(current: () -> Bool) async throws -> (rows: [RemoteHostSenderAccess], genesis: String, head: String, pending: RemotePendingHostChange?) {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let genesis = log.genesisHash()
        return try (RemoteHostSenderAccess.rows(in: log), genesis, log.head().hash, decisionPublisher(genesis: genesis).pendingHostChange(in: log))
    }

    public func resumeHostChange(genesis: String, entryHash: String, current: () -> Bool) async throws -> Bool {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        return try await decisionPublisher(genesis: genesis).resumeHostChange(entryHash: entryHash, verified: {
            try await decisionMembership(genesis: genesis, current: current)
        }, check: {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        })
    }

    public func checkHostMessaging(host: String, genesis: String, head: String, current: @escaping () -> Bool,
        confirm: @escaping () async -> Bool) async throws -> String {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        return try await withHostVerifierLinks(current: current, confirm: confirm, targets: [host], reviewedHead: head) { log, links in
            guard log.genesisHash() == genesis, let link = links[host],
                  link.hasAuthenticatedWelcome(member: deviceID, log: log) else { throw RemoteChannelError.staleLink }
            let setting = try await link.messagingSetting()
            let latest = try await refreshMembership(current: current)
            try requireHomeManager(in: latest)
            guard current(), latest.genesisHash() == genesis, latest.head() == log.head(),
                  link.hasAuthenticatedWelcome(member: deviceID, log: latest) else { throw RemoteChannelError.staleLink }
            return setting
        }
    }

    private struct HostKeyRequest: Codable {
        let generation: UInt64
        let previous: String
        let request: UUID
    }

    private func rotationRequest(host: String, genesis: String, generation: UInt64, previous: String) throws -> String {
        let fields = [issuer, owner, station, deviceID, genesis, host]
        let scope = hashFields(fields: fields.map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "phone-host-key-rotation")
        if let data = try store.read() {
            let saved = try PropertyListDecoder().decode(HostKeyRequest.self, from: data)
            if saved.previous == previous && saved.generation == generation { return saved.request.uuidString.lowercased() }
        }
        let next = HostKeyRequest(generation: generation, previous: previous, request: UUID())
        try store.write(PropertyListEncoder().encode(next))
        return next.request.uuidString.lowercased()
    }

    public func confirmHostMessagingKey(host: String, genesis: String, head: String, current: @escaping () -> Bool,
        confirmConnections: @escaping () async -> Bool, confirmKey: @escaping (String) async -> Bool) async throws {
        try await changeHostMessagingKey(host: host, genesis: genesis, head: head, replacing: nil, retirePrevious: false,
            current: current, confirmConnections: confirmConnections) { kid, _ in await confirmKey(kid) }
    }

    public func changeHostMessagingKey(host: String, genesis: String, head: String, replacing previous: String?,
        retirePrevious: Bool, current: @escaping () -> Bool,
        confirmConnections: @escaping () async -> Bool, confirmKey: @escaping (String, String) async -> Bool) async throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        guard log.genesisHash() == genesis else { throw RemoteRecoveryError.requiresReview }
        if previous == nil, !retirePrevious, let saved = try decisionPublisher(genesis: genesis).savedHostKey(host: host, head: head, in: log) {
            try await publishDecision(.hostKey(saved), genesis: genesis, head: head, current: current) { _ in false }
            return
        }
        let installed = log.hostEncKey(hostId: host)?.current
        guard log.head().hash == head, let memberHost = log.host(hostId: host), installed?.encKid == previous,
              installed == nil || installed?.hostTrustGen == memberHost.hostTrustGen, previous != nil || !retirePrevious,
              try !decisionPublisher(genesis: genesis).hasOutstanding(in: log),
              try await transport.offersHostMessagingEnrollment() else { throw RemoteRecoveryError.requiresReview }
        try requireNoOpenOffer(log)
        try await withHostVerifierLinks(current: current, confirm: confirmConnections) { latest, links in
            guard latest.head() == log.head(), latest.genesisHash() == genesis, let target = links[host],
                  target.hostVerifierInventory(member: deviceID, log: latest) != nil else { throw RemoteChannelError.staleLink }
            let rotationID = try previous.map { try rotationRequest(host: host, genesis: genesis, generation: memberHost.hostTrustGen, previous: $0) }
            let key = try await target.messagingKey(rotationID: rotationID)
            guard key.hostID == host else { throw RemoteRecoveryError.requiresReview }
            let kid = try encKid(encKey: key.publicKey)
            try await publishDecision(.hostKey(key, replacing: previous, retirePrevious: retirePrevious), genesis: genesis, head: head, current: current, collect: { [self] request, pinned in
                let evidence = try await hostGrantEvidence(request, log: pinned, links: links, current: current)
                return RemoteHostMembershipEvidence(check: evidence.check, refresh: { verified in
                    guard try await target.messagingKey(rotationID: rotationID) == key else { throw RemoteRecoveryError.requiresReview }
                    return try await evidence.refresh(verified)
                })
            }, confirm: { reviewed in
                guard let previous else { return await confirmKey(kid, "Confirm messaging key " + kid + " for " + host + "?") }
                let stamp = self.now().wallMs
                let action = try key.action(in: reviewed, replacing: previous, retirePrevious: retirePrevious, signedAt: stamp)
                let change = try reviewed.changeAdvisories(actionJson: action, nowMs: stamp)
                guard change.refusal == nil else { throw RemoteRecoveryError.requiresReview }
                var message = "Rotate the messaging key for " + host + " from " + previous + " to " + kid + "?"
                message += retirePrevious ? " Atem will immediately refuse messages and replies sealed to " + previous + "."
                    : " Atem can accept messages for " + previous + " for up to 24 hours."
                for case .previousKeyWindow(_, let older, _, _) in change.advisories {
                    message += " Rotating now also ends the remaining delivery window for " + older + "."
                }
                return await confirmKey(kid, message)
            })
        }
    }

    public func changeHostSending(_ host: String, operation: RemoteHostSenderReview.Operation, genesis: String,
        head: String, current: @escaping () -> Bool, confirmConnections: @escaping () async -> Bool,
        confirmChange: @escaping () async -> Bool) async throws {
        try await changeMessaging(.hostSending(host, operation), genesis: genesis, head: head, current: current,
            confirmConnections: confirmConnections, confirmChange: { _ in await confirmChange() })
    }

    public func messagingProjects(current: () -> Bool) async throws -> (station: String, genesis: String, head: String,
        hosts: [String], projects: [ProjectInfo], pending: (change: RemoteMessagingProjectChange, head: String)?) {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let hosts = try Self.hosts(in: log).map(\.atem_device_id).filter { RemoteMessagingProjectChange.eligible($0, in: log) }.sorted()
        let pending = try decisionPublisher(genesis: log.genesisHash()).pendingProject(in: log)
        return (station, log.genesisHash(), log.head().hash, hosts, log.projects().sorted { $0.name < $1.name }, pending)
    }

    public func changeMessagingProject(_ change: RemoteMessagingProjectChange, genesis: String, head: String,
        current: @escaping () -> Bool, confirmConnections: @escaping () async -> Bool,
        confirmChange: @escaping (String) async -> Bool) async throws {
        try await changeMessaging(.project(change), genesis: genesis, head: head, current: current,
            confirmConnections: confirmConnections, confirmChange: { log in
                let old = log.projects().first { $0.name == change.name }
                let hosts = change.kind == .remove ? old?.members ?? [] : change.hosts
                let ops = change.kind == .remove ? old?.ops ?? [] : change.operations
                let verb = change.kind.rawValue.capitalized
                return await confirmChange("\(verb) \(change.name) on \(self.station)? Hosts: \(hosts.joined(separator: ", ")). Permissions: \(ops.joined(separator: ", ")).")
            })
    }

    private func changeMessaging(_ decision: RemotePhoneMemberDecision, genesis: String,
        head: String, current: @escaping () -> Bool, confirmConnections: @escaping () async -> Bool,
        confirmChange: @escaping (MembershipLog) async -> Bool) async throws {
        // A lost append is replayed from its signed journal; opening host links is only needed to sign a new entry.
        var retained: [String: RemoteRelayClient] = [:]
        defer { for link in retained.values { link.disconnect() } }
        try await publishDecision(decision, genesis: genesis, head: head, current: current,
            collect: { [self] request, log in
                guard try await transport.offersHostMessagingEnrollment() else { throw RemoteVerifierGateError.unconfirmedVerifiers }
                return try await withHostVerifierLinks(current: current, confirm: confirmConnections, keep: { retained = $0 }) { latest, links in
                    guard latest.head() == log.head() else { throw RemoteVerifierGateError.staleMembership }
                    let evidence = try await hostGrantEvidence(request, log: latest, links: links, current: current)
                    guard case .project(let project) = decision, project.kind == .create else { return evidence }
                    @MainActor func checkSelected(_ list: MembershipLog) async throws {
                        for id in project.hosts {
                            guard current(), let link = links[id], link.hostVerifierInventory(member: self.deviceID, log: list) != nil
                            else { throw RemoteVerifierGateError.unconfirmedHosts([id]) }
                            try await link.requireMessagingEnabled()
                        }
                    }
                    try await checkSelected(latest)
                    return RemoteHostMembershipEvidence(check: evidence.check, refresh: { verified in
                        let authorize = try await evidence.refresh(verified)
                        try await checkSelected(verified)
                        return authorize
                    })
                }
            }, confirm: confirmChange)
    }

    private func hostGrantEvidence(_ request: SignRequest, log: MembershipLog, links: [String: RemoteRelayClient],
        service: RemoteServiceApproval? = nil, reviewParticipants: (([String]) async -> Bool)? = nil,
        current: @escaping () -> Bool) async throws -> RemoteHostMembershipEvidence {
        guard let body = request.bodyJson, let required = try membershipRequiredVersion(bodyJson: body) else {
            throw RemoteVerifierGateError.unsupportedEntry
        }
        let retained = try verifierOrigins(log)
        try retained.retain(station)
        let origins = try retained.including(station)
        func membership() throws -> MembershipLog {
            try Task.checkCancellation()
            let latest = try localMembership()
            try requireHomeManager(in: latest)
            guard current(), latest.accountId() == log.accountId(), latest.genesisHash() == log.genesisHash(),
                  latest.head() == log.head(), try retained.including(station) == origins
            else { throw RemoteVerifierGateError.staleMembership }
            return latest
        }

        let sources = try origins.map { origin in
            let servers = try stationServerStore(genesis: log.genesisHash(), origin: origin)
            let processes = try processRosterStore(log, origin: origin)
            guard let roster = try acceptedServers(servers) else { throw RemoteVerifierGateError.invalidRoster }
            let members = try processRosters(processes)
            return try RemotePhoneVerifierStation(origin: origin, selected: origin == station,
                transport: stationTransport(origin), roster: roster, members: members, manager: deviceID, log: log,
                current: current, wall: { self.now().wallMs }, membership: membership, checkRoster: { [self] in
                    guard try acceptedServers(servers) == roster, try processRosters(processes) == members
                    else { throw RemoteVerifierGateError.invalidRoster }
                })
        }
        let rosters = Dictionary(uniqueKeysWithValues: sources.map { ($0.roster.origin, $0.roster) })
        let carriers = Dictionary(uniqueKeysWithValues: sources.map { ($0.roster.origin, $0.transport) })
        let processMembers = Set(sources.flatMap { $0.slots.map(\.memberID) })
        let hosts = try Self.hosts(in: log).map(\.atem_device_id)
        let review = try service.map(RemoteServiceReview.init)
        let services = log.members().filter { $0.kind == "service" && $0.status == .active && $0.deviceId != review?.serviceID }.map(\.deviceId).sorted()
        var enrollmentPages: [RemoteManagedServiceVerifierEvidence] = []
        if let service, let review {
            guard let carrier = sources.first(where: { $0.roster.origin == service.stationOrigin }),
                  let reviewParticipants else { throw RemoteVerifierGateError.invalidRoster }
            guard Set(review.hosts).isSubset(of: Set(hosts)) else { throw StationIntegrationError.hostUpgradeRequired }
            let enrolling = service.change == .approve
            for start in stride(from: 0, to: max(services.count, 1), by: 63) {
                let page = (services[start..<min(start + 63, services.count)] + [review.serviceID]).sorted()
                let gate = try RemoteVerifierSigningGate(log: log, station: carrier.roster, prospectiveServiceID: enrolling ? review.serviceID : nil,
                    wall: { self.now().wallMs })
                enrollmentPages.append(try RemoteManagedServiceVerifierEvidence(gate: gate, roster: carrier.roster, log: log,
                    memberIDs: page, prospectiveRequest: enrolling ? request : nil,
                    renewalRequest: service.change == .renew ? request : nil,
                    sessionRestriction: service.restrictedSessions.map { (request, $0) }))
            }
            var rows = sources.map { $0.roster.origin + " (revision " + String($0.roster.generation) + "): " + $0.roster.replicas.joined(separator: ", ") }
            rows += ["Atem hosts: " + hosts.sorted().joined(separator: ", "), "Service keys: " + (services + [review.serviceID]).joined(separator: ", ")]
            rows += sources.flatMap { source in source.slots.map { source.roster.origin + " / " + $0.memberID + " / " + $0.slot + " / " + $0.process } }
            guard await reviewParticipants(rows) else { throw RemoteRecoveryError.confirmationRequired }
        }
        var issued = false
        var generations: [String: [UInt64]] = [:]
        return try await RemoteHostMembershipEvidence.collect(request: request, manager: deviceID, log: log, enrollment: service, current: current,
            hosts: { latest in
                _ = try membership()
                let missing = hosts.filter { host in
                    let features = review.flatMap { $0.hosts.contains(host) ? $0.requiredHostFeatures : nil } ?? []
                    guard let inventory = links[host]?.hostVerifierInventory(member: self.deviceID, log: latest,
                        requiredControlFeatures: features) else { return true }
                    return inventory.version < required.minimumVersion || !inventory.actions.contains(required.action)
                }
                guard missing.isEmpty else { throw RemoteVerifierGateError.unconfirmedHosts(missing) }
            }, members: { [self] latest in
                if !issued {
                    for source in sources {
                        try await source.poller?.pollSlots(source.slots, issue: true)
                        if source.answersLocally {
                            let local = try RemotePhoneVerifierCheck(log: latest, origin: source.roster.origin, identity: identity.publicIdentity)
                            _ = try await answerLocalVerifierCheck(local, log: latest, using: source.transport, current: current)
                        }
                    }
                    let waitsForAnotherProcess = sources.contains { source in
                        source.slots.contains { $0.memberID != deviceID || $0.slot != RemotePhoneVerifierCheck.slot || !source.answersLocally }
                    }
                    if waitsForAnotherProcess { try await Task.sleep(for: .seconds(5)) }
                    issued = true
                }
                for source in sources { try await source.poller?.pollSlots(source.slots, issue: false) }
                return { verified in
                    for source in sources {
                        try source.check()
                        try source.process?.requireSupport(required, log: verified, wallMs: self.now().wallMs)
                    }
                }
            }, stations: { [self] _ in
                if service == nil, try await !transport.offersHostMessagingEnrollment() { throw RemoteVerifierGateError.unconfirmedVerifiers }
                for source in sources {
                    generations[source.roster.origin] = try await source.replicas.refreshApproval(using: source.transport, requirement: required) {
                        _ = try membership()
                        try source.check()
                    }
                }
                return { latest in
                    for source in sources { try source.replicas.requireApproval(log: latest) }
                }
            }, services: { [self] latest, validate in
                if let service, let review {
                    guard let carrier = carriers[service.stationOrigin] else { throw RemoteVerifierGateError.invalidRoster }
                    let custody = custodyPortal.flatMap { $0.confirmsBuiltInOrigin(for: service) ? (approval: service, portal: $0) : nil }
                    for page in enrollmentPages {
                        let live = try await page.refreshEnrollment(using: carrier, custody: custody, current: validate)
                        guard live == generations[service.stationOrigin] else { throw RemoteVerifierGateError.staleConnection }
                    }
                    return ([service.stationOrigin: Set(services + [review.serviceID])], enrollmentPages)
                }
                return try await RemoteHostMembershipEvidence.serviceCustody(request: request, log: latest, rosters: rosters,
                    processMembers: processMembers, generations: generations, portal: custodyPortal,
                    transport: { origin in
                        guard let carrier = carriers[origin] else { throw RemoteVerifierGateError.invalidRoster }
                        return carrier
                    }, wall: { self.now().wallMs }, now: RemoteVerifierSigningGate.evidenceTimeMilliseconds, validate: validate)
            })
    }

    private func binding(log: MembershipLog) throws -> RemotePhoneStationOwnership {
        let fields = [issuer, owner, station, log.accountId(), log.genesisHash(), deviceID]
        let store = try RemoteRecoveryStore(accountID: hashFields(fields: fields.map { Data($0.utf8) }), operation: "phone-station-binding")
        return try RemotePhoneStationOwnership(origin: station, identity: identity, client: RemoteStationBindingApproval(origin: station),
            read: store.read, write: store.write, now: now)
    }

    public func stationOwnership(current: () -> Bool) async throws -> RemotePhoneOwnershipView? {
        let log = try await currentMembership(current: current)
        guard (try? requireHomeManager(in: log)) != nil else { return nil }
        return try binding(log: log).status(log: log, subject: owner)
    }

    private func verifierOrigins(_ log: MembershipLog) throws -> RemotePhoneVerifierOrigins {
        let scope = hashFields(fields: [issuer, owner, log.genesisHash(), deviceID].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "phone-verifier-origins")
        return RemotePhoneVerifierOrigins(read: store.read, write: store.write)
    }

    public func otherVerifierStations(in log: MembershipLog) throws -> [String] {
        try requireHomeManager(in: log)
        return try verifierOrigins(log).including(station).filter { $0 != station }
    }

    public func checkVerifierStation(_ origin: String, review: RemotePhoneStationServers, current: () -> Bool) async throws {
        let log = try await currentMembership(current: current)
        guard current(), review.candidate.origin == station, try otherVerifierStations(in: log).contains(origin)
        else { throw RemoteRecoveryError.requiresReview }
        try review.check(log: log, member: deviceID, previous: acceptedServers(stationServerStore(genesis: log.genesisHash())),
            now: RemoteVerifierSigningGate.evidenceTimeMilliseconds())
    }

    private func processRosterStore(_ log: MembershipLog, origin: String? = nil) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, origin ?? station, log.genesisHash(), deviceID, "member-processes"].map { Data($0.utf8) })
        return try RemoteRecoveryStore(accountID: scope, operation: "phone-member-processes")
    }

    private func processRosters(_ store: RemoteRecoveryStore) throws -> [String: RemoteMemberProcessRoster] {
        guard let bytes = try store.read() else { return [:] }
        let rows = try JSONDecoder().decode([String: RemoteMemberProcessRoster].self, from: bytes)
        guard !rows.isEmpty, rows.allSatisfy({ $0.key == $0.value.member }) else { throw RemoteRecoveryError.invalidCheckpoint }
        return rows
    }

    public func processMembers(current: () -> Bool) async throws -> [(member: String, status: String)] {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let rosters = try processRosters(processRosterStore(log))
        return try log.members().filter { $0.status == .active }.map { member in
            let status: String
            if member.kind == "service", (member.expiresAt ?? 0) <= now().wallMs { status = "expired" }
            else if let row = rosters[member.deviceId] {
                try row.requireAncestor(in: log, member: member.deviceId, station: station)
                if row.sequence != log.head().seq { status = "listChanged" }
                else if member.deviceId == deviceID,
                        !row.lines.contains(RemotePhoneVerifierCheck.slot + " " + verifierReportProcess()) { status = "processChanged" }
                else { status = "reviewed" }
            } else { status = "needsReview" }
            return (member.deviceId, status)
        }.sorted { $0.0 < $1.0 }
    }

    /// Check each owner-reviewed process with the same signed report reader and protected history used on Mac.
    public func checkMemberProcesses(_ member: String, current: @escaping () -> Bool) async throws
        -> [(slot: String, process: String, answered: Bool)] {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        let log = try await refreshMembership(current: current)
        try requireHomeManager(in: log)
        let rows = try processRosterStore(log)
        let servers = try stationServerStore(genesis: log.genesisHash())
        guard let row = try processRosters(rows)[member], let roster = try acceptedServers(servers),
              roster.origin == station, row.sequence == log.head().seq else { throw RemoteRecoveryError.requiresReview }
        try row.requireAncestor(in: log, member: member, station: station)
        try RemotePhoneProcessReview.requireTarget(member, in: log, wall: now().wallMs)
        let slots = try row.slots()
        func check(_ latest: MembershipLog) throws {
            try Task.checkCancellation()
            try requireHomeManager(in: latest)
            guard current(), latest.accountId() == log.accountId(), latest.genesisHash() == log.genesisHash(),
                  latest.head() == log.head(), try processRosters(rows)[member] == row,
                  try acceptedServers(servers) == roster else { throw RemoteVerifierGateError.staleMembership }
        }
        let gate = try RemoteVerifierSigningGate(log: log, station: roster)
        let journal = try RemoteMemberVerifierJournal(log: log, origin: station)
        let evidence = try RemoteMemberVerifierEvidence(gate: gate, log: log, origin: station, slots: slots,
            journal: journal, current: current)
        let poller = RemoteMemberVerifierPoller(evidence: evidence, transport: transport, membership: { [self] in
            let latest = try localMembership()
            try check(latest)
            return latest
        }, wall: { self.now().wallMs })
        defer { poller.retire() }
        let local = member == deviceID && row.localReporterSlot == RemotePhoneVerifierCheck.slot
            ? try RemotePhoneVerifierCheck(log: log, origin: station, identity: identity.publicIdentity) : nil
        var results: [(String, String, Bool)] = []
        for start in stride(from: 0, to: slots.count, by: 8) {
            let batch = Array(slots[start..<min(start + 8, slots.count)])
            try await poller.pollSlots(batch, issue: true)
            if let local, batch.contains(where: { $0.slot == RemotePhoneVerifierCheck.slot }) {
                _ = try await answerLocalVerifierCheck(local, log: log, current: current)
            }
            try await Task.sleep(for: .seconds(5))
            let answered = try await poller.pollSlots(batch, issue: false)
            results.append(contentsOf: batch.map { ($0.slot, $0.process, answered.contains($0)) })
        }
        try check(try await refreshMembership(current: current))
        return results
    }

    public func reviewMemberProcesses(_ member: String, current: () -> Bool) async throws -> RemotePhoneProcessReview {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let rosters = try processRosters(processRosterStore(log))
        try RemotePhoneProcessReview.requireTarget(member, in: log, wall: now().wallMs)
        let journal = try RemoteMemberVerifierJournal(log: log, origin: station, creating: rosters.isEmpty)
        let incidents = try journal.reviewIncidents(member: member, log: log, origin: station)
        return try RemotePhoneProcessReview(member: member, manager: deviceID, station: station, log: log,
            previous: rosters[member], incidents: incidents, wall: now().wallMs)
    }

    public func acceptMemberProcesses(_ review: RemotePhoneProcessReview, lines: [String], current: () -> Bool,
        confirm: () async -> Bool) async throws {
        guard !busy, current(), review.station == station, review.manager == deviceID else { throw RemoteRecoveryError.requiresReview }
        busy = true
        defer { busy = false }
        let candidate = try review.candidate(lines: lines)
        let initial = try await refreshMembership(current: current)
        try review.requireCurrent(initial, wall: now().wallMs)
        try requireHomeManager(in: initial)
        let store = try processRosterStore(initial)
        var rosters = try processRosters(store)
        let journal = try RemoteMemberVerifierJournal(log: initial, origin: station)
        func check(_ log: MembershipLog) throws {
            try Task.checkCancellation()
            try requireHomeManager(in: log)
            try review.requireCurrent(log, wall: now().wallMs)
            guard current(),
                  try processRosters(store)[review.member] == review.previous,
                  try journal.reviewIncidents(member: review.member, log: log, origin: station) == review.incidents
            else { throw RemoteRecoveryError.requiresReview }
        }
        try check(initial)
        rosters[review.member] = candidate
        guard rosters.values.reduce(0, { $0 + $1.lines.count }) <= 4096,
              rosters.values.reduce(0, { $0 + ($1.earlier?.count ?? 0) }) <= 4096 else { throw RemoteVerifierGateError.invalidRoster }
        let start = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let confirmed = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        try check(try await refreshMembership(current: current))
        let end = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        guard start <= confirmed, confirmed <= end, end - start < 300_000, end - confirmed < 30_000
        else { throw RemoteRecoveryError.requiresReview }
        try verifierOrigins(initial).retain(station)
        try store.write(JSONEncoder().encode(rosters))
    }

    private func stationServerStore(genesis: String, origin: String? = nil) throws -> RemoteRecoveryStore {
        let scope = hashFields(fields: [issuer, owner, origin ?? station, genesis, deviceID, "station-servers"].map { Data($0.utf8) })
        return try RemoteRecoveryStore(accountID: scope, operation: "phone-station-servers")
    }

    private func acceptedServers(_ store: RemoteRecoveryStore) throws -> RemoteStationVerifierRoster? {
        try store.read().map { try JSONDecoder().decode(RemoteStationVerifierRoster.self, from: $0) }
    }

    public func reviewStationServers(current: () -> Bool) async throws -> RemotePhoneStationServers {
        let log = try await currentMembership(current: current)
        try requireHomeManager(in: log)
        let snapshot = try await transport.stationVerifiers(genesisHash: log.genesisHash())
        guard current(), try localMembership().head() == log.head() else { throw AccountLoginError.changed }
        return try RemotePhoneStationServers(snapshot: snapshot, log: log, member: deviceID, origin: station,
            previous: acceptedServers(stationServerStore(genesis: log.genesisHash())),
            now: RemoteVerifierSigningGate.evidenceTimeMilliseconds())
    }

    public func acceptStationServers(_ review: RemotePhoneStationServers, current: () -> Bool,
        confirm: () async -> Bool) async throws {
        guard !busy, current(), review.candidate.origin == station else { throw RemoteRecoveryError.requiresReview }
        busy = true
        defer { busy = false }
        let store = try stationServerStore(genesis: review.genesis)
        func check(_ log: MembershipLog) throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
            try requireHomeManager(in: log)
            try review.check(log: log, member: deviceID, previous: acceptedServers(store),
                now: RemoteVerifierSigningGate.evidenceTimeMilliseconds())
        }
        try check(try await refreshMembership(current: current))
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let confirmedAt = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        let log = try await refreshMembership(current: current)
        try check(log)
        let snapshot = try await transport.stationVerifiers(genesisHash: review.genesis)
        try check(localMembership())
        let end = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        guard end >= confirmedAt, end - confirmedAt < 30_000, snapshot.roster == review.candidate,
              snapshot.head == review.head, snapshot.accountID == review.account, snapshot.genesisHash == review.genesis
        else { throw RemoteRecoveryError.requiresReview }
        try verifierOrigins(log).retain(station)
        try store.write(JSONEncoder().encode(review.candidate))
    }

    func changeStationOwnership(action: String, revision: String, reference: String?, session: AccountLoginSession,
        current: () -> Bool, confirm: (String) async -> Bool) async throws -> RemotePhoneOwnershipView {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        let pinned = try localMembership()
        try requireHomeManager(in: pinned)
        guard session.subject == owner, session.configuration.issuer == issuer, session.configuration.resource == station
        else { throw AccountLoginError.changed }
        func verified() async throws -> MembershipLog {
            let log = try await refreshMembership(current: current)
            try requireHomeManager(in: log)
            guard current(), log.genesisHash() == pinned.genesisHash() else { throw AccountLoginError.changed }
            return log
        }
        return try await binding(log: pinned).change(action: action, revision: revision, reference: reference, session: session,
            verified: verified, current: current, confirm: confirm)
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
            read: store.read, write: store.write, readServiceReceipt: receipt.read, writeServiceReceipt: receipt.write, archiveSupersededHostEntry: { bytes in
                let archive = try RemoteRecoveryStore(journalScope: scope, relatedOperation: "phone-superseded-host-decisions")
                var entries = try archive.read().map { try PropertyListDecoder().decode([Data].self, from: $0) } ?? []
                if entries.contains(bytes) { return }
                guard entries.count < 16 else { throw RemoteRecoveryError.requiresReview }
                entries.append(bytes)
                try archive.write(PropertyListEncoder().encode(entries))
            })
    }

    public func decideRecovery(genesis: String, head: String, target: String, allow: Bool,
        current: () -> Bool, confirm: (RemotePhoneRecoveryRequest) async -> Bool) async throws {
        try await publishDecision(.recovery(target: target, allow: allow), genesis: genesis, head: head, current: current) { log in
            guard let row = try RemotePhoneRecoveryRequest.pending(in: log, now: self.now()).first(where: { $0.target == target }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return await confirm(row)
        }
    }

    public func beginVerifierCheck(current: () -> Bool) async throws -> RemotePhoneVerifierCheck {
        let log = try await currentMembership(current: current)
        guard current() else { throw AccountLoginError.changed }
        return try RemotePhoneVerifierCheck(log: log, origin: station, identity: identity.publicIdentity)
    }

    public func answerVerifierCheck(_ run: RemotePhoneVerifierCheck, current: () -> Bool) async throws -> Int {
        let log = try await currentMembership(current: current)
        return try await answerLocalVerifierCheck(run, log: log, current: current)
    }

    private func answerLocalVerifierCheck(_ run: RemotePhoneVerifierCheck, log: MembershipLog, using route: RemoteRecoveryHTTP? = nil,
        current: () -> Bool) async throws -> Int {
        let carrier = route ?? transport
        func check() throws {
            try Task.checkCancellation()
            guard current(), run.member == deviceID, run.origin == carrier.controlStationOrigin else { throw AccountLoginError.changed }
            let local = try localMembership()
            try run.anchor.require(local)
            guard local.head() == run.head else { throw RemoteVerifierGateError.staleMembership }
        }
        return try await run.answer(log: log, transport: carrier, now: { self.now().wallMs },
            current: check, sign: { challenge, wall in
                try self.identity.verifierReport(log: log, anchor: run.anchor, challengeJSON: challenge,
                    slot: RemotePhoneVerifierCheck.slot, origin: carrier.controlStationOrigin, wallMs: wall, current: current)
            })
    }

    public func trustedDevices() throws -> [RemotePhoneTrustedDevice]? {
        let log = try localMembership()
        guard (try? requireHomeManager(in: log)) != nil else { return nil }
        return RemotePhoneTrustedDevice.active(in: log, excluding: deviceID)
    }

    /// Grants or removes control, or removes manage. A device becomes a manager only by accepting an offer
    /// (`offerManagerAccess`) or through its own approved request.
    public func changeDeviceRole(_ role: RemotePhoneTrustedDevice.Role, on row: RemotePhoneTrustedDevice, allow: Bool,
        current: () -> Bool, confirm: () async -> Bool) async throws {
        guard row.roles.contains(role.rawValue) != allow, role != .manage || !allow else {
            throw RemoteRecoveryError.requiresReview
        }
        let roles = allow ? (row.roles + [role.rawValue]).sorted() : row.roles.filter { $0 != role.rawValue }
        try await publishDecision(.setRoles(device: row.device, roles: roles, changing: role), genesis: row.genesis,
            head: row.head, current: current) { _ in await confirm() }
        if role == .manage { await rotateKey(current: current) }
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
        current: () -> Bool, confirm: () async -> Bool) async throws {
        try await publishDecision(.removeDevice(device), genesis: genesis, head: head,
            current: current) { _ in await confirm() }
        await rotateKey(current: current)
    }

    public func removeHost(genesis: String, head: String, host: String, generation: UInt64,
        current: () -> Bool, confirm: () async -> Bool) async throws {
        try await publishDecision(.removeHost(host), genesis: genesis, head: head, current: current) { log in
            guard log.host(hostId: host)?.hostTrustGen == generation else { throw RemoteRecoveryError.requiresReview }
            return await confirm()
        }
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
        current: () -> Bool, collect: ((SignRequest, MembershipLog) async throws -> RemoteHostMembershipEvidence)? = nil,
        reusing confirmation: HostClock? = nil, confirm: (MembershipLog) async throws -> Bool) async throws {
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
        if case .service(let grant) = change {
            guard let portal = custodyPortal else { throw AccountLoginError.signInRequired }
            let approval = grant.approval
            func currentRecord() async throws -> PortalIntegrationRecord {
                let records = try await portal.owned(stationOrigin: station)
                try check()
                guard let record = records.first(where: { $0.id == approval.integrationID }) else { throw AccountLoginError.changed }
                return record
            }
            func date() -> Date { Date(timeIntervalSince1970: Double(now().wallMs) / 1000) }
            try await decision.publish(head: head, decision: change, verified: verified, check: check, collect: collect,
                validatePolicy: {
                    let record = try await currentRecord()
                    guard record == grant.record else { throw AccountLoginError.changed }
                    if approval.change == .enrollSDK { try approval.checkSDKEnrollment(record: record, now: now().wallMs) }
                    else if approval.previousExpiry != nil { try approval.checkExistingGrant(record: record, now: now().wallMs) }
                    else {
                        guard try RemoteServiceReview(approval: approval).expiresAt > date()
                        else { throw AccountLoginError.changed }
                    }
                }, confirm: confirm)
            let record = try await currentRecord()
            let latest = try await verified()
            try await grant.finish(record, in: latest, now: date()) {
                _ = try await portal.approve(approval, committedLog: latest, current: current, now: date())
            }
            let final = try await verified()
            try grant.checkCommitted(in: final, now: date())
            try decision.finishReceipt(grant)
        } else if case .removeService(let removal) = change {
            guard let portal = custodyPortal, portal.ownerAccount == owner, portal.configuration.issuer == issuer
            else { throw AccountLoginError.signInRequired }
            try await decision.publish(head: head, decision: change, verified: verified, check: check, validatePolicy: {
                let records = try await portal.owned(stationOrigin: self.station)
                try check()
                guard records.contains(where: removal.matches) else { throw AccountLoginError.changed }
            }, confirm: confirm)
            let latest = try await verified()
            guard let member = latest.member(deviceId: removal.device), member.kind == "service", member.status == .removed,
                  try RemoteServiceKeyFingerprint.compute(member.authKey) == removal.fingerprint else {
                throw RemoteRecoveryError.notCommitted
            }
        } else {
            try await decision.publish(head: head, decision: change, verified: verified, check: check, collect: collect,
                reusing: confirmation, confirm: confirm)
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

    private func authority(for pinned: MembershipLog) throws -> RemotePhoneHostAuthority {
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
            }, verified: { [weak self] host, certificate in
                self?.hostVerified(host, certificate, account: account, genesis: genesis)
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
    /// `deviceNames` gets Station's names for the account's devices, by device ID, to show only.
    public func serveHome(label: String, current: @escaping () -> Bool,
        deviceNames: ([String: String]) -> Void = { _ in },
        hostAuthenticated: @escaping (String) -> Void = { _ in }) async throws {
        guard try hasManagerSetup() else { throw RemoteRecoveryError.notCommitted }
        let membership = try await currentMembership(current: current)
        try requireHomeManager(in: membership)
        let authority = try authority(for: membership)
        let (account, socket, waiting) = try await transport.openManagerRoom(identity, label: label,
            knownHost: authority.hasPin(host:), deviceNames: deviceNames) {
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

    /// Open the phone's own Station socket after checking the selected host against the current signed list.
    public func connect(to host: RemoteWorkHost, current: @escaping () -> Bool, confirm: @escaping () async -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        let pinned = try localMembership()
        guard current(), pinned.accountId() == host.account_id,
              pinned.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let signer = agentSigner(current: current, confirm: confirm)
        try await signer.prepare(isCurrent: current)
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
        guard log.accountId() == host.account_id, log.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let relay = try await transport.memberRelay(genesis: log.genesisHash(), host: host.atem_device_id, observe: observe)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        let id = identity.publicIdentity.deviceID
        try relay.connect(identity: ClientIdentity(kind: .native, deviceId: id, keyId: id, grantJson: nil), log: log) { request in
            try await signer.sign(request, isCurrent: current)
        }
        return relay
    }

    func agentSigner(current: @escaping () -> Bool, confirm: @escaping () async -> Bool) -> RemoteRoutineChannelSigner {
        identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds, active: current,
            confirmation: channelConfirmation, confirm: confirm)
    }

    /// Lock or background: the next agent or unlock channel asks the owner again.
    public func endChannelConfirmation() { channelConfirmation.end() }

    public var deviceID: String { identity.publicIdentity.deviceID }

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

    public func custodyStation() throws -> RemoteCustodyStation { try transport.custodyStation() }

    /// Answers an unlock on the home link it came on; false once that link is gone.
    public func sendCustodyAnswer(link: String, unlockID: String, body: UnlockAnswerBody) -> Bool {
        homeLink?.sendCustody(link: link, unlockID: unlockID, body: body) ?? false
    }

    /// A routine channel signer for the custodian's own channels. One owner confirmation covers them and the
    /// agent channels for five minutes.
    public func custodySigner(active: @escaping () -> Bool, confirm: @escaping () async -> Bool) -> RemoteRoutineChannelSigner {
        identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds, active: active,
            confirmation: channelConfirmation, confirm: confirm)
    }

    /// This phone's own channel to `host`, to fetch and answer its unlock with `unlock_get` and `unlock_answer`.
    /// `quietly` for a key need: only under a live routine confirmation, never asking the owner.
    public func openUnlockChannel(host: String, signer: RemoteRoutineChannelSigner, current: @escaping () -> Bool,
        quietly: Bool = false, observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        guard current(), try localMembership().host(hostId: host) != nil else { throw RemoteDeviceEnrollmentError.wrongContext }
        try await signer.prepare(isCurrent: current, quietly: quietly)
        let log = try await currentMembership(current: current, waitForPreviousRefresh: true)
        guard log.host(hostId: host) != nil else { throw RemoteDeviceEnrollmentError.wrongContext }
        let relay = try await transport.memberRelay(genesis: log.genesisHash(), host: host, observe: observe)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        let id = identity.publicIdentity.deviceID
        try relay.connect(identity: ClientIdentity(kind: .native, deviceId: id, keyId: id, grantJson: nil), log: log) { request in
            try await signer.sign(request, isCurrent: current, quietly: quietly)
        }
        return relay
    }

    /// Deny and Revoke: `remove_host` for `host` at `generation`, after the owner's own confirmation. True once
    /// the list no longer holds the host; false when it was paired again.
    public func revokeHost(_ host: String, generation: UInt64, current: () -> Bool, confirm: () async -> Bool) async throws -> Bool {
        let log = try await currentMembership(current: current)
        guard let listed = log.host(hostId: host) else { return true }
        guard listed.hostTrustGen == generation else { return false }
        try await removeHost(genesis: log.genesisHash(), head: log.head().hash, host: host, generation: generation,
            current: current, confirm: confirm)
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
    public func useCredentials(current: @escaping @MainActor @Sendable () -> Bool,
        confirm: @escaping @MainActor @Sendable (String) async -> Bool) {
        credentialApp = (current, confirm)
        credentialKeys = { [weak self] _ in await (try? self?.credentials())?.handing() }
    }

    /// This manager phone's client for the account's Atem credentials. A phone that isn't a manager of its list
    /// gets none.
    public func credentials() throws -> RemoteCredentialCustodian {
        try credentials(station: transport.credentialStation())
    }

    func credentials(station: @autoclosure () throws -> RemoteCredentialStation) throws -> RemoteCredentialCustodian {
        let log = try localMembership()
        try requireHomeManager(in: log)
        let account = log.accountId(), genesis = log.genesisHash(), device = deviceID
        if let held = credentialClient, held.genesis == genesis { return held.custodian }
        guard let app = credentialApp else { throw RemoteDeviceEnrollmentError.wrongContext }
        let signer = RemotePhoneCredentialSigner(confirm: app.confirm) { [weak self] request in
            guard let self, app.current() else { throw AccountLoginError.changed }
            return try self.identity.signCredentialStatement(request, log: self.localMembership())
        }
        let custodian = RemoteCredentialCustodian(account: account, genesis: genesis, signer: device, keyID: device,
            station: try station(),
            storage: try RemotePhoneCredentialKeychain(account: account, genesis: genesis, device: device),
            membership: { @MainActor [weak self] in
                guard let self, app.current() else { throw AccountLoginError.changed }
                let log = try await self.currentMembership(current: app.current, waitForPreviousRefresh: true)
                guard log.accountId() == account, log.genesisHash() == genesis else { throw AccountLoginError.changed }
                try self.requireHomeManager(in: log)
                return log.snapshot()
            }, signing: signer,
            handedKeys: { @MainActor [weak self] log in try await self?.credentialKeysHanded(in: log) ?? [] },
            keysChanged: { [weak self] in
                Task { @MainActor in
                    // Only a phone that holds the account keys can seal a handoff.
                    guard let self, (try? self.hasManagerSetup()) == true else { return }
                    _ = try? await self.sendMissingManagerHandoffs(current: app.current)
                }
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

    /// Keeps a newly paired host's certificate and gives it to the Station. Neither undoes the pairing: one the
    /// Station didn't take is offered when the Credentials page reads.
    @discardableResult
    func hostVerified(_ host: String, _ certificate: RemoteCredentialCertificate, account: String, genesis: String)
        -> Task<Void, Never> {
        try? RemotePhoneHostCertificates(account: account, genesis: genesis, device: deviceID).keep(certificate, host: host)
        return Task {
            guard let custodian = try? self.credentials(), custodian.account == account, custodian.genesis == genesis else {
                return
            }
            try? await custodian.uploadCertificate(device: host, certificate: certificate)
        }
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

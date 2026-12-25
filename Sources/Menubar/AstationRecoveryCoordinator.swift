import AtemClient
import AstationRemote
import AppKit
import CryptoKit
import Foundation

@MainActor
protocol AstationRecoveryCheckpointStorage: AnyObject {
    func read() throws -> Data?
    func write(_ data: Data) throws
}
extension RemoteRecoveryStore: AstationRecoveryCheckpointStorage {}

protocol AstationRecoveryDataKeys {
    func recoveryKeys(dataAccount: String) throws -> [AccountDataKey]
    func generate() throws -> AccountDataKey
    func install(_ value: AccountDataKey, dataAccount: String) throws
    func installRecovered(_ values: [AccountDataKey], dataAccount: String) throws
    /// Exactly `values`, current first: the keys a committed `k_backup` lists.
    func replaceAll(_ values: [AccountDataKey], dataAccount: String) throws
}
extension DataEncryptionKeyManager: AstationRecoveryDataKeys {}

enum AstationKeyRotationError: LocalizedError, Equatable {
    /// Another manager committed a newer `k_backup` first.
    case superseded
    /// This Mac doesn't hold every key the newest `k_backup` lists.
    case keysMissing

    var errorDescription: String? {
        switch self {
        case .superseded: return "Another manager changed the key first."
        case .keysMissing: return "This Mac doesn't have every account key."
        }
    }
}

enum AstationHostEnrollmentError: LocalizedError {
    case generationNotAdvanced

    var errorDescription: String? {
        "A previous verification already registered this Atem generation. Atem must start verification with a newer trust generation. Your pairing and account data were retained."
    }
}

enum DeviceRemovalError: LocalizedError, Equatable {
    case otherPending(String)
    case notManager

    var errorDescription: String? {
        switch self {
        case .notManager:
            return "This Mac isn't a manager of this account, so ask a manager to remove the device. If every manager is lost, restore the account with your Recovery Kit in Settings > Devices and Security > Recovery."
        case .otherPending(let device):
            return "Removing \(device) is still waiting for the Station. Open Settings > Devices and Security to finish it first."
        }
    }
}

/// Change Access…: the `set_roles` a manager signs so another device can only view, or can also control agents. The
/// phones sign the same entry.
enum DeviceAccessChange {
    enum Refusal: LocalizedError, Equatable {
        case notManager, notListed, thisDevice, unchanged
        /// An access change of this device was signed and still waits for the Station's answer.
        case pending(String)

        var errorDescription: String? {
            switch self {
            case .notManager:
                return "This Mac isn't a manager of this account, so it can't change a device's access. Ask a manager to change it."
            case .notListed: return "That device is no longer on your device list."
            case .thisDevice: return "A device can't change its own access. Change it from another manager."
            case .unchanged: return "That device already has this access."
            case .pending(let device):
                return "Changing \(device)'s access is still waiting for the Station. Open Settings > Devices and Security to finish it first."
            }
        }
    }

    static func roles(control: Bool) -> [String] { control ? ["control", "view"] : ["view"] }

    /// The action `signer` may sign so `device` holds exactly `roles`, or why not.
    static func action(device: String, roles: [String], signer: String, in log: MembershipLog) throws -> String {
        guard log.frozen() == nil, let manager = log.member(deviceId: signer), manager.kind == "native",
              manager.status == .active, manager.roles.contains("manage") else { throw Refusal.notManager }
        guard device != signer else { throw Refusal.thisDevice }
        guard let member = log.member(deviceId: device), member.kind == "native", member.status == .active else {
            throw Refusal.notListed
        }
        guard member.roles.sorted() != roles else { throw Refusal.unchanged }
        return String(decoding: try JSONSerialization.data(withJSONObject:
            ["action": "set_roles", "device_id": device, "roles": roles], options: [.sortedKeys]), as: UTF8.self)
    }
}

enum HostRemovalError: LocalizedError, Equatable {
    /// A Deny and Revoke removal of this host was saved and hasn't finished.
    case pending(String)

    var errorDescription: String? {
        switch self {
        case .pending(let host):
            return "Removing \(host) from this account hasn't finished. In Settings > Devices and Security > This Mac, click Finish Removing \(host)... to retry or cancel it first."
        }
    }
}

/// Where this Mac's open manager offer stands. Each case names the offered device.
enum ManagerOfferStatus: Equatable {
    case none
    case waiting(target: String, expires: UInt64)
    case added(String), declined(String), withdrawn(String), expired(String), changed(String)
}

enum ManagerPromotionError: LocalizedError {
    case backupIncomplete

    var errorDescription: String? {
        "This Mac hasn't finished backing up its account keys. In Settings, open Devices and Security > Recovery and click Show… beside Recovery Kit to finish. Then have the device request manager access again."
    }
}

/// One account, one protected checkpoint and one process owner for all v2 operations.
/// A relay reply cannot replace this independently saved genesis or authorize a device.
@MainActor
final class AstationRecoveryCoordinator {
    private struct SavedKey: Codable {
        let kid: String
        let bytes: Data
        /// A key this Mac made: the `k_backup`'s kids, this one first, and the kids of the newest `k_backup` it
        /// replaces (none for the first key). Nil for an imported key, kept with every held key.
        var kids: [String]?
        var replaces: [String]?
        /// A rotation by rule: its `k_backup` is signed with no prompt.
        var silent = false

        init(kid: String, bytes: Data, kids: [String]? = nil, replaces: [String]? = nil, silent: Bool = false) {
            self.kid = kid; self.bytes = bytes; self.kids = kids; self.replaces = replaces; self.silent = silent
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            kid = try values.decode(String.self, forKey: .kid)
            bytes = try values.decode(Data.self, forKey: .bytes)
            kids = try values.decodeIfPresent([String].self, forKey: .kids)
            replaces = try values.decodeIfPresent([String].self, forKey: .replaces)
            // A pending import an earlier build saved has no flag; reading it must not lose the record.
            silent = try values.decodeIfPresent(Bool.self, forKey: .silent) ?? false
        }
    }
    private struct PendingPairingKey: Codable {
        let station: String
        let genesis: String
        let entry: String
        let hash: String
        let previous: String
        let sequence: UInt64
        var append: AppendRequest { AppendRequest(entryJson: entry, entryHash: hash, expected: LogHead(seq: sequence, hash: previous)) }
    }
    /// A `set_roles` draft in `publication` that grants `manage`, followed by a sealed handoff.
    private struct ManagerPromotion: Codable, Equatable {
        let target: String
        let roles: [String]
        let body: String
        /// Set for a manager offer: the role is signed with the offer and sent only after the target accepts.
        var offer: ManagerOfferProgress?
    }
    private struct ManagerOfferProgress: Codable, Equatable {
        /// Saved before the PUT; nil while the offer isn't signed yet.
        var signed: RemoteManagerOffer?
        /// Saved before the role's first append, once the target's signed acceptance verified.
        var accepted = false
    }
    private struct Saved: Codable {
        var version = 2
        let accountID: String
        let managerID: String
        var bootstrap: Data?
        var entries: [String] = []
        var membership: String?
        var publication: Data?
        var hostBody: String?
        var pendingPairingKey: PendingPairingKey?
        var supersededHostPublications: [Data]?
        var serviceApproval: Data?
        var supersededServiceReviews: [Data]?
        var serviceRemoval: Data?
        var supersededServiceRemovals: [Data]?
        var deviceEnrollment: Data?
        var deviceReview: Data?
        var backup: Data?
        var restoreKit: String?
        var restore: Data?
        var pendingDataKey: SavedKey?
        /// A kid whose `k_backup` this Mac committed and installed, until the key controller records it.
        var unannouncedKid: String?
        var controlJournalIDs: [String: Data]?
        var controlPublications: [String: Data]?
        var controlRecoveryPublications: [String: Data]?
        var stationBindingProofs: [String: String]?
        var stationBindingReceipts: [String: RemoteStationBindingReceipt]?
        var managerPromotion: ManagerPromotion?
        var hostRemoval: Data?
        var supersededHostRemovals: [Data]?
        var deviceRemoval: Data?
        var supersededDeviceRemovals: [Data]?
    }

    nonisolated static let bootID = RemoteSystemClock.bootIdentifier
    nonisolated static func clock() -> HostClock {
        RemoteSystemClock.now()
    }

    let accountID: String
    let managerID: String
    private let store: AstationRecoveryCheckpointStorage
    private let identity: AtemE2EIdentity
    private let http: RemoteRecoveryTransport
    let relayURL: String
    private let allowNewDataKey: () -> Bool
    private let confirmOwner: (SignRequest) async -> Bool
    private let confirmServiceOwner: (RemoteServiceApproval, SignRequest) async -> Bool
    private let authorizeDelegatedControl: ((MembershipLog) throws -> Void)?
    private let controlSigningJournal: @MainActor (MembershipLog, String) throws -> RemoteControlSigningJournal
    private let controlRecoveryAuthority: RemoteControlRecoveryAuthorizing?
    private let enrollmentTestStation: String?
    private let hostSenderTestAccount: String?
    private var hostMessagingStationGenesis: String?
    nonisolated static var configuredHostSenderTestAccount: String? {
#if DEBUG
        ProcessInfo.processInfo.environment["ASTATION_HOST_SENDER_TEST_ACCOUNT"]
#else
        nil
#endif
    }
    nonisolated static var configuredEnrollmentTestStation: String? {
#if DEBUG
        ProcessInfo.processInfo.environment["ASTATION_ENROLLMENT_TEST_STATION"]
#else
        nil
#endif
    }
    private let makeDeviceCheck: (_ genesis: String) -> RemoteDeviceCheck
    private var savedDeviceCheck: RemoteDeviceCheck?
    private var deliveredVerifierChallenges: Set<String> = []
    /// The caller authenticates this account's Station roster and scopes each transport's token
    /// to its exact origin. A cached presence list is not a complete roster.
    private let additionalControlStations: ((MembershipLog) throws -> [String: RemoteControlStationTransport])?
    private let retainedControlTransport: ((String) throws -> RemoteControlStationTransport)?
    private let confirmReplacement: (String) async -> Bool
    private let saveKit: (String) async -> Bool
    private let dataKeys: AstationRecoveryDataKeys
    private let now: () -> HostClock
    private var checkpointTimer: Timer?
    private var lifecycleObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var saved: Saved
    private var bootstrap: RemoteRecoveryBootstrap?
    private var publication: RemoteMembershipPublication?
    /// What this process last handed off to each manager. One that left custody copies out is tried again.
    private struct SentHandoff {
        /// `handoffMarker` when it was sealed.
        let marker: String
        /// What it carried: the list head, the custody copies (`RemoteCustodyBridging.digest`) and the credential
        /// keys (`RemoteCredentialKeySet.digest`).
        let carried: String
        /// Nothing this Mac could hand was left out.
        let complete: Bool
    }
    private var sentManagerHandoffs: [String: SentHandoff] = [:]
    /// How often this Mac's credential key set changed in this process: part of `handoffMarker`.
    private var credentialKeyChanges = 0
    private var backup: RemoteRecoveryBackup?
    private var restoreOperation: RemoteRecoveryRestore?
    private var membershipLog: MembershipLog?
    private var controlPublications: [String: RemoteControlPublication] = [:]
    private var controlRecoveryPublications: [String: RemoteControlRecoveryPublication] = [:]
    private var controlDeliveryContext: (portal: PortalIntegrationHTTP, current: () -> Bool)?
    private var controlDeliveryTask: Task<Void, Never>?
    private var lastControlDeliveryOrigin: String?
    private var lastControlDeliveryRecord: [String: String] = [:]
    private var controlActivityContext: (generation: UUID, current: () -> Bool,
        updated: (String, MembershipLog, [RemoteControlActivity]) -> Void)?
    private var controlActivityTask: Task<Void, Never>?
    private var controlActivityPages: [String: ControlDiscoveryPage] = [:]
    private var lastControlActivityOrigin: String?
    var onControlDelivery: ((RemoteControlDelivery) -> Void)?
    /// Deliver only durable head changes, after the account operation releases its lock.
    var onMembershipCommit: ((LogHead) -> Void)?
    /// Each device-list entry this Mac applies, as the list before and after it, in order and ahead of
    /// `onMembershipCommit`. `confirmedAt` is the owner's answer it was signed under here, on `clock()`.
    var onListEntry: ((_ before: MembershipLog, _ after: MembershipLog, _ confirmedAt: UInt64?) -> Void)?
    /// A `k_backup` this Mac committed lists this kid first, and its key is installed. True once the key
    /// controller durably recorded it; until then `announceCommittedKey` offers it again.
    var onKeyCommitted: ((String) -> Bool)?
    /// This Mac's custody copies for the handoffs at a head (the bridge), or nil when it has none to hand now.
    /// It throws only when nothing could be decided (a locked key store), and the handoff then waits. `quiet` is
    /// the watcher's round, which nobody asked for: a copy that doesn't open is logged there, not shown.
    var custodyHandover: ((MembershipLog, _ quiet: Bool) async throws -> RemoteCustodyHanding?)?
    /// This Mac's credential keys for the handoffs at a head (`RemoteCredentialCustodian.handing`), or nil when it
    /// holds none.
    var credentialKeys: ((MembershipLog) async -> RemoteCredentialKeySet?)?
    /// Drops a stale verification pin of this account (see `sweepHostPins`), given the host's entry in the
    /// committed list or nil, throwing while it can't.
    var dropHostPin: ((_ host: String, _ listed: HostInfo?) throws -> Void)? { didSet { sweepHostPins() } }
    private var pendingMembershipHead: LogHead?
    private var pendingListEntries: [(before: MembershipLog, after: MembershipLog)] = []
    /// When the owner confirmed each entry signed in the account operation under way, by the entry's body.
    private var ownerAnswers: [String: UInt64] = [:]
    private var sweepingHostPins = false
    private var busy = false {
        didSet { dropCancelledHost(); notifyMembershipCommit(); sweepHostPins() }
    }
    /// The body of a pairing that was cancelled, until its draft can go.
    private var cancelledHost: String?
    private var uncertain = false

    convenience init(accountID: String, managerID: String, identity: AtemE2EIdentity, relayURL: String,
        accessToken: @escaping @Sendable () async throws -> String, allowNewDataKey: @escaping () -> Bool,
        retainedControlTransport: ((String) throws -> RemoteControlStationTransport)? = nil) throws {
        let station = try RemoteRecoveryHTTP(relayURL: relayURL, accessToken: accessToken)
        try self.init(accountID: accountID, managerID: managerID, identity: identity, relayURL: relayURL,
            store: RemoteRecoveryStore(accountID: accountID),
            transport: station,
            dataKeys: DataEncryptionKeyManager.shared, allowNewDataKey: allowNewDataKey,
            confirmOwner: { request in
                await withCheckedContinuation { continuation in
                    let reason = request.purpose == .genesis ? "confirm this account's recovery setup"
                        : request.purpose == .signerReport ? "sign this Mac's recovery report for the reviewed Station plan"
                        : request.purpose == .controlRecord ? "authorize the reviewed stop of delegated agent work"
                        : request.purpose == .host ? "remove a host from this account"
                        : request.purpose == .remove ? "remove a device or integration from this account"
                        : request.purpose != .keyBackup ? "approve this account's device or integration access"
                        : "confirm this account's encrypted key backup"
                    DeviceOwnerAuth.authenticate(reason: reason) {
                        continuation.resume(returning: $0)
                    }
                }
            }, confirmReplacement: { account in
                await withCheckedContinuation { continuation in
                    DeviceOwnerAuth.authenticate(reason: "add this Mac as the replacement device for account \(account)") { continuation.resume(returning: $0) }
                }
            }, saveKit: { text in
                await withCheckedContinuation { continuation in
                    _ = AtemVerificationUI.saveRecovery(text) { continuation.resume(returning: $0) }
                }
            }, confirmServiceOwner: { approval, _ in
                await withCheckedContinuation { continuation in
                    DeviceOwnerAuth.authenticate(reason: IntegrationAccessNotice.ownerAuthenticationReason(stationOrigin: approval.stationOrigin)) {
                        continuation.resume(returning: $0)
                    }
                }
            }, controlRecoveryAuthority: RemoteStationRecoveryCopyAuthority(station: station),
            retainedControlTransport: retainedControlTransport, deviceCheck: { genesis in
                let scope = hashFields(fields: [accountID, genesis, managerID, "device-check"].map { Data($0.utf8) })
                // The store is opened for each read and write, so nothing holds its lock in between.
                return RemoteDeviceCheck(account: accountID, genesis: genesis,
                    read: { try RemoteRecoveryStore(accountID: scope, operation: "device-check").read() },
                    write: { try RemoteRecoveryStore(accountID: scope, operation: "device-check").write($0) },
                    wall: { Self.clock().wallMs })
            })
    }

    init(accountID: String, managerID: String, identity: AtemE2EIdentity, relayURL: String,
        store: AstationRecoveryCheckpointStorage, transport: RemoteRecoveryTransport, dataKeys: AstationRecoveryDataKeys,
        allowNewDataKey: @escaping () -> Bool, confirmOwner: @escaping (SignRequest) async -> Bool,
        confirmReplacement: @escaping (String) async -> Bool, saveKit: @escaping (String) async -> Bool,
        confirmServiceOwner: ((RemoteServiceApproval, SignRequest) async -> Bool)? = nil,
        authorizeDelegatedControl: ((MembershipLog) throws -> Void)? = nil,
        controlRecoveryAuthority: RemoteControlRecoveryAuthorizing? = nil,
        controlSigningJournal: @escaping @MainActor (MembershipLog, String) throws -> RemoteControlSigningJournal = RemoteControlSigningJournal.init(log:memberID:),
        enrollmentTestStation: String? = AstationRecoveryCoordinator.configuredEnrollmentTestStation,
        hostSenderTestAccount: String? = AstationRecoveryCoordinator.configuredHostSenderTestAccount,
        additionalControlStations: ((MembershipLog) throws -> [String: RemoteControlStationTransport])? = nil,
        retainedControlTransport: ((String) throws -> RemoteControlStationTransport)? = nil,
        deviceCheck: @escaping (_ genesis: String) -> RemoteDeviceCheck,
        now: @escaping () -> HostClock = { AstationRecoveryCoordinator.clock() }) throws {
        self.accountID = accountID
        self.managerID = managerID
        self.identity = identity
        self.relayURL = relayURL
        self.allowNewDataKey = allowNewDataKey
        self.store = store
        http = transport
        self.dataKeys = dataKeys
        self.confirmOwner = confirmOwner
        self.confirmServiceOwner = confirmServiceOwner ?? { _, request in await confirmOwner(request) }
        self.authorizeDelegatedControl = authorizeDelegatedControl
        self.controlRecoveryAuthority = controlRecoveryAuthority
        self.controlSigningJournal = controlSigningJournal
        self.enrollmentTestStation = enrollmentTestStation
        self.hostSenderTestAccount = hostSenderTestAccount
        self.additionalControlStations = additionalControlStations
        self.retainedControlTransport = retainedControlTransport
        makeDeviceCheck = deviceCheck
        self.confirmReplacement = confirmReplacement
        self.saveKit = saveKit
        self.now = now
        if let data = try store.read() {
            saved = try PropertyListDecoder().decode(Saved.self, from: data)
            guard (2...16).contains(saved.version), saved.accountID == accountID, saved.managerID == managerID,
                  saved.version >= 15 || (saved.deviceRemoval == nil && saved.supersededDeviceRemovals == nil),
                  saved.deviceRemoval == nil || saved.publication != nil,
                  saved.version >= 14 || (saved.hostRemoval == nil && saved.supersededHostRemovals == nil),
                  saved.hostRemoval == nil || saved.publication != nil,
                  saved.version >= 13 || saved.managerPromotion == nil,
                  saved.managerPromotion == nil || saved.publication != nil,
                  saved.version >= 12 || saved.pendingPairingKey == nil,
                  saved.version >= 10 || (saved.stationBindingProofs == nil && saved.stationBindingReceipts == nil),
                  (saved.controlJournalIDs ?? [:]).allSatisfy({ RemoteRecoveryKit.validHash($0.key) && $0.value.count == 16 }),
                  saved.version >= 6 || saved.controlJournalIDs == nil,
                  saved.version >= 4 || (saved.controlRecoveryPublications ?? [:]).isEmpty else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
        } else { saved = Saved(accountID: accountID, managerID: managerID) }
        if !saved.entries.isEmpty {
            guard let genesis = try currentKit()?.genesisHash else { throw RemoteRecoveryError.invalidCheckpoint }
            let log = try RemoteMembershipCheckpoint.load(accountID: accountID, genesisHash: genesis,
                entries: saved.entries, storedJSON: saved.membership, now: now())
            try commitLog(log)
            if let draft = try hostDraft(), draft.entry?.expected != log.head() { try dropHostDraft() }
        } else if saved.membership != nil { throw RemoteRecoveryError.invalidCheckpoint }
        checkpointTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkpointFromLifecycle()
                self?.refreshControlActivityInBackground()
            }
        }
        for (center, name) in [(NotificationCenter.default, NSApplication.didResignActiveNotification),
                               (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification)] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkpointFromLifecycle() }
            }
            lifecycleObservers.append((center, observer))
        }
    }

    deinit {
        checkpointTimer?.invalidate()
        controlActivityTask?.cancel()
        for (center, observer) in lifecycleObservers { center.removeObserver(observer) }
    }

    private func checkpointFromLifecycle() {
        do { try checkpointPendingWaits() }
        catch { uncertain = true; Log.error("[Recovery] Membership checkpoint failed; account operations are paused") }
        retrySavedControlsIfNeeded()
    }

    func checkpointPendingWaits() throws {
        guard !uncertain else { throw RemoteRecoveryError.storageUncertain }
        guard !busy, let current = membershipLog else { return }
        do {
            let log = current.snapshot()
            _ = try log.advance(now: now())
            if try log.storedJson() != saved.membership { try commitLog(log) }
        } catch { uncertain = true; throw error }
    }

    private func commitLog(_ log: MembershipLog, change: (inout Saved) -> Void = { _ in }) throws {
        do {
            let state = try log.storedJson()
            let entries = log.entries()
            let previous = membershipLog
            let headChanged = previous?.head() != log.head()
            try persist { $0.entries = entries; $0.membership = state; change(&$0) }
            membershipLog = log.snapshot()
            if headChanged {
                pendingMembershipHead = log.head()
                pendingListEntries += listEntries(from: previous, to: log)
            }
            notifyMembershipCommit()
            sweepHostPins()
        } catch { uncertain = true; throw error }
    }

    /// The list before and after each entry `log` adds to `previous`; none when `log` doesn't continue it.
    private func listEntries(from previous: MembershipLog?, to log: MembershipLog) -> [(before: MembershipLog, after: MembershipLog)] {
        guard let previous, previous.genesisHash() == log.genesisHash(), previous.head().seq < log.head().seq else { return [] }
        var steps: [(before: MembershipLog, after: MembershipLog)] = []
        var before = previous
        for entry in log.entriesAfter(seq: previous.head().seq) {
            let after = before.snapshot()
            guard (try? after.extend(entries: [entry], now: now()))?.appended == 1 else {
                Log.warn("[Membership] A committed device-list entry could not be replayed for the credentials")
                break
            }
            steps.append((before, after))
            before = after
        }
        return steps
    }

    private func notifyMembershipCommit() {
        guard !busy, let head = pendingMembershipHead else { return }
        pendingMembershipHead = nil
        let applied = pendingListEntries, answers = ownerAnswers
        pendingListEntries = []
        ownerAnswers = [:]
        for step in applied {
            let body = step.after.entries().last.flatMap { try? signedObjectInfo(json: $0).bodyJcs }
            onListEntry?(step.before, step.after, body.flatMap { answers[$0] })
        }
        onMembershipCommit?(head)
    }

    /// Reconciles this account's host pins with the committed list, after every committed list and account
    /// operation: a pin whose host the list no longer holds, or whose recorded entry isn't the listed one, is
    /// dropped. A pin with no recorded entry (written before pins kept one) stays while its host is listed. Nothing
    /// is saved: a drop that fails is found again on the next pass. Pins are written only once this Mac's own
    /// add_host is committed, so the committed list never lags a current pin.
    private func sweepHostPins() {
        guard !busy, !uncertain, !sweepingHostPins, let drop = dropHostPin, let log = membershipLog,
              log.accountId() == accountID, log.frozen() == nil,
              let kit = try? currentKit(), log.genesisHash() == kit.genesisHash,
              let pins = try? identity.hostPins(account: accountID) else { return }
        sweepingHostPins = true
        defer { sweepingHostPins = false }
        for (host, pin) in pins.sorted(by: { $0.key < $1.key }) {
            let listed = log.host(hostId: host)
            guard !pin.isCurrent(for: listed) else { continue }
            try? drop(host, listed)
        }
    }

    private func persist(_ change: (inout Saved) -> Void) throws {
        guard !uncertain else { throw RemoteRecoveryError.storageUncertain }
        var next = saved
        change(&next)
        // Older readers must refuse rather than rewrite away recovery signatures.
        next.version = max(saved.version, next.version)
        if next.pendingPairingKey != nil { next.version = max(next.version, 12) }
        if next.managerPromotion != nil { next.version = max(next.version, 13) }
        if next.hostRemoval != nil || next.supersededHostRemovals != nil { next.version = max(next.version, 14) }
        if next.deviceRemoval != nil || next.supersededDeviceRemovals != nil { next.version = max(next.version, 15) }
        if !(next.controlRecoveryPublications ?? [:]).isEmpty { next.version = max(next.version, 4) }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try store.write(encoder.encode(next))
            saved = next
        } catch { uncertain = true; throw error }
    }

    private func begin(nativeDevice: Bool = false) throws {
        guard !uncertain else { throw RemoteRecoveryError.storageUncertain }
        guard !busy, nativeDevice || saved.deviceReview == nil else { throw RemoteRecoveryError.busy }
        busy = true
    }

    private func provider() throws -> AstationMembershipKeyProvider {
        AstationMembershipKeyProvider(identity: identity, keyID: managerID, publicKey: try identity.remotePublicKeys().signing)
    }

    private func confirmed(_ request: SignRequest, at time: UInt64? = nil) async throws -> RemoteConfirmedSigner {
        if time == nil {
            let ok = await confirmOwner(request)
            guard ok else { throw RemoteRecoveryError.confirmationRequired }
        }
        let confirmedAt = time ?? Self.clock().monoMs
        // A rotation by rule signs its `k_backup` with nobody asked.
        if request.purpose != .keyBackup, let body = request.bodyJson { ownerAnswers[body] = confirmedAt }
        return try RemoteConfirmedSigner(provider: provider(), request: request,
            confirmedAt: confirmedAt, now: { Self.clock().monoMs })
    }

    private func loadBootstrap() throws -> RemoteRecoveryBootstrap? {
        if let bootstrap { return bootstrap }
        guard let checkpoint = saved.bootstrap else { return nil }
        let value = try RemoteRecoveryBootstrap(checkpoint: checkpoint, accountID: accountID, now: now(),
            persist: { [unowned self] bytes in try self.persist { $0.bootstrap = bytes } })
        bootstrap = value
        return value
    }

    private enum KeyBackupPolicy { case required, allowEmptyGenesis, importingKey }

    /// Setup is an explicit owner-confirmed creation, never an automatic restore fallback.
    func setup() async throws -> RemoteRecoveryKit {
        try await setup(backup: .required)
    }

    private func setup(backup policy: KeyBackupPolicy) async throws -> RemoteRecoveryKit {
        try begin(); defer { busy = false }
        if let text = saved.restoreKit {
            let kit = try RemoteRecoveryKit(text: text)
            let log = try await refreshedLog(genesis: kit.genesisHash)
            guard log.recoveryKey() == kit.recoveryKey else { throw RemoteRecoveryError.kitNotCurrent }
            if log.member(deviceId: managerID)?.status == .active {
                try requireManager(log)
                if policy != .importingKey { try await finishBackup() }
            }
            return try kit.replacingRelayURL(relayURL)
        }
        var value = try loadBootstrap()
        if value == nil {
            let keys = try identity.remotePublicKeys()
            value = try RemoteRecoveryBootstrap(accountID: accountID, managerID: managerID, keyID: managerID,
                authKey: PublicKeyData(alg: .p256, raw: keys.signing),
                encryptionKey: PublicKeyData(alg: .x25519, raw: keys.encryption),
                recoverySecret: AtemSecureEnclaveCryptography.random32(), relayURL: relayURL, signedAt: now().wallMs,
                persist: { [unowned self] bytes in try self.persist { $0.bootstrap = bytes } })
            bootstrap = value
        }
        let operation = value!
        if (try? operation.committedLog(now: now())) == nil {
            let request: AppendRequest
            if let outstanding = try operation.outstanding() { request = outstanding }
            else {
                let signer = try await confirmed(operation.signingRequest())
                request = try operation.sign(provider: signer, now: now())
            }
            switch try await http.append(genesisHash: operation.genesisHash, request: request) {
            case .stored: break
            case .conflict: throw RemoteRecoveryError.requiresReview
            }
            try operation.relayStored(now: now())
        }
        if saved.entries.isEmpty {
            try commitLog(operation.committedLog(now: now()))
        }
        let originalKit = try operation.kit(now: now())
        let currentLog = try await refreshedLog(genesis: originalKit.genesisHash)
        guard currentLog.recoveryKey() == (try operation.committedLog(now: now())).recoveryKey() else {
            throw RemoteRecoveryError.kitNotCurrent
        }
        let kit = try originalKit.replacingRelayURL(relayURL)
        if !operation.recoveryIsSaved {
            let accepted = await saveKit(kit.text())
            guard accepted else { throw AtemIdentityError.recoveryNotSaved }
            try operation.markKitSaved(originalKit, now: now())
        }
        try identity.markRecoverySaved(signingPublicKey: identity.remotePublicKeys().signing)
        // A new manager can reach its first owner-approved verification before it
        // has an encryption state. Only the untouched local genesis has no key to back up.
        if policy == .allowEmptyGenesis, currentLog.head().seq == 1,
           saved.pendingDataKey == nil, saved.backup == nil, !allowNewDataKey(),
           try dataKeys.recoveryKeys(dataAccount: accountID).isEmpty {
            return kit
        }
        if policy != .importingKey { try await finishBackup() }
        return kit
    }

    /// Rotation and imported AEK1 keys are backed up with all retained keys before use.
    func installBackedUpKey(_ value: AccountDataKey) async throws {
        _ = try await setup(backup: .importingKey)
        try begin(); defer { busy = false }
        if let pending = saved.pendingDataKey {
            guard pending.kid == value.kid, pending.bytes == value.key else { throw RemoteRecoveryError.requiresReview }
        } else {
            guard saved.backup == nil else { throw RemoteRecoveryError.requiresReview }
            try persist { $0.pendingDataKey = SavedKey(kid: value.kid, bytes: value.key) }
        }
        try await finishBackup()
    }

    /// Changes the account key: by rule when a removal, a host's removal or a demotion came after the newest
    /// `k_backup`, with no prompt; or from Settings (`manual`) after the owner confirms. The next `k_backup` keeps the
    /// listed kids up to the newest one in `on` (kids with a verified `on`), at most 8. Unfinished work comes first,
    /// due or not (see `unfinishedKey`). The new kid, or nil when nothing was due or another manager changed the key
    /// first.
    func rotateKey(on: Set<String>, manual: Bool) async throws -> String? {
        try begin(); defer { busy = false }
        if !manual, let pending = saved.pendingDataKey, !pending.silent {
            // A key the owner started (Settings, an import, the first key): finished in the background once its
            // k_backup committed (nothing to sign), or as the rotation a rule asks for now; else left for the owner.
            guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
            let log = try await refreshedLog(genesis: kit.genesisHash)
            if log.kBackup()?.kids.contains(pending.kid) != true {
                guard pending.replaces?.isEmpty == false, RemoteKeyRotation.due(log, now: now()) else { return nil }
                try persist { $0.pendingDataKey?.silent = true }
            }
        }
        if saved.pendingDataKey == nil, saved.backup == nil {
            guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
            let log = try await refreshedLog(genesis: kit.genesisHash)
            guard log.member(deviceId: managerID)?.roles.contains("manage") == true,
                  let listed = log.kBackup()?.kids, !listed.isEmpty, manual || RemoteKeyRotation.due(log, now: now())
            else { return nil }
            try requireManager(log)
            let held = Set(try dataKeys.recoveryKeys(dataAccount: accountID).map(\.kid))
            guard listed.allSatisfy(held.contains) else { throw AstationKeyRotationError.keysMissing }
            let new = try dataKeys.generate()
            guard !held.contains(new.kid) else { throw AtemIdentityError.invalidState }
            try persist { $0.pendingDataKey = SavedKey(kid: new.kid, bytes: new.key,
                kids: RemoteKeyRotation.kids(new: new.kid, listed: listed, on: on), replaces: listed, silent: !manual) }
        }
        let kid = saved.pendingDataKey?.kid
        do { try await finishBackup(ownerPresent: manual) } catch AstationKeyRotationError.superseded {
            Log.info("[Keys] Another manager changed the key first; this Mac's rotation stopped")
            return nil
        }
        return kid
    }

    /// Rotation work a crash or a failed key-store write left: a key this Mac made whose `k_backup` committed but
    /// which isn't installed, or a rotation by rule not committed yet. `rotateKey(manual: false)` finishes it with
    /// no prompt, whether or not a rotation is still due.
    var unfinishedKey: Bool {
        guard let pending = saved.pendingDataKey else { return false }
        return pending.silent || membershipLog?.kBackup()?.kids.contains(pending.kid) == true
    }

    /// Another account operation holds the lock: a background step waits for the next poll.
    var isBusy: Bool { busy }

    /// Offers the key controller a committed kid it hasn't recorded (a crash or a failed write after the install).
    func announceCommittedKey() {
        guard let kid = saved.unannouncedKid, onKeyCommitted?(kid) == true else { return }
        do { try persist { $0.unannouncedKid = nil } } catch {
            Log.warn("[Keys] Key \(kid)'s announcement couldn't be cleared; it is offered again")
        }
    }

    func exportedKit() async throws -> RemoteRecoveryKit {
        try await setup(backup: .allowEmptyGenesis)
    }

    var securitySetupComplete: Bool {
        get throws {
            guard !saved.entries.isEmpty else { return false }
            if saved.restoreKit != nil { return true }
            return try loadBootstrap()?.recoveryIsSaved == true
        }
    }

    func pairingKeys(nonce: Data) async throws -> AtemVerifyKeys {
        let kit = try await setup(backup: .allowEmptyGenesis)
        let log = try await refreshedLog(genesis: kit.genesisHash)
        let keys = try identity.remotePublicKeys()
        try requireManager(log)
        return AtemVerifyKeys(signPub: keys.signing, encPub: keys.encryption,
            recoverySignPub: log.recoveryKey().raw, nonce: nonce, genesisHash: kit.genesisHash, accountID: log.accountId())
    }

    func prepareHost(commit: RemotePairingCommit, reveal: RemotePairingReveal, keys: AtemVerifyKeys) async throws -> SignRequest {
        try begin(); defer { busy = false }
        try reveal.verifyHostKey(commit: commit, keys: keys.remote())
        try requireNoPendingRemoval()
        guard saved.serviceApproval == nil, saved.serviceRemoval == nil else { throw RemoteRecoveryError.busy }
        guard let genesis = keys.genesisHash else { throw AtemIdentityError.invalidState }
        let log = try await refreshedLog(genesis: genesis)
        try requireManager(log)
        guard log.host(hostId: commit.context.hostID).map({ $0.hostTrustGen < commit.hostTrustGeneration }) ?? true else {
            throw AstationHostEnrollmentError.generationNotAdvanced
        }
        if let checkpoint = saved.publication {
            publication = nil
            publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: log.genesisHash(), now: now(), persist: { [unowned self] bytes in try self.persist { $0.publication = bytes } })
            if let body = saved.hostBody, let outstanding = try publication?.outstanding(),
               try !archiveInvalidHostDraft(body: body, outstanding: outstanding, checkpoint: checkpoint,
                   log: log, hostID: commit.context.hostID) {
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: managerID)
                let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
                let host = object?["host"] as? [String: Any]
                let key = host?["host_key"] as? [String: Any]
                guard host?["host_id"] as? String == commit.context.hostID,
                      (host?["host_trust_gen"] as? NSNumber)?.uint64Value == commit.hostTrustGeneration,
                      key?["pub"] as? String == reveal.hostChannelPublicKey.base64URLEncodedString(),
                      reveal.machineMatches(host) else {
                    throw RemoteRecoveryError.requiresReview
                }
                return request
            }
            publication = nil
        }
        let publisher = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in try self.persist { $0.publication = bytes } })
        publication = publisher
        let body = try publisher.prepareHost(commit: commit,
            hostChannelKey: PublicKeyData(alg: .ed25519, raw: reveal.hostChannelPublicKey), machine: reveal.machine,
            signer: managerID, signedAt: now().wallMs)
        try persist { $0.hostBody = body }
        return try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: managerID)
    }

    private func archiveInvalidHostDraft(body: String, outstanding: AppendRequest, checkpoint: Data,
        log: MembershipLog, hostID: String) throws -> Bool {
        guard try signedObjectInfo(json: outstanding.entryJson).bodyJcs == body else { throw RemoteRecoveryError.requiresReview }
        if try log.entries().contains(where: { try signedObjectInfo(json: $0).entryHash == outstanding.entryHash }) {
            try persist { $0.publication = nil; $0.hostBody = nil }
            publication = nil
            return true
        }
        let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let host = object?["host"] as? [String: Any]
        guard object?["action"] as? String == "add_host", object?["signer"] as? String == managerID,
              host?["host_id"] as? String == hostID, let generation = host?["host_trust_gen"] as? NSNumber,
              let currentHost = log.host(hostId: hostID), generation.uint64Value <= currentHost.hostTrustGen,
              outstanding.expected == log.head(), try signedObjectInfo(json: outstanding.entryJson).bodyJcs == body else { return false }
        let evaluation = try log.snapshot().extend(entries: [outstanding.entryJson], now: now())
        guard evaluation.appended == 0, case .invalid(_, let code) = evaluation.stop,
              code == "host_trust_gen_not_increasing" else { return false }
        guard (saved.supersededHostPublications?.count ?? 0) < 16 else { throw RemoteRecoveryError.requiresReview }
        // Only the anchored verifier can prove this signed draft invalid.
        // Preserve its evidence before preparing a higher-generation replacement.
        let evidence = try PropertyListEncoder().encode(["publication": checkpoint, "body": Data(body.utf8)])
        try persist {
            $0.supersededHostPublications = ($0.supersededHostPublications ?? []) + [evidence]
            $0.publication = nil; $0.hostBody = nil
        }
        publication = nil
        return true
    }

    func commitHost(request: SignRequest, confirmedAt: UInt64, current: () -> Bool) async throws -> [String] {
        try begin(); defer { busy = false }
        return try await publishHost(request: request, confirmedAt: confirmedAt, current: current)
    }

    private func publishHost(request: SignRequest, confirmedAt: UInt64, current: () -> Bool) async throws -> [String] {
        guard current(), let publication, let body = saved.hostBody,
              request == (try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: managerID)),
              let genesis = try currentKit()?.genesisHash else { throw RemoteChannelError.staleLink }
        let signer = try await confirmed(request, at: confirmedAt)
        guard current() else { throw RemoteChannelError.staleLink }
        let entry = try publication.sign(provider: signer, keyID: managerID)
        switch try await http.append(genesisHash: genesis, request: entry) {
        case .stored:
            guard case .committed = try publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
        case .conflict(let page):
            _ = try publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
            try commitLog(publication.committedLog()) { $0.publication = nil; $0.hostBody = nil }
            self.publication = nil
            throw RemoteRecoveryError.confirmationRequired
        }
        let committed = try publication.committedLog()
        let entries = committed.entries()
        try commitLog(committed) { $0.publication = nil; $0.hostBody = nil }
        self.publication = nil
        guard current() else { throw RemoteChannelError.staleLink }
        return entries
    }

    /// The draft of a pairing that ended goes unless it was signed: now, or once the operation under way ends.
    func cancelUnsignedHost(request: SignRequest) {
        cancelledHost = request.bodyJson
        dropCancelledHost()
    }

    private func dropCancelledHost() {
        guard !busy, let body = cancelledHost else { return }
        cancelledHost = nil
        guard saved.hostBody == body else { return }
        do { if let draft = try hostDraft(), draft.entry == nil { try dropHostDraft() } } catch {
            Log.warn("[Recovery] The draft of a cancelled pairing couldn't be dropped: \(error.localizedDescription)")
        }
    }

    /// A pairing that isn't finished, with its entry once that is signed and can still be sent.
    private func hostDraft() throws -> (publication: RemoteMembershipPublication, entry: AppendRequest?)? {
        guard saved.hostBody != nil, let checkpoint = saved.publication, let kit = try currentKit() else { return nil }
        let draft = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: kit.genesisHash, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.publication = bytes }
            })
        publication = draft
        return (draft, draft.requiresRefresh ? nil : try draft.outstanding())
    }

    private func dropHostDraft() throws {
        try persist { $0.publication = nil; $0.hostBody = nil }
        publication = nil
    }

    /// A pairing that isn't finished holds up no other change. Its entry is sent first when the owner's confirmation
    /// signed it and it is still the list's next one: the answer is the head it followed and the one it made. Else its
    /// draft goes.
    @discardableResult
    private func settleHostDraft(current: () -> Bool) async throws -> (before: LogHead, after: LogHead)? {
        guard let draft = try hostDraft() else { return nil }
        guard current() else { throw RemoteChannelError.staleLink }
        guard let entry = draft.entry, let kit = try currentKit() else { try dropHostDraft(); return nil }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        guard current() else { throw RemoteChannelError.staleLink }
        guard entry.expected == log.head(),
              try log.snapshot().extend(entries: [entry.entryJson], now: now()).appended == 1 else {
            try dropHostDraft()
            return nil
        }
        var sent = false
        switch try await http.append(genesisHash: kit.genesisHash, request: entry) {
        case .stored:
            guard case .committed = try draft.publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            sent = true
        case .conflict(let page):
            _ = try draft.publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
        }
        let committed = try draft.publication.committedLog()
        try commitLog(committed) { $0.publication = nil; $0.hostBody = nil }
        publication = nil
        guard current() else { throw RemoteChannelError.staleLink }
        return sent ? (entry.expected, committed.head()) : nil
    }

    func prepareHostApproval(commit: RemotePairingCommit, reveal: RemotePairingReveal,
        keys: AtemVerifyKeys, includeMessagingKey: Bool = false) async throws -> AtemPairingMembershipApproval {
        let host = try await prepareHost(commit: commit, reveal: reveal, keys: keys)
        do {
            let review = try RemotePairingMembershipReview(addHost: host, commit: commit, keys: keys.remote(), reveal: reveal)
            return AtemPairingMembershipApproval(review: review, includesEncryptionKey: includeMessagingKey)
        } catch {
            cancelUnsignedHost(request: host)
            throw error
        }
    }

    func commitHost(approval: AtemPairingMembershipApproval, confirmedAt: UInt64, current: () -> Bool) async throws -> [String] {
        try begin(); defer { busy = false }
        let review = approval.review
        let hostEntries = try await publishHost(request: review.addHost, confirmedAt: confirmedAt, current: current)
        guard approval.includesEncryptionKey, let genesis = membershipLog?.genesisHash() else {
            return hostEntries
        }
        do {
            let log = try await refreshedLog(genesis: genesis)
            guard current(), !Task.isCancelled, log.entries() == hostEntries, saved.pendingPairingKey == nil else {
                return hostEntries
            }
            try requireManager(log)
            let body = try log.draftEntry(signer: managerID, signedAt: review.signedAt, actionJson: review.keyAction)
            guard body == review.encryptionKey.bodyJson else { throw RemoteRecoveryError.requiresReview }
            // The core holds no host key for the device check, so it follows the host's entry at once.
            let entry = try await publishHostMembership(review.encryptionKey, log: log, confirmedAt: confirmedAt, current: current)
            return hostEntries + [entry]
        } catch {
            Log.warn("[Pairing] Device enrolled; its messaging key still needs confirmation or delivery")
        }
        return hostEntries
    }

    private func publishHostMembership(_ request: SignRequest, log: MembershipLog, confirmedAt: UInt64,
        checked: RemoteDeviceCheck.Pass? = nil, current: () -> Bool) async throws -> String {
        guard let body = request.bodyJson, saved.pendingPairingKey == nil, current(), !Task.isCancelled else {
            throw RemoteRecoveryError.requiresReview
        }
        let provider = AstationMembershipKeyProvider(identity: identity, keyID: managerID,
            publicKey: try identity.remotePublicKeys(create: false).signing,
            authorizeNewMembership: checked.map { pass in { _ in try pass.require(log) } })
        let signer = try RemoteConfirmedSigner(provider: provider, request: request, confirmedAt: confirmedAt,
            now: { Self.clock().monoMs })
        ownerAnswers[body] = confirmedAt
        let writer = EntryPublisher()
        try writer.prepare(log: log, bodyJson: body)
        let append = try writer.sign(provider: signer, keyId: managerID, cosignKit: nil)
        let pending = PendingPairingKey(station: relayURL, genesis: log.genesisHash(), entry: append.entryJson,
            hash: append.entryHash, previous: append.expected.hash, sequence: append.expected.seq)
        try persist { $0.pendingPairingKey = pending }
        do { try await reconcilePairingKey(pending, log: log) }
        catch {
            guard current(), !Task.isCancelled, !uncertain, saved.pendingPairingKey != nil else { throw error }
            try await reconcilePairingKey(pending, log: log)
        }
        guard let entry = log.entriesAfter(seq: append.expected.seq).first,
              try signedObjectInfo(json: entry).entryHash == append.entryHash else { throw RemoteRecoveryError.requiresReview }
        return entry
    }

    /// Signs a project change, after the messaging key of each host in `keys`. One answer of the owner covers the
    /// batch: `confirm` gives its time, or nil when they declined. The whole batch waits for the device check, so
    /// the owner is asked and a key is signed only once it passed. Gives the list the project's own entry follows.
    /// The owner declining throws `CancellationError`, and a list that moved since `expected` `StaleRevision`.
    func signProject(_ change: RemoteMessagingProjectChange, adding keys: [RemotePairingHostKey], expected: LogHead,
        reach: ReachHosts, current: @escaping () -> Bool, confirm: () async -> UInt64?) async throws -> MembershipLog {
        try begin(); defer { busy = false }
        try requireNoPendingRemoval()
        let pairing = try await settleHostDraft(current: current)
        guard current(), let kit = try currentKit(),
              saved.publication == nil, saved.restore == nil else { throw RemoteRecoveryError.requiresReview }
        // What the owner saw at `expected` holds: only the pairing's own entry came after it.
        var head = pairing.map { $0.before == expected ? $0.after : expected } ?? expected
        func latest() async throws -> MembershipLog {
            let log = try await refreshedLog(genesis: kit.genesisHash)
            guard log.head() == head else { throw StaleRevision() }
            try requireManager(log, createKeys: false)
            guard await stationOffersHostMessaging(), current(), !Task.isCancelled else { throw RemoteRecoveryError.requiresReview }
            return log
        }
        do {
            var log = try await latest()
            let time = now().wallMs
            // The core takes a messaging project before its hosts' keys are on the list.
            let draft: String
            switch change {
            case .set(let project): draft = try projectSetAction(project: project, signedAt: time)
            case .remove: draft = try change.action(in: log, signedAt: time)
            }
            var pass: RemoteDeviceCheck.Pass?
            if let need = try membershipRequiredVersion(bodyJson: log.draftEntry(signer: managerID, signedAt: time, actionJson: draft)) {
                pass = try await devicePass(need, in: log, reach: reach, current: current)
            }
            var actions: [(MembershipLog, UInt64) throws -> String] = keys.map { key in { try key.initialAction(in: $0, signedAt: $1) } }
            actions.append { try change.action(in: $0, signedAt: $1) }
            var before = log
            for action in actions {
                let stamp = now().wallMs, json = try action(log, stamp)
                guard try log.checkChange(actionJson: json, nowMs: stamp) == nil else { throw RemoteRecoveryError.requiresReview }
                let body = try log.draftEntry(signer: managerID, signedAt: stamp, actionJson: json)
                guard let confirmedAt = await confirm() else { throw CancellationError() }
                log = try await latest()
                let need = try membershipRequiredVersion(bodyJson: body)
                if let need { pass = try await devicePass(need, in: log, earlier: pass, reach: reach, current: current) }
                before = log.snapshot()
                _ = try await publishHostMembership(RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: managerID),
                    log: log, confirmedAt: confirmedAt, checked: need == nil ? nil : pass, current: current)
                head = log.head()
            }
            return before
        } catch {
            if !(error is CancellationError), committedHead != head { throw StaleRevision() }
            throw error
        }
    }

    private func reconcilePairingKey(_ pending: PendingPairingKey, log: MembershipLog) async throws {
        try requireDurableRecoveryCheckpoint()
        guard pending.genesis == log.genesisHash(),
              log.frozen() == nil, pending.sequence >= 1, pending.sequence <= log.head().seq,
              try signedObjectInfo(json: log.entries()[Int(pending.sequence - 1)]).entryHash == pending.previous,
              try signedObjectInfo(json: pending.entry).entryHash == pending.hash else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
        if log.head().seq == pending.sequence {
            guard pending.station == relayURL else { throw RemoteRecoveryError.requiresReview }
            let candidate = log.snapshot()
            let change = try candidate.extend(entries: [pending.entry], now: now())
            guard change.appended == 1, change.stop == nil else { throw RemoteRecoveryError.invalidCheckpoint }
            switch try await http.append(genesisHash: pending.genesis, request: pending.append) {
            case .stored:
                try requireDurableRecoveryCheckpoint()
                let applied = try log.extend(entries: [pending.entry], now: now())
                guard applied.appended == 1, applied.stop == nil else { throw RemoteRecoveryError.requiresReview }
            case .conflict:
                try await RemoteMembershipCheckpoint.refresh(log, from: http, now: now,
                    check: requireDurableRecoveryCheckpoint, commit: { try self.commitLog($0) })
                guard log.head().seq > pending.sequence else { throw RemoteRecoveryError.requiresReview }
            }
        }
        try commitLog(log) { $0.pendingPairingKey = nil }
    }

    private func deviceTransport() throws -> any RemoteDeviceEnrollmentTransport {
        guard let transport = http as? any RemoteDeviceEnrollmentTransport else {
            throw RemoteRecoveryTransportError.unavailable
        }
        return transport
    }

    private func managerAccessContext(current: () -> Bool) async throws -> (RemoteRecoveryHTTP, MembershipLog) {
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        guard let station = http as? RemoteRecoveryHTTP else { throw RemoteRecoveryTransportError.unavailable }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try identity.requireVerifierManager(log: log, memberID: managerID)
        return (station, log)
    }

    func managerAccessInbox(current: () -> Bool) async throws -> RemoteManagerInbox {
        try begin(); defer { busy = false }
        let (station, log) = try await managerAccessContext(current: current)
        return try await station.managerAccessInbox(log: log, manager: managerID) {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
    }

    /// The committed list when it names this Mac a current manager. Reads no network and needs no `busy`. An
    /// unreadable identity throws, so a locked key store isn't taken for a demotion.
    private func committedManagerLog() throws -> MembershipLog? {
        guard !uncertain, let log = membershipLog?.snapshot() else { return nil }
        return try managingLog(log)
    }

    /// `log` when it is this account's list and names this Mac a current manager.
    private func managingLog(_ log: MembershipLog) throws -> MembershipLog? {
        guard let kit = try currentKit(), log.genesisHash() == kit.genesisHash, log.frozen() == nil,
              let member = log.member(deviceId: managerID), member.kind == "native", member.status == .active,
              member.roles.contains("manage") else { return nil }
        try identity.requireVerifierManager(log: log, memberID: managerID)
        return log
    }

    /// Presence and seen are routing hints that Station checks against its own list, so they're signed at the
    /// committed list without holding `busy`.
    func reportManagerPresence(active: Bool, current: () -> Bool) async throws -> Bool {
        guard let station = http as? RemoteRecoveryHTTP, let log = try committedManagerLog() else { return false }
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try await station.reportManagerPresence(log: log, device: managerID, active: active, at: now().wallMs) { input in
            try self.identity.signManagerReport(input, log: log, managerID: self.managerID)
        }
        return true
    }

    func reportManagerSeen(_ review: RemoteManagerAccessReview, current: () -> Bool) async throws {
        guard let station = http as? RemoteRecoveryHTTP, review.manager == managerID,
              let log = try committedManagerLog() else { throw RemoteRecoveryError.requiresReview }
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try await station.reportManagerSeen(review, log: log, at: now().wallMs) { input in
            try self.identity.signManagerReport(input, log: log, managerID: self.managerID)
        }
    }

    /// The watcher's inbox read. Requests name the list head, so only a request at a newer head than the committed
    /// one needs the list read again. That read is optional work and never takes `busy`, so an operation the owner
    /// starts never waits for it or fails as busy. It reads into a copy and commits it only when no operation holds
    /// `busy` and the checkpoint still holds the list it started from. A round that needs it while an operation
    /// holds `busy` skips.
    func managerRequestPoll(current: () -> Bool) async throws -> ManagerRequestPoll {
        guard let station = http as? RemoteRecoveryHTTP, let log = try committedManagerLog() else { return .notManager }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        do {
            return .init(try await station.managerAccessInbox(log: log, manager: managerID, check: check))
        } catch RemoteRecoveryError.requiresReview {}
        guard !busy else { return .busy }
        let (entries, membership) = (saved.entries, saved.membership)
        try await RemoteMembershipCheckpoint.refresh(log, from: http, now: now, check: {
            try check()
            try requireDurableRecoveryCheckpoint()
        }, commit: { _ in })
        try check()
        // Synchronous from the last check on, so no operation can start before the commit.
        if !busy, !uncertain, saved.entries == entries, saved.membership == membership, saved.pendingPairingKey == nil,
           saved.deviceReview == nil {
            try commitLog(log)
        }
        guard let latest = try managingLog(log) else { return .notManager }
        return .init(try await station.managerAccessInbox(log: latest, manager: managerID, check: check))
    }

    /// Approval also publishes `manage` and the sealed handoff, under the same owner confirmation when it is still fresh.
    func decideManagerAccess(_ review: RemoteManagerAccessReview, code: String?, current: () -> Bool,
        confirm: () async throws -> Void) async throws -> RemoteManagerAccessState {
        try begin(); defer { busy = false }
        let (station, log) = try await managerAccessContext(current: current)
        guard review.manager == managerID else { throw AccountLoginError.changed }
        if let winner = try await station.managerAccessResult(for: review, log: log) {
            return try await finishApproval(winner, review: review, approving: code != nil, log: log, confirmedAt: nil,
                current: current)
        }
        guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
        let decision = try review.prepare(code: code, log: log, now: now().wallMs) { peer in
            try self.identity.managerRequestOpeningSecret(peer: peer, managerID: self.managerID, log: log)
        }
        if code != nil { try preparePromotion(target: review.target, log: log) }
        var finished = false
        defer { if !finished { try? discardUnsignedPromotion() } }
        try await confirm()
        let confirmedAt = Self.clock().monoMs
        let (_, latest) = try await managerAccessContext(current: current)
        guard latest.head() == log.head(), latest.genesisHash() == log.genesisHash() else {
            throw RemoteRecoveryError.requiresReview
        }
        var result: RemoteManagerAccessState
        if let winner = try await station.managerAccessResult(for: review, log: latest) { result = winner }
        else {
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            guard now().wallMs < review.expires else { throw RemoteDeviceEnrollmentTransportError.closed }
            let signature = try identity.signManagerAccessDecision(decision, log: latest)
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            result = try await station.submitManagerDecision(decision, for: review, signature: signature, log: latest)
        }
        // Any current manager may publish the role once a request is approved, whichever manager won.
        guard result == .approved, code != nil, !Self.promoted(review.target, in: latest) else {
            return try finishedApproval(result, review: review, log: latest)
        }
        finished = true
        try await completePromotion(confirmedAt: confirmedAt, current: current)
        return result
    }

    private static func promoted(_ target: String, in log: MembershipLog) -> Bool {
        guard let member = log.member(deviceId: target) else { return false }
        return member.kind == "native" && member.status == .active && member.roles.contains("manage")
    }

    /// An approval can win without its role entry: a reply lost on the way back, or another manager whose
    /// publish failed. An approving owner adds the role here, so the reviewer never reports a manager the list
    /// doesn't name.
    private func finishApproval(_ winner: RemoteManagerAccessState, review: RemoteManagerAccessReview, approving: Bool,
        log: MembershipLog, confirmedAt: UInt64?, current: () -> Bool) async throws -> RemoteManagerAccessState {
        guard winner == .approved, approving, !Self.promoted(review.target, in: log) else {
            return try finishedApproval(winner, review: review, log: log)
        }
        // An open offer's entry is sent only on that offer's own acceptance.
        guard saved.managerPromotion?.offer == nil else { throw RemoteRecoveryError.busy }
        if saved.managerPromotion?.target != review.target {
            guard review.head == log.head().hash else {
                throw RemoteManagerReviewError.notFinished(name: review.name,
                    reason: "The device list changed before its manager access was added.")
            }
            try preparePromotion(target: review.target, log: log)
        }
        try await completePromotion(confirmedAt: confirmedAt, current: current)
        return winner
    }

    /// A denial never adds the role, so losing to an approval without it is reported, not called a new manager.
    private func finishedApproval(_ result: RemoteManagerAccessState, review: RemoteManagerAccessReview,
        log: MembershipLog) throws -> RemoteManagerAccessState {
        guard result == .approved, !Self.promoted(review.target, in: log) else { return result }
        throw RemoteManagerReviewError.alreadyApproved(name: review.name)
    }

    var pendingManagerPromotion: String? { saved.managerPromotion?.target }

    /// The device an open manager offer waits on.
    var managerOfferTarget: String? { saved.managerPromotion.flatMap { $0.offer == nil ? nil : $0.target } }

    /// Finishes a promotion interrupted after its approval, without asking to approve again. An offer is finished
    /// only once its target has accepted.
    func resumeManagerPromotion(current: () -> Bool) async throws -> String? {
        try begin(); defer { busy = false }
        guard let target = saved.managerPromotion?.target else { return nil }
        if saved.managerPromotion?.offer != nil {
            _ = try await settleManagerOffer(withdraw: false, current: current)
            return target
        }
        _ = try await managerAccessContext(current: current)
        try await completePromotion(confirmedAt: nil, current: current)
        return target
    }

    /// The devices this Mac can offer manager access to, from the refreshed list.
    func managerOfferCandidates(current: () -> Bool) async throws -> [String] {
        try begin(); defer { busy = false }
        let (_, log) = try await managerAccessContext(current: current)
        return RemoteManagerOffer.candidates(in: log, manager: managerID)
    }

    /// Offers manager access to `target` after `confirm`, the owner's device authentication. The `set_roles` entry is
    /// signed under the same confirmation and kept here; it is sent only after the target's signed acceptance.
    func offerManagerAccess(to target: String, name: String, current: () -> Bool,
        confirm: () async throws -> Void) async throws -> ManagerOfferStatus {
        try begin(); defer { busy = false }
        guard saved.managerPromotion == nil else { throw RemoteRecoveryError.busy }
        let (station, log) = try await managerAccessContext(current: current)
        let body = try RemoteManagerOffer.draft(station: station.controlStationOrigin, log: log, manager: managerID,
            target: target, name: name, now: now().wallMs)
        try preparePromotion(target: target, log: log, offer: true)
        var sent = false
        defer { if !sent { try? discardManagerOffer() } }
        try await confirm()
        let confirmedAt = Self.clock().monoMs
        guard current(), !Task.isCancelled, let promotion = saved.managerPromotion, let publisher = publication else {
            throw AccountLoginError.changed
        }
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: promotion.body, keyID: managerID)
        _ = try publisher.sign(provider: try await confirmed(request, at: confirmedAt), keyID: managerID)
        let signature = try identity.signManagerOffer(RemoteManagerOffer.signingInput(body), log: log, managerID: managerID)
        let offer = try RemoteManagerOffer.signed(body, signature: signature, log: log)
        try persist { $0.managerPromotion?.offer?.signed = offer }
        sent = true
        do { try await station.publishManagerOffer(offer, log: log) }
        catch let error as RemoteManagerOfferError {
            try discardManagerOffer()
            throw error
        } catch RemoteDeviceEnrollmentTransportError.conflict {
            try discardManagerOffer()
            return .changed(target)
        }
        return .waiting(target: target, expires: offer.expires)
    }

    /// Reads the open offer's answer and finishes or discards it. A lost PUT is sent again while the offer can still
    /// be answered.
    func managerOfferStatus(current: () -> Bool) async throws -> ManagerOfferStatus {
        try begin(); defer { busy = false }
        return try await settleManagerOffer(withdraw: false, current: current)
    }

    /// Withdraws the open offer. If the target accepted first, the acceptance stands and the promotion finishes.
    func withdrawManagerOffer(current: () -> Bool) async throws -> ManagerOfferStatus {
        try begin(); defer { busy = false }
        return try await settleManagerOffer(withdraw: true, current: current)
    }

    private func settleManagerOffer(withdraw: Bool, current: () -> Bool) async throws -> ManagerOfferStatus {
        guard let promotion = saved.managerPromotion, let progress = promotion.offer else { return .none }
        let target = promotion.target
        guard let offer = progress.signed else {
            try discardManagerOffer()
            return .none
        }
        let (station, log) = try await managerAccessContext(current: current)
        if !progress.accepted {
            var outcome: RemoteManagerOffer.Outcome?
            do {
                do { outcome = try await station.managerOfferOutcome(offer, log: log) }
                catch RemoteDeviceEnrollmentTransportError.notFound where now().wallMs < offer.expires {
                    outcome = try await station.publishManagerOffer(offer, log: log)
                }
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
                if outcome == nil, withdraw {
                    outcome = try await station.withdrawManagerOffer(offer, manager: managerID, log: log) { input in
                        try self.identity.signManagerOffer(input, log: log, managerID: self.managerID)
                    }
                }
            } catch RemoteDeviceEnrollmentTransportError.closed {
                try discardManagerOffer()
                return .expired(target)
            } catch RemoteDeviceEnrollmentTransportError.notFound {
                try discardManagerOffer()
                return .expired(target)
            } catch RemoteDeviceEnrollmentTransportError.conflict {
                try discardManagerOffer()
                return .changed(target)
            }
            switch outcome {
            case nil: return .waiting(target: target, expires: offer.expires)
            case .declined?:
                try discardManagerOffer()
                return .declined(target)
            case .withdrawn?:
                try discardManagerOffer()
                return .withdrawn(target)
            case .accepted?:
                try persist { $0.managerPromotion?.offer?.accepted = true }
            }
        }
        do { try await completePromotion(confirmedAt: nil, current: current) }
        catch RemoteRecoveryError.requiresReview {
            // Another list change took the offer's place before the role was added; its entry can't apply now.
            try discardManagerOffer()
            guard saved.managerPromotion == nil else { throw RemoteRecoveryError.requiresReview }
            return .changed(target)
        }
        return .added(target)
    }

    /// Drops an offer whose role entry was never sent: one not accepted, or one whose entry lost its place.
    private func discardManagerOffer() throws {
        guard let promotion = saved.managerPromotion, let progress = promotion.offer else { return }
        if progress.accepted, let checkpoint = saved.publication, let kit = try currentKit() {
            let candidate = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: kit.genesisHash, now: now(), persist: { _ in })
            guard try candidate.outstanding() == nil else { return }
        }
        try persist { $0.publication = nil; $0.managerPromotion = nil }
        publication = nil
    }

    /// Mac-level manager capabilities: a promoted device can also launch and control agents.
    static func promotedRoles(_ roles: [String]) -> [String] {
        Array(Set(roles).union(["control", "manage", "view"])).sorted()
    }

    private func preparePromotion(target: String, log: MembershipLog, offer: Bool = false) throws {
        try requireNoPendingRemoval()
        guard saved.publication == nil, saved.managerPromotion == nil, publication == nil,
              saved.hostBody == nil, saved.serviceApproval == nil, saved.serviceRemoval == nil else {
            throw RemoteRecoveryError.busy
        }
        guard target != managerID, log.frozen() == nil, let member = log.member(deviceId: target),
              member.kind == "native", member.status == .active, !member.roles.contains("manage"),
              member.authKey.alg == .p256, member.encKey?.alg == .x25519 else {
            throw RemoteRecoveryError.requiresReview
        }
        // A promoted manager reads the mode as Off when the list has no k_backup, so every
        // key this Mac holds must be backed up before another manager can pair hosts.
        let keys = try dataKeys.recoveryKeys(dataAccount: accountID)
        guard saved.pendingDataKey == nil, saved.backup == nil,
              keys.isEmpty || log.kBackup()?.kids == keys.map(\.kid) else {
            throw ManagerPromotionError.backupIncomplete
        }
        let roles = Self.promotedRoles(member.roles)
        let action = String(decoding: try JSONSerialization.data(withJSONObject:
            ["action": "set_roles", "device_id": target, "roles": roles], options: [.sortedKeys]), as: UTF8.self)
        let stamp = now().wallMs
        guard try log.checkChange(actionJson: action, nowMs: stamp) == nil else { throw RemoteRecoveryError.requiresReview }
        let promotion = ManagerPromotion(target: target, roles: roles,
            body: try log.draftEntry(signer: managerID, signedAt: stamp, actionJson: action),
            offer: offer ? ManagerOfferProgress() : nil)
        let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
            try self.persist { $0.publication = bytes; $0.managerPromotion = promotion }
        })
        guard try candidate.prepare(actionJSON: action, signer: managerID, signedAt: stamp) == promotion.body else {
            try discardUnsignedPromotion()
            throw RemoteRecoveryError.requiresReview
        }
        publication = candidate
    }

    private func discardUnsignedPromotion() throws {
        guard saved.managerPromotion != nil else { return }
        if saved.managerPromotion?.offer != nil { return try discardManagerOffer() }
        if let checkpoint = saved.publication, let kit = try currentKit() {
            let candidate = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: kit.genesisHash, now: now(), persist: { _ in })
            guard try candidate.outstanding() == nil else { return }
        }
        try persist { $0.publication = nil; $0.managerPromotion = nil }
        publication = nil
    }

    /// Publishes the reviewed `set_roles`, reusing a saved signature after a lost reply, then the handoff.
    private func completePromotion(confirmedAt: UInt64?, current: () -> Bool) async throws {
        guard let promotion = saved.managerPromotion, let checkpoint = saved.publication,
              let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let publisher = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: kit.genesisHash, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.publication = bytes }
            })
        publication = publisher
        var log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        func promoted(_ log: MembershipLog) -> Bool {
            guard let member = log.member(deviceId: promotion.target) else { return false }
            return member.kind == "native" && member.status == .active && member.roles.contains("manage")
        }
        if !promoted(log) {
            if log.head() != publisher.head {
                _ = try publisher.relayConflict(head: log.head(), entries: log.entriesAfter(seq: publisher.head.seq),
                    more: false, now: now())
            }
            if publisher.requiresRefresh, try publisher.outstanding() == nil {
                // The list moved before signing. Review the role change again at the new head.
                try discardUnsignedPromotion()
                throw RemoteRecoveryError.requiresReview
            }
            let append: AppendRequest
            if let retry = try publisher.outstanding() { append = retry }
            else {
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: promotion.body, keyID: managerID)
                let fresh = confirmedAt.flatMap { time in Self.clock().monoMs < time + 25_000 ? time : nil }
                let signer = try await confirmed(request, at: fresh)
                guard current(), !Task.isCancelled else { throw RemoteRecoveryError.confirmationRequired }
                append = try publisher.sign(provider: signer, keyID: managerID)
            }
            switch try await http.append(genesisHash: kit.genesisHash, request: append) {
            case .stored:
                guard case .committed = try publisher.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            case .conflict(let page):
                _ = try publisher.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
            }
            try commitLog(publisher.committedLog())
            log = try await refreshedLog(genesis: kit.genesisHash)
            guard promoted(log) else { throw RemoteRecoveryError.requiresReview }
        }
        try await handOff(to: promotion.target, log: log, marker: handoffMarker(log),
            handover: custodyHandover?(log, false) ?? nil, credentials: credentialKeys?(log) ?? nil)
        try persist { $0.publication = nil; $0.managerPromotion = nil }
        publication = nil
    }

    /// Hands the current keys again to every other native manager whose copy may be out of date, such as
    /// after rotating the account key or a change of this Mac's credential keys, and tries again a handoff that
    /// left custody copies out.
    func refreshManagerHandoffs(current: () -> Bool) async throws {
        try begin(); defer { busy = false }
        let (_, log) = try await managerAccessContext(current: current)
        let marker = handoffMarker(log)
        var handover: RemoteCustodyHanding?
        var credentials: RemoteCredentialKeySet?
        var handoverRead = false
        for target in otherManagers(log) {
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            if let sent = sentManagerHandoffs[target], sent.marker == marker, sent.complete { continue }
            if !handoverRead {
                try requireListedKeys(log)
                // Read once for every target at this head.
                handover = try await custodyHandover?(log, false) ?? nil
                credentials = await credentialKeys?(log) ?? nil
                handoverRead = true
                guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            }
            do {
                try await handOff(to: target, log: log, marker: marker, handover: handover, credentials: credentials)
            } catch RemoteDeviceEnrollmentTransportError.conflict {
                // Another manager handed off at a newer head.
                sentManagerHandoffs[target] = .init(marker: marker, carried: "", complete: true)
            }
        }
    }

    /// The watcher's key round: hands the keys to each other manager not handed to yet at the committed head, or
    /// since this Mac's credential keys changed, so a manager that lacks them gets them while Astation runs. It
    /// reads no list and never takes `busy` itself, so an operation the owner starts never waits for it; a round
    /// skips while one runs or waits. Only a round with a handoff to send reads this Mac's credential keys, which
    /// refreshes the list as any credentials read does. A handoff that left custody copies out isn't read again
    /// here: the manager window does that.
    func sendManagerKeys(current: () -> Bool) async throws {
        guard http is RemoteRecoveryHTTP, let log = try committedManagerLog() else { return }
        let marker = handoffMarker(log)
        let owed = otherManagers(log).filter { sentManagerHandoffs[$0]?.marker != marker }
        guard !owed.isEmpty, idle else { return }
        try requireListedKeys(log)
        let handover = try await custodyHandover?(log, true) ?? nil
        let credentials = await credentialKeys?(log) ?? nil
        for target in owed {
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            // Synchronous from here to the handoff's PUT, so the keys sealed are the ones this list commits.
            guard idle, membershipLog?.head().hash == log.head().hash else { return }
            do {
                try await handOff(to: target, log: log, marker: marker, handover: handover, credentials: credentials)
            } catch RemoteDeviceEnrollmentTransportError.conflict {
                sentManagerHandoffs[target] = .init(marker: marker, carried: "", complete: true)
            }
        }
    }

    /// This Mac's credential key set changed (the custodian's `keysChanged`): every other manager is owed a
    /// handoff again, which the key round or the manager window sends.
    func credentialKeysChanged() { credentialKeyChanges += 1 }

    /// The credential keys in the handoff the Station holds for this Mac, for its credential custodian. The handoff
    /// is verified against `log` and opened with this Mac's key, as a phone opens its own; one that doesn't verify
    /// or open brings none. Nothing of it is kept.
    func handedCredentialKeys(in log: MembershipLog) async throws -> [RemoteCredentialKeySet] {
        guard let station = http as? RemoteRecoveryHTTP,
              let handoff = try await station.managerHandoff(log: log, target: managerID) else { return [] }
        do {
            let keys = try identity.remotePublicKeys(create: false)
            let credentials = try handoff.credentials(log: log, device: managerID,
                authKey: PublicKeyData(alg: .p256, raw: keys.signing),
                encryptionKey: PublicKeyData(alg: .x25519, raw: keys.encryption)) { enc, ciphertext, info, aad in
                    try self.identity.openManagerHandoff(enc: enc, ciphertext: ciphertext, info: info, aad: aad, log: log,
                        managerID: self.managerID)
                }
            return credentials.map { [$0] } ?? []
        } catch {
            Log.warn("[Credentials] The manager handoff for this Mac wasn't used: \(error.localizedDescription)")
            return []
        }
    }

    /// No operation runs, and no list change or key waits to be signed, sent or reviewed.
    private var idle: Bool {
        !busy && !uncertain && saved.publication == nil && saved.backup == nil && saved.pendingDataKey == nil &&
            saved.pendingPairingKey == nil && saved.deviceReview == nil
    }

    /// The other native managers a handoff can be sealed to.
    private func otherManagers(_ log: MembershipLog) -> [String] {
        log.members().filter { $0.deviceId != managerID && $0.kind == "native" && $0.status == .active &&
            $0.roles.contains("manage") && $0.authKey.alg == .p256 }.map(\.deviceId)
    }

    /// A handoff replaces the one the Station holds for its target, whoever sealed it, so this Mac refreshes one
    /// only while it holds every key the newest `k_backup` lists.
    private func requireListedKeys(_ log: MembershipLog) throws {
        let held = Set(try dataKeys.recoveryKeys(dataAccount: accountID).map(\.kid))
        guard (log.kBackup()?.kids ?? []).allSatisfy(held.contains) else { throw AstationKeyRotationError.keysMissing }
    }

    /// A new key is a new k_backup, so the head says when a handoff's account keys are out of date. The count says
    /// when its credential keys may be: a round takes its marker before it reads them, so no change is missed.
    private func handoffMarker(_ log: MembershipLog) -> String { "\(log.head().hash)+\(credentialKeyChanges)" }

    /// Seals every account key, the custody copies and the credential keys this Mac holds to another manager, unless
    /// the last handoff this process sent it carried the same at this head. A copy left out is logged. Account
    /// states aren't handed: the target reads them from the Station.
    private func handOff(to target: String, log: MembershipLog, marker: String, handover: RemoteCustodyHanding?,
        credentials: RemoteCredentialKeySet?) async throws {
        guard let station = http as? RemoteRecoveryHTTP else { throw RemoteRecoveryTransportError.unavailable }
        try requireManager(log)
        let recovery = try dataKeys.recoveryKeys(dataAccount: accountID)
        let keys = recovery.map { AccountKey(kid: $0.kid, k: $0.key) }
        let checked = try handover?.bridges(to: target, log: log) ?? .none
        let fitted = try RemoteManagerHandoff.fit(checked.bridges, keys: keys, credentials: credentials)
        let custody = RemoteCustodyBridging(bridges: fitted.bridges, leftOut: checked.leftOut + fitted.leftOut)
        let sent = SentHandoff(marker: marker,
            carried: [log.head().hash, custody.digest, credentials?.digest ?? ""].joined(separator: "+"),
            complete: custodyHandover == nil || (handover != nil && custody.leftOut.isEmpty))
        if sentManagerHandoffs[target]?.carried == sent.carried {
            sentManagerHandoffs[target] = sent
            return
        }
        for refusal in custody.leftOut {
            Log.warn("[Custody] \(refusal.host)'s copy isn't handed to \(target): \(refusal.code)")
        }
        let handoff = try RemoteManagerHandoff.seal(log: log, signer: managerID, target: target,
            keys: keys, custody: custody.bridges, credentials: credentials) { input in
                try self.identity.signManagerHandoff(input, log: log, managerID: self.managerID)
            }
        try await station.publishManagerHandoff(handoff, log: log)
        sentManagerHandoffs[target] = sent
    }

    private func deviceSession(issuer: String, owner: String) throws -> RemoteDeviceEnrollmentSession {
        guard let checkpoint = saved.deviceEnrollment else { throw RemoteRecoveryError.notCommitted }
        return try RemoteDeviceEnrollmentSession(checkpoint: checkpoint, issuer: issuer, owner: owner,
            station: relayURL, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.deviceEnrollment = bytes }
            })
    }

    /// The QR remains in the native window and protected checkpoint, never the relay or Flutter.
    func startDeviceEnrollment(issuer: String, owner: String, roles: [String],
        current: () -> Bool) async throws -> RemoteDeviceEnrollmentInvitation {
        try begin(nativeDevice: true); defer { busy = false }
        try requireNoPendingRemoval()
        guard current(), let kit = try currentKit(), saved.hostBody == nil,
              saved.serviceApproval == nil, saved.serviceRemoval == nil,
              saved.publication == nil || saved.deviceReview != nil else { throw RemoteRecoveryError.busy }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireManager(log)
        var previous = try saved.deviceEnrollment.map { _ in try deviceSession(issuer: issuer, owner: owner) }
        if let expired = previous, now().wallMs >= expired.invitation.expires {
            try requireDiscardableDeviceReview(expired)
            try clearDeviceSetup()
            previous = nil
        }
        let session: RemoteDeviceEnrollmentSession
        if let previous {
            guard previous.invitation.roles == roles else { throw RemoteRecoveryError.requiresReview }
            session = previous
        } else {
            let invitation = try RemoteDeviceEnrollmentInvitation(issuer: issuer, owner: owner,
                station: relayURL, log: log, manager: managerID, roles: roles, now: now())
            session = try RemoteDeviceEnrollmentSession(invitation: invitation, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.deviceEnrollment = bytes }
            })
        }
        _ = try session.qrJSON(now: now())
        _ = try await deviceTransport().createEnrollment(session.invitation, now: now().wallMs)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        return session.invitation
    }

    func readDeviceEnrollment(issuer: String, owner: String, current: () -> Bool) async throws
        -> (request: RemoteDeviceEnrollmentRequest?, handedOff: Bool) {
        try begin(nativeDevice: true); defer { busy = false }
        guard current() else { throw RemoteChannelError.staleLink }
        let session = try deviceSession(issuer: issuer, owner: owner)
        let mailbox = try await deviceTransport().readEnrollment(session.invitation, now: now().wallMs)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        if let request = mailbox.request { _ = try session.bind(requestJSON: request.json(), now: now()) }
        if let response = mailbox.response {
            guard try session.matchesHandoff(response, now: now()) else { throw RemoteDeviceEnrollmentError.invalidProof }
        }
        return (mailbox.request, mailbox.response != nil)
    }

    /// Save the exact reviewed add in the same serialized writer used by host and service changes.
    func prepareDeviceEnrollment(issuer: String, owner: String, request: RemoteDeviceEnrollmentRequest,
        current: () -> Bool) async throws -> RemoteNativeEnrollment {
        try begin(nativeDevice: true); defer { busy = false }
        guard current(), saved.hostBody == nil, saved.serviceApproval == nil,
              saved.serviceRemoval == nil else { throw RemoteRecoveryError.busy }
        let session = try deviceSession(issuer: issuer, owner: owner)
        _ = try session.bind(requestJSON: request.json(), now: now())
        if let checkpoint = saved.deviceReview {
            let review = try JSONDecoder().decode(RemoteNativeEnrollment.self, from: checkpoint)
            guard review.deviceID == request.deviceID, review.requestID == session.invitation.id else {
                throw RemoteRecoveryError.requiresReview
            }
            return review
        }
        try requireNoPendingRemoval()
        guard saved.publication == nil else { throw RemoteRecoveryError.busy }
        let log = try await refreshedLog(genesis: session.invitation.genesis)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireManager(log)
        let review = try session.review(log: log, now: now())
        let context = try review.checkpoint()
        let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
            try self.persist { $0.publication = bytes; $0.deviceReview = context }
        })
        _ = try review.prepare(publication: candidate, managerID: managerID, now: now())
        publication = candidate
        return review
    }

    func approveDeviceEnrollment(_ review: RemoteNativeEnrollment, issuer: String, owner: String,
        current: @escaping () -> Bool, ownerPrompt: (Bool) async throws -> Void = { _ in }) async throws {
        try begin(nativeDevice: true); defer { busy = false }
        guard current(), saved.deviceReview == (try review.checkpoint()), let checkpoint = saved.publication else {
            throw RemoteChannelError.staleLink
        }
        let session = try deviceSession(issuer: issuer, owner: owner)
        _ = try session.qrJSON(now: now())
        if publication == nil {
            publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: review.genesisHash, now: now(), persist: { [unowned self] bytes in
                    try self.persist { $0.publication = bytes }
                })
        }
        guard let publication, publication.operationContext == (try review.checkpoint()) else {
            throw RemoteRecoveryError.requiresReview
        }
        var latest = try await refreshedLog(genesis: review.genesisHash)
        try requireManager(latest)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        if latest.head() != publication.head {
            _ = try publication.relayConflict(head: latest.head(), entries: latest.entriesAfter(seq: publication.head.seq), more: false, now: now())
        }
        let alreadyStored = try latest.entries().contains { try signedObjectInfo(json: $0).bodyJcs == review.bodyJSON }
        if !alreadyStored {
            guard !publication.requiresRefresh else { throw RemoteRecoveryError.requiresReview }
            let append: AppendRequest
            if let retry = try publication.outstanding() { append = retry }
            else {
                let signRequest = try RemoteConfirmedSigner.membershipRequest(bodyJSON: review.bodyJSON, keyID: managerID)
                try await ownerPrompt(true)
                guard await confirmOwner(signRequest) else { throw RemoteRecoveryError.confirmationRequired }
                let stamp = Self.clock().monoMs
                try await ownerPrompt(false)
                guard current(), !Task.isCancelled else {
                    throw RemoteRecoveryError.confirmationRequired
                }
                latest = try await refreshedLog(genesis: review.genesisHash)
                try requireManager(latest)
                guard current(), latest.head() == publication.head, !Task.isCancelled else {
                    throw RemoteRecoveryError.requiresReview
                }
                append = try review.sign(publication: publication, provider: provider(), managerID: managerID,
                    confirmedFingerprint: review.fingerprint, validationClock: now(), confirmedAt: stamp,
                    now: { Self.clock().monoMs }, current: current)
            }
            guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
            switch try await http.append(genesisHash: review.genesisHash, request: append) {
            case .stored:
                guard case .committed = try publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            case .conflict(let page):
                _ = try publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                try commitLog(publication.committedLog())
                throw RemoteRecoveryError.requiresReview
            }
            try commitLog(publication.committedLog())
        }
        latest = try await refreshedLog(genesis: review.genesisHash)
        try requireManager(latest)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        let keys = try dataKeys.recoveryKeys(dataAccount: accountID).map { AccountKey(kid: $0.kid, k: $0.key) }
        let response = try session.handoff(committedLog: latest, keys: keys, now: now())
        let mailbox = try await deviceTransport().readEnrollment(session.invitation, now: now().wallMs)
        guard current(), !Task.isCancelled, let request = mailbox.request,
              request.deviceID == review.deviceID else { throw RemoteChannelError.staleLink }
        _ = try session.bind(requestJSON: request.json(), now: now())
        let handoff = try RemoteDeviceEnrollmentHandoff(json: response, invitation: session.invitation, request: request, now: now())
        _ = try await deviceTransport().publishEnrollment(handoff, request: request, invitation: session.invitation, now: now().wallMs)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try persist { $0.publication = nil; $0.deviceReview = nil }
        self.publication = nil
    }

    /// Cancels setup carriage, not an already committed member. An uncertain signed append must be reconciled first.
    func cancelDeviceEnrollment(issuer: String, owner: String, current: () -> Bool) async throws {
        try begin(nativeDevice: true); defer { busy = false }
        guard current() else { throw RemoteChannelError.staleLink }
        let session = try deviceSession(issuer: issuer, owner: owner)
        try requireDiscardableDeviceReview(session)
        try session.cancel()
        try await deviceTransport().cancelEnrollment(session.invitation)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try clearDeviceSetup()
    }

    private func requireDiscardableDeviceReview(_ session: RemoteDeviceEnrollmentSession) throws {
        guard saved.deviceReview != nil else { return }
        guard let checkpoint = saved.publication else { throw RemoteRecoveryError.invalidCheckpoint }
        let candidate = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: session.invitation.genesis, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.publication = bytes }
            })
        guard try candidate.outstanding() == nil else { throw RemoteRecoveryError.requiresReview }
    }

    private func clearDeviceSetup() throws {
        let ownsPublication = saved.deviceReview != nil
        try persist {
            $0.deviceEnrollment = nil; $0.deviceReview = nil
            if ownsPublication { $0.publication = nil }
        }
        if ownsPublication { publication = nil }
    }

    func serviceMembership() async throws -> MembershipLog {
        try begin(); defer { busy = false }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        return log.snapshot()
    }

    /// A new Station receives the existing signed chain, never a new genesis or K.
    /// Signed replay is idempotent, so a lost reply can resume from its verified prefix.
    func connectAccountSecurity(current: () -> Bool, confirm: () async -> Bool) async throws {
        try begin(); defer { busy = false }
        try requireNoPendingRemoval()
        guard current(), let kit = try currentKit(), let retained = membershipLog,
              saved.publication == nil, saved.restore == nil else { throw RemoteRecoveryError.requiresReview }
        var log = retained.snapshot()
        try requireManager(log)
        guard !(try dataKeys.recoveryKeys(dataAccount: accountID)).isEmpty || saved.pendingDataKey != nil else {
            throw DataEncryptionKeyError.invalidKey
        }
        guard await confirm(), current(), !Task.isCancelled else { throw RemoteRecoveryError.confirmationRequired }
        do {
            let page = try await http.entries(genesisHash: kit.genesisHash, after: 0)
            guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
            if page.head.seq > log.head().seq {
                // A lost backup-append reply can leave this Station one entry ahead.
                // Verify and durably retain the extension before resuming its writer.
                log = try await refreshedLog(genesis: kit.genesisHash)
                try requireManager(log)
            }
        } catch RemoteRecoveryTransportError.recordNotFound {}
        try await RemoteRecoveryLogReplication.publish(log: log.snapshot(), transport: http, current: current)
        guard current() else { throw RemoteChannelError.staleLink }
        let latest = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(latest)
        try await finishBackup(current: current)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
    }

    func pendingServiceApproval() throws -> RemoteServiceApproval? {
        guard !uncertain else { throw RemoteRecoveryError.storageUncertain }
        return try saved.serviceApproval.map { try JSONDecoder().decode(RemoteServiceApproval.self, from: $0) }
    }

    enum ServiceApprovalProgress { case needsSignature, signed, recorded, needsReview }

    func serviceApprovalProgress(_ approval: RemoteServiceApproval, membership: MembershipLog) throws -> ServiceApprovalProgress {
        guard try pendingServiceApproval() == approval, let bytes = saved.publication,
              membership.accountId() == accountID, membership.genesisHash() == approval.genesisHash
        else { throw RemoteRecoveryError.invalidCheckpoint }
        // The live publisher owns the process-wide append slot. Only restore a
        // snapshot for inspection after restart, without writing it back.
        let stored = try publication ?? RemoteMembershipPublication(checkpoint: bytes, accountID: accountID,
            genesisHash: approval.genesisHash, now: now(), persist: { _ in })
        guard stored.operationContext == (try approval.checkpoint()) else { throw RemoteRecoveryError.invalidCheckpoint }
        let review = try RemoteServiceReview(approval: approval)
        guard !stored.requiresRefresh, membership.frozen() == nil else { return .needsReview }
        if membership.head().hash != review.predecessor {
            let recorded = try membership.entries().contains { try signedObjectInfo(json: $0).bodyJcs == approval.bodyJSON }
            return recorded ? .recorded : .needsReview
        }
        guard stored.head.hash == review.predecessor else { return .needsReview }
        if let request = try stored.outstanding() {
            guard try signedObjectInfo(json: request.entryJson).bodyJcs == approval.bodyJSON else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            return .signed
        }
        return .needsSignature
    }

    var sdkVerifierEnrollmentAvailable: Bool { enrollmentTestStation == relayURL }
    var hostMessagingTestEnrollment: Bool { sdkVerifierEnrollmentAvailable && hostSenderTestAccount == accountID }
    var hostMessagingEnrollmentAvailable: Bool {
        hostMessagingTestEnrollment || (hostMessagingStationGenesis != nil && hostMessagingStationGenesis == membershipLog?.genesisHash())
    }

    func stationOffersHostMessaging() async -> Bool {
        if hostSenderTestAccount != nil { return hostMessagingTestEnrollment }
        guard let station = http as? RemoteHostMessagingStation, station.controlStationOrigin == relayURL else { return false }
        return (try? await station.offersHostMessagingEnrollment()) == true
    }

    /// The committed list's binding at a Station that offers host messaging (the test hook included); nil if unread.
    func stationListBinding() async -> RemoteStationListBinding? {
        guard hostMessagingEnrollmentAvailable, let genesis = membershipLog?.genesisHash(),
              let station = http as? RemoteHostMessagingStation, station.controlStationOrigin == relayURL else { return nil }
        return try? await station.listBinding(genesisHash: genesis)
    }

    func prepareService(_ approval: RemoteServiceApproval) async throws {
        try begin(); defer { busy = false }
        if approval.sdkPublicKeyJSON != nil, !sdkVerifierEnrollmentAvailable { throw AstationDelegatedControlError.notVerified }
        try requireNoPendingRemoval()
        guard saved.hostBody == nil, saved.serviceRemoval == nil,
              let kit = try currentKit(), kit.genesisHash == approval.genesisHash else {
            throw RemoteRecoveryError.busy
        }
        if let pending = try pendingServiceApproval() {
            guard pending == approval else { throw RemoteRecoveryError.requiresReview }
            return
        }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        let consent = try approval.checkpoint()
        let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
            try self.persist { $0.publication = bytes; $0.serviceApproval = consent }
        })
        _ = try approval.prepare(publication: candidate, managerID: managerID, now: now())
        publication = candidate
    }

    /// Retain the exact publication across lost relay/Portal replies. A retry
    /// uses its saved signature; a conflicting head requires another review.
    /// A grant the core holds for the device check needs `checkHosts` too, up to the signature.
    @discardableResult
    func approveService(_ approval: RemoteServiceApproval, portal: PortalIntegrationHTTP,
        checkHosts: ((MembershipLog) throws -> Void)? = nil, reach: ReachHosts = { _, _ in },
        confirmationClock: @escaping @Sendable () -> UInt64 = { RemoteVerifierSigningGate.evidenceTimeMilliseconds() },
        current: @escaping () -> Bool) async throws -> (record: PortalIntegrationRecord, membership: MembershipLog) {
        try begin(); defer { busy = false }
        guard current(), try pendingServiceApproval() == approval, let checkpoint = saved.publication else {
            throw RemoteChannelError.staleLink
        }
        if publication == nil {
            publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: approval.genesisHash, now: now(), persist: { [unowned self] bytes in
                    try self.persist { $0.publication = bytes }
                })
        }
        guard let publication, publication.operationContext == (try approval.checkpoint()) else {
            throw RemoteRecoveryError.notCommitted
        }
        func portalRecord() async throws -> PortalIntegrationRecord {
            guard current(), approval.issuer == portal.configuration.issuer, approval.ownerAccount == portal.ownerAccount,
                  approval.stationOrigin == relayURL else { throw AccountLoginError.changed }
            let records = try await portal.owned(stationOrigin: approval.stationOrigin)
            guard current(), !Task.isCancelled, let record = records.first(where: { $0.id == approval.integrationID })
            else { throw AccountLoginError.changed }
            return record
        }
        func verifyGrantChange() async throws {
            if approval.sdkPublicKeyJSON != nil {
                guard sdkVerifierEnrollmentAvailable else { throw AstationDelegatedControlError.notVerified }
                try await approval.checkSDKEnrollment(record: portalRecord(), now: now().wallMs)
            } else if approval.previousExpiry != nil {
                try await approval.checkExistingGrant(record: portalRecord(), now: now().wallMs)
            }
        }
        let committed = try publication.committedLog()
        // A lost Station reply can precede a Portal hold or revocation. First
        // recognize the signed append on the verified log without sending it again.
        let observed = approval.previousExpiry == nil ? committed : try await refreshedLog(genesis: approval.genesisHash)
        let exists = try observed.entries().contains { try signedObjectInfo(json: $0).bodyJcs == approval.bodyJSON }
        if !exists {
            guard current(), observed.head() == publication.head else { throw RemoteRecoveryError.requiresReview }
            try await verifyGrantChange()
            let append: AppendRequest
            if let retry = try publication.outstanding() { append = retry }
            else {
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: approval.bodyJSON, keyID: managerID)
                let need = try membershipRequiredVersion(bodyJson: approval.bodyJSON)
                var pass: RemoteDeviceCheck.Pass?
                if let need {
                    guard let checkHosts else { throw StationIntegrationError.hostUpgradeRequired }
                    guard enrollmentTestStation == approval.stationOrigin, approval.stationOrigin == relayURL else {
                        throw StationIntegrationError.hostWorkNotEnabled
                    }
                    try checkHosts(committed)
                    pass = try await devicePass(need, in: committed, reach: reach, current: current)
                    guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                }
                guard await confirmServiceOwner(approval, request), current() else { throw RemoteRecoveryError.confirmationRequired }
                let stamp = confirmationClock()
                let latest = try await refreshedLog(genesis: approval.genesisHash)
                try requireManager(latest)
                guard current(), latest.head() == publication.head else { throw RemoteRecoveryError.requiresReview }
                if let need {
                    pass = try await devicePass(need, in: latest, earlier: pass, reach: reach, current: current)
                    guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                }
                try await verifyGrantChange()
                let snapshot = latest.snapshot()
                let signer = AstationMembershipKeyProvider(identity: identity, keyID: managerID,
                    publicKey: try identity.remotePublicKeys(create: false).signing,
                    authorizeNewMembership: pass.map { pass in
                        { signing in
                            guard signing == request, let checkHosts else { throw RemoteRecoveryError.requiresReview }
                            try checkHosts(snapshot)
                            try pass.require(snapshot)
                            let finished = confirmationClock()
                            guard current(), !Task.isCancelled, finished >= stamp, finished - stamp < 30_000 else {
                                throw RemoteRecoveryError.confirmationRequired
                            }
                        }
                    })
                append = try approval.sign(publication: publication, provider: signer, managerID: managerID,
                    validationClock: now(), confirmedAt: stamp, now: confirmationClock, current: current)
            }
            guard current() else { throw RemoteChannelError.staleLink }
            switch try await http.append(genesisHash: approval.genesisHash, request: append) {
            case .stored:
                guard case .committed = try publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            case .conflict(let page):
                _ = try publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                try commitLog(publication.committedLog())
                throw RemoteRecoveryError.requiresReview
            }
            try commitLog(publication.committedLog())
        }
        guard current() else { throw RemoteChannelError.staleLink }
        let latest = try await refreshedLog(genesis: approval.genesisHash)
        try requireManager(latest)
        guard current(), latest.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        let record = try await portalRecord()
        let approved: PortalIntegrationRecord
        if approval.previousExpiry != nil {
            guard try latest.entries().contains(where: { try signedObjectInfo(json: $0).bodyJcs == approval.bodyJSON })
            else { throw RemoteRecoveryError.requiresReview }
            // Session restrictions live in the signed list. Portal already
            // knows about a renewal and its current state may have moved on.
            approved = record
        } else {
            let review = try RemoteServiceReview(approval: approval)
            let member = latest.member(deviceId: review.serviceID)
            guard member?.status == .active,
                  member?.memberJson == (try publication.committedLog().member(deviceId: review.serviceID)?.memberJson),
                  member?.expiresAt.map({ $0 > now().wallMs }) == true else { throw RemoteRecoveryError.requiresReview }
            if record.state == "awaiting_approval" {
                if approval.sdkPublicKeyJSON != nil {
                    try approval.checkSDKEnrollment(record: record, now: now().wallMs)
                }
                approved = try await portal.approve(approval, publication: publication, current: current)
            } else {
                guard ["provisioning", "waiting_for_host", "ready"].contains(record.state), record.r9Svc == approval.fingerprint else {
                    throw AccountLoginError.changed
                }
                approved = record
            }
        }
        guard current() else { throw RemoteChannelError.staleLink }
        try persist { $0.publication = nil; $0.serviceApproval = nil }
        self.publication = nil
        return (approved, latest.snapshot())
    }

    func cancelUnsignedService(_ approval: RemoteServiceApproval) throws {
        guard !busy, try pendingServiceApproval() == approval else { return }
        if publication == nil, let checkpoint = saved.publication {
            publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                genesisHash: approval.genesisHash, now: now(), persist: { [unowned self] bytes in
                    try self.persist { $0.publication = bytes }
                })
        }
        guard try publication?.outstanding() == nil else { throw RemoteRecoveryError.requiresReview }
        if let log = try publication?.committedLog(), try log.entries().contains(where: { try signedObjectInfo(json: $0).bodyJcs == approval.bodyJSON }) {
            throw RemoteRecoveryError.requiresReview
        }
        try persist { $0.publication = nil; $0.serviceApproval = nil }
        publication = nil
    }

    private struct ServiceRemoval: Codable, Equatable {
        let integrationID: String
        let issuer: String
        let ownerAccount: String
        let stationOrigin: String
        let genesisHash: String
        let serviceID: String
        let fingerprint: String
        let bodyJSON: String

        func checkpoint() throws -> Data {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }
    }

    static func removableService(record: PortalIntegrationRecord, log: MembershipLog) throws -> String? {
        try RemoteServiceRemoval.reviews([record], in: log)[record.id]?.device
    }

    static func serviceRemovalComplete(record: PortalIntegrationRecord, log: MembershipLog) throws -> Bool {
        try RemoteServiceRemoval.completed([record], in: log).contains(record.id)
    }

    func pendingServiceRemovalID() throws -> String? {
        guard !uncertain else { throw RemoteRecoveryError.storageUncertain }
        return try saved.serviceRemoval.map { try JSONDecoder().decode(ServiceRemoval.self, from: $0).integrationID }
    }

    /// Remove only already-revoked access. Portal never supplies the member ID;
    /// the signed account log binds the reviewed fingerprint to the exact key.
    func removeRevokedService(_ record: PortalIntegrationRecord, ownerAccount: String,
        portal: PortalIntegrationHTTP, current: @escaping () -> Bool) async throws {
        try begin(); defer { busy = false }
        try requireNoPendingRemoval()
        try await settleHostDraft(current: current)
        guard current(), portal.ownerAccount == ownerAccount,
              record.stationOrigin == relayURL, ["revoking", "revoked"].contains(record.state),
              let fingerprint = record.r9Svc, saved.hostBody == nil, saved.serviceApproval == nil,
              let kit = try currentKit() else { throw RemoteRecoveryError.requiresReview }
        let records = try await portal.owned(stationOrigin: relayURL)
        guard current(), let fresh = records.first(where: { $0.id == record.id }),
              ["revoking", "revoked"].contains(fresh.state), fresh.r9Svc == fingerprint else {
            throw AccountLoginError.changed
        }
        let removal: ServiceRemoval
        if let data = saved.serviceRemoval {
            removal = try JSONDecoder().decode(ServiceRemoval.self, from: data)
            guard removal.integrationID == record.id, removal.issuer == portal.configuration.issuer,
                  removal.ownerAccount == ownerAccount, removal.stationOrigin == relayURL,
                  removal.genesisHash == kit.genesisHash, removal.fingerprint == fingerprint,
                  let checkpoint = saved.publication else { throw RemoteRecoveryError.requiresReview }
            if publication == nil {
                publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                    genesisHash: kit.genesisHash, now: now(), persist: { [unowned self] bytes in
                        try self.persist { $0.publication = bytes }
                    })
            }
        } else {
            let log = try await refreshedLog(genesis: kit.genesisHash)
            try requireManager(log)
            guard current(), let id = try Self.removableService(record: fresh, log: log) else {
                throw RemoteRecoveryError.requiresReview
            }
            let signedAt = now().wallMs
            let action = String(decoding: try JSONSerialization.data(withJSONObject: ["action": "remove", "device_id": id]), as: UTF8.self)
            let body = try log.draftEntry(signer: managerID, signedAt: signedAt, actionJson: action)
            removal = ServiceRemoval(integrationID: record.id, issuer: portal.configuration.issuer,
                ownerAccount: ownerAccount, stationOrigin: relayURL, genesisHash: kit.genesisHash,
                serviceID: id, fingerprint: fingerprint, bodyJSON: body)
            let context = try removal.checkpoint()
            let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
                try self.persist { $0.version = 3; $0.publication = bytes; $0.serviceRemoval = context }
            })
            guard try candidate.prepare(actionJSON: action, signer: managerID, signedAt: signedAt,
                operationContext: context) == body else { throw RemoteRecoveryError.requiresReview }
            publication = candidate
        }
        guard let publication, publication.operationContext == (try removal.checkpoint()) else {
            throw RemoteRecoveryError.requiresReview
        }
        let reconciled = try await refreshedLog(genesis: removal.genesisHash)
        try requireManager(reconciled)
        guard current(), let member = reconciled.member(deviceId: removal.serviceID), member.kind == "service",
              try RemoteServiceKeyFingerprint.compute(member.authKey) == removal.fingerprint else {
            throw RemoteRecoveryError.requiresReview
        }
        if member.status == .removed {
            if try !reconciled.entries().contains(where: { try signedObjectInfo(json: $0).bodyJcs == removal.bodyJSON }) {
                try archiveSupersededRemoval(removal, latest: reconciled)
            }
            try persist { $0.publication = nil; $0.serviceRemoval = nil }
            self.publication = nil
            return
        }
        guard member.status == .active else { throw RemoteRecoveryError.requiresReview }
        if publication.requiresRefresh || reconciled.head() != publication.head {
            try archiveSupersededRemoval(removal, latest: reconciled)
            throw RemoteRecoveryError.requiresReview
        }
        let committed = try publication.committedLog()
        let stored = try committed.entries().contains { try signedObjectInfo(json: $0).bodyJcs == removal.bodyJSON }
        if !stored {
            let append: AppendRequest
            if let retry = try publication.outstanding() { append = retry }
            else {
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: removal.bodyJSON, keyID: managerID)
                guard await confirmOwner(request), current() else { throw RemoteRecoveryError.confirmationRequired }
                let confirmedAt = Self.clock().monoMs
                let latest = try await refreshedLog(genesis: removal.genesisHash)
                try requireManager(latest)
                guard current(), latest.head() == publication.head,
                      try Self.removableService(record: fresh, log: latest) == removal.serviceID else {
                    try archiveSupersededRemoval(removal, latest: latest)
                    throw RemoteRecoveryError.requiresReview
                }
                let signer = try await confirmed(request, at: confirmedAt)
                guard current() else { signer.invalidate(); throw RemoteChannelError.staleLink }
                append = try publication.sign(provider: signer, keyID: managerID)
            }
            guard current(), try signedObjectInfo(json: append.entryJson).bodyJcs == removal.bodyJSON else {
                throw RemoteChannelError.staleLink
            }
            switch try await http.append(genesisHash: removal.genesisHash, request: append) {
            case .stored:
                guard case .committed = try publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            case .conflict(let page):
                _ = try publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                let latest = try publication.committedLog()
                try commitLog(latest)
                try archiveSupersededRemoval(removal, latest: latest)
                throw RemoteRecoveryError.requiresReview
            }
            try commitLog(publication.committedLog())
        }
        guard current() else { throw RemoteChannelError.staleLink }
        let latest = try await refreshedLog(genesis: removal.genesisHash)
        try requireManager(latest)
        guard current(), latest.frozen() == nil,
              latest.member(deviceId: removal.serviceID)?.status == .removed else { throw RemoteRecoveryError.requiresReview }
        try persist { $0.publication = nil; $0.serviceRemoval = nil }
        self.publication = nil
    }

    private func archiveSupersededRemoval(_ removal: ServiceRemoval, latest: MembershipLog) throws {
        let body = try JSONSerialization.jsonObject(with: Data(removal.bodyJSON.utf8)) as? [String: Any]
        guard let sequence = body?["seq"] as? NSNumber, let checkpoint = saved.publication,
              (saved.supersededServiceRemovals?.count ?? 0) < 16 else { throw RemoteRecoveryError.requiresReview }
        let replaced = try latest.entries().contains {
            let info = try signedObjectInfo(json: $0)
            let fields = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any]
            return fields?["seq"] as? NSNumber == sequence && info.bodyJcs != removal.bodyJSON
        }
        guard replaced else { throw RemoteRecoveryError.requiresReview }
        let evidence = try PropertyListEncoder().encode(["publication": checkpoint, "removal": removal.checkpoint()])
        try persist {
            $0.supersededServiceRemovals = ($0.supersededServiceRemovals ?? []) + [evidence]
            $0.publication = nil; $0.serviceRemoval = nil
        }
        publication = nil
    }

    private struct HostRemoval: Codable, Equatable {
        let stationOrigin: String
        let genesisHash: String
        let hostID: String
        let generation: UInt64
        let bodyJSON: String

        func checkpoint() throws -> Data {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }
    }

    /// Deny and Revoke: publishes `remove_host` for `hostID` at `generation` after a fresh owner confirmation.
    /// Nothing is signed once the host is gone or was paired again. A signed draft whose reply was lost is sent
    /// again without asking; one that lost its place in this call is kept as evidence and drafted once more,
    /// and one already answered before this call is kept as evidence and must be started over. True once the
    /// list no longer holds the host; false while it holds it again, even after this removal was stored. A failure
    /// leaves the draft for `pendingHostRemoval`.
    @discardableResult
    func removeHost(_ hostID: String, generation: UInt64, current: () -> Bool) async throws -> Bool {
        try begin(); defer { busy = false }
        try await settleHostDraft(current: current)
        guard current(), saved.hostBody == nil, saved.serviceApproval == nil, saved.serviceRemoval == nil,
              let kit = try currentKit() else { throw RemoteRecoveryError.requiresReview }
        if let change = try pendingDeviceChange() { throw change.pending }
        for _ in 0..<3 {
            let removal: HostRemoval
            switch try await hostRemoval(hostID, generation: generation, genesis: kit.genesisHash, current: current) {
            case .draft(let draft): removal = draft
            case .listed(let log): return log.host(hostId: hostID) == nil
            }
            guard let publication, publication.operationContext == (try removal.checkpoint()) else {
                throw RemoteRecoveryError.requiresReview
            }
            let latest = try await refreshedLog(genesis: removal.genesisHash)
            guard current() else { throw RemoteChannelError.staleLink }
            let stored = try Self.holds(latest, removal.bodyJSON)
            if stored || latest.host(hostId: hostID)?.hostTrustGen != generation {
                // A lost reply can be followed by another manager pairing the host again: it stays.
                if !stored, try !publication.unsigned() { try archiveSupersededHostRemoval(removal) }
                else { try persist { $0.publication = nil; $0.hostRemoval = nil } }
                self.publication = nil
                return latest.host(hostId: hostID) == nil
            }
            // Settled above even if this Mac stopped managing meanwhile; only a write needs the role.
            try requireManager(latest, createKeys: false)
            let append: AppendRequest
            if let retry = try publication.requiresRefresh ? nil : publication.outstanding() {
                guard latest.head() == publication.head else { try archiveSupersededHostRemoval(removal); continue }
                append = retry
            } else {
                // A saved draft without a request was signed and answered already: never sign it again.
                guard try publication.unsigned() else {
                    try archiveSupersededHostRemoval(removal)
                    throw RemoteRecoveryError.requiresReview
                }
                guard latest.head() == publication.head, latest.frozen() == nil else {
                    try persist { $0.publication = nil; $0.hostRemoval = nil }
                    self.publication = nil
                    continue
                }
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: removal.bodyJSON, keyID: managerID)
                guard await confirmOwner(request), current() else { throw RemoteRecoveryError.confirmationRequired }
                let confirmedAt = Self.clock().monoMs
                let fresh = try await refreshedLog(genesis: removal.genesisHash)
                try requireManager(fresh, createKeys: false)
                guard current() else { throw RemoteChannelError.staleLink }
                guard fresh.head() == publication.head, fresh.host(hostId: hostID)?.hostTrustGen == generation else { continue }
                let signer = try await confirmed(request, at: confirmedAt)
                guard current() else { signer.invalidate(); throw RemoteChannelError.staleLink }
                append = try publication.sign(provider: signer, keyID: managerID)
            }
            switch try await http.append(genesisHash: removal.genesisHash, request: append) {
            case .stored:
                guard case .committed = try publication.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
                try commitLog(publication.committedLog()) { $0.publication = nil; $0.hostRemoval = nil }
                self.publication = nil
                return true
            case .conflict(let page):
                _ = try publication.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                let won = try publication.committedLog()
                try commitLog(won)
                // The entry that won may have removed or re-paired the host: settle here, since a last attempt never
                // reaches the next read.
                guard won.host(hostId: hostID)?.hostTrustGen == generation else {
                    try archiveSupersededHostRemoval(removal)
                    return won.host(hostId: hostID) == nil
                }
                try archiveSupersededHostRemoval(removal)
            }
        }
        throw RemoteRecoveryError.requiresReview
    }

    /// The Deny and Revoke removal a failure left saved, to retry or cancel.
    func pendingHostRemoval() throws -> (hostID: String, generation: UInt64)? {
        guard let data = saved.hostRemoval else { return nil }
        let removal = try JSONDecoder().decode(HostRemoval.self, from: data)
        return (removal.hostID, removal.generation)
    }

    /// The owner gave up on the pending removal of `hostID` at `generation`; false leaves any other draft
    /// alone. A signed one is kept as evidence: the Station may hold it.
    @discardableResult
    func cancelHostRemoval(_ hostID: String, generation: UInt64) throws -> Bool {
        try begin(); defer { busy = false }
        guard let data = saved.hostRemoval, let checkpoint = saved.publication else { return false }
        let removal = try JSONDecoder().decode(HostRemoval.self, from: data)
        guard removal.hostID == hostID, removal.generation == generation, removal.stationOrigin == relayURL else { return false }
        let draft = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: removal.genesisHash, now: now(), persist: { _ in })
        if try !draft.unsigned() {
            try archiveSupersededHostRemoval(removal)
            return true
        }
        try persist { $0.publication = nil; $0.hostRemoval = nil }
        publication = nil
        return true
    }

    private enum HostRemovalDraft {
        case draft(HostRemoval)
        /// Nothing to remove: the refreshed list no longer holds the host at that generation.
        case listed(MembershipLog)
    }

    /// The saved removal, or a new draft at the refreshed head.
    private func hostRemoval(_ hostID: String, generation: UInt64, genesis: String,
        current: () -> Bool) async throws -> HostRemovalDraft {
        if let data = saved.hostRemoval {
            let removal = try JSONDecoder().decode(HostRemoval.self, from: data)
            guard removal.hostID == hostID, removal.generation == generation else { throw HostRemovalError.pending(removal.hostID) }
            guard removal.stationOrigin == relayURL, removal.genesisHash == genesis,
                  let checkpoint = saved.publication else { throw RemoteRecoveryError.requiresReview }
            if publication == nil {
                publication = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
                    genesisHash: genesis, now: now(), persist: { [unowned self] bytes in
                        try self.persist { $0.publication = bytes }
                    })
            }
            return .draft(removal)
        }
        guard saved.publication == nil else { throw RemoteRecoveryError.busy }
        let log = try await refreshedLog(genesis: genesis)
        try requireManager(log, createKeys: false)
        guard current() else { throw RemoteChannelError.staleLink }
        guard log.host(hostId: hostID)?.hostTrustGen == generation else { return .listed(log) }
        guard log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        let signedAt = now().wallMs
        let action = String(decoding: try JSONSerialization.data(withJSONObject: ["action": "remove_host", "host_id": hostID]), as: UTF8.self)
        let body = try log.draftEntry(signer: managerID, signedAt: signedAt, actionJson: action)
        let removal = HostRemoval(stationOrigin: relayURL, genesisHash: genesis, hostID: hostID, generation: generation, bodyJSON: body)
        let context = try removal.checkpoint()
        let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
            try self.persist { $0.publication = bytes; $0.hostRemoval = context }
        })
        guard try candidate.prepare(actionJSON: action, signer: managerID, signedAt: signedAt,
            operationContext: context) == body else { throw RemoteRecoveryError.requiresReview }
        publication = candidate
        return .draft(removal)
    }

    private func archiveSupersededHostRemoval(_ removal: HostRemoval) throws {
        guard let checkpoint = saved.publication else { throw RemoteRecoveryError.requiresReview }
        let evidence = try PropertyListEncoder().encode(["publication": checkpoint, "removal": removal.checkpoint()])
        try persist {
            $0.supersededHostRemovals = Self.keepingNewest($0.supersededHostRemovals, adding: evidence)
            $0.publication = nil; $0.hostRemoval = nil
        }
        publication = nil
    }

    /// Any list read that holds the pending removal settles it, whatever the read was for.
    private func settleStoredHostRemoval(_ log: MembershipLog) throws {
        guard let data = saved.hostRemoval else { return }
        let removal = try JSONDecoder().decode(HostRemoval.self, from: data)
        guard try Self.holds(log, removal.bodyJSON) else { return }
        try persist { $0.publication = nil; $0.hostRemoval = nil }
        publication = nil
    }

    private static func holds(_ log: MembershipLog, _ bodyJSON: String) throws -> Bool {
        try log.entries().contains { try signedObjectInfo(json: $0).bodyJcs == bodyJSON }
    }

    /// Keeps the 16 newest. An archived draft can never be appended, so the oldest goes first rather than block.
    private static func keepingNewest(_ archive: [Data]?, adding evidence: Data) -> [Data] {
        Array((archive ?? []).suffix(15)) + [evidence]
    }

    /// A saved change to one native member: its removal, or with `roles` its new access.
    private struct DeviceRemoval: Codable, Equatable {
        let stationOrigin: String
        let genesisHash: String
        let deviceID: String
        let bodyJSON: String
        /// The access a `set_roles` draft gives the device; nil for a removal.
        var roles: [String]?

        func checkpoint() throws -> Data {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }

        /// Whether `log` shows what this change asked for.
        func done(in log: MembershipLog) -> Bool {
            let member = log.member(deviceId: deviceID)
            guard let roles else { return member?.status != .active }
            return member?.status == .active && member?.roles.sorted() == roles
        }

        var pending: Error { roles == nil ? DeviceRemovalError.otherPending(deviceID) : DeviceAccessChange.Refusal.pending(deviceID) }
    }

    struct RemovableDevices {
        /// A removal a lost reply left waiting, finished first: the device, and whether it is now removed.
        var finished: (device: String, removed: Bool)?
        /// An access change a lost reply left waiting, finished first: the device, the access, and whether it has it.
        var access: (device: String, roles: [String], changed: Bool)?
        var devices: [RemotePhoneTrustedDevice]
        /// Why no device can be offered after `finished` or `access`, which still happened: say, this Mac was
        /// removed meanwhile.
        var unavailable: Error?
    }

    private func pendingDeviceChange() throws -> DeviceRemoval? {
        try saved.deviceRemoval.map { try JSONDecoder().decode(DeviceRemoval.self, from: $0) }
    }

    /// The device whose signed removal still waits for the Station's answer; Settings finishes it.
    func pendingDeviceRemoval() throws -> String? {
        guard let change = try pendingDeviceChange(), change.roles == nil else { return nil }
        return change.deviceID
    }

    /// The device whose signed access change still waits for the Station's answer; Settings finishes it.
    func pendingDeviceAccess() throws -> String? {
        guard let change = try pendingDeviceChange(), change.roles != nil else { return nil }
        return change.deviceID
    }

    /// The other native members (phones, tablets and desktops) this Mac can remove, at the refreshed head. A
    /// removal a lost reply left waiting is finished first, without asking again.
    func removableDevices(current: () -> Bool) async throws -> RemovableDevices {
        try begin(); defer { busy = false }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        if let host = try pendingHostRemoval() { throw HostRemovalError.pending(host.hostID) }
        try discardUnsignedDeviceRemoval()
        var finished: (device: String, removed: Bool)?
        var access: (device: String, roles: [String], changed: Bool)?
        if let change = try pendingDeviceChange() {
            let took = try await sendDeviceRemoval(change, confirmedAt: nil, current: current)
            if let roles = change.roles { access = (change.deviceID, roles, took) } else { finished = (change.deviceID, took) }
        }
        do {
            let log = try await refreshedLog(genesis: kit.genesisHash)
            try requireRemovingManager(log)
            guard current() else { throw AccountLoginError.changed }
            return RemovableDevices(finished: finished, access: access,
                devices: RemotePhoneTrustedDevice.active(in: log, excluding: managerID))
        } catch let failure where finished != nil || access != nil {
            return RemovableDevices(finished: finished, access: access, devices: [], unavailable: failure)
        }
    }

    /// Publishes `remove` for another native member after `confirm`, the owner's explicit approval with device
    /// authentication. A signed draft whose reply was lost is sent again without asking twice; one that lost its
    /// place in the list is kept as evidence and must be reviewed again. An unsigned draft never outlives the call.
    func removeTrustedDevice(_ device: String, current: () -> Bool, confirm: () async throws -> Void) async throws {
        try await changeDevice(device, roles: nil, current: current, confirm: confirm)
    }

    /// Publishes `set_roles` so another native member can only view, or can also control agents, after `confirm`.
    /// Taking `manage` from a manager this way makes the account key change by rule. The draft is handled as a
    /// removal's is.
    func changeDeviceAccess(_ device: String, control: Bool, current: () -> Bool,
        confirm: () async throws -> Void) async throws {
        try await changeDevice(device, roles: DeviceAccessChange.roles(control: control), current: current, confirm: confirm)
    }

    private func changeDevice(_ device: String, roles: [String]?, current: () -> Bool,
        confirm: () async throws -> Void) async throws {
        try begin(); defer { busy = false }
        if let host = try pendingHostRemoval() { throw HostRemovalError.pending(host.hostID) }
        try await settleHostDraft(current: current)
        guard current(), saved.hostBody == nil, saved.serviceApproval == nil, saved.serviceRemoval == nil,
              saved.managerPromotion == nil, let kit = try currentKit() else {
            throw RemoteRecoveryError.busy
        }
        try discardUnsignedDeviceRemoval()
        defer { try? discardUnsignedDeviceRemoval() }
        var confirmedAt: UInt64?
        if saved.deviceRemoval == nil {
            guard saved.publication == nil else { throw RemoteRecoveryError.busy }
            let log = try await refreshedLog(genesis: kit.genesisHash)
            try requireRemovingManager(log, access: roles != nil)
            guard current() else { throw AccountLoginError.changed }
            let signedAt = now().wallMs
            let action: String
            if let roles {
                action = try DeviceAccessChange.action(device: device, roles: roles, signer: managerID, in: log)
                guard try log.checkChange(actionJson: action, nowMs: signedAt) == nil else { throw RemoteRecoveryError.requiresReview }
            } else {
                action = try RemoteTrustedDeviceRemoval.action(removing: device, signer: managerID, in: log)
            }
            let removal = DeviceRemoval(stationOrigin: relayURL, genesisHash: kit.genesisHash, deviceID: device,
                bodyJSON: try log.draftEntry(signer: managerID, signedAt: signedAt, actionJson: action), roles: roles)
            let context = try removal.checkpoint()
            let candidate = RemoteMembershipPublication(log: log, persist: { [unowned self] bytes in
                try self.persist { $0.publication = bytes; $0.deviceRemoval = context }
            })
            guard try candidate.prepare(actionJSON: action, signer: managerID, signedAt: signedAt,
                operationContext: context) == removal.bodyJSON else { throw RemoteRecoveryError.requiresReview }
            publication = candidate
            try await confirm()
            confirmedAt = Self.clock().monoMs
        }
        guard let removal = try pendingDeviceChange() else { throw RemoteRecoveryError.requiresReview }
        guard removal.deviceID == device, removal.roles == roles else { throw removal.pending }
        guard try await sendDeviceRemoval(removal, confirmedAt: confirmedAt, current: current) else {
            throw RemoteRecoveryError.requiresReview
        }
    }

    /// Sends the saved removal or access change and settles its draft. Signs only a draft the owner confirmed in this
    /// call. True once the list shows the change; false when the signed draft lost its place, kept as evidence,
    /// or when the list no longer shows the access it gave.
    private func sendDeviceRemoval(_ removal: DeviceRemoval, confirmedAt: UInt64?, current: () -> Bool) async throws -> Bool {
        guard let checkpoint = saved.publication, removal.stationOrigin == relayURL,
              try removal.genesisHash == currentKit()?.genesisHash else { throw RemoteRecoveryError.requiresReview }
        let publisher = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: removal.genesisHash, now: now(), persist: { [unowned self] bytes in
                try self.persist { $0.publication = bytes }
            })
        publication = publisher
        let latest = try await refreshedLog(genesis: removal.genesisHash)
        guard current() else { throw RemoteChannelError.staleLink }
        if try Self.holds(latest, removal.bodyJSON) || removal.done(in: latest) {
            try clearDeviceRemoval(removal, settled: latest)
            // A stored access change can be replaced by another manager's before this Mac reads the list again.
            return removal.roles == nil || removal.done(in: latest)
        }
        // Settled above even if this Mac stopped managing meanwhile; only a write needs the role.
        try requireRemovingManager(latest, access: removal.roles != nil)
        let append: AppendRequest
        if let retry = try publisher.requiresRefresh ? nil : publisher.outstanding() {
            guard latest.head() == publisher.head else {
                try archiveSupersededDeviceRemoval(removal)
                return false
            }
            append = retry
        } else {
            // A saved draft without a request was signed and answered already: never sign it again.
            guard let confirmedAt, try publisher.unsigned(), latest.head() == publisher.head, latest.frozen() == nil else {
                if try !publisher.unsigned() { try archiveSupersededDeviceRemoval(removal) }
                throw RemoteRecoveryError.requiresReview
            }
            let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: removal.bodyJSON, keyID: managerID)
            let fresh = Self.clock().monoMs < confirmedAt + 25_000 ? confirmedAt : nil
            let signer = try await confirmed(request, at: fresh)
            guard current(), !Task.isCancelled else { signer.invalidate(); throw RemoteRecoveryError.confirmationRequired }
            append = try publisher.sign(provider: signer, keyID: managerID)
        }
        switch try await http.append(genesisHash: removal.genesisHash, request: append) {
        case .stored:
            guard case .committed = try publisher.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            try commitLog(publisher.committedLog()) { $0.publication = nil; $0.deviceRemoval = nil }
            publication = nil
            return true
        case .conflict(let page):
            _ = try publisher.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
            let settled = try publisher.committedLog()
            try commitLog(settled)
            try archiveSupersededDeviceRemoval(removal)
            return removal.done(in: settled)
        }
    }

    /// Other list changes wait, naming it, until a removal that didn't finish is finished from Settings. Pairing
    /// and integration changes would otherwise replace its saved draft.
    private func requireNoPendingRemoval() throws {
        if let change = try pendingDeviceChange() { throw change.pending }
        if let host = try pendingHostRemoval() { throw HostRemovalError.pending(host.hostID) }
    }

    private func requireRemovingManager(_ log: MembershipLog, access: Bool = false) throws {
        guard let me = log.member(deviceId: managerID), me.status == .active, me.roles.contains("manage") else {
            throw access ? DeviceAccessChange.Refusal.notManager : DeviceRemovalError.notManager
        }
        try requireManager(log, createKeys: false)
    }

    /// Any list read that holds the pending removal settles it, whatever the read was for.
    private func settleStoredDeviceRemoval(_ log: MembershipLog) throws {
        guard let data = saved.deviceRemoval else { return }
        let removal = try JSONDecoder().decode(DeviceRemoval.self, from: data)
        guard try Self.holds(log, removal.bodyJSON) else { return }
        try persist { $0.publication = nil; $0.deviceRemoval = nil }
        publication = nil
    }

    /// The removal of a device that is no longer active: our draft was stored, or another manager removed it.
    private func clearDeviceRemoval(_ removal: DeviceRemoval, settled log: MembershipLog) throws {
        let stored = try Self.holds(log, removal.bodyJSON)
        if !stored, let publication, try !publication.unsigned() { try archiveSupersededDeviceRemoval(removal); return }
        try persist { $0.publication = nil; $0.deviceRemoval = nil }
        publication = nil
    }

    private func discardUnsignedDeviceRemoval() throws {
        guard saved.deviceRemoval != nil, let checkpoint = saved.publication, let kit = try currentKit() else { return }
        let draft = try publication ?? RemoteMembershipPublication(checkpoint: checkpoint, accountID: accountID,
            genesisHash: kit.genesisHash, now: now(), persist: { _ in })
        guard try draft.unsigned() else { return }
        try persist { $0.publication = nil; $0.deviceRemoval = nil }
        publication = nil
    }

    private func archiveSupersededDeviceRemoval(_ removal: DeviceRemoval) throws {
        guard let checkpoint = saved.publication else { throw RemoteRecoveryError.requiresReview }
        let evidence = try PropertyListEncoder().encode(["publication": checkpoint, "removal": removal.checkpoint()])
        try persist {
            $0.supersededDeviceRemovals = Self.keepingNewest($0.supersededDeviceRemovals, adding: evidence)
            $0.publication = nil; $0.deviceRemoval = nil
        }
        publication = nil
    }

    /// A signed losing draft is safe to replace only after the anchored chain
    /// proves another body permanently occupies its sequence. Keep its evidence.
    func reviewServiceAgain(_ approval: RemoteServiceApproval) async throws {
        try begin(); defer { busy = false }
        guard try pendingServiceApproval() == approval, let checkpoint = saved.publication else {
            throw RemoteRecoveryError.requiresReview
        }
        let latest = try await refreshedLog(genesis: approval.genesisHash)
        try requireManager(latest)
        let fields = try JSONSerialization.jsonObject(with: Data(approval.bodyJSON.utf8)) as? [String: Any]
        guard let sequence = fields?["seq"] as? NSNumber else { throw RemoteRecoveryError.requiresReview }
        let replacement = try latest.entries().first { entry in
            let info = try signedObjectInfo(json: entry)
            let body = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any]
            return body?["seq"] as? NSNumber == sequence && info.bodyJcs != approval.bodyJSON
        }
        guard replacement != nil, (saved.supersededServiceReviews?.count ?? 0) < 16 else {
            throw RemoteRecoveryError.requiresReview
        }
        let evidence = try PropertyListEncoder().encode(["publication": checkpoint, "consent": approval.checkpoint()])
        try persist {
            $0.supersededServiceReviews = ($0.supersededServiceReviews ?? []) + [evidence]
            $0.publication = nil; $0.serviceApproval = nil
        }
        publication = nil
    }

    /// A proof requires a foreground owner confirmation even for a recently unlocked Mac.
    func approveStationBinding(action: BindingAction, previous: ExpectedBinding, session: AccountLoginSession,
                               current: () -> Bool) async throws -> String {
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let approvals = try RemoteStationBindingApproval(origin: relayURL)
        return try await approvals.prove(action: action, previous: previous, session: session, managerID: managerID,
            membership: {
                try self.requireDurableRecoveryCheckpoint()
                let log = try RemoteMembershipCheckpoint.load(accountID: self.accountID, genesisHash: kit.genesisHash,
                    entries: self.saved.entries, storedJSON: self.saved.membership, now: self.now())
                _ = try log.advance(now: self.now())
                try self.identity.requireVerifierManager(log: log, memberID: self.managerID)
                return log
            }, now: { self.now().wallMs }, current: current, confirm: { review in
                await withCheckedContinuation { continuation in
                    DeviceOwnerAuth.authenticate(reason: review.confirmation) { continuation.resume(returning: $0) }
                }
            }, sign: { try self.identity.signStationBinding($0, expectedKey: $1) })
    }

    var lastStationBindingReceipt: RemoteStationBindingReceipt? { saved.stationBindingReceipts?[relayURL] }
    var hasPendingStationBinding: Bool { saved.stationBindingProofs?[relayURL] != nil }

    enum StationBindingSubmission {
        case retry
        case change(BindingAction, ExpectedBinding)
    }

    func submitStationBinding(_ submission: StationBindingSubmission, session: AccountLoginSession,
                              current: () -> Bool, awaitingConsent: () -> Void = {}) async throws -> RemoteStationBindingReceipt {
        try begin()
        defer { busy = false }
        try requireDurableRecoveryCheckpoint()
        guard let kit = try currentKit(), current() else { throw RemoteRecoveryError.notCommitted }
        let client = try RemoteStationBindingApproval(origin: relayURL)
        let proof: String
        switch submission {
        case .retry:
            guard let pending = saved.stationBindingProofs?[relayURL] else { throw AccountLoginError.changed }
            proof = pending
        case let .change(action, previous):
            guard !hasPendingStationBinding, (lastStationBindingReceipt?.ownership ?? .neverBound) == previous else {
                throw AccountLoginError.changed
            }
            proof = try await approveStationBinding(action: action, previous: previous, session: session, current: current)
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            try requireDurableRecoveryCheckpoint()
            try persist {
                $0.version = max($0.version, 10)
                $0.stationBindingProofs = ($0.stationBindingProofs ?? [:]).merging([relayURL: proof]) { _, new in new }
            }
        }
        let retry: Bool
        switch submission { case .retry: retry = true; case .change: retry = false }
        let result: RemoteStationBindingReceipt
        do {
            result = try await client.submit(proof: proof, session: session, accountID: accountID,
                genesisHash: kit.genesisHash, retry: retry, now: { self.now().wallMs }, current: current, awaitingConsent: awaitingConsent)
        } catch RemoteStationBindingError.expiredWithoutCommit {
            try requireDurableRecoveryCheckpoint()
            guard current(), saved.stationBindingProofs?[relayURL] == proof else { throw AccountLoginError.changed }
            try persist { $0.stationBindingProofs?.removeValue(forKey: relayURL) }
            throw RemoteStationBindingError.expiredWithoutCommit
        }
        try requireDurableRecoveryCheckpoint()
        guard saved.stationBindingProofs?[relayURL] == proof else { throw AccountLoginError.changed }
        try persist {
            $0.stationBindingReceipts = ($0.stationBindingReceipts ?? [:]).merging([relayURL: result]) { _, new in new }
            $0.stationBindingProofs?.removeValue(forKey: relayURL)
        }
        return result
    }

    private func refreshedLog(genesis: String, transport: RemoteRecoveryTransport? = nil) async throws -> MembershipLog {
        guard !saved.entries.isEmpty else { throw RemoteRecoveryError.notCommitted }
        try requireDurableRecoveryCheckpoint()
        let log: MembershipLog
        if let previous = membershipLog, previous.entries() == saved.entries {
            log = previous.snapshot()
        } else {
            log = try RemoteMembershipCheckpoint.load(accountID: accountID, genesisHash: genesis,
                entries: saved.entries, storedJSON: saved.membership, now: now())
        }
        try await RemoteMembershipCheckpoint.refresh(log, from: transport ?? http, now: now,
            check: requireDurableRecoveryCheckpoint, commit: { try self.commitLog($0) })
        if let pending = saved.pendingPairingKey {
            try await reconcilePairingKey(pending, log: log)
        }
        try settleStoredDeviceRemoval(log)
        try settleStoredHostRemoval(log)
        return log
    }

    /// The genesis of this account's device list, which the Station's session bindings name.
    var committedGenesis: String? { try? currentKit()?.genesisHash }

    /// The committed device list, refreshed, for signing Atem credentials as this manager.
    func credentialLog() async throws -> MembershipLog {
        try begin(); defer { busy = false }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log, createKeys: false)
        return log.snapshot()
    }

    private func currentKit() throws -> RemoteRecoveryKit? {
        if let text = saved.restoreKit { return try RemoteRecoveryKit(text: text) }
        return try loadBootstrap()?.kit(now: now())
    }

    /// Use the independently anchored, durable log. A relay/account login never creates membership.
    func refreshChannelMembership(hostID: String, requiredHead: LogHead) async throws {
        try begin(); defer { busy = false }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        switch try log.relation(head: requiredHead) {
        case .same, .hostBehind: break
        case .hostAhead, .diverged: throw RemoteRecoveryError.requiresReview
        }
        guard log.host(hostId: hostID) != nil else { throw RemoteRecoveryError.requiresReview }
    }

    func channelMembership(hostID: String) throws -> MembershipLog {
        guard !busy, !uncertain, let kit = try currentKit(), let log = membershipLog?.snapshot(),
              log.genesisHash() == kit.genesisHash else { throw RemoteRecoveryError.notCommitted }
        _ = try log.advance(now: now())
        try commitLog(log)
        let keys = try identity.remotePublicKeys()
        guard let member = log.member(deviceId: managerID), member.kind == "native",
              member.status == .active, member.roles.contains("view"),
              member.authKey == PublicKeyData(alg: .p256, raw: keys.signing),
              member.encKey == PublicKeyData(alg: .x25519, raw: keys.encryption) else {
            throw RemoteRecoveryError.requiresReview
        }
        guard log.frozen() == nil, log.host(hostId: hostID) != nil else { throw RemoteRecoveryError.requiresReview }
        return log.snapshot()
    }

    /// The committed list as a custodian reads it: a frozen list too, since the core judges custody at it.
    func custodyMembership() throws -> MembershipLog {
        guard !uncertain, let kit = try currentKit(), let log = membershipLog?.snapshot(),
              log.genesisHash() == kit.genesisHash else { throw RemoteRecoveryError.notCommitted }
        _ = try log.advance(now: now())
        return log
    }

    func refreshCustodyMembership() async throws -> MembershipLog {
        // A manager handoff holds `busy` while it reads custody copies; an unlock's refresh waits its turn.
        let deadline = Self.clock().monoMs + 30_000
        while busy, Self.clock().monoMs < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        try begin(); defer { busy = false }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        return try await refreshedLog(genesis: kit.genesisHash).snapshot()
    }

    func stationRouteAnchor(hostID: String) throws -> RemoteStationRoute.Anchor? {
        guard let log = membershipLog, let host = log.host(hostId: hostID) else { return nil }
        return RemoteStationRoute.Anchor(account: accountID, genesis: log.genesisHash(),
            host: host.hostId, trust: host.hostTrustGen)
    }

    private func requireManager(_ log: MembershipLog, createKeys: Bool = true) throws {
        let keys = try identity.remotePublicKeys(create: createKeys)
        guard let manager = log.member(deviceId: managerID) else { throw RemoteRecoveryError.requiresReview }
        guard manager.status != .pending else { throw RemoteRecoveryError.enrollmentPending }
        guard manager.status == .active, manager.roles.contains("manage"),
              manager.authKey == PublicKeyData(alg: .p256, raw: keys.signing),
              manager.encKey == PublicKeyData(alg: .x25519, raw: keys.encryption) else { throw RemoteRecoveryError.requiresReview }
    }

    /// `ownerPresent`: an owner-started step (setup, pairing, Settings) that may prompt. Without it nothing prompts
    /// and no first key is made: a step that needs the owner throws `confirmationRequired`.
    private func finishBackup(current: () -> Bool = { true }, ownerPresent: Bool = true) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw RemoteChannelError.staleLink }
        }
        try check()
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let genesis = kit.genesisHash
        let log = try await refreshedLog(genesis: genesis)
        try check()
        try requireManager(log)
        var keys = try dataKeys.recoveryKeys(dataAccount: accountID)
        var opened = false
        if saved.backup == nil, saved.pendingDataKey?.kids == nil, log.kBackup() != nil {
            // Every key the newest k_backup lists, never only this Mac's: those would drop another manager's newer key.
            (keys, opened) = try await listedKeys(log, held: keys, kit: kit, check: check)
        }
        if let pending = saved.pendingDataKey {
            let candidate = AccountDataKey(kid: pending.kid, key: pending.bytes)
            guard !keys.contains(where: { $0.kid == candidate.kid && $0 != candidate }) else {
                throw AtemIdentityError.identityChanged
            }
            if let kids = pending.kids {
                keys = try [candidate] + kids.dropFirst().map { kid in
                    guard let key = keys.first(where: { $0.kid == kid }) else { throw AtemIdentityError.invalidState }
                    return key
                }
            } else {
                keys = [candidate] + keys.filter { $0.kid != candidate.kid }
            }
        } else if keys.isEmpty {
            // The first key, for a list with no k_backup yet: an existing one needs the keys it lists. Only owner-started
            // steps get here (setup, pairing, Manager Access).
            guard ownerPresent else { throw RemoteRecoveryError.confirmationRequired }
            guard allowNewDataKey(), log.kBackup() == nil else { throw AtemIdentityError.invalidState }
            let new = try dataKeys.generate()
            try persist { $0.pendingDataKey = SavedKey(kid: new.kid, bytes: new.key, kids: [new.kid], replaces: []) }
            keys = [new]
        }
        let silent = saved.pendingDataKey?.silent == true
        if let replaces = saved.pendingDataKey?.replaces, log.kBackup()?.kids != keys.map(\.kid),
           log.kBackup()?.kids ?? [] != replaces {
            try settlePendingKey(log, keys: keys)
            throw AstationKeyRotationError.superseded
        }
        if saved.backup == nil, let committed = log.kBackup(), committed.kids == keys.map(\.kid),
           committed.recoveryKey == kit.recoveryKey {
            do {
                if !opened {
                    let envelope = try await http.backup(log: log)
                    try check()
                    guard try kit.openBackup(envelope) == keys.map({ AccountKey(kid: $0.kid, k: $0.key) }) else {
                        throw AtemIdentityError.identityChanged
                    }
                }
                if saved.pendingDataKey == nil {
                    if try dataKeys.recoveryKeys(dataAccount: accountID) != keys {
                        try dataKeys.replaceAll(keys, dataAccount: accountID)
                    }
                } else {
                    try installPendingKey(keys, announce: saved.pendingDataKey?.kids != nil)
                }
                return
            } catch RemoteRecoveryTransportError.recordNotFound {
                // A new Station has the signed log but not the old encrypted blob.
                // Use the normal durable backup writer with the same keys and kit.
            }
        }
        try check()
        if backup == nil {
            if let checkpoint = saved.backup {
                backup = try RemoteRecoveryBackup(checkpoint: checkpoint, accountID: accountID, genesisHash: genesis,
                    now: now(), persist: { [unowned self] bytes in try self.persist { $0.backup = bytes } })
            } else {
                let kids = keys.map(\.kid)
                backup = try RemoteRecoveryBackup(log: log, kids: kids,
                    pruned: RemoteKeyRotation.pruned(listed: saved.pendingDataKey?.replaces ?? [], kids: kids), signer: managerID,
                    persist: { [unowned self] bytes in try self.persist { $0.backup = bytes } })
            }
        }
        let committed: MembershipLog
        do {
            committed = try await backup!.publish(keys: keys.map { AccountKey(kid: $0.kid, k: $0.key) },
                managerID: managerID, transport: http, now: now, check: check) { log, request in
                    try self.requireManager(log)
                    // A newer k_backup landed first (another Mac's rotation): this one stops.
                    if let replaces = self.saved.pendingDataKey?.replaces, log.kBackup()?.kids ?? [] != replaces {
                        throw AstationKeyRotationError.superseded
                    }
                    // Without a new key, a k_backup only re-lists the newest one's kids.
                    if self.saved.pendingDataKey == nil, let newest = log.kBackup(), newest.kids != keys.map(\.kid) {
                        throw AstationKeyRotationError.superseded
                    }
                    if silent { return try await self.confirmed(request, at: Self.clock().monoMs) }
                    guard ownerPresent else { throw RemoteRecoveryError.confirmationRequired }
                    return try await self.confirmed(request)
                }
        } catch {
            // A writer that failed never resumes: its key is settled like a superseded one, so a rotation can start over.
            var failed = false
            if case .failed = backup?.step { failed = true }
            // The writer re-bases on another manager's newer k_backup and stops when it lacks that one's key. Without
            // a new key it only re-lists the newest one's kids.
            let newest = failed ? (try? backup?.committedLog())?.kBackup()?.kids : nil
            let expected = saved.pendingDataKey == nil ? keys.map(\.kid) : saved.pendingDataKey?.replaces
            if error as? AstationKeyRotationError == .superseded || failed {
                if saved.pendingDataKey?.replaces != nil { try settlePendingKey(log, keys: keys) }
                else if saved.pendingDataKey == nil { try abandonPendingKey() }
            }
            if let expected, let newest, newest != expected { throw AstationKeyRotationError.superseded }
            throw error
        }
        try commitLog(committed) { $0.backup = nil }
        backup = nil
        try installPendingKey(keys, announce: true)
    }

    /// Exactly the keys `log`'s newest `k_backup` lists, current first (`kids` order). One this Mac lacks (another
    /// manager's) is opened from that backup with the Kit (`opened`); when it can't be, nothing is backed up.
    /// `http.backup(log:)` returns only the envelope whose header matches the newest entry.
    private func listedKeys(_ log: MembershipLog, held: [AccountDataKey], kit: RemoteRecoveryKit,
        check: () throws -> Void) async throws -> (keys: [AccountDataKey], opened: Bool) {
        guard let committed = log.kBackup() else { return (held, false) }
        let found = committed.kids.compactMap { kid in held.first { $0.kid == kid } }
        if found.count == committed.kids.count { return (found, false) }
        guard committed.recoveryKey == kit.recoveryKey else { throw AstationKeyRotationError.keysMissing }
        let envelope: String
        do { envelope = try await http.backup(log: log) }
        catch RemoteRecoveryTransportError.recordNotFound { throw AstationKeyRotationError.keysMissing }
        try check()
        guard let opened = try? kit.openBackup(envelope).map({ AccountDataKey(kid: $0.kid, key: $0.k) }) else {
            throw AstationKeyRotationError.keysMissing
        }
        guard opened.map(\.kid) == committed.kids,
              !opened.contains(where: { key in held.contains { $0.kid == key.kid && $0 != key } }) else {
            throw AtemIdentityError.identityChanged
        }
        return (opened, true)
    }

    /// A rotation's key whose `k_backup` can no longer commit (a newer one landed, or its writer failed). One the
    /// newest `k_backup` lists committed here first, so this Mac keeps it with its other listed keys, announcing it only
    /// while current. Any other was never used and is dropped with its backup.
    private func settlePendingKey(_ log: MembershipLog, keys: [AccountDataKey]) throws {
        let listed = log.kBackup()?.kids ?? []
        guard let pending = saved.pendingDataKey, listed.contains(pending.kid) else { return try abandonPendingKey() }
        let held = keys + (try dataKeys.recoveryKeys(dataAccount: accountID))
        try dataKeys.replaceAll(listed.compactMap { kid in held.first { $0.kid == kid } }, dataAccount: accountID)
        let current = listed.first == pending.kid
        try persist { $0.pendingDataKey = nil; $0.backup = nil; if current { $0.unannouncedKid = pending.kid } }
        backup = nil
        if current { announceCommittedKey() }
    }

    /// `keys` are what the committed `k_backup` lists. `announce` when this Mac committed it: only then may it sign
    /// `enabling` for the new kid.
    private func installPendingKey(_ keys: [AccountDataKey], announce: Bool) throws {
        guard let pending = saved.pendingDataKey else { return }
        if pending.kids != nil { try dataKeys.replaceAll(keys, dataAccount: accountID) }
        else { try dataKeys.install(AccountDataKey(kid: pending.kid, key: pending.bytes), dataAccount: accountID) }
        // The journal gives way to the marker in one write, so a crash can't lose the announcement.
        try persist { $0.pendingDataKey = nil; if announce { $0.unannouncedKid = pending.kid } }
        if announce { announceCommittedKey() }
    }

    /// The key was never committed or used: it and its unsigned or refused backup are dropped.
    private func abandonPendingKey() throws {
        try persist { $0.pendingDataKey = nil; $0.backup = nil }
        backup = nil
    }

    /// Import never replaces an existing genesis, device ID or signing key.
    /// A successful recovery request still waits for manager approval / the host's 24-hour timer.
    func restoreAccount(kit: RemoteRecoveryKit) async throws -> String {
        try begin(); defer { busy = false }
        guard kit.accountID == accountID, saved.bootstrap == nil else { throw RemoteRecoveryError.requiresReview }
        if let existing = saved.restoreKit {
            guard try RemoteRecoveryKit(text: existing) == kit else { throw RemoteRecoveryError.invalidCheckpoint }
        } else { try persist { $0.restoreKit = kit.text() } }
        if restoreOperation == nil {
            restoreOperation = try RemoteRecoveryRestore(kit: kit, checkpoint: saved.restore,
                now: now(),
                persist: { [unowned self] bytes in try self.persist { $0.restore = bytes } })
        }
        let operation = restoreOperation!
        try await operation.confirmCurrentHead(on: http, replacementDeviceID: managerID, now: now,
            check: { try Task.checkCancellation() })
        guard operation.phase == .readyToEnroll || operation.phase == .enrollmentPending || operation.phase == .published else {
            return operation.statusText
        }
        let recovered = try operation.recoveredKeys()
        try commitRestoredLog(operation.verifiedLog())
        try dataKeys.installRecovered(recovered.map { AccountDataKey(kid: $0.kid, key: $0.k) }, dataAccount: accountID)
        try identity.markRecoverySaved(signingPublicKey: identity.remotePublicKeys().signing)
        if operation.phase == .published {
            if let member = membershipLog?.member(deviceId: managerID), member.status == .active {
                return "Account restored. This device is an active member of your signed device list."
            }
            return operation.statusText
        }
        let request: AppendRequest
        if let pending = try operation.outstanding() { request = pending }
        else {
            let keys = try identity.remotePublicKeys()
            let member: [String: Any] = ["device_id": managerID, "kind": "native", "roles": ["control", "manage", "view"],
                "auth_key": ["alg": "p256", "pub": keys.signing.base64URLEncodedString()],
                "enc_key": ["alg": "x25519", "pub": keys.encryption.base64URLEncodedString()]]
            let json = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: member), as: UTF8.self))
            let accepted = await confirmReplacement(kit.accountID)
            guard accepted, try identity.remotePublicKeys().signing == keys.signing,
                  try identity.remotePublicKeys().encryption == keys.encryption else { throw RemoteRecoveryError.confirmationRequired }
            request = try operation.enroll(confirmedMemberJSON: json, signedAt: now().wallMs)
        }
        switch try await http.append(genesisHash: kit.genesisHash, request: request) {
        case .stored:
            _ = try operation.relayStored(now: now())
            try commitRestoredLog(operation.verifiedLog())
        case .conflict(let page):
            _ = try operation.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
        }
        return operation.statusText
    }

    private func commitRestoredLog(_ restored: MembershipLog) throws {
        guard let previous = membershipLog else { try commitLog(restored); return }
        let log = previous.snapshot()
        let result = try log.extend(entries: restored.entries(), now: now())
        try commitLog(log)
        guard result.stop == nil, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
    }
}

/// The automatic device check (designs/projects §5.2): what this Mac remembers, asks and answers.
extension AstationRecoveryCoordinator {
    /// Connects this Mac to `hosts` of `log`, so that their welcomes are remembered.
    typealias ReachHosts = (_ hosts: Set<String>, _ log: MembershipLog) async throws -> Void

    /// The remembered answers for `log`'s list.
    func deviceCheck(for log: MembershipLog) -> RemoteDeviceCheck {
        let genesis = log.genesisHash()
        if let savedDeviceCheck, savedDeviceCheck.genesis == genesis { return savedDeviceCheck }
        let check = makeDeviceCheck(genesis)
        savedDeviceCheck = check
        return check
    }

    /// The check of one change this Mac signs at `log`'s head. `earlier` is its pass from before the owner was asked.
    private func devicePass(_ need: VerifierRequirement, in log: MembershipLog, earlier: RemoteDeviceCheck.Pass? = nil,
        reach: ReachHosts, current: @escaping () -> Bool) async throws -> RemoteDeviceCheck.Pass {
        guard let station = http as? RemoteDeviceCheck.Station else { throw RemoteDeviceCheck.Blocker.station }
        return try await deviceCheck(for: log).pass(need, in: log, device: managerID, earlier: earlier, station: station,
            origin: relayURL, reach: { try await reach($0, log) }, current: { try Self.requireCurrent(current) })
    }

    private static func requireCurrent(_ current: () -> Bool) throws {
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
    }

    /// The background round: a manager asks the other member devices it has no answer from.
    func askSilentDevices(current: @escaping () -> Bool) async throws {
        guard let log = try committedManagerLog(), let station = http as? any RemoteVerifierReportTransport else { return }
        try await deviceCheck(for: log).askSilent(in: log, device: managerID, station: station, origin: relayURL,
            current: { try Self.requireCurrent(current) })
    }

    /// This Mac is a device of its committed list, so other devices may ask what it reads.
    var answersDeviceChecks: Bool {
        guard !uncertain, let log = membershipLog, log.frozen() == nil, let member = log.member(deviceId: managerID) else { return false }
        return member.status == .active && member.kind == "native"
    }

    /// This Mac and the account's other devices, and how many of them are known to read what this Mac reads. nil
    /// while this Mac isn't on a device list.
    var devicesReady: (ready: Int, all: Int)? {
        guard answersDeviceChecks, let log = membershipLog else { return nil }
        return try? deviceCheck(for: log).ready(in: log, device: managerID)
    }

    /// Answers the checks other devices asked of this Mac, with no prompt.
    func answerDeviceChecks(current: @escaping @MainActor @Sendable () -> Bool,
        transport: (@escaping @MainActor @Sendable () -> Bool) throws -> any RemoteVerifierReportTransport) async throws {
        guard current(), !Task.isCancelled, answersDeviceChecks, let log = membershipLog?.snapshot() else { return }
        try requireDurableRecoveryCheckpoint()
        let anchor = try RemoteVerifierReportAnchor(log: log)
        let head = log.head(), slot = RemoteDeviceCheck.slot, origin = relayURL
        let active: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return current() && !Task.isCancelled && !self.uncertain && self.membershipLog?.head() == head &&
                self.membershipLog?.frozen() == nil
        }
        let station = try transport(active)
        let challenges = try await station.verifierChallenges(genesisHash: anchor.genesisHash,
            signer: "member:" + managerID, slot: slot, expected: head)
        guard active(), challenges.count <= 16 else { throw RemoteChannelError.staleLink }
        deliveredVerifierChallenges.formIntersection(challenges)
        for challenge in challenges where !deliveredVerifierChallenges.contains(challenge) {
            guard active() else { throw RemoteChannelError.staleLink }
            try requireDurableRecoveryCheckpoint()
            // An inbox entry can expire while an earlier entry is being answered.
            let wall = now().wallMs
            let parsed = try parseVerifierReportChallenge(challengeJson: challenge)
            guard wall < parsed.expiresAt else { continue }
            let report = try identity.verifierReport(log: log, anchor: anchor, memberID: managerID,
                challengeJSON: challenge, slot: slot, origin: origin, wallMs: wall, current: active)
            let receipt = try await station.publishVerifierReport(genesisHash: anchor.genesisHash,
                challengeJSON: challenge, expected: head, reportJSON: report)
            guard active() else { throw RemoteChannelError.staleLink }
            // Station may have kept an earlier valid signature for this same body.
            let body = try signedObjectInfo(json: report).bodyJcs
            let receivedAt = now().wallMs
            guard receipt.reports.contains(where: { returned in
                guard let proof = try? verifyVerifierReport(log: log, reportJson: returned,
                    expectedChallengeJson: challenge, nowMs: receivedAt), proof.atHead else { return false }
                return (try? signedObjectInfo(json: returned).bodyJcs) == body
            })
            else { throw RemoteRecoveryTransportError.invalidResponse }
            deliveredVerifierChallenges.insert(challenge)
        }
    }

    func hostSenderMembership(checkMessagingStation: Bool = false) async throws -> MembershipLog {
        try begin(); defer { busy = false }
        if checkMessagingStation { hostMessagingStationGenesis = nil }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        if checkMessagingStation, await stationOffersHostMessaging() { hostMessagingStationGenesis = log.genesisHash() }
        return log.snapshot()
    }

    /// The head of the device list this Mac last committed.
    var committedHead: LogHead? { membershipLog?.head() }
}

extension AstationRecoveryCoordinator {
    struct ServiceControlReview {
        let integrationID: String
        let integrationName: String
        let issuer: String
        let ownerAccount: String
        let stationOrigin: String
        let recordID: String
        let body: ControlRecordBody
        let request: SignRequest
    }

    // Production supplies no authorization until the real delegated joint checks pass.
    var delegatedControlsAvailable: Bool { authorizeDelegatedControl != nil }

    func localControlActivity(stationOrigin: String? = nil) throws -> [RemoteControlActivity] {
        guard !busy, !uncertain, let log = membershipLog else { throw RemoteRecoveryError.busy }
        return try controls(stationOrigin: stationOrigin).activity(log: log)
    }

    func exportControlRecoveryEvidence(stationOrigin: String? = nil, current: () -> Bool) throws -> String {
        guard !busy, !uncertain, current() else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        // Reading retained public evidence needs neither network access nor new
        // signing authority. Removed managers' originals must remain exportable.
        return try controls(stationOrigin: stationOrigin).recoveryEvidenceJSON(authorJournal: readControlJournal)
    }

    private func requireDurableRecoveryCheckpoint() throws {
        guard let checkpoint = try store.read(), checkpoint.count <= 8_388_608 else {
            throw RemoteRecoveryError.notCommitted
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(PropertyListDecoder().decode(Saved.self, from: checkpoint)) == encoder.encode(saved) else {
            uncertain = true
            throw RemoteRecoveryError.storageUncertain
        }
    }

    var controlRecoveryAvailable: Bool { delegatedControlsAvailable && controlRecoveryAuthority != nil }

    /// The account store owns all outboxes under its process lock. A host
    /// interrupt saved at another Station is still part of this origin's review.
    func localControlAuthorInventory(stationOrigin: String, current: () -> Bool) throws -> RemoteControlAuthorInventory {
        guard !busy, !uncertain else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        guard current(), !Task.isCancelled, PortalIntegrationRecord.validOrigin(stationOrigin),
              let log = membershipLog, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        let journal = try readControlJournal(member: managerID)
        let origins = (saved.controlPublications ?? [:]).keys.sorted()
        let recoveryOrigins = (saved.controlRecoveryPublications ?? [:]).keys.sorted()
        guard origins.count <= 64, recoveryOrigins.count <= 64 else { throw RemoteControlPublicationError.full }
        let inventory = try journal.inventory(stationOrigin: stationOrigin,
            outboxes: origins.map { try controls(stationOrigin: $0) },
            recoveryCopies: recoveryOrigins.map { try recoveryControls(origin: $0) })
        try requireDurableRecoveryCheckpoint()
        guard current(), !Task.isCancelled, membershipLog?.head() == log.head(),
              membershipLog?.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        return inventory
    }

    func localControlRecoveryOriginals(stationOrigin: String, current: () -> Bool) throws -> [RemoteControlActivity] {
        guard !busy, !uncertain, current(), let log = membershipLog else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        guard saved.controlPublications?[stationOrigin] != nil else { return [] }
        return try controls(stationOrigin: stationOrigin).activity(log: log).filter(\.signed)
    }

    struct StationRecoveryOriginal {
        let body: ControlRecordBody
        fileprivate let recordJSON: String
        fileprivate let review: RemoteControlRecoveryPreparation
    }

    func loadStationRecoveryOriginals(for review: RemoteControlRecoveryPreparation,
        current: () -> Bool) async throws -> [StationRecoveryOriginal] {
        try begin(); defer { busy = false }
        let context = review.context
        guard current(), !Task.isCancelled, context.stationOrigin == relayURL, context.accountID == accountID,
              let log = membershipLog, log.genesisHash() == context.genesisHash, log.frozen() == nil,
              log.head() == context.membershipHead, let transport = http as? RemoteControlRecoveryOriginalsTransport
        else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        let records = try await transport.controlRecoveryOriginals(for: review)
        guard current(), !Task.isCancelled, membershipLog?.head() == context.membershipHead,
              membershipLog?.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        return try records.map { record in
            let body = try parseControlRecord(recordJson: record)
            guard body.accountId == accountID, body.genesisHash == context.genesisHash,
                  body.origin == relayURL, body.signer.hasPrefix("member:"),
                  ["revoke", "interrupt_running"].contains(body.action),
                  case .refused(let reason) = try verifyControlRecord(log: log, recordJson: record),
                  reason == "removed_manager" else { throw RemoteRecoveryError.requiresReview }
            // The SDK returns removed_manager only after verifying a historical manager key.
            return StationRecoveryOriginal(body: body, recordJSON: record, review: review)
        }
    }

    func loadControlRecoveryPreparation(stationOrigin: String, current: () -> Bool) async throws -> RemoteControlRecoveryPreparation {
        try begin(); defer { busy = false }
        guard current(), !Task.isCancelled, let kit = try currentKit(), let log = membershipLog,
              log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        let head = log.head()
        let source = try controlActivitySource(origin: stationOrigin, log: log)
        guard let transport = source as? RemoteControlRecoveryReviewTransport else {
            throw RemoteRecoveryTransportError.unavailable
        }
        let result = try await transport.controlRecoveryReview(accountID: accountID, genesisHash: kit.genesisHash, expected: head)
        guard current(), !Task.isCancelled, membershipLog?.frozen() == nil, membershipLog?.head() == head,
              result.context.accountID == accountID, result.context.genesisHash == kit.genesisHash,
              result.context.stationOrigin == stationOrigin, result.context.membershipHead == head else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        if !(saved.controlJournalIDs ?? [:]).isEmpty {
            try readControlJournal(member: managerID).reconcileSupersedingPlan(result)
        }
        // Reading a plan never installs recovery signing or publication authority.
        return result
    }

    func checkSigningHold(_ context: RemoteControlRecoveryContext, current: () -> Bool) async throws -> RemoteStationPlanEnd.Outcome? {
        try begin(); defer { busy = false }
        guard current(), !Task.isCancelled, context.stationOrigin == relayURL, context.accountID == accountID,
              try currentKit()?.genesisHash == context.genesisHash,
              let station = http as? RemoteRecoveryHTTP else { throw RemoteRecoveryError.requiresReview }
        guard let end = try await station.planEnd(for: context) else { return nil }
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try readControlJournal(member: managerID).reconcilePlanEnd(end)
        return end.outcome
    }

    /// A transport retry sends the existing signed evidence without a second owner prompt.
    func retrySignerReport(_ context: RemoteControlRecoveryContext, current: () -> Bool) async throws -> Bool {
        try begin(); defer { busy = false }
        guard current(), !Task.isCancelled, context.stationOrigin == relayURL, context.accountID == accountID,
              let station = http as? RemoteRecoveryHTTP, let log = membershipLog, log.frozen() == nil,
              log.genesisHash() == context.genesisHash, log.head() == context.membershipHead else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        guard let submission = try readControlJournal(member: managerID).exposedSubmission(for: context, log: log) else {
            return false
        }
        let retained = try await station.retainSignerReport(submission)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        return retained
    }

    /// The slot this Mac's own report of a recovery plan is retained under.
    func localSignerReportSlot(_ context: RemoteControlRecoveryContext) throws -> String {
        try requireDurableRecoveryCheckpoint()
        guard !uncertain, let log = membershipLog, log.frozen() == nil, context.accountID == accountID,
              context.stationOrigin == relayURL, context.genesisHash == log.genesisHash(),
              context.membershipHead == log.head() else { throw RemoteRecoveryError.requiresReview }
        return "astation-macos"
    }

    func submitSignerReport(_ context: RemoteControlRecoveryContext, slot: String, preview: RemoteControlAuthorInventory,
        current: () -> Bool) async throws {
        try begin(); defer { busy = false }
        guard current(), !Task.isCancelled, context.stationOrigin == relayURL, context.accountID == accountID,
              try currentKit()?.genesisHash == context.genesisHash,
              let station = http as? RemoteRecoveryHTTP else { throw RemoteRecoveryError.requiresReview }
        let log = try await refreshedLog(genesis: context.genesisHash)
        try requireDelegatedControl(log)
        guard current(), !Task.isCancelled, log.head() == context.membershipHead else { throw RemoteChannelError.staleLink }
        guard slot == (try localSignerReportSlot(context)) else { throw RemoteRecoveryError.requiresReview }
        let issued = try await station.signerChallenge(for: context, memberID: managerID, slot: slot,
            nowMs: { Self.clock().wallMs })
        guard current(), !Task.isCancelled, membershipLog?.head() == context.membershipHead else { throw RemoteChannelError.staleLink }
        try requireDelegatedControl(log)
        // The protected hold spans authentication; release the process lock while the owner responds.
        let review = try pinnedControlJournal(log: log, member: managerID).reviewReport(issued,
            log: log, preview: preview, nowMs: now().wallMs,
            outboxes: (saved.controlPublications ?? [:]).keys.map { try controls(stationOrigin: $0) },
            recoveryCopies: (saved.controlRecoveryPublications ?? [:]).keys.map { try recoveryControls(origin: $0) })
        guard await confirmOwner(review.request), current(), !Task.isCancelled else { throw RemoteRecoveryError.confirmationRequired }
        let confirmedAt = Self.clock().monoMs
        let latest = try await refreshedLog(genesis: context.genesisHash)
        guard current(), !Task.isCancelled, latest.head() == context.membershipHead,
              let key = latest.member(deviceId: managerID)?.authKey, key.alg == .p256 else { throw RemoteChannelError.staleLink }
        try requireDelegatedControl(latest)
        try requireDurableRecoveryCheckpoint()
        let submission = try pinnedControlJournal(log: latest, member: managerID).finishReport(review,
            log: latest, nowMs: { now().wallMs },
            current: { current() && !Task.isCancelled },
            sign: { keyRequest in
                let time = Self.clock()
                guard time.monoMs >= confirmedAt, time.monoMs - confirmedAt < 30_000,
                      time.wallMs >= issued.challenge.issuedAt, time.wallMs < issued.challenge.expiresAt else {
                    throw RemoteRecoveryError.confirmationRequired
                }
                return try identity.signRecoveryReport(keyRequest, expectedPublicKey: key.raw)
            })
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        guard try await station.retainSignerReport(submission) else { throw RemoteRecoveryError.requiresReview }
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
    }

    func localControlRecoveryReviews(stationOrigin: String? = nil, current: () -> Bool) throws -> [RemoteControlRecoveryReview] {
        guard !busy, !uncertain, current() else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        return try retainedRecoveryControls(origin: stationOrigin ?? relayURL)?.reviews() ?? []
    }

    func prepareControlRecoveryCopy(recordID: String, context: RemoteControlRecoveryContext,
        stationOriginal: StationRecoveryOriginal? = nil, current: () -> Bool) async throws -> RemoteControlRecoveryReview {
        try begin(); defer { busy = false }
        guard controlRecoveryAvailable, let authority = controlRecoveryAuthority else {
            throw AstationDelegatedControlError.notVerified
        }
        guard current(), !Task.isCancelled, context.stationOrigin == relayURL, context.accountID == accountID,
              let kit = try currentKit(), kit.genesisHash == context.genesisHash else {
            throw RemoteChannelError.staleLink
        }
        try requireDurableRecoveryCheckpoint()
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        try requireDelegatedControl(log)
        guard current(), !Task.isCancelled, log.head() == context.membershipHead else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        let original: String
        if let stationOriginal {
            guard stationOriginal.body.recordId == recordID, stationOriginal.review.context == context,
                  let transport = http as? RemoteControlRecoveryReviewTransport else { throw RemoteRecoveryError.requiresReview }
            let latest = try await transport.controlRecoveryReview(accountID: accountID, genesisHash: kit.genesisHash,
                expected: context.membershipHead)
            guard current(), !Task.isCancelled, latest.context == context,
                  latest.reconstructionHash == stationOriginal.review.reconstructionHash,
                  membershipLog?.head() == context.membershipHead, membershipLog?.frozen() == nil
            else { throw RemoteRecoveryError.requiresReview }
            try controls().checkRecoveryOriginal(stationOriginal.recordJSON)
            original = stationOriginal.recordJSON
        } else if let local = try controls().retainedDelivery(recordID: recordID) {
            original = local.recordJSON
        } else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        let recovery = try recoveryControls(origin: context.stationOrigin)
        let reviews = try recovery.reviews()
        var replacing: String?
        if let prior = reviews.last(where: { $0.context == context && $0.originalRecordID == recordID }) {
            guard prior.body.signer == "member:" + managerID, try canonicalJson(json: prior.originalRecordJSON) == canonicalJson(json: original) else {
                throw RemoteRecoveryError.requiresReview
            }
            do {
                try await authority.revalidate(prior, log: log)
            } catch RemoteRecoveryCopyReservationError.changed {
                // A later signed stop may have passed this reservation. A new
                // draft requires the Station to confirm the obligation again.
                replacing = prior.body.recordId
            }
            guard current(), !Task.isCancelled, log.head() == context.membershipHead else { throw RemoteChannelError.staleLink }
            try requireManager(log)
            try requireDelegatedControl(log)
            try requireDurableRecoveryCheckpoint()
            if replacing == nil { return prior }
        }
        let principal = try parseControlRecord(recordJson: original).principal
        let lastTime = reviews.last(where: { $0.body.principal == principal })?.body.issuedAt ?? 0
        let time = try await authority.reserve(originalRecordJSON: original, context: context,
            managerID: managerID, log: log, after: lastTime)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireDurableRecoveryCheckpoint()
        let latest = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(latest)
        try requireDelegatedControl(latest)
        guard current(), !Task.isCancelled, latest.head() == context.membershipHead else { throw RemoteChannelError.staleLink }
        try requireDurableRecoveryCheckpoint()
        return try recovery.prepare(originalRecordJSON: original, context: context, managerID: managerID,
            issuedAt: time, log: latest, authority: authority, replacingRecordID: replacing)
    }

    /// Owner confirmation signs only the protected recovery draft. No live feed,
    /// ordinary delivery, Portal mirror or recovery fence is changed here.
    func signControlRecoveryCopy(_ review: RemoteControlRecoveryReview, current: () -> Bool) async throws -> String {
        try begin(); defer { busy = false }
        guard controlRecoveryAvailable, let authority = controlRecoveryAuthority else {
            throw AstationDelegatedControlError.notVerified
        }
        guard current(), !Task.isCancelled, review.context.stationOrigin == relayURL,
              review.body.signer == "member:" + managerID, let kit = try currentKit(),
              kit.genesisHash == review.context.genesisHash else { throw RemoteChannelError.staleLink }
        try requireDurableRecoveryCheckpoint()
        let recovery = try recoveryControls(origin: relayURL)
        guard let retained = try recovery.reviews().first(where: { $0.body.recordId == review.body.recordId }),
              retained.context == review.context, retained.body == review.body, retained.request == review.request,
              retained.originalRecordJSON == review.originalRecordJSON else { throw RemoteRecoveryError.requiresReview }
        let before = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(before)
        try requireDelegatedControl(before)
        guard current(), !Task.isCancelled, before.head() == retained.context.membershipHead else {
            throw RemoteChannelError.staleLink
        }
        try requireDurableRecoveryCheckpoint()
        try await authority.revalidate(retained, log: before)
        guard current(), !Task.isCancelled, membershipLog?.head() == before.head() else { throw RemoteChannelError.staleLink }
        try requireManager(before)
        try requireDelegatedControl(before)
        try requireDurableRecoveryCheckpoint()
        var confirmedAt: UInt64 = 0
        if !retained.signed {
            try requireControlChange(retained.request)
            guard current(), !Task.isCancelled, await confirmOwner(retained.request), current(), !Task.isCancelled else {
                throw RemoteRecoveryError.confirmationRequired
            }
            confirmedAt = Self.clock().monoMs
        }
        try requireDurableRecoveryCheckpoint()
        let latest = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(latest)
        try requireDelegatedControl(latest)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try await authority.revalidate(retained, log: latest)
        guard current(), !Task.isCancelled, membershipLog?.head() == latest.head() else { throw RemoteChannelError.staleLink }
        try requireManager(latest)
        try requireDelegatedControl(latest)
        try requireDurableRecoveryCheckpoint()
        let provider = AstationMembershipKeyProvider(identity: identity, keyID: managerID,
            publicKey: try identity.remotePublicKeys().signing, controlRecordsAllowed: true)
        _ = try recovery.sign(recordID: retained.body.recordId, log: latest, provider: provider, authorJournal: pinnedControlJournal, authority: authority,
            confirmedAt: confirmedAt, now: { Self.clock().monoMs }, current: current)
        return try recovery.export(context: retained.context, recordIDs: [retained.body.recordId])
    }

    func exportControlRecoveryCopies(context: RemoteControlRecoveryContext, recordIDs: [String], current: () -> Bool) throws -> String {
        guard !busy, !uncertain, current(), context.accountID == accountID else { throw RemoteRecoveryError.requiresReview }
        try requireDurableRecoveryCheckpoint()
        guard let recovery = try retainedRecoveryControls(origin: context.stationOrigin) else {
            throw RemoteRecoveryError.requiresReview
        }
        return try recovery.export(context: context, recordIDs: recordIDs)
    }

    /// Send only an already durable signature. A lost reply retries the same
    /// bytes, without reserving another clock or asking the owner to sign again.
    func retainControlRecoveryCopy(_ review: RemoteControlRecoveryReview, current: () -> Bool) async throws -> RemoteControlRecoveryRetention {
        try begin(); defer { busy = false }
        guard current(), !Task.isCancelled, review.signed, review.context.stationOrigin == relayURL,
              review.context.accountID == accountID, let log = membershipLog, log.frozen() == nil,
              log.head() == review.context.membershipHead, log.genesisHash() == review.context.genesisHash else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        guard let recovery = try retainedRecoveryControls(origin: review.context.stationOrigin),
              try recovery.reviews().contains(review) else { throw RemoteRecoveryError.requiresReview }
        let json = try recovery.export(context: review.context, recordIDs: [review.body.recordId])
        let source = try controlActivitySource(origin: review.context.stationOrigin, log: log)
        guard let reviews = source as? RemoteControlRecoveryReviewTransport,
              let retention = source as? RemoteControlRecoveryRetentionTransport else {
            throw RemoteRecoveryTransportError.unavailable
        }
        let preparation = try await reviews.controlRecoveryReview(accountID: accountID,
            genesisHash: review.context.genesisHash, expected: review.context.membershipHead)
        guard current(), !Task.isCancelled, preparation.context == review.context,
              membershipLog?.head() == review.context.membershipHead, membershipLog?.frozen() == nil else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        guard try recovery.export(context: review.context, recordIDs: [review.body.recordId]) == json else {
            throw RemoteRecoveryError.requiresReview
        }
        let receipt = try await retention.retainControlRecoveryCopies(context: review.context, copiesJSON: json)
        guard current(), !Task.isCancelled, membershipLog?.head() == review.context.membershipHead,
              membershipLog?.frozen() == nil, receipt.recordIDs == [review.body.recordId] else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireDurableRecoveryCheckpoint()
        // Keep the protected original and copy. This receipt is neither a live
        // feed ACK nor evidence that the replacement snapshot may be opened.
        return receipt
    }

    private func retainedRecoveryControls(origin: String) throws -> RemoteControlRecoveryPublication? {
        guard PortalIntegrationRecord.validOrigin(origin) else { throw RemoteRecoveryError.requiresReview }
        // Evidence reads must not consume origin slots by creating empty journals.
        guard saved.controlRecoveryPublications?[origin] != nil else { return nil }
        return try recoveryControls(origin: origin)
    }

    private func recoveryControls(origin: String) throws -> RemoteControlRecoveryPublication {
        guard PortalIntegrationRecord.validOrigin(origin), let kit = try currentKit() else { throw RemoteRecoveryError.requiresReview }
        if let value = controlRecoveryPublications[origin] { return value }
        let retained = Set((saved.controlRecoveryPublications ?? [:]).keys).union(controlRecoveryPublications.keys)
        guard retained.contains(origin) || retained.count < 64 else { throw RemoteControlPublicationError.full }
        let save: (Data) throws -> Void = { [unowned self] bytes in
            try self.persist {
                $0.version = 6
                $0.controlRecoveryPublications = ($0.controlRecoveryPublications ?? [:]).merging([origin: bytes]) { _, new in new }
            }
        }
        let value: RemoteControlRecoveryPublication
        if let data = saved.controlRecoveryPublications?[origin] {
            value = try RemoteControlRecoveryPublication(checkpoint: data, accountID: accountID,
                genesisHash: kit.genesisHash, stationOrigin: origin,
                draftJournal: { [unowned self] _, member in try self.readControlJournal(member: member) }, persist: save)
        } else {
            value = try RemoteControlRecoveryPublication(accountID: accountID, genesisHash: kit.genesisHash,
                stationOrigin: origin,
                draftJournal: { [unowned self] _, member in try self.readControlJournal(member: member) }, persist: save)
        }
        controlRecoveryPublications[origin] = value
        return value
    }

    struct ControlDiscoveryPage {
        let stationOrigin: String
        let feedID: String
        let after: UInt64
        let more: Bool
        let membershipHead: LogHead
    }

    func resumeControlActivity(generation: UUID, current: @escaping () -> Bool,
        updated: @escaping (String, MembershipLog, [RemoteControlActivity]) -> Void) {
        guard delegatedControlsAvailable, controlActivityContext?.generation != generation else { return }
        controlActivityTask?.cancel()
        controlActivityPages = [:]
        lastControlActivityOrigin = nil
        controlActivityContext = (generation, current, updated)
        refreshControlActivityInBackground()
    }

    func stopControlActivity() {
        controlActivityContext = nil
        controlActivityPages = [:]
        lastControlActivityOrigin = nil
        controlActivityTask?.cancel()
    }

    /// One bounded feed page per tick, rotating origins even after a failure.
    /// An unavailable Station never blocks another one or resolves its alerts.
    func refreshControlActivityInBackground() {
        guard delegatedControlsAvailable, !busy, !uncertain, controlActivityTask == nil,
              let context = controlActivityContext, context.current() else { return }
        let current: () -> Bool = { [weak self] in
            self?.controlActivityContext?.generation == context.generation && context.current()
        }
        controlActivityTask = Task { [weak self] in
            guard let self else { return }
            defer { self.controlActivityTask = nil }
            do {
                guard let log = self.membershipLog else { return }
                let origins = try self.controlActivityOrigins(log)
                let origin = origins.first(where: { $0 > (self.lastControlActivityOrigin ?? "") }) ?? origins[0]
                self.lastControlActivityOrigin = origin
                let page = try await self.discoverControlActivity(previous: self.controlActivityPages[origin],
                    stationOrigin: origin, current: current)
                guard current(), !Task.isCancelled else { return }
                let activity = try await self.refreshControlActivity(stationOrigin: origin, current: current)
                guard current(), !Task.isCancelled, !self.uncertain, let log = self.membershipLog else { return }
                try self.requireManager(log)
                try self.requireDelegatedControl(log)
                self.controlActivityPages[origin] = page
                context.updated(origin, log, activity)
            } catch {
                // Keep the previous cursor and durable journal for the next tick.
                // An unavailable source is never an empty, resolved alert set.
            }
        }
    }

    /// One bounded page per refresh. A list change restarts discovery at zero.
    func discoverControlActivity(previous: ControlDiscoveryPage?, stationOrigin: String? = nil,
        current: () -> Bool) async throws -> ControlDiscoveryPage {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        guard current(), !Task.isCancelled, let kit = try currentKit(), let anchor = membershipLog else {
            throw RemoteChannelError.staleLink
        }
        let origin = stationOrigin ?? relayURL
        let source = try controlActivitySource(origin: origin, log: anchor)
        guard let transport = source as? RemoteControlFeedTransport else { throw RemoteChannelError.staleLink }
        let log = try await refreshedLog(genesis: kit.genesisHash, transport: source)
        try requireControlActivitySource(origin: origin, log: log)
        try requireManager(log)
        try requireDelegatedControl(log)
        let heads = try relayDecodeToHost(message: await transport.controlHeads(genesisHash: kit.genesisHash))
        guard current(), !Task.isCancelled, case .heads(let feeds, let head) = heads,
              head == log.head(), feeds.count == 1, feeds[0].origin == origin else {
            throw RemoteRecoveryError.requiresReview
        }
        try requireControlActivitySource(origin: origin, log: log)
        let feed = feeds[0]
        let after = previous.flatMap {
            $0.more && $0.stationOrigin == origin && $0.feedID == feed.feedId && $0.membershipHead == log.head() ? $0.after : nil
        } ?? 0
        let call = try relayControlSync(requestId: UUID().uuidString.lowercased(), origin: origin, feedId: feed.feedId, after: after)
        let result = try await transport.controlSync(genesisHash: kit.genesisHash, callJSON: call)
        guard current(), !Task.isCancelled, try relayControlSyncAnswers(call: call, result: result) == .answers,
              case .controlSyncResult(_, _, let feedID, _, let feedHead, _, let records) = try relayDecodeToHost(message: result),
              records.count <= 64, feedHead >= max(after, feed.head), !records.isEmpty || feedHead == after else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        try requireControlActivitySource(origin: origin, log: log)
        let latest = try await refreshedLog(genesis: kit.genesisHash, transport: source)
        guard current(), !Task.isCancelled, latest.head() == log.head() else { throw RemoteChannelError.staleLink }
        try requireManager(latest)
        try requireDelegatedControl(latest)
        try requireControlActivitySource(origin: origin, log: latest)
        let journal = try controls(stationOrigin: origin)
        for row in records {
            // Feed entries can be future or malformed record types; they grant no authority.
            guard let body = try? parseControlRecord(recordJson: row.recordJson), body.signer.hasPrefix("member:"),
                  case .refused(let reason) = try? verifyControlRecord(log: latest, recordJson: row.recordJson),
                  reason == "removed_manager" else { continue }
            do { try journal.retainRemovedManagerStop(recordJSON: row.recordJson, log: latest) }
            catch RemoteControlPublicationError.invalidRecord { continue }
        }
        let cursor = records.last?.feedSeq ?? after
        return ControlDiscoveryPage(stationOrigin: origin, feedID: feedID, after: cursor,
            more: cursor < feedHead, membershipHead: latest.head())
    }

    func prepareControlResign(recordID: String, current: () -> Bool) async throws -> RemoteControlReview {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        guard current(), !Task.isCancelled, let kit = try currentKit(), let transport = http as? RemoteControlTransport else {
            throw RemoteChannelError.staleLink
        }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        try requireDelegatedControl(log)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        let journal = try controls()
        guard try journal.activity(log: log).contains(where: { $0.body.recordId == recordID && $0.managerReviewRequired }) else {
            throw RemoteRecoveryError.requiresReview
        }
        if let saved = try journal.savedResignReview(recordID: recordID) {
            guard saved.body.signer == "member:" + managerID else { throw RemoteRecoveryError.requiresReview }
            if !saved.signed { _ = try journal.signingRequest(recordID: saved.body.recordId, log: log) }
            return saved
        }
        let heads = try relayDecodeToHost(message: await transport.controlHeads(genesisHash: kit.genesisHash))
        guard current(), !Task.isCancelled, case .heads(let feeds, let head) = heads,
              head == log.head(), feeds.count == 1, feeds[0].origin == relayURL,
              let source = try journal.activity(log: log).first(where: { $0.body.recordId == recordID }) else {
            throw RemoteRecoveryError.requiresReview
        }
        let time = try await transport.reserveControlTime(genesisHash: kit.genesisHash, principal: source.body.principal,
            managerID: managerID, expected: log.head())
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        return try journal.prepareResign(recordID: recordID, managerID: managerID, issuedAt: time,
            feedID: feeds[0].feedId, log: log)
    }

    func commitControlResign(_ review: RemoteControlReview, current: () -> Bool) async throws -> RemoteControlDelivery {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        guard current(), !Task.isCancelled, let source = review.resignsRecordID, let kit = try currentKit(),
              let saved = try controls().savedResignReview(recordID: source), saved.body == review.body,
              saved.request == review.request, review.body.signer == "member:" + managerID else {
            throw RemoteRecoveryError.requiresReview
        }
        if !saved.signed {
            try await signControl(recordID: review.body.recordId, request: review.request, genesis: kit.genesisHash, current: current)
        }
        // The original record retains its independently approved Portal mirror.
        return try await deliverControl(review.body.recordId, portal: nil, current: current)
    }

    func cancelUnsignedControlResign(recordID: String) throws {
        guard !busy, !uncertain, let review = try controls().savedResignReview(recordID: recordID), !review.signed else {
            throw RemoteRecoveryError.requiresReview
        }
        try controls().cancelUnsigned(recordID: review.body.recordId, authorJournal: readControlJournal)
    }

    func refreshControlActivity(stationOrigin: String? = nil, current: @escaping () -> Bool) async throws -> [RemoteControlActivity] {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable, current(), let kit = try currentKit(), let anchor = membershipLog else {
            throw AstationDelegatedControlError.notVerified
        }
        let origin = stationOrigin ?? relayURL
        let source = try controlActivitySource(origin: origin, log: anchor)
        guard let transport = source as? RemoteControlStatusTransport else { throw RemoteChannelError.staleLink }
        let log = try await refreshedLog(genesis: kit.genesisHash, transport: source)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireManager(log)
        try requireDelegatedControl(log)
        try requireControlActivitySource(origin: origin, log: log)
        let activity = try controls(stationOrigin: origin).activity(log: log)
        let ids = activity.filter(\.signed).map { $0.body.recordId }
        func readStatus(_ station: String, _ transport: RemoteControlStatusTransport,
            _ recordIDs: [String]) async throws -> [String: RemoteControlApplicationState] {
            var result: [String: RemoteControlApplicationState] = [:]
            for offset in stride(from: 0, to: recordIDs.count, by: 64) {
                let batch = Array(recordIDs[offset..<min(offset + 64, recordIDs.count)])
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                try requireControlActivitySource(origin: station, log: log)
                let page = try await transport.controlStatus(genesisHash: kit.genesisHash, recordIDs: batch, expected: log.head())
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                try requireControlActivitySource(origin: station, log: log)
                guard Set(page.keys) == Set(batch) else { throw RemoteRecoveryTransportError.invalidResponse }
                result.merge(page) { _, new in new }
            }
            return result
        }
        let reports = try await readStatus(origin, transport, ids)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireControlActivitySource(origin: origin, log: log)
        // Reject a changed list even if a delayed status response looked complete.
        let latest = try await refreshedLog(genesis: kit.genesisHash, transport: source)
        guard current(), !Task.isCancelled, latest.head() == log.head() else { throw RemoteChannelError.staleLink }
        try requireManager(latest)
        try requireDelegatedControl(latest)
        try requireControlActivitySource(origin: origin, log: latest)
        return try controls(stationOrigin: origin).activity(log: latest, status: reports)
    }

    func resumeControlDelivery(portal: PortalIntegrationHTTP, current: @escaping () -> Bool) {
        guard delegatedControlsAvailable else { return }
        controlDeliveryContext = (portal, current)
        retrySavedControlsIfNeeded()
    }

    private func retrySavedControlsIfNeeded() {
        guard delegatedControlsAvailable, !busy, !uncertain, controlDeliveryTask == nil,
              let context = controlDeliveryContext, context.current() else { return }
        controlDeliveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.controlDeliveryTask = nil }
            do {
                let origins = try self.pendingControlDeliveryOrigins()
                guard let origin = origins.first(where: { $0 > (self.lastControlDeliveryOrigin ?? "") }) ?? origins.first else { return }
                self.lastControlDeliveryOrigin = origin
                let deliveries = try await self.retryPendingControls(portal: context.portal,
                    stationOrigin: origin, current: context.current)
                for delivery in deliveries { self.onControlDelivery?(delivery) }
            } catch {
                Log.warn("[Delegated] Saved control delivery will resume after account access is available")
            }
        }
    }

    private func pendingControlDeliveryOrigins() throws -> [String] {
        let origins = Set((saved.controlPublications ?? [:]).keys).union(controlPublications.keys)
        return try origins.sorted().filter { try !controls(stationOrigin: $0).pendingDeliveryIDs().isEmpty }
    }

    private func requireDelegatedControl(_ log: MembershipLog) throws {
        guard let authorizeDelegatedControl else { throw AstationDelegatedControlError.notVerified }
        try authorizeDelegatedControl(log)
    }

    private func controls(stationOrigin: String? = nil) throws -> RemoteControlPublication {
        let origin = stationOrigin ?? relayURL
        guard PortalIntegrationRecord.validOrigin(origin) else { throw RemoteRecoveryError.requiresReview }
        if let value = controlPublications[origin] { return value }
        let retained = Set((saved.controlPublications ?? [:]).keys).union(controlPublications.keys)
        guard retained.contains(origin) || retained.count < 64 else { throw RemoteControlPublicationError.full }
        guard let kit = try currentKit() else { throw RemoteRecoveryError.notCommitted }
        let persistControl: (Data) throws -> Void = { [unowned self] bytes in
            try self.persist {
                $0.version = 6
                $0.controlPublications = ($0.controlPublications ?? [:]).merging([origin: bytes]) { _, new in new }
            }
        }
        let value: RemoteControlPublication
        if let data = saved.controlPublications?[origin] {
            value = try RemoteControlPublication(checkpoint: data, accountID: accountID, genesisHash: kit.genesisHash,
                stationOrigin: origin,
                draftJournal: { [unowned self] _, member in try self.readControlJournal(member: member) }, persist: persistControl)
        } else {
            value = try RemoteControlPublication(accountID: accountID, genesisHash: kit.genesisHash,
                stationOrigin: origin,
                draftJournal: { [unowned self] _, member in try self.readControlJournal(member: member) }, persist: persistControl)
        }
        controlPublications[origin] = value
        return value
    }

    private func controlActivitySource(origin: String, log: MembershipLog) throws -> RemoteRecoveryTransport {
        guard PortalIntegrationRecord.validOrigin(origin) else { throw RemoteRecoveryError.requiresReview }
        if origin == relayURL { return http }
        let value: RemoteControlStationTransport
        if let supplied = try controlStationTransports(log)[origin] { value = supplied }
        else {
            guard let retainedControlTransport, try retainedControlOrigins().contains(origin) else {
                throw RemoteChannelError.staleLink
            }
            value = try retainedControlTransport(origin)
        }
        guard PortalIntegrationRecord.validOrigin(origin), value.controlStationOrigin == origin else {
            throw RemoteRecoveryError.requiresReview
        }
        return value
    }

    private func retainedControlOrigins() throws -> Set<String> {
        let origins = Set((saved.controlPublications ?? [:]).keys)
        guard origins.union([relayURL]).count <= 64 else { throw RemoteRecoveryError.requiresReview }
        return origins
    }

    private func controlActivityOrigins(_ log: MembershipLog) throws -> [String] {
        var origins = Set(try controlStationTransports(log).keys)
        origins.insert(relayURL)
        if retainedControlTransport != nil { origins.formUnion(try retainedControlOrigins()) }
        guard origins.count <= 64, origins.allSatisfy(PortalIntegrationRecord.validOrigin) else {
            throw RemoteRecoveryError.requiresReview
        }
        return origins.sorted()
    }

    private func requireControlActivitySource(origin: String, log: MembershipLog) throws {
        if origin == relayURL { return }
        guard try controlStationTransports(log)[origin] != nil ||
                (retainedControlTransport != nil && retainedControlOrigins().contains(origin)) else {
            throw RemoteChannelError.staleLink
        }
    }

    /// Looking up a draft never creates a protected journal or a pin. A rolled-back
    /// outbox can predate its pin while the independent journal still retains the signature.
    private func readControlJournal(member: String) throws -> RemoteControlSigningJournal {
        try requireDurableRecoveryCheckpoint()
        guard member == managerID, let log = membershipLog else { throw RemoteRecoveryError.requiresReview }
        let journal = try controlSigningJournal(log, member)
        if let pinned = saved.controlJournalIDs?[journal.storageScope], pinned != journal.id {
            throw RemoteRecoveryError.storageUncertain
        }
        return journal
    }

    private func pinnedControlJournal(log: MembershipLog, member: String) throws -> RemoteControlSigningJournal {
        try requireDurableRecoveryCheckpoint()
        guard member == managerID, log.accountId() == accountID else {
            throw RemoteRecoveryError.requiresReview
        }
        let journal = try controlSigningJournal(log, member)
        let scope = journal.storageScope
        if let id = saved.controlJournalIDs?[scope] {
            guard journal.id == id else { throw RemoteRecoveryError.storageUncertain }
        } else {
            guard journal.canEstablishInitialPin else { throw RemoteRecoveryError.requiresReview }
            try journal.establish()
            try persist {
                $0.version = 6
                $0.controlJournalIDs = ($0.controlJournalIDs ?? [:]).merging([scope: journal.id]) { _, new in new }
            }
        }
        return journal
    }

    func requireServiceStopChange(origin: String) throws {
        guard origin == relayURL, !busy, !uncertain else { throw RemoteRecoveryError.requiresReview }
        try readControlJournal(member: managerID).requireStopChange(origin: origin)
    }

    func requireControlChange(_ request: SignRequest) throws {
        guard request.keyId == managerID, let json = request.bodyJson,
              request == (try RemoteConfirmedSigner.controlRequest(bodyJSON: json, keyID: managerID)) else {
            throw RemoteRecoveryError.requiresReview
        }
        try readControlJournal(member: managerID).requireStopChange(bodyJSON: json)
    }

    private func signControl(recordID: String, request: SignRequest, genesis: String, current: () -> Bool) async throws {
        let before = try await refreshedLog(genesis: genesis)
        try requireManager(before)
        try requireDelegatedControl(before)
        guard try controls().signingRequest(recordID: recordID, log: before) == request else {
            throw RemoteRecoveryError.requiresReview
        }
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireControlChange(request)
        guard await confirmOwner(request), current(), !Task.isCancelled else { throw RemoteRecoveryError.confirmationRequired }
        let confirmedAt = Self.clock().monoMs
        let log = try await refreshedLog(genesis: genesis)
        try requireManager(log)
        try requireDelegatedControl(log)
        let provider = AstationMembershipKeyProvider(identity: identity, keyID: managerID,
            publicKey: try identity.remotePublicKeys().signing, controlRecordsAllowed: true)
        _ = try controls().sign(recordID: recordID, log: log, provider: provider, authorJournal: pinnedControlJournal,
            confirmedAt: confirmedAt, now: { Self.clock().monoMs }, current: current)
    }

    static func controlService(record: PortalIntegrationRecord, log: MembershipLog) throws -> String? {
        guard let fingerprint = record.r9Svc, log.frozen() == nil else { return nil }
        let ids = try log.entries().compactMap { entry -> String? in
            let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
            guard body?["action"] as? String == "add", let member = body?["member"] as? [String: Any],
                  member["kind"] as? String == "service" else { return nil }
            return member["device_id"] as? String
        }
        let matches = try Set(ids).compactMap { log.member(deviceId: $0) }.filter {
            try $0.kind == "service" && RemoteServiceKeyFingerprint.compute($0.authKey) == fingerprint
        }
        return matches.count == 1 ? matches[0].deviceId : nil
    }

    func prepareServiceControl(_ record: PortalIntegrationRecord, portal: PortalIntegrationHTTP,
        interruptOnly: Bool, interruptRunning: Bool, current: () -> Bool) async throws -> ServiceControlReview {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        guard current(), record.stationOrigin == relayURL, let kit = try currentKit(),
              let transport = http as? RemoteControlTransport else { throw RemoteChannelError.staleLink }
        let log = try await refreshedLog(genesis: kit.genesisHash)
        try requireManager(log)
        try requireDelegatedControl(log)
        let records = try await portal.owned(stationOrigin: relayURL)
        guard current(), let fresh = records.first(where: { $0.id == record.id }), fresh.role == "owner",
              fresh.r9Svc == record.r9Svc, let key = fresh.r9Svc,
              let service = try Self.controlService(record: fresh, log: log),
              !interruptOnly || ["revoking", "revoked"].contains(fresh.state) else { throw AccountLoginError.changed }
        let heads = try relayDecodeToHost(message: await transport.controlHeads(genesisHash: kit.genesisHash))
        guard current(), case .heads(let feeds, let head) = heads, head == log.head(), feeds.count == 1,
              feeds[0].origin == relayURL else { throw RemoteRecoveryError.requiresReview }
        let principal = "service:" + service
        let time = try await transport.reserveControlTime(genesisHash: kit.genesisHash, principal: principal,
            managerID: managerID, expected: log.head())
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        let body = ControlRecordBody(accountId: accountID, genesisHash: kit.genesisHash, origin: relayURL,
            feedId: feeds[0].feedId, principal: principal, principalKey: key, signer: "member:" + managerID,
            action: interruptOnly ? "interrupt_running" : "revoke", interruptRunning: interruptOnly ? nil : interruptRunning,
            recordId: UUID().uuidString.lowercased(), issuedAt: time, integrationId: fresh.id, by: "owner")
        let mirror = interruptOnly ? nil : try RemoteControlPortalMirror(issuer: portal.configuration.issuer,
            ownerAccount: portal.ownerAccount, stationOrigin: relayURL, integrationID: fresh.id, interruptRunning: interruptRunning)
        let request = try controls().prepare(body: body, log: log, portalMirror: mirror)
        return ServiceControlReview(integrationID: fresh.id, integrationName: fresh.name, issuer: portal.configuration.issuer,
            ownerAccount: portal.ownerAccount, stationOrigin: relayURL, recordID: body.recordId, body: body, request: request)
    }

    /// Fresh confirmation happens only after the exact draft has been durably saved.
    func commitServiceControl(_ review: ServiceControlReview, portal: PortalIntegrationHTTP,
        current: () -> Bool) async throws -> RemoteControlDelivery {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        guard current(), review.issuer == portal.configuration.issuer, review.ownerAccount == portal.ownerAccount,
              review.stationOrigin == relayURL, let kit = try currentKit() else { throw AccountLoginError.changed }
        let journal = try controls()
        if try journal.retainedDelivery(recordID: review.recordID) == nil {
            guard try journal.signingRequest(recordID: review.recordID) == review.request else {
                throw RemoteRecoveryError.requiresReview
            }
            try await signControl(recordID: review.recordID, request: review.request, genesis: kit.genesisHash, current: current)
        }
        return try await deliverControl(review.recordID, portal: portal, current: current)
    }

    func cancelUnsignedControl(_ review: ServiceControlReview) throws {
        guard !busy, !uncertain else { throw RemoteRecoveryError.busy }
        try controls().cancelUnsigned(recordID: review.recordID, authorJournal: readControlJournal)
    }

    /// Existing signatures and Portal intents are retried; no owner approval is reused.
    func retryPendingControls(portal: PortalIntegrationHTTP, stationOrigin: String? = nil,
        current: () -> Bool) async throws -> [RemoteControlDelivery] {
        try begin(); defer { busy = false }
        guard delegatedControlsAvailable else { throw AstationDelegatedControlError.notVerified }
        let origin = stationOrigin ?? relayURL
        guard origin == relayURL || saved.controlPublications?[origin] != nil else {
            throw RemoteChannelError.staleLink
        }
        var results: [RemoteControlDelivery] = []
        let pending = try controls(stationOrigin: origin).pendingDeliveryIDs()
        let start = lastControlDeliveryRecord[origin].flatMap { pending.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        // Unavailable records must not keep later signed stops outside every batch.
        let batch = (Array(pending.dropFirst(start)) + Array(pending.prefix(start))).prefix(8)
        for id in batch {
            guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
            lastControlDeliveryRecord[origin] = id
            results.append(try await deliverControl(id, portal: portal, stationOrigin: origin, current: current))
        }
        return results
    }

    private func deliverControl(_ id: String, portal: PortalIntegrationHTTP?, stationOrigin: String? = nil,
        current: () -> Bool) async throws -> RemoteControlDelivery {
        guard current(), !Task.isCancelled, let kit = try currentKit() else {
            throw RemoteChannelError.staleLink
        }
        let origin = stationOrigin ?? relayURL
        let journal = try controls(stationOrigin: origin)
        guard let delivery = try journal.retainedDelivery(recordID: id) else { throw RemoteRecoveryError.notCommitted }
        if try journal.stationDeliveryNeeded(recordID: id) {
            do {
                guard let anchor = membershipLog?.snapshot() else { throw RemoteChannelError.staleLink }
                let membershipTransport = try controlDeliverySource(origin: origin, log: anchor)
                guard let target = membershipTransport as? RemoteControlTransport else { throw RemoteChannelError.staleLink }
                let log = try await refreshedLog(genesis: kit.genesisHash, transport: membershipTransport)
                try requireDelegatedControl(log)
                guard current(), !Task.isCancelled, let verified = try journal.delivery(recordID: id, log: log) else {
                    throw RemoteChannelError.staleLink
                }
                _ = try controlDeliverySource(origin: origin, log: log)
                _ = try await target.publishControl(log: log, recordJSON: verified.recordJSON)
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                _ = try controlDeliverySource(origin: origin, log: log)
                try journal.stationStored(verified)
            } catch {
                guard !uncertain, !journal.storageUncertain else { throw RemoteRecoveryError.storageUncertain }
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                Log.warn("[Delegated] Signed stop retained for Station retry or a fresh manager review")
            }
        }
        // This independent leg remains necessary even if Station is down or the signer lost manage.
        if let mirror = delivery.portalMirror, !delivery.portalSettled, let portal {
            do {
                let result = try await portal.mirrorRevoke(mirror)
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                switch result {
                case .confirmed: try journal.portalMirrored(delivery)
                case .finalRefusal(let reason): try journal.portalRefused(delivery, reason: reason)
                }
            } catch {
                guard !uncertain, !journal.storageUncertain else { throw RemoteRecoveryError.storageUncertain }
                guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
                Log.warn("[Delegated] Native revoke retained for Portal retry")
            }
        }
        guard let result = try journal.retainedDelivery(recordID: id) else { throw RemoteRecoveryError.notCommitted }
        return result
    }

    /// A retained signature goes only to the Station whose journal holds it.
    private func controlDeliverySource(origin: String, log: MembershipLog) throws -> RemoteRecoveryTransport {
        guard PortalIntegrationRecord.validOrigin(origin) else { throw RemoteRecoveryError.requiresReview }
        if origin == relayURL { return http }
        let source: RemoteControlStationTransport
        if let current = try controlStationTransports(log)[origin] { source = current }
        else if let retainedControlTransport { source = try retainedControlTransport(origin) }
        else { throw RemoteChannelError.staleLink }
        guard source.controlStationOrigin == origin else { throw RemoteRecoveryError.requiresReview }
        return source
    }

    private func controlStationTransports(_ log: MembershipLog) throws -> [String: RemoteControlStationTransport] {
        let targets = try additionalControlStations?(log) ?? [:]
        guard targets.count <= 63, targets[relayURL] == nil,
              targets.allSatisfy({ origin, transport in
                  PortalIntegrationRecord.validOrigin(origin) && transport.controlStationOrigin == origin
              }) else {
            throw RemoteRecoveryError.requiresReview
        }
        return targets
    }
}

enum AstationDelegatedControlError: LocalizedError {
    case notVerified
    var errorDescription: String? { "Delegated controls are waiting for the Station and native verification checks. Your existing access is unchanged." }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

extension AstationRecoveryCoordinator: ManagerRequestSource {}

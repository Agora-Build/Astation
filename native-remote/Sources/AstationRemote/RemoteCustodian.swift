import AtemClient
import Foundation

/// A custodian's durable state (e2e-encryption.md "Unlock custody (#234)"): per host, keyed by the
/// copy's own `host_id`, the floor, the sealed copy that set it and the release log; one high-water clock.
public struct RemoteCustodyState: Codable, Equatable, Sendable {
    public struct Floor: Codable, Equatable, Sendable {
        let hostTrustGen: UInt64
        let epoch: UInt64
        let bodyHash: String

        init(_ floor: CustodyFloor) {
            hostTrustGen = floor.hostTrustGen; epoch = floor.epoch; bodyHash = floor.bodyHash
        }
        var core: CustodyFloor { CustodyFloor(hostTrustGen: hostTrustGen, epoch: epoch, bodyHash: bodyHash) }
    }

    public struct Release: Codable, Equatable, Sendable {
        let hostTrustGen: UInt64
        let epoch: UInt64
        let storageKid: String
        let createdAt: UInt64
        let releasedAt: UInt64

        init(_ entry: UnlockReleased) {
            hostTrustGen = entry.hostTrustGen; epoch = entry.epoch; storageKid = entry.storageKid
            createdAt = entry.createdAt; releasedAt = entry.releasedAt
        }
        var core: UnlockReleased {
            UnlockReleased(hostTrustGen: hostTrustGen, epoch: epoch, storageKid: storageKid, createdAt: createdAt, releasedAt: releasedAt)
        }
    }

    public struct Host: Codable, Equatable, Sendable {
        var floor: Floor?
        /// The custody object that set the floor, as the Station served it. Still sealed to this device.
        var copy: String?
        var releases: [Release] = []
        /// Released kids an alarm was already raised for.
        var alarmed: [String] = []
    }

    var version = 1
    let account: String
    let genesis: String
    let device: String
    var highWater: UInt64 = 0
    var hosts: [String: Host] = [:]
}

/// A copy this custodian may release from: the object read now and the key it opened.
/// `storageKey` is plain bytes: keep it only while its prompt is open.
public struct RemoteCustodyHeld: Sendable {
    public let copy: String
    public let storageKey: Data
    public let body: CustodyBodyInfo
}

public enum RemoteCustodyReadOutcome: Sendable {
    /// Checks 1 to 15 passed; the floor was raised.
    case held(RemoteCustodyHeld, alarm: UnlockReleaseAlarm?)
    /// `stale`, `conflict`, `open_failed` or `key_check_mismatch`: the floor's copy, if it still opens.
    /// `hostFault` is a signed copy that doesn't open: tell the owner.
    case fallback(RemoteCustodyHeld?, code: String, hostFault: Bool)
    /// Fetch the list (at most once a minute per host), then read again.
    case listBehind
    /// Any other refusal: nothing is held.
    case refused(code: String)
}

public enum RemoteCustodyCheck: Sendable {
    /// An automatic refusal, ready to send; recorded by the host, never ending the unlock.
    case deny(UnlockDenied)
    /// Ask the owner: the verdict's confirmations, in order.
    case prompt(CheckedUnlockRequest)
}

/// The custodian reader: the floor, the high-water clock, W, the release log and the stale-key
/// decision, all judged by the shared core. Safe from any thread; the core reads `nowMs()` while signing.
public final class RemoteCustodian: CustodianClock, @unchecked Sendable {
    public static let maximumReleases = 64
    public let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider
    private let persist: (Data) throws -> Void
    private let wall: () -> UInt64
    private let lock = NSLock()
    private var state: RemoteCustodyState
    public private(set) var storageUncertain = false

    public init(account: String, genesis: String, device: String, encKeyID: String, provider: AppKeyProvider,
        checkpoint: Data? = nil, persist: @escaping (Data) throws -> Void,
        wall: @escaping () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }) throws {
        guard !account.isEmpty, RemoteRecoveryKit.validHash(genesis), RemoteRecoveryKit.validID(device) else {
            throw RemoteChannelError.invalidInput
        }
        if let checkpoint {
            guard checkpoint.count <= 4 << 20, let saved = try? JSONDecoder().decode(RemoteCustodyState.self, from: checkpoint),
                  saved.version == 1, saved.account == account, saved.genesis == genesis, saved.device == device,
                  saved.hosts.count <= 4096 else { throw RemoteRecoveryError.invalidCheckpoint }
            state = saved
        } else {
            state = RemoteCustodyState(account: account, genesis: genesis, device: device)
        }
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
        self.persist = persist
        self.wall = wall
    }

    // MARK: The clock

    /// `custodian_now`, its high-water mark stored before it is used.
    public func now() throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return try advance()
    }

    /// The core's read after the prompt. A clock that can't be stored reads as the far future,
    /// so the request's `time` check refuses and nothing is released.
    public func nowMs() -> UInt64 {
        (try? now()) ?? (1 << 53) - 1
    }

    private func advance() throws -> UInt64 {
        let value = custodianNow(wallMs: wall(), highWaterMs: state.highWater)
        if value > state.highWater { try save { $0.highWater = value } }
        return value
    }

    // MARK: Reading a copy

    /// Reads `objectJSON` (the Station's bytes) at `log`'s head and raises the floor. Throws when the key
    /// store itself failed (`unavailable`): nothing is decided; read again later.
    public func read(_ objectJSON: String, log: MembershipLog) throws -> RemoteCustodyReadOutcome {
        lock.lock(); defer { lock.unlock() }
        let now = try advance()
        guard let host = (try? custodyParse(objectJson: objectJSON))?.body.rotation.hostId else {
            return .refused(code: "malformed")
        }
        let saved = state.hosts[host]
        do {
            let opened = try open(objectJSON, log: log, floor: saved?.floor, now: now)
            let raised = try custodyFloorRaise(current: saved?.floor?.core, read: opened.floor)
            var entry = state.hosts[opened.hostId] ?? .init()
            var alarm: UnlockReleaseAlarm?
            if let found = try unlockReleaseAlarm(log: entry.releases.map(\.core), newerJson: objectJSON),
               !entry.alarmed.contains(found.released) {
                alarm = found
                entry.alarmed = Array((entry.alarmed + [found.released]).suffix(Self.maximumReleases))
            }
            if raised.moved {
                entry.floor = .init(raised.floor)
                entry.copy = objectJSON
            }
            // Reads hold the lock, so an accepted read that didn't move the floor is the floor's own body.
            if raised.moved || alarm != nil { try save { $0.hosts[opened.hostId] = entry } }
            return .held(.init(copy: objectJSON, storageKey: opened.storageKey, body: opened.body), alarm: alarm)
        } catch AtemError.Custody(let code, _, _) {
            switch code {
            case "list_behind": return .listBehind
            case "stale", "conflict", "open_failed", "key_check_mismatch":
                return .fallback(try floorCopy(host, log: log, now: now), code: code,
                    hostFault: code == "open_failed" || code == "key_check_mismatch")
            case "unavailable": throw RemoteCustodianError.keyStoreUnavailable
            default: return .refused(code: code)
            }
        }
    }

    private func open(_ objectJSON: String, log: MembershipLog, floor: RemoteCustodyState.Floor?, now: UInt64) throws -> CustodyOpened {
        try custodyReadCopy(provider: provider, log: log, objectJson: objectJSON, reader: device,
            floor: floor?.core, nowMs: now, encKeyId: encKeyID)
    }

    /// The floor's own copy, read again: it passes check 13 only while it is still the floor.
    private func floorCopy(_ host: String, log: MembershipLog, now: UInt64) throws -> RemoteCustodyHeld? {
        guard let saved = state.hosts[host], let copy = saved.copy, let floor = saved.floor else { return nil }
        do {
            let opened = try open(copy, log: log, floor: floor, now: now)
            return .init(copy: copy, storageKey: opened.storageKey, body: opened.body)
        } catch AtemError.Custody(let code, _, _) where code == "unavailable" {
            throw RemoteCustodianError.keyStoreUnavailable
        } catch AtemError.Custody { return nil }
    }

    // MARK: Checking a request

    /// Checks 1 to 7 before any prompt. A copy beyond W goes the stale-key path: the fresh
    /// confirmation, then the stale-key one; never released without both.
    public func check(statement: Data, signature: Data, held: RemoteCustodyHeld?, log: MembershipLog) throws -> RemoteCustodyCheck {
        let now = try self.now()
        func checked(_ mode: UnlockMode) throws -> CheckedUnlockRequest {
            try unlockCheckRequest(log: log, custodian: device, heldJson: held?.copy, statement: statement,
                signature: signature, nowMs: now, mode: mode)
        }
        do { return .prompt(try checked(.prompt)) }
        catch AtemError.Custody(let code, _, let denied?) {
            guard code == "copy_too_old" else { return .deny(denied) }
            do { return .prompt(try checked(.stale)) }
            catch AtemError.Custody(_, _, let denied?) { return .deny(denied) }
        }
    }

    // MARK: The release log

    /// Logs a release from `held` before the grant leaves. Throws when it can't be stored: send nothing.
    public func released(_ held: RemoteCustodyHeld) throws {
        lock.lock(); defer { lock.unlock() }
        let entry = try unlockReleased(heldJson: held.copy, releasedAt: try advance())
        let host = held.body.rotation.hostId
        var saved = state.hosts[host] ?? .init()
        saved.releases = Array((saved.releases + [.init(entry)]).suffix(Self.maximumReleases))
        try save { $0.hosts[host] = saved }
    }

    /// The last release this custodian logged for `host`, in ms.
    public func lastRelease(host: String) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return state.hosts[host]?.releases.last?.releasedAt
    }

    /// Forgets hosts no longer current at `log`'s head: their copies count for nothing.
    public func prune(log: MembershipLog) throws {
        lock.lock(); defer { lock.unlock() }
        let gone = state.hosts.keys.filter { log.host(hostId: $0) == nil }
        guard !gone.isEmpty else { return }
        try save { for host in gone { $0.hosts.removeValue(forKey: host) } }
    }

    var snapshot: RemoteCustodyState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    private func save(_ change: (inout RemoteCustodyState) -> Void) throws {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        var next = state
        change(&next)
        do { try persist(try JSONEncoder().encode(next)) }
        catch { storageUncertain = true; throw RemoteRecoveryError.storageUncertain }
        state = next
    }
}

public enum RemoteCustodianError: Error, Equatable {
    /// The key store failed (not a seal that didn't open): decide nothing, read again later.
    case keyStoreUnavailable
}

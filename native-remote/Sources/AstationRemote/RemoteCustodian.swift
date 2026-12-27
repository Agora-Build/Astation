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
        /// Set when `copy` came in a manager handoff: sealed to the handing manager, with the key it opened.
        var bridged: Bridged?
        /// The highest counter seen of the host's lock statements.
        var lockCounter: UInt64?
    }

    /// A floor a manager handoff's bridge set (e2e-encryption.md "The bridge while locked").
    public struct Bridged: Codable, Equatable, Sendable {
        let handing: String
        /// The handed storage key, checked against the copy's `key_check`. The checkpoint is protected storage.
        let storageKey: Data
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
                entry.bridged = nil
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
        if saved.bridged != nil { return Self.bridgedHeld(saved) }
        do {
            let opened = try open(copy, log: log, floor: floor, now: now)
            return .init(copy: copy, storageKey: opened.storageKey, body: opened.body)
        } catch AtemError.Custody(let code, _, _) where code == "unavailable" {
            throw RemoteCustodianError.keyStoreUnavailable
        } catch AtemError.Custody { return nil }
    }

    // MARK: The bridge

    /// The bridged copy that is `host`'s floor, with its key: what this custodian holds while the Station has no
    /// copy of its own. The core judges it again at each request (`no_custody` once its host is gone or paired
    /// again), whoever it was sealed to; it isn't checked against the handing manager's standing again.
    public func bridged(host: String) -> RemoteCustodyHeld? {
        lock.lock(); defer { lock.unlock() }
        return state.hosts[host].flatMap(Self.bridgedHeld)
    }

    private static func bridgedHeld(_ saved: RemoteCustodyState.Host) -> RemoteCustodyHeld? {
        guard let copy = saved.copy, let bridged = saved.bridged,
              let body = try? custodyParse(objectJson: copy).body else { return nil }
        return .init(copy: copy, storageKey: bridged.storageKey, body: body)
    }

    /// The receiving manager's side: each bridged copy checked by the core's `check_bridge` at `log`'s head against
    /// this custodian's floor, then kept as the host's floor with its key until a copy of its own replaces it.
    /// A copy at the floor's order leaves the floor as it is. Nothing refused is kept.
    public func receive(_ bridges: [RemoteCustodyBridge], from handing: String, log: MembershipLog) throws -> RemoteCustodyReceipt {
        lock.lock(); defer { lock.unlock() }
        let now = try advance()
        var hosts = state.hosts
        var refused: [RemoteCustodyRefusal] = []
        var alarms: [UnlockReleaseAlarm] = []
        for bridge in bridges {
            let host = (try? custodyParse(objectJson: bridge.custody))?.body.rotation.hostId ?? ""
            do {
                let key = try bridge.key()
                let read = try custodyCheckBridge(log: log, objectJson: bridge.custody, handing: handing, receiver: device,
                    floor: hosts[host]?.floor?.core, nowMs: now, storageKey: key)
                let raised = try custodyFloorRaise(current: hosts[host]?.floor?.core, read: read)
                var entry = hosts[host] ?? .init()
                var alarm: UnlockReleaseAlarm?
                if let found = try unlockReleaseAlarm(log: entry.releases.map(\.core), newerJson: bridge.custody),
                   !entry.alarmed.contains(found.released) {
                    alarm = found
                    entry.alarmed = Array((entry.alarmed + [found.released]).suffix(Self.maximumReleases))
                }
                guard raised.moved || alarm != nil else { continue }
                if let alarm { alarms.append(alarm) }
                if raised.moved {
                    entry.floor = .init(raised.floor)
                    entry.copy = bridge.custody
                    entry.bridged = .init(handing: handing, storageKey: key)
                }
                hosts[host] = entry
            } catch AtemError.Custody(let code, _, _) {
                refused.append(.init(host: host, code: code))
            } catch {
                refused.append(.init(host: host, code: "malformed"))
            }
        }
        if hosts != state.hosts { try save { $0.hosts = hosts } }
        return .init(refused: refused, alarms: alarms)
    }

    /// The handing manager's side: each current host's copy for this custodian, fetched and read now at `log`'s
    /// head (a lower copy answers from the floor's). Only a key store that fails (`unavailable`) twice throws:
    /// nothing was decided, so the handoff waits for its next try. Any other copy that can't be fetched or read
    /// is listed and left out; after a failure that isn't one host's, the rest aren't fetched.
    @MainActor
    public func handover(log: MembershipLog, fetch: (String) async throws -> String?,
        notify: (RemoteUnlockCustodian.Notice) -> Void) async throws -> RemoteCustodyHandover {
        var held: [RemoteCustodyHeld] = []
        var unread: [RemoteCustodyRefusal] = []
        var stopped: String?
        for host in Self.hosts(in: log) {
            if let stopped {
                unread.append(.init(host: host, code: stopped))
                continue
            }
            let fetched: String?
            do { fetched = try await fetch(host) }
            catch {
                try Task.checkCancellation()
                switch error {
                case RemoteCustodyStationError.refused(_, _), RemoteCustodyStationError.invalidResponse:
                    unread.append(.init(host: host, code: "fetch_failed"))
                default:
                    stopped = "station_unavailable"
                    unread.append(.init(host: host, code: "station_unavailable"))
                }
                continue
            }
            guard let copy = fetched else { continue }
            // Another host's copy in this slot would raise that host's floor and bridge it twice.
            if let served = try? custodyParse(objectJson: copy).body.rotation.hostId, served != host {
                unread.append(.init(host: host, code: "not_this_host"))
                continue
            }
            let outcome: RemoteCustodyReadOutcome
            do {
                do { outcome = try read(copy, log: log) }
                catch RemoteCustodianError.keyStoreUnavailable { outcome = try read(copy, log: log) }
            } catch RemoteCustodianError.keyStoreUnavailable {
                throw RemoteCustodianError.keyStoreUnavailable
            } catch {
                unread.append(.init(host: host, code: "read_failed"))
                continue
            }
            switch outcome {
            case .held(let copy, let alarm):
                if let alarm { notify(.releaseAlarm(alarm)) }
                held.append(copy)
            case .fallback(let copy, let code, let fault):
                if fault { notify(.hostCopyUnreadable(host: host, code: code)) }
                if let copy { held.append(copy) } else { unread.append(.init(host: host, code: code)) }
            case .listBehind: unread.append(.init(host: host, code: "list_behind"))
            case .refused(let code): unread.append(.init(host: host, code: code))
            }
        }
        return RemoteCustodyHandover(custodian: self, held: held, unread: unread)
    }

    /// The hosts current at `log`'s head, by their `add_host` entries.
    static func hosts(in log: MembershipLog) -> [String] {
        let ids = log.entries().compactMap { entry -> String? in
            guard let info = try? signedObjectInfo(json: entry),
                  let body = try? JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any],
                  body["action"] as? String == "add_host" else { return nil }
            return (body["host"] as? [String: Any])?["host_id"] as? String
        }
        return Set(ids).filter { log.host(hostId: $0) != nil }.sorted()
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

    /// The host's own request after its start, over this app's own channel: released with nobody asked only when all
    /// five conditions of credentials.md "Automatic unlock" hold.
    func checkAutomatic(statement: Data, signature: Data, ask: UnlockAsk, held: RemoteCustodyHeld, log: MembershipLog,
        evidence: AutoUnlockEvidence) throws -> AutoUnlock {
        try unlockCheckRequestAuto(log: log, custodian: device, heldJson: held.copy, statement: statement, signature: signature,
            nowMs: try now(), ask: ask, evidence: evidence)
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

    // MARK: The lock statements

    /// The highest counter seen of `host`'s lock statements, or 0.
    public func lockCounter(host: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return state.hosts[host]?.lockCounter ?? 0
    }

    /// Stores `counter` before its statement is acted on. It never goes down.
    public func sawLock(_ counter: UInt64, host: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard counter > state.hosts[host]?.lockCounter ?? 0 else { return }
        try save { $0.hosts[host, default: .init()].lockCounter = counter }
    }

    /// Forgets hosts no longer current at `log`'s head: their copies count for nothing. A host id's lock counter
    /// goes on when the host is paired again, so it stays.
    public func prune(log: MembershipLog) throws {
        lock.lock(); defer { lock.unlock() }
        let gone = state.hosts.keys.filter { log.host(hostId: $0) == nil }
        guard !gone.isEmpty else { return }
        try save { for host in gone { $0.hosts[host] = $0.hosts[host]?.lockCounter.map { .init(lockCounter: $0) } } }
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

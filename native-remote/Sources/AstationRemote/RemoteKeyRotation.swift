import AtemClient
import Foundation

/// When the account key must change, and what the next `k_backup` keeps (owner decisions, Astation #327: a removal
/// and a demotion both rotate; any manager that sees a rotation due finishes it by rule, with no prompt).
public enum RemoteKeyRotation {
    public static let maximumKids = 8

    /// A `remove`, a `remove_host` or a demotion (a `set_roles` taking `manage` from a member) after the newest
    /// `k_backup`. False before the first `k_backup`: there is no key to change.
    public static func due(_ log: MembershipLog, now: HostClock) -> Bool {
        let entries = log.entries()
        let bodies = entries.map(body)
        guard let backup = bodies.lastIndex(where: { $0["action"] as? String == "k_backup" }) else { return false }
        for index in bodies.indices where index > backup {
            switch bodies[index]["action"] as? String {
            case "remove", "remove_host":
                return true
            case "set_roles":
                guard let device = bodies[index]["device_id"] as? String,
                      let roles = bodies[index]["roles"] as? [String], !roles.contains("manage") else { continue }
                let before = try? MembershipLog.verify(accountId: log.accountId(), genesisHash: log.genesisHash(),
                    entries: Array(entries.prefix(index)), now: now)
                if before?.member(deviceId: device)?.roles.contains("manage") == true { return true }
            default:
                continue
            }
        }
        return false
    }

    private static func body(_ entry: String) -> [String: Any] {
        (try? signedObjectInfo(json: entry)).flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.bodyJcs.utf8)) as? [String: Any]
        } ?? [:]
    }

    /// The next `k_backup`'s kids: `new`, then the listed kids up to and including the newest one with a known `on`
    /// (the kids after it are retired), at most 8.
    public static func kids(new: String, listed: [String], on: Set<String>) -> [String] {
        let kept = listed.firstIndex(where: on.contains).map { Array(listed[...$0]) } ?? listed
        return Array(([new] + kept.filter { $0 != new }).prefix(maximumKids))
    }

    /// The listed kids a `k_backup` of `kids` leaves out on purpose: the trailing ones `kids(new:listed:on:)` retired.
    public static func pruned(listed: [String], kids: [String]) -> [String] { listed.filter { !kids.contains($0) } }

    /// The owner saw the encryption recovery key for `shown`; it is out of date once the current kid differs. A key
    /// never shown is never out of date.
    public static func recoveryKeyStale(shown: String?, current: String?) -> Bool {
        guard let shown, let current else { return false }
        return shown != current
    }
}

/// What a manager keeps of K rotation v2 for one account and genesis, in its protected storage.
public struct RemoteKeyBook: Codable, Equatable, Sendable {
    public struct Signed: Codable, Equatable, Sendable {
        public let statement: Data
        public let signature: Data
    }

    public var genesis: String
    /// v2 states this device signed, or a current manager's read from the Station and checked.
    public var states: [Signed] = []
    /// Kids a verified `on` retired for good. A host's `key_info` claim alone never lands here.
    public var retired: Set<String> = []
    /// Kids with a verified `on`: this device's that the Station keeps, or a current manager's checked.
    public var on: Set<String> = []
    /// The kid of the `k_backup` this device committed last: the only kid it signs `enabling` for.
    public var committed: String?
    /// Hashes of this device's states the Station kept (or answered superseded for).
    public var stored: Set<String> = []
    /// Hosts whose latest `key_info` counted `on` for `hostsOnKid`, by the trust generation it came under: for the
    /// status only.
    public var hostsOn: [String: UInt64] = [:]
    public var hostsOnKid: String?
    /// Why the last rotation stopped; cleared by the next commit.
    public var failure: String?
    /// The last rotation waits for this device to hold every listed key; cleared by the next commit.
    public var waitingForKeys = false
    /// Hosts whose latest migration report for `rowsLeftKid` left rows, and how many: for the status only. Optional,
    /// like `leaveRowsFor`, so a book saved before them still reads.
    public var rowsLeft: [String: UInt64]?
    public var rowsLeftKid: String?
    /// The kid whose rows no host could move the owner chose to leave behind (an in-app confirmation).
    public var leaveRowsFor: String?

    public init(genesis: String) { self.genesis = genesis }

    public var known: [RemoteKeyCustodian.KnownState] {
        states.compactMap { try? RemoteKeyCustodian.KnownState(statement: $0.statement, signature: $0.signature) }
    }

    public func own(_ mode: KeyModeKind, kid: String, device: String) -> RemoteKeyCustodian.KnownState? {
        known.first { $0.mode == mode && $0.kid == kid && $0.signer == device }
    }

    /// Keeps `state`, and only states for kids `listed` still names (at most 16).
    public mutating func keep(_ state: RemoteKeyCustodian.KnownState, listed: [String]) {
        let signed = Signed(statement: state.statement, signature: state.signature)
        if !states.contains(signed) { states.append(signed) }
        let live = Set(listed)
        states = Array(states.filter { (try? keyStateParse(statement: $0.statement)).map { live.contains($0.kid) } == true }.suffix(16))
        stored = stored.filter { hash in known.contains { $0.stateHash == hash } }
    }

    public mutating func hostOn(_ host: String, kid: String, generation: UInt64) {
        if hostsOnKid != kid { hostsOnKid = kid; hostsOn = [:] }
        hostsOn[host] = generation
    }

    /// The host's latest `key_info` isn't `on` for the current kid.
    public mutating func hostNotOn(_ host: String) { hostsOn[host] = nil }

    /// The rows `host`'s latest migration report for `kid` left; 0 clears it.
    public mutating func hostRowsLeft(_ host: String, kid: String, remaining: UInt64) {
        if rowsLeftKid != kid { rowsLeftKid = kid; rowsLeft = [:] }
        rowsLeft?[host] = remaining > 0 ? remaining : nil
    }

    /// The most rows any of `hosts` reports left for `log`'s current kid.
    public func rowsLeft(in log: MembershipLog, hosts: [String]) -> UInt64 {
        guard let current = keyCurrentKid(log: log), rowsLeftKid == current else { return 0 }
        return hosts.compactMap { rowsLeft?[$0] }.max() ?? 0
    }

    /// Hosts of `log` counted `on` for its current kid under their current trust generation.
    public func hostsOn(in log: MembershipLog, hosts: [String]) -> Set<String> {
        guard let current = keyCurrentKid(log: log), hostsOnKid == current else { return [] }
        return Set(hosts.filter { host in hostsOn[host].map { $0 == log.host(hostId: host)?.hostTrustGen } == true })
    }

    public mutating func verifiedOn(_ kid: String, listed: [String]) {
        on.insert(kid)
        retired.formUnion(RemoteKeyCustodian.retired(byOn: kid, listed: listed))
    }
}

/// Where the account key stands, for the Account screen.
public enum RemoteKeyStatus: Equatable, Sendable {
    case unavailable
    case noKey
    case on(kid: String)
    /// `rowsLeft`: the most rows a host reports it can't move (no host knows their project); `leavingRows`: the owner
    /// chose to leave them behind.
    case rotating(kid: String, hostsOn: Int, hosts: Int, rowsLeft: UInt64 = 0, leavingRows: Bool = false)
    case rotationDue(kid: String)
    case rotationWaitsForKeys(kid: String)
    case rotationFailed(kid: String, reason: String)

    /// `hosts` are the hosts current in `log`; `due` is `RemoteKeyRotation.due`.
    public static func read(log: MembershipLog, book: RemoteKeyBook?, hosts: [String], due: Bool) -> RemoteKeyStatus {
        guard let current = keyCurrentKid(log: log) else { return .noKey }
        if due, book?.waitingForKeys == true { return .rotationWaitsForKeys(kid: current) }
        if let failure = book?.failure, due { return .rotationFailed(kid: current, reason: failure) }
        if due { return .rotationDue(kid: current) }
        if keyListedKids(log: log).count == 1 { return .on(kid: current) }
        let on = book?.hostsOn(in: log, hosts: hosts) ?? []
        if book?.on.contains(current) == true, on.count == hosts.count { return .on(kid: current) }
        return .rotating(kid: current, hostsOn: on.count, hosts: hosts.count,
            rowsLeft: book?.rowsLeft(in: log, hosts: hosts) ?? 0, leavingRows: book?.leaveRowsFor == current)
    }

    /// The Flutter snapshot's `keyStatus`.
    public var presentation: [String: Any] {
        switch self {
        case .unavailable: return ["state": "unavailable"]
        case .noKey: return ["state": "none"]
        case .on(let kid): return ["state": "on", "kid": kid]
        case let .rotating(kid, on, hosts, rows, leaving):
            var status: [String: Any] = ["state": "rotating", "kid": kid, "hostsOn": on, "hosts": hosts]
            // Capped where Dart's integers stop being exact.
            if rows > 0 { status["rowsLeft"] = min(rows, 9_007_199_254_740_991) }
            if leaving { status["leavingRows"] = true }
            return status
        case .rotationDue(let kid): return ["state": "rotationDue", "kid": kid]
        case .rotationWaitsForKeys(let kid): return ["state": "waitingForKeys", "kid": kid]
        case let .rotationFailed(kid, reason): return ["state": "failed", "kid": kid, "reason": reason]
        }
    }
}

public enum RemoteKeyRotationError: LocalizedError, Equatable {
    /// Another manager committed a newer `k_backup` first.
    case superseded
    /// This phone doesn't hold every key the newest `k_backup` lists.
    case keysMissing

    public var errorDescription: String? {
        switch self {
        case .superseded: return "Another manager changed the key first."
        case .keysMissing: return "This phone doesn't have every account key."
        }
    }
}

/// What a pairing hands the new host (R-19): the current kid's grant and the older listed kids' this device holds
/// that aren't retired, at most 8; `on` only for a one-kid `k_backup`, this device's own the Station keeps. None
/// before the first `k_backup`. `log` is the committed list after the host's `add_host`.
public enum RemotePairingKeyItems {
    @MainActor
    public static func build(log: MembershipLog, host: KeyHost, keys: [String: Data], retired: Set<String>,
                             on: KeySignedState?, signer: RemoteKeySigner) throws -> (state: KeySignedState?, grants: [KeyGrantWire]) {
        guard let current = keyCurrentKid(log: log), keys[current] != nil, !retired.contains(current) else { return (nil, []) }
        let listed = keyListedKids(log: log)
        let kids = ([current] + listed.dropFirst().filter { !retired.contains($0) && keys[$0] != nil })
            .prefix(RemoteKeyCustodian.maximumGrants)
        let grants = try kids.map { kid -> KeyGrantWire in
            guard case .grant(let grant) = try signer.sign(keyGrantRequest(log: log, signer: signer.deviceID, host: host,
                kid: kid, key: keys[kid] ?? Data())) else { throw RemoteChannelError.invalidInput }
            return grant
        }
        var state: KeySignedState?
        if listed.count == 1, let on, let fields = try? keyStateParse(statement: on.statement), fields.mode == .on,
           fields.kid == current, fields.account == log.accountId(), fields.signer == signer.deviceID {
            state = on
        }
        return (state, grants)
    }
}

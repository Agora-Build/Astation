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
        let bodies = entries.map { entry in
            (try? signedObjectInfo(json: entry)).flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.bodyJcs.utf8)) as? [String: Any]
            } ?? [:]
        }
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

    /// A pre-v2 rule: the newest `k_backup` lists more than one kid, was signed more than 15 minutes ago, this device
    /// didn't commit its first kid, and no current manager's v2 state for that kid is kept at the Station (`announced`).
    /// No manager will announce it, so the key changes again.
    public static func unannounced(_ log: MembershipLog, now: HostClock, committed: String?, announced: Bool) -> Bool {
        guard !announced, let backup = log.kBackup(), backup.kids.count > 1, committed != backup.kids[0] else { return false }
        let bodies = log.entries().compactMap { entry in
            (try? signedObjectInfo(json: entry)).flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.bodyJcs.utf8)) as? [String: Any]
            }
        }
        guard let entry = bodies.last(where: { $0["action"] as? String == "k_backup" }),
              let signedAt = (entry["signed_at"] as? NSNumber)?.uint64Value else { return false }
        return now.wallMs > signedAt && now.wallMs - signedAt > unannouncedAfter
    }

    public static let unannouncedAfter: UInt64 = 15 * 60_000

    /// The next `k_backup`'s kids: `new`, then the listed kids up to and including the newest one with a known `on`
    /// (the kids after it are retired), at most 8.
    public static func kids(new: String, listed: [String], on: Set<String>) -> [String] {
        let kept = listed.firstIndex(where: on.contains).map { Array(listed[...$0]) } ?? listed
        return Array(([new] + kept.filter { $0 != new }).prefix(maximumKids))
    }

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

    /// Hosts of `log` counted `on` for its current kid under their current trust generation.
    public func hostsOn(in log: MembershipLog, hosts: [String]) -> Set<String> {
        guard let current = keyCurrentKid(log: log), hostsOnKid == current else { return [] }
        return Set(hosts.filter { host in hostsOn[host].map { $0 == log.host(hostId: host)?.hostTrustGen } == true })
    }

    /// Kids with a current manager's v2 state the Station keeps, as last read: `device`'s stored ones and the other
    /// managers' checked ones.
    public func announced(in log: MembershipLog, device: String) -> Set<String> {
        Set(known.filter { state in
            custodyStanding(log: log, deviceId: state.signer) == .custodian
                && (state.signer != device || stored.contains(state.stateHash))
        }.map(\.kid))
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
    case rotating(kid: String, hostsOn: Int, hosts: Int)
    case rotationDue(kid: String)
    case rotationFailed(kid: String, reason: String)

    /// `hosts` are the hosts current in `log`; `due` is `RemoteKeyRotation.due`.
    public static func read(log: MembershipLog, book: RemoteKeyBook?, hosts: [String], due: Bool) -> RemoteKeyStatus {
        guard let current = keyCurrentKid(log: log) else { return .noKey }
        if let failure = book?.failure, due { return .rotationFailed(kid: current, reason: failure) }
        if due { return .rotationDue(kid: current) }
        if keyListedKids(log: log).count == 1 { return .on(kid: current) }
        let on = book?.hostsOn(in: log, hosts: hosts) ?? []
        if book?.on.contains(current) == true, on.count == hosts.count { return .on(kid: current) }
        return .rotating(kid: current, hostsOn: on.count, hosts: hosts.count)
    }

    /// The Flutter snapshot's `keyStatus`.
    public var presentation: [String: Any] {
        switch self {
        case .unavailable: return ["state": "unavailable"]
        case .noKey: return ["state": "none"]
        case .on(let kid): return ["state": "on", "kid": kid]
        case let .rotating(kid, on, hosts): return ["state": "rotating", "kid": kid, "hostsOn": on, "hosts": hosts]
        case .rotationDue(let kid): return ["state": "rotationDue", "kid": kid]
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

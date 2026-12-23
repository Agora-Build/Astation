import AtemClient
import CryptoKit
import Foundation

/// A key custodian's side of K rotation v2 (e2e-encryption.md "K rotation v2 (#234)", session-v1 R9.16): what this
/// manager puts to a host after its `key_get`. Any current manager answers; the order comes from the newest
/// `k_backup` at this device's committed head. `answer` decides from plain values, `put` signs and seals through
/// the bindings.
///
/// The owner's rules: `enabling` only for the kid of a `k_backup` this device just committed (`committed`); `on`
/// only after that host's own migration report checks against an `enabling` this device knows, or at once when the
/// newest `k_backup` lists one kid, and never to a host whose report left rows (`remaining` > 0) unless the owner
/// chose to leave them behind for that kid (`leaveRowsFor`); grants only to a host current at this head, sealed to
/// the key its `key_info` gave; never anything under a retired kid, and a retired kid made current again is a failed
/// rotation.
public struct RemoteKeyCustodian: Sendable {
    /// A signed `atem-account-state-v2` this device knows: one it signed, or another manager's copy it verified
    /// on intake (`verified`). An `enabling` names what a host's migration report must answer.
    public struct KnownState: Equatable, Sendable {
        public let statement: Data
        public let signature: Data
        public let account: String
        public let signer: String
        public let mode: KeyModeKind
        public let kid: String
        /// SHA-256 of the statement's bytes, 64 lowercase hex: a migration report's `state_hash`.
        public let stateHash: String

        /// The statement read strictly. Its signature isn't checked here: pass only states this device signed or
        /// verified on intake.
        public init(statement: Data, signature: Data) throws {
            let fields = try keyStateParse(statement: statement)
            self.init(account: fields.account, signer: fields.signer, mode: fields.mode, kid: fields.kid,
                statement: statement, signature: signature)
        }

        init(account: String, signer: String, mode: KeyModeKind, kid: String, statement: Data, signature: Data) {
            self.statement = statement
            self.signature = signature
            self.account = account
            self.signer = signer
            self.mode = mode
            self.kid = kid
            stateHash = SHA256.hash(data: statement).map { String(format: "%02x", $0) }.joined()
        }

        /// Another manager's stored copy, judged at `log`'s head as a host would (steps 1 to 5).
        public static func verified(statement: Data, signature: Data, log: MembershipLog) throws -> KnownState {
            _ = try keyCheckState(log: log, statement: statement, signature: signature)
            return try KnownState(statement: statement, signature: signature)
        }

        public init(_ signed: KeySignedState) throws { try self.init(statement: signed.statement, signature: signed.signature) }

        public var wire: KeySignedState { KeySignedState(statement: statement, signature: signature) }
    }

    /// What this device's list says at its committed head.
    public struct Head: Equatable, Sendable {
        public var account: String
        public var seq: UInt64
        public var hash: String
        public var frozen: Bool
        /// `kids[0]` of the newest `k_backup`; nil: no key yet.
        public var currentKid: String?
        /// Every kid the newest `k_backup` lists, current first.
        public var listed: [String]
        /// Of the devices asked about, the key custodians here.
        public var custodians: Set<String>
        /// Of the hosts asked about, those current here.
        public var hosts: Set<String>

        public init(account: String, seq: UInt64, hash: String, frozen: Bool, currentKid: String?, listed: [String],
                    custodians: Set<String>, hosts: Set<String>) {
            self.account = account; self.seq = seq; self.hash = hash; self.frozen = frozen
            self.currentKid = currentKid; self.listed = listed; self.custodians = custodians; self.hosts = hosts
        }

        /// Read from `log` for `device`, the `hosts` it may answer and the `signers` of the states it knows.
        public init(log: MembershipLog, device: String, hosts: [String], signers: [String] = []) {
            let head = log.head()
            self.init(account: log.accountId(), seq: head.seq, hash: head.hash, frozen: log.frozen() != nil,
                currentKid: keyCurrentKid(log: log), listed: keyListedKids(log: log),
                custodians: Set(([device] + signers).filter { custodyStanding(log: log, deviceId: $0) == .custodian }),
                hosts: Set(hosts.filter { log.host(hostId: $0) != nil }))
        }
    }

    public enum StatePlan: Equatable, Sendable {
        /// A state already signed, by this device or another custodian here.
        case send(KnownState)
        /// Sign `mode` for `kid`, the current kid.
        case sign(KeyModeKind, kid: String)

        public var item: Outcome.Item {
            switch self {
            case .send(let known): return .state(known.mode, kid: known.kid)
            case .sign(let mode, let kid): return .state(mode, kid: kid)
            }
        }
    }

    public enum Reason: Equatable, Sendable {
        /// This device's list is frozen: nobody signs.
        case frozen
        /// This device isn't a key custodian at its head.
        case notCustodian
        /// The `key_info` names another host than the channel's, or one this head doesn't list.
        case hostNotListed
        /// The host's head is ahead of this device's: refresh the list first.
        case listBehind
        /// The host's head has this seq with another hash.
        case headMismatch
        /// The host's cred agent is locked: its unlock comes first.
        case locked
        /// No `k_backup` yet.
        case noKey
        /// The current kid is a retired one: a failed rotation, never served.
        case retiredKid
        /// The host lacks the current kid's `K` and this device doesn't hold it.
        case keyNotHeld(String)
        /// The host needs a state and this device knows no `enabling` for the current kid it may send.
        case noEnabling
        /// `enabling` counts and the host's migration report isn't ready.
        case migrating
        /// The host's report left rows under projects it can't name: no `on` until a report leaves none (the Station
        /// refuses it, `migration_incomplete`).
        case rowsLeft(UInt64)
        /// The report answers no `enabling` this device knows for the current kid.
        case reportUnknown
        /// The report's proof doesn't check with the current kid's `K`.
        case reportRefused
        /// What is left waits on the host until its next hint (`Exchange`).
        case waiting
        /// The host has what this device can give.
        case satisfied
    }

    public enum Answer: Equatable, Sendable {
        /// A `key_put`: the state, if any, and the kids to grant, current first, at most 8.
        case put(state: StatePlan?, grants: [String])
        case nothing(Reason)
    }

    public typealias ReportCheck = @Sendable (_ key: Data, _ account: String, _ device: String, _ kid: String,
        _ stateHash: String, _ report: KeyMigrationReport) -> Bool

    public static let maximumGrants = 8

    public let device: String
    /// `K` by kid.
    public let keys: [String: Data]
    public let states: [KnownState]
    /// Kids retired for good on this device.
    public let retired: Set<String>
    /// The kid of a `k_backup` this device just committed: the only kid it signs `enabling` for.
    public let committed: String?
    /// The kid whose rows no host could move the owner chose to leave behind on this device: a report's rows left no
    /// longer hold back `on` for it. The report must still check.
    public let leaveRowsFor: String?
    private let checkReport: ReportCheck

    public init(device: String, keys: [String: Data], states: [KnownState], retired: Set<String>, committed: String? = nil,
                leaveRowsFor: String? = nil,
                checkReport: @escaping ReportCheck = { key, account, device, kid, stateHash, report in
                    (try? keyVerifyMigrationReport(key: key, account: account, deviceId: device, kid: kid,
                        stateHash: stateHash, report: report)) == true
                }) {
        self.device = device
        self.keys = keys
        self.states = states
        self.retired = retired
        self.committed = committed
        self.leaveRowsFor = leaveRowsFor
        self.checkReport = checkReport
    }

    /// The head `answer` needs from `log`: this device, `host` and the signers of the known states.
    public func head(_ log: MembershipLog, host: String) -> Head {
        Head(log: log, device: device, hosts: [host], signers: states.map(\.signer))
    }

    // MARK: The answer

    /// What to put to `host` (the channel's host id) after its `key_info`, judged at `head`.
    public func answer(_ info: KeyInfoMessage, host: String, head: Head) -> Answer {
        guard !head.frozen else { return .nothing(.frozen) }
        guard head.custodians.contains(device) else { return .nothing(.notCustodian) }
        guard info.deviceId == host, head.hosts.contains(host) else { return .nothing(.hostNotListed) }
        guard info.head.seq <= head.seq else { return .nothing(.listBehind) }
        guard info.head.seq < head.seq || info.head.hash == head.hash else { return .nothing(.headMismatch) }
        guard !info.locked else { return .nothing(.locked) }
        guard let current = head.currentKid else { return .nothing(.noKey) }
        let retired = self.retired.union(retiring(info, head: head))
        guard !retired.contains(current) else { return .nothing(.retiredKid) }

        let held = Set(info.held)
        // A state the host counts for an older kid (its list behind) counts nothing for this one.
        let counting = info.state.flatMap { $0.kid == current ? $0.mode : nil }
        var reason = Reason.satisfied
        var grants: [String] = []
        if !held.contains(current) {
            if keys[current] != nil { grants.append(current) } else { reason = .keyNotHeld(current) }
        }
        // Older keys open older rows only until `on`: none once it counts or the report is in.
        if counting != .on, info.need != .on, info.migration == nil {
            grants += head.listed.dropFirst().filter { !held.contains($0) && !retired.contains($0) && keys[$0] != nil }
        }

        var state: StatePlan?
        switch counting {
        case .on?:
            break
        case .enabling?:
            if let left = info.migration?.remaining, left > 0, leaveRowsFor != current {
                if reason == .satisfied { reason = .rowsLeft(left) }
            } else if head.listed.count == 1 {
                state = on(current, account: head.account)
            } else if let report = info.migration {
                switch verify(report, host: host, kid: current, account: head.account) {
                case nil: state = on(current, account: head.account)
                case let failure?: if reason == .satisfied { reason = failure }
                }
            } else if reason == .satisfied {
                reason = .migrating
            }
        case nil:
            if head.listed.count == 1 {
                state = on(current, account: head.account)
            } else if let enabling = sendable(.enabling, kid: current, head: head) {
                state = .send(enabling)
            } else if committed == current {
                state = .sign(.enabling, kid: current)
            } else if reason == .satisfied {
                reason = .noEnabling
            }
        }
        grants = Array(grants.prefix(Self.maximumGrants))
        guard state != nil || !grants.isEmpty else { return .nothing(reason) }
        return .put(state: state, grants: grants)
    }

    /// Nil when the report answers an `enabling` this device knows and its proof checks with `K`.
    private func verify(_ report: KeyMigrationReport, host: String, kid: String, account: String) -> Reason? {
        guard report.kid == kid else { return .reportUnknown }
        guard let key = keys[kid] else { return .keyNotHeld(kid) }
        guard let expected = states.first(where: {
            $0.mode == .enabling && $0.kid == kid && $0.account == account && $0.stateHash == report.stateHash
        }) else { return .reportUnknown }
        return checkReport(key, account, host, kid, expected.stateHash, report) ? nil : .reportRefused
    }

    /// This device's own `on` for `kid` if it signed one, else a new one.
    private func on(_ kid: String, account: String) -> StatePlan {
        if let own = states.first(where: { $0.mode == .on && $0.kid == kid && $0.signer == device && $0.account == account }) {
            return .send(own)
        }
        return .sign(.on, kid: kid)
    }

    /// A known state a host at this head takes: its signer a custodian here, this device's own first.
    private func sendable(_ mode: KeyModeKind, kid: String, head: Head) -> KnownState? {
        let usable = states.filter { $0.mode == mode && $0.kid == kid && $0.account == head.account && head.custodians.contains($0.signer) }
        return usable.first { $0.signer == device } ?? usable.first
    }

    // MARK: Retired kids

    /// The kids listed after `kid` in the newest `k_backup`: retired for good once `on` applies for `kid`.
    public static func retired(byOn kid: String, listed: [String]) -> Set<String> {
        guard let index = listed.firstIndex(of: kid) else { return [] }
        return Set(listed[(index + 1)...])
    }

    /// The kids a host's `key_info` claims retired, not yet in this device's record: it counts `on` for a listed
    /// kid. An unverified claim: `answer` reads it for that host's answer only. Never keep it durably; durable
    /// retired kids come only from an `on` this device signed or checked (`Outcome.retire`, `KnownState.verified`).
    public func retiring(_ info: KeyInfoMessage, head: Head) -> Set<String> {
        guard !head.frozen, head.hosts.contains(info.deviceId), info.head.seq <= head.seq,
              let state = info.state, state.mode == .on else { return [] }
        return Self.retired(byOn: state.kid, listed: head.listed).subtracting(retired)
    }

    // MARK: The put

    /// A `key_put`'s items, signed and sealed: send them with `.keyPut(state:grants:)`.
    public struct Put: Equatable, Sendable {
        public let state: KeySignedState?
        public let grants: [KeyGrantWire]
        /// The put's state as a known state; `signed` when this put signed it (keep it with the known states).
        public let known: KnownState?
        public let signed: Bool
        /// The grants' kids, in the put's order.
        public let grantKids: [String]

        public var items: [Outcome.Item] {
            (known.map { [Outcome.Item.state($0.mode, kid: $0.kid)] } ?? []) + grantKids.map { .grant(kid: $0) }
        }

        /// The grants alone, for a state that may not go yet (the Station refused to keep it); nil without grants.
        public var grantsOnly: Put? {
            grants.isEmpty ? nil : Put(state: nil, grants: grants, known: nil, signed: false, grantKids: grantKids)
        }
    }

    /// Signs and seals `answer`'s put at `log` (this device's head) for the host whose `key_info` is `info`. The
    /// builders refuse what a host would refuse at this head (`AtemError.Keys`) before any signature.
    @MainActor
    public func put(_ answer: Answer, info: KeyInfoMessage, log: MembershipLog, signer: RemoteKeySigner) throws -> Put? {
        guard case .put(let plan, let kids) = answer else { return nil }
        guard signer.deviceID == device, kids.count <= Self.maximumGrants, Set(kids).count == kids.count,
              !kids.contains(where: retired.contains) else { throw RemoteChannelError.invalidInput }
        let current = keyCurrentKid(log: log)
        var known: KnownState?
        var signed = false
        switch plan {
        case .send(let state)?:
            guard state.account == log.accountId(), state.kid == current, !retired.contains(state.kid),
                  state.mode != .on || onAllowed(state.kid, info: info, log: log) else {
                throw RemoteChannelError.invalidInput
            }
            known = state
        case .sign(let mode, let kid)?:
            guard kid == current, !retired.contains(kid),
                  mode == .on ? onAllowed(kid, info: info, log: log) : committed == kid else {
                throw RemoteChannelError.invalidInput
            }
            guard case .state(let state) = try signer.sign(keyStateRequest(log: log, signer: device, mode: mode, kid: kid)) else {
                throw RemoteChannelError.invalidInput
            }
            known = try KnownState(state)
            signed = true
        case nil:
            break
        }
        let host = keyInfoHost(info: info)
        var grants: [KeyGrantWire] = []
        for kid in kids {
            guard let key = keys[kid] else { throw RemoteChannelError.invalidInput }
            guard case .grant(let grant) = try signer.sign(keyGrantRequest(log: log, signer: device, host: host, kid: kid, key: key)) else {
                throw RemoteChannelError.invalidInput
            }
            grants.append(grant)
        }
        guard known != nil || !grants.isEmpty else { return nil }
        return Put(state: known?.wire, grants: grants, known: known, signed: signed, grantKids: kids)
    }

    /// `on` goes to a host only on a one-kid list or after its own migration report checks, and never beside a report
    /// that left rows unless the owner chose to leave them behind for `kid`.
    private func onAllowed(_ kid: String, info: KeyInfoMessage, log: MembershipLog) -> Bool {
        if let left = info.migration?.remaining, left > 0, leaveRowsFor != kid { return false }
        if keyListedKids(log: log).count == 1 { return true }
        guard let report = info.migration else { return false }
        return verify(report, host: info.deviceId, kid: kid, account: log.accountId()) == nil
    }

    // MARK: The host's replies

    /// A `session` message on the channel that belongs to `host.keys`.
    public enum Reply: Equatable, Sendable {
        case info(KeyInfoMessage)
        case result(KeyPutResultInfo)

        /// Nil for another op; a `key_info` or `key_put_result` that doesn't read throws.
        public static func read(_ event: ClientEvent) throws -> Reply? {
            guard case .family("session", let op?, let json) = event else { return nil }
            switch op {
            case "key_info": return .info(try keyInfoRead(messageJson: json))
            case "key_put_result": return .result(try keyPutResultRead(messageJson: json))
            default: return nil
            }
        }
    }

    /// A refused `key_get` or `key_put` (§7's `error` with its `re`).
    public enum Refusal: Equatable, Sendable {
        /// `forbidden`: not a custodian at the host's head (its list or this one is behind).
        case notCustodian
        /// `unsupported_version`: the host doesn't list `host.keys`.
        case unsupported
        /// `busy`: the cred agent is unavailable or there are too many key calls; ask again after a while.
        case busy
        case other(String)

        public init(code: String) {
            switch code {
            case "forbidden": self = .notCustodian
            case "unsupported_version": self = .unsupported
            case "busy": self = .busy
            default: self = .other(code)
            }
        }
    }

    /// What a `key_put_result` said of each item. Whatever it says, `key_get` again: `pending` items wait for the
    /// host's next hint, and `refused` ones are surfaced.
    public struct Outcome: Equatable, Sendable {
        public enum Item: Hashable, Sendable {
            case state(KeyModeKind, kid: String)
            case grant(kid: String)
        }

        public struct Result: Equatable, Sendable {
            public let item: Item
            public let outcome: KeyItemOutcome
            public let code: String?
            public let detail: String?
        }

        public let results: [Result]
        /// Kids the put's `on` retired, when it applied or was a duplicate: keep them durably.
        public let retire: Set<String>

        public var refused: [Result] { results.filter { $0.outcome == .refused } }
        public var pending: [Result] { results.filter { $0.outcome == .pending } }
    }

    /// Whether `result` answers the put sent as `id` with a state (`state`) and `grants` grants.
    public static func answers(_ result: KeyPutResultInfo, id: String, state: Bool, grants: Int) -> Bool {
        result.re == id && (result.state != nil) == state && result.grants.count == grants
    }

    /// `result` read against `put`, sent as `id`; nil when it doesn't answer that put.
    public func outcome(_ result: KeyPutResultInfo, put: Put, id: String, head: Head) -> Outcome? {
        guard Self.answers(result, id: id, state: put.known != nil, grants: put.grants.count) else { return nil }
        var results: [Outcome.Result] = []
        var retire: Set<String> = []
        if let known = put.known, let state = result.state {
            results.append(.init(item: .state(known.mode, kid: known.kid), outcome: state.outcome, code: state.code, detail: state.detail))
            if known.mode == .on, [.applied, .duplicate].contains(state.outcome) {
                retire = Self.retired(byOn: known.kid, listed: head.listed).subtracting(retired)
            }
        }
        for (kid, grant) in zip(put.grantKids, result.grants) {
            results.append(.init(item: .grant(kid: kid), outcome: grant.outcome, code: grant.code, detail: grant.detail))
        }
        return Outcome(results: results, retire: retire)
    }

    /// One host's exchange on a channel: `key_get`, a put, then `key_get` again after every result. An item the host
    /// kept pending or refused isn't put again in this exchange (it waits for the next hint), nor anything after
    /// `maximumPuts`.
    public struct Exchange: Equatable, Sendable {
        public static let maximumPuts = 4
        private var settled: Set<Outcome.Item> = []
        public private(set) var puts = 0

        public init() {}

        /// `answer` less what already waits on the host; a put it returns counts.
        public mutating func next(_ answer: Answer) -> Answer {
            guard case .put(let state, let grants) = answer else { return answer }
            guard puts < Self.maximumPuts else { return .nothing(.waiting) }
            let keep = state.flatMap { settled.contains($0.item) ? nil : $0 }
            let left = grants.filter { !settled.contains(.grant(kid: $0)) }
            guard keep != nil || !left.isEmpty else { return .nothing(.waiting) }
            puts += 1
            return .put(state: keep, grants: left)
        }

        public mutating func record(_ outcome: Outcome) {
            for result in outcome.results where [.pending, .refused].contains(result.outcome) { settled.insert(result.item) }
        }
    }
}

/// A channel a custodian opened to answer a host's `key_needed` (`host.keys`).
@MainActor
public protocol RemoteKeyChannel: AnyObject {
    /// The operation's id, or nil when it wasn't sent.
    func sendKeys(_ operation: RemoteAgentOperation) -> String?
    func close()
}

extension RemoteRelayClient: RemoteKeyChannel {}

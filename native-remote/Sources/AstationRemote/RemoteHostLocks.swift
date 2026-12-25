import AtemClient
import Foundation

/// A host's own report of its lock (`cred`, credentials.md "Lock states"). Only this says Locked or Unlocked.
public struct RemoteHostCred: Equatable, Sendable {
    public enum State: String, Decodable, Sendable { case locked, unlocked, session }
    public enum Cause: String, Decodable, Sendable {
        case start, command, manager, removed, grant
        case sessionEnd = "session_end"
    }

    public let state: State
    /// When the state began, ms on the host's clock.
    public let since: UInt64
    public let cause: Cause
    /// The manager device whose lock statement or grant caused it.
    public let by: String?
    /// The sessions served while the state is `session`.
    public let sessions: [String]
    /// The counter of the newest lock statement the host applied, or 0.
    public let lock: UInt64
    /// A service's default set on this host (`atem cred default`): for the agents of `project` there, or with none for
    /// the host itself.
    public struct Default: Equatable, Sendable {
        /// `Service:name`
        public let ref: String
        public let project: String?

        public init(ref: String, project: String?) {
            self.ref = ref; self.project = project
        }
    }
    /// One that an agent set for its own session isn't among them.
    public let defaults: [Default]

    /// Reads an r9 welcome or a `cred_changed`. Nil without a `cred` that says what the contract says.
    public init?(message json: String) {
        struct Message: Decodable { let data: Body }
        struct Body: Decodable { let cred: Wire }
        struct Wire: Decodable {
            let state: State
            let since: UInt64
            let cause: Cause
            let by: String?
            let sessions: [String]?
            let lock: UInt64
            let defaults: [Set]?
        }
        struct Set: Decodable {
            let ref: String
            let project_id: String?
            let session_id: String?
        }
        let bytes = Data(json.utf8), decoder = JSONDecoder()
        guard let wire = (try? decoder.decode(Message.self, from: bytes))?.data.cred ?? (try? decoder.decode(Body.self, from: bytes))?.cred,
              (wire.cause == .grant) == (wire.state != .locked),
              (wire.by != nil) == (wire.cause == .grant || wire.cause == .manager),
              wire.by.map(RemoteRecoveryKit.validID) ?? true,
              (wire.sessions != nil) == (wire.state == .session), wire.sessions?.isEmpty != true,
              wire.sessions?.allSatisfy(RemoteRecoveryKit.validID) ?? true, wire.lock <= 1 << 62 else { return nil }
        state = wire.state
        since = wire.since
        cause = wire.cause
        by = wire.by
        sessions = wire.sessions ?? []
        lock = wire.lock
        defaults = (wire.defaults ?? []).filter { $0.session_id == nil }.map { Default(ref: $0.ref, project: $0.project_id) }
    }
}

/// The hosts' lock statements as one custodian reads and signs them (credentials.md "Unlock", "Lock by hand, and the
/// off switch"): the only place that builds, checks, stores and sends one. Pages, the unlock flow and pairing call it.
@MainActor
public final class RemoteHostLocks {
    /// A host's newest statement, verified. `unset` for a host that has none.
    public struct Statement: Equatable, Sendable {
        public let counter: UInt64
        public let locked: Bool
        public let auto: Bool
        /// ms, for display.
        public let time: UInt64
        /// False once its signer isn't a current manager: an approval signs the same flags again.
        public let current: Bool
        let signed: RemoteCredentialSigned?

        static let unset = Statement(counter: 0, locked: false, auto: true, time: 0, current: true, signed: nil)

        func sameFlags(_ other: Statement) -> Bool { locked == other.locked && auto == other.auto }
    }

    public struct Environment {
        public var log: @MainActor () throws -> MembershipLog
        public var refreshLog: @MainActor () async throws -> MembershipLog
        public var station: RemoteHostLockStation
        public var genesis: String
        /// The custodian's `auth_key` id in the provider.
        public var keyID: String
        /// Signs a lock statement. `confirmed`: the owner has just confirmed this one, as a fresh request needs.
        public var sign: @MainActor (SignRequest, _ confirmed: Bool) throws -> Data
        /// The routine signature of a Station call, such as the custody read's.
        public var signReport: @MainActor (Data) throws -> Data
        /// Sends `host_lock` when a channel to the host is open. A host without one reads the statement when it is back.
        public var send: @MainActor (_ host: String, RemoteCredentialSigned) -> Void
        /// The host's own report, while a channel to it says.
        public var cred: @MainActor (_ host: String) -> RemoteHostCred?
        /// Whether an unlock of the host is open here.
        public var unlocking: @MainActor (_ host: String) -> Bool
        public var changed: @MainActor (_ host: String) -> Void
        public var pause: @Sendable (TimeInterval) async -> Void

        public init(log: @escaping @MainActor () throws -> MembershipLog,
            refreshLog: @escaping @MainActor () async throws -> MembershipLog, station: RemoteHostLockStation,
            genesis: String, keyID: String, sign: @escaping @MainActor (SignRequest, Bool) throws -> Data,
            signReport: @escaping @MainActor (Data) throws -> Data,
            send: @escaping @MainActor (String, RemoteCredentialSigned) -> Void,
            cred: @escaping @MainActor (String) -> RemoteHostCred?, unlocking: @escaping @MainActor (String) -> Bool,
            changed: @escaping @MainActor (String) -> Void = { _ in },
            pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
            self.log = log; self.refreshLog = refreshLog; self.station = station; self.genesis = genesis
            self.keyID = keyID; self.sign = sign; self.signReport = signReport; self.send = send; self.cred = cred
            self.unlocking = unlocking; self.changed = changed; self.pause = pause
        }
    }

    /// Reports of a pairing's unlock while the host's link isn't up yet.
    static let pairingReports = 5

    private let custodian: RemoteCustodian
    private let env: Environment
    private var statements: [String: Statement] = [:]
    private var copied: Set<String> = []
    /// Hosts this app is locking by itself now.
    private var locking: Set<String> = []
    /// The `atem cred lock` already kept outside the host, by its `since`: an unlock on another device that clears
    /// the statement isn't locked again.
    private var kept: [String: UInt64] = [:]
    /// Hosts sent a grant they haven't answered, until their request's window ends.
    private var granted: [String: Date] = [:]
    private var listFetchedAt: [String: Date] = [:]

    public init(custodian: RemoteCustodian, environment: Environment) {
        self.custodian = custodian
        env = environment
    }

    /// The last statement read, for the page. It never says whether the host is locked.
    public func statement(_ host: String) -> Statement? { statements[host] }

    /// Station's last word on a second copy of `host`.
    public func isCopied(_ host: String) -> Bool { copied.contains(host) }

    /// `host_lock` (credentials.md), under `host.creds`.
    public static func message(id: String, lock: RemoteCredentialSigned) throws -> String {
        String(decoding: try RemoteCredentialWire.encode(["type": "session",
            "data": ["v": 1, "op": "host_lock", "id": id, "lock": lock.wire] as [String: Any]]), as: UTF8.self)
    }

    // MARK: Reading

    @discardableResult
    public func read(_ host: String) async throws -> Statement {
        try await accept(try await env.station.hostLock(genesis: env.genesis, host: host), host: host)
    }

    /// The Station's statement of `host`, checked and its counter saved before anything acts on it.
    private func accept(_ signed: RemoteCredentialSigned?, host: String) async throws -> Statement {
        let read: Statement
        do { read = try verify(signed, host: host, log: try env.log()) }
        catch AtemError.Credential(let code, _) {
            guard code == "signer_unknown" || code == "signer_not_manager" else { throw RemoteCustodyStationError.invalidResponse }
            var log = try env.log()
            // The signer may be a manager this device's list doesn't have yet.
            if listFetchedAt[host].map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
                log = try await env.refreshLog()
                listFetchedAt[host] = Date()
            }
            do { read = try verify(signed, host: host, log: log) }
            catch AtemError.Credential(_, _) { read = try uncheckable(signed, host: host, log: log) }
        }
        try custodian.sawLock(read.counter, host: host)
        statements[host] = read
        return read
    }

    private func verify(_ signed: RemoteCredentialSigned?, host: String, log: MembershipLog) throws -> Statement {
        let seen = custodian.lockCounter(host: host)
        guard let signed else {
            guard seen == 0 else { throw RemoteCustodyStationError.invalidResponse }
            return .unset
        }
        let lock = try verifyHostLockForCustodian(log: log, statement: signed.statement, signature: signed.signature, highestSeen: seen)
        guard lock.hostId == host else { throw RemoteCustodyStationError.invalidResponse }
        return Statement(counter: lock.counter, locked: lock.locked, auto: lock.auto, time: lock.time, current: true, signed: signed)
    }

    /// A statement of a signer that isn't a manager any more: the core's builder still checks its signature, account
    /// and host.
    private func uncheckable(_ signed: RemoteCredentialSigned?, host: String, log: MembershipLog) throws -> Statement {
        guard let signed, let lock = try? hostLockParse(statement: signed.statement),
              (try? HostLockRequest(log: log, signer: custodian.device, hostId: host, locked: true, autoUnlock: false, time: 0,
                  previous: signed.cred, keyId: env.keyID)) != nil,
              lock.counter >= custodian.lockCounter(host: host) else { throw RemoteCustodyStationError.invalidResponse }
        return Statement(counter: lock.counter, locked: lock.locked, auto: lock.auto, time: lock.time, current: false, signed: signed)
    }

    // MARK: Signing

    /// Lock Host, and End Now: `locked` set, with no confirmation.
    public func lock(_ host: String) async throws {
        try await change(host, over: try await read(host), to: Self.locked)
    }

    /// Unlock Automatically. `confirm` runs only when the core asks the owner's fresh confirmation: always to turn it on.
    public func setAutomatic(_ host: String, _ on: Bool, confirm: @MainActor () async throws -> Void) async throws {
        let shown = try await read(host)
        guard shown.auto != on else { return }
        try await change(host, over: shown, confirm: confirm) { ($0.locked, on) }
    }

    /// `auto` stays as it was. Over a statement that can't be checked only `locked` set and `auto` clear needs no
    /// confirmation.
    private static func locked(_ held: Statement) -> (locked: Bool, auto: Bool) { (true, held.current && held.auto) }

    /// Before a person's grant, under the same confirmation: clears a lock by hand, or signs again the flags of a
    /// signer that isn't a manager any more. `shown` is what the owner approved over.
    func clear(_ host: String, shown: Statement?) async throws {
        let held = try await read(host)
        guard held.locked || !held.current else { return }
        guard let shown, held.sameFlags(shown) else { throw RemoteRecoveryError.confirmationRequired }
        try await change(host, over: held, confirm: {}) { (false, $0.auto) }
    }

    /// Signs and stores the next statement, once more on the statement a conflict returns. One the owner confirmed is
    /// signed again only over the flags they were shown.
    private func change(_ host: String, over shown: Statement,
        confirm: @MainActor () async throws -> Void = { throw RemoteRecoveryError.confirmationRequired },
        to flags: (Statement) -> (locked: Bool, auto: Bool)) async throws {
        var held = shown
        var confirmed = false
        for _ in 0..<2 {
            let request = try request(host, flags(held), over: held)
            if request.confirmation() == .fresh, !confirmed {
                try await confirm()
                confirmed = true
            }
            guard let returned = try await store(request, host: host, confirmed: confirmed) else { return }
            held = returned
            if confirmed, !held.sameFlags(shown) { throw RemoteRecoveryError.confirmationRequired }
        }
        throw RemoteCustodyStationError.refused(409, "lock_conflict")
    }

    private func request(_ host: String, _ flags: (locked: Bool, auto: Bool), over held: Statement) throws -> HostLockRequest {
        try RemoteCredentialCustodian.core {
            try HostLockRequest(log: env.log(), signer: custodian.device, hostId: host, locked: flags.locked, autoUnlock: flags.auto,
                time: custodian.now(), previous: held.signed?.cred, keyId: env.keyID)
        }
    }

    /// Stores the statement, then sends it to the host. Nil when it is stored, else the one the Station holds.
    private func store(_ request: HostLockRequest, host: String, confirmed: Bool) async throws -> Statement? {
        let signature = try env.sign(request.signRequest(), confirmed)
        let signed = RemoteCredentialSigned(statement: request.statementBytes(),
            signature: try RemoteCredentialCustodian.core { try request.finish(signature: signature) })
        let lock = request.statement()
        switch try await env.station.storeHostLock(signed, genesis: env.genesis, host: host) {
        case .conflict(let held): return try await accept(held, host: host)
        case .stored(let counter):
            guard counter == lock.counter else { throw RemoteCustodyStationError.invalidResponse }
            try custodian.sawLock(counter, host: host)
            statements[host] = Statement(counter: counter, locked: lock.locked, auto: lock.auto, time: lock.time, current: true, signed: signed)
            env.send(host, signed)
            env.changed(host)
            return nil
        }
    }

    // MARK: Locking by itself

    /// Station's hosts with a second copy connected: each is locked unless its newest statement already says so. Returns
    /// the ones it locked now.
    @discardableResult
    public func secondCopies(_ hosts: Set<String>) async -> [String] {
        let moved = copied.symmetricDifference(hosts)
        copied = hosts
        for host in moved { env.changed(host) }
        var locked: [String] = []
        for host in hosts.sorted() {
            var already = false
            // The mark and the statement in one step: a mark that an unlock has just ended isn't locked over.
            let isLocked = await lockByItself(host) {
                let link = try await env.station.hostLink(genesis: env.genesis, host: host)
                guard link.copies else { return nil }
                let held = try await self.accept(link.lock, host: host)
                already = held.locked
                return held
            }
            if isLocked, !already { locked.append(host) }
        }
        return locked
    }

    /// The host's `cred`, from its welcome or `cred_changed`.
    public func reported(_ cred: RemoteHostCred, host: String) {
        if cred.cause == .grant, cred.by == custodian.device { accepted(host) }
        review(host)
    }

    /// Keeps an `atem cred lock` outside the host, unless an unlock of it is under way here.
    func review(_ host: String) {
        guard let cred = env.cred(host), cred.state == .locked, cred.cause == .command, kept[host] != cred.since else { return }
        Task { @MainActor in
            let isKept = await lockByItself(host) {
                let held = try await self.read(host)
                return cred.lock == held.counter && self.env.cred(host) == cred && !self.isUnlocking(host) ? held : nil
            }
            if isKept { kept[host] = cred.since }
        }
    }

    private func isUnlocking(_ host: String) -> Bool {
        env.unlocking(host) || granted[host].map { Date() < $0 } ?? false
    }

    /// One try with no confirmation; true once the newest statement has `locked` set. A conflict leaves it to the next
    /// report: someone may be unlocking the host.
    private func lockByItself(_ host: String, _ newest: @MainActor () async throws -> Statement?) async -> Bool {
        guard locking.insert(host).inserted else { return false }
        defer { locking.remove(host) }
        do {
            guard RemoteManagerHandoff.isManager(custodian.device, in: try env.log()), let held = try await newest() else { return false }
            if held.locked { return true }
            return try await store(try request(host, Self.locked(held), over: held), host: host, confirmed: false) == nil
        } catch { return false }
    }

    // MARK: Reporting an unlock

    /// A grant left for `host`.
    func granted(_ host: String) { granted[host] = Date().addingTimeInterval(RemoteUnlockCustodian.window) }

    /// The host took this device's grant: tells the Station once. A report that fails changes nothing.
    func accepted(_ host: String) {
        guard granted.removeValue(forKey: host) != nil else { return }
        Task { @MainActor in await report(host, tries: 1) }
    }

    /// The host refused the grant, or its unlock ended.
    func ended(_ host: String) { granted[host] = nil }

    /// The owner has just approved `host`'s pairing, which confirms clearing a lock left on its id. The host is
    /// unlocked then, so that is reported once its link is up.
    public func paired(_ host: String) async {
        do {
            let held = try await read(host)
            if held.locked { try await change(host, over: held, confirm: {}) { (false, $0.auto) } }
        } catch { return }
        await report(host, tries: Self.pairingReports)
    }

    private func report(_ host: String, tries: Int) async {
        for attempt in 1...tries {
            do {
                let challenge = try await env.station.challenge(genesis: env.genesis, device: custodian.device)
                let input = try RemoteCustodyRead.input(label: hostUnlockedLabel(), challenge: challenge, device: custodian.device,
                    genesis: env.genesis, host: host)
                try await env.station.hostUnlocked(genesis: env.genesis, host: host, device: custodian.device, challenge: challenge,
                    signature: try RemoteP256Signature.normalize(env.signReport(input)))
                return
            } catch RemoteCustodyStationError.refused(409, "host_not_connected") where attempt < tries {
                await env.pause(RemoteUnlockCustodian.retryDelay(failures: attempt))
            } catch { return }
        }
    }
}

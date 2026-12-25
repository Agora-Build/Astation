import AtemClient
import Foundation

/// The automatic device check (designs/projects §5.2). A change the core holds for it is signed only once every
/// host, every other member device and the Station said it can read the change. A host says so in each welcome
/// and a member device in a signed report; both are remembered here, for one account and list, with no time
/// limit. The Station is asked at each save.
@MainActor
public final class RemoteDeviceCheck {
    public typealias Station = RemoteVerifierReportTransport & RemoteStationVerifierTransport

    /// The one verifier report slot of every app.
    public nonisolated static let slot = "app"
    /// How long a challenge is open, in milliseconds.
    private static let lease: UInt64 = 30_000

    /// What stops a change, in the words the owner reads. It carries the device's id until `named`.
    public enum Blocker: LocalizedError, Equatable {
        case hostSilent(String)
        case hostOld(String)
        case deviceSilent(String)
        case deviceOld(String)
        case twoCopies(String)
        case station

        public func named(_ name: (String) -> String?) -> Blocker {
            switch self {
            case .hostSilent(let id): return .hostSilent(name(id) ?? id)
            case .hostOld(let id): return .hostOld(name(id) ?? id)
            case .deviceSilent(let id): return .deviceSilent(name(id) ?? id)
            case .deviceOld(let id): return .deviceOld(name(id) ?? id)
            case .twoCopies(let id): return .twoCopies(name(id) ?? id)
            case .station: return .station
            }
        }

        public var errorDescription: String? {
            switch self {
            case .hostSilent(let name):
                return name + " hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account."
            case .hostOld(let name):
                return name + " needs a newer Atem for this change. Update Atem on it, or remove it from the account."
            case .deviceSilent(let name):
                return name + " hasn’t confirmed it can read this change. Open Astation on it, or remove it from the account."
            case .deviceOld(let name):
                return name + " needs a newer Astation for this change. Update Astation on it, or remove it from the account."
            case .twoCopies(let name):
                return "Your " + name + " answered from two app copies. Open Astation on it and try again, or remove it."
            case .station: return "The Station didn’t answer. Try again."
            }
        }
    }

    /// A check that passed, held until the signature.
    public struct Pass {
        fileprivate let check: RemoteDeviceCheck
        fileprivate let need: VerifierRequirement
        fileprivate let device: String
        fileprivate let head: LogHead
        /// Where the Station's reply ends, on the check's clock.
        fileprivate let lease: UInt64

        /// At the signature: the list the check passed at, every answer still confirming, and the Station's reply
        /// still inside its lease.
        @MainActor public func require(_ log: MembershipLog) throws {
            guard log.head() == head else { throw RemoteVerifierGateError.staleMembership }
            if let blocker = try check.blockers(need, in: log, device: device).first { throw blocker }
            guard check.clock() < lease else { throw Blocker.station }
        }
    }

    private struct Answer: Codable, Equatable {
        /// The host's trust generation or the member's auth key: an answer counts while the list says the same.
        let bound: String
        let version: UInt32
        let actions: [String]

        /// Nil for an inventory that isn't in the contract's shape.
        init?(_ inventory: VerifierInventory, bound: String) {
            guard (try? RemoteVerifierSigningGate.validateInventory(inventory)) != nil else { return nil }
            self.bound = bound
            version = inventory.version
            actions = inventory.actions
        }

        func confirms(_ need: VerifierRequirement) -> Bool {
            version >= need.minimumVersion && actions.contains(need.action)
        }
    }

    private struct Remembered: Codable, Equatable {
        var hosts: [String: Answer] = [:]
        var members: [String: Answer] = [:]
    }

    public let account: String
    public let genesis: String
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let wall: () -> UInt64
    fileprivate let clock: () -> UInt64
    private let wait: (Duration) async throws -> Void

    /// `read` and `write` keep the answers in the app's store for this account and list: every use reads them
    /// again, so two of these on one store agree. `clock` is the one a Station reply's `requestStartedAt` is
    /// taken on.
    public init(account: String, genesis: String, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        wall: @escaping () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) },
        clock: @escaping () -> UInt64 = { RemoteVerifierSigningGate.evidenceTimeMilliseconds() },
        wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.account = account
        self.genesis = genesis
        self.read = read
        self.write = write
        self.wall = wall
        self.clock = clock
        self.wait = wait
    }

    /// A verified welcome is its host's newest answer: it replaces the remembered one, also when it lists less
    /// or has no `verifier`. `log` is the list the channel verified the welcome against.
    public func remember(_ welcome: WelcomeInfo, in log: MembershipLog) {
        guard welcome.accountId == account, covers(log),
              log.host(hostId: welcome.atemDeviceId)?.hostTrustGen == welcome.hostTrustGen,
              let before = try? load() else { return }
        var saved = before
        saved.hosts = saved.hosts.filter { id, answer in log.host(hostId: id).map { String($0.hostTrustGen) } == answer.bound }
        saved.hosts[welcome.atemDeviceId] = welcome.revision == 9
            ? welcome.verifier.flatMap { Answer($0, bound: String(welcome.hostTrustGen)) } : nil
        if saved != before { try? save(saved) }
    }

    /// The rule for one change at `log`'s head, signed by `device`. `reach` connects once to the hosts with no
    /// confirming answer, and to `live`, the hosts this change needs a channel to all the same: their welcomes
    /// are remembered as they arrive. `earlier` is this change's pass from before the owner was asked: no host is
    /// reached and no device asked a second time, and the Station is read again only when its lease ran out.
    public func pass(_ need: VerifierRequirement, in log: MembershipLog, device: String, earlier: Pass? = nil,
        live: Set<String> = [], station: any Station, origin: String, reach: (Set<String>) async throws -> Void,
        current: () throws -> Void) async throws -> Pass {
        guard covers(log) else { throw RemoteVerifierGateError.staleMembership }
        if let earlier, earlier.head == log.head(), clock() < earlier.lease {
            try earlier.require(log)
            return earlier
        }
        var twice = Set<String>()
        if earlier == nil {
            let hosts = try live.union(unconfirmed(need, in: log, device: device).hosts.map(\.id))
            if !hosts.isEmpty {
                try await reach(hosts)
                try current()
            }
            let left = try unconfirmed(need, in: log, device: device)
            if left.hosts.isEmpty, !left.devices.isEmpty {
                twice = try await ask(left.devices.map(\.id), in: log, station: station, origin: origin, current: current)
            }
        }
        if let blocker = try blockers(need, in: log, device: device, twice: twice).first { throw blocker }
        let reply = try await Self.asked { try await station.stationVerifiers(genesisHash: self.genesis) }
        try current()
        // Only the Station the change is saved to answers, for every server its own reply lists.
        guard reply.accountID == account, reply.genesisHash == genesis, reply.head == log.head(),
              reply.replicas.allSatisfy({ $0.inventory.map { $0.version >= need.minimumVersion && $0.actions.contains(need.action) } == true }),
              let left = reply.replicas.compactMap(\.authorizationMilliseconds).min() else { throw Blocker.station }
        return Pass(check: self, need: need, device: device, head: log.head(), lease: reply.requestStartedAt + left)
    }

    /// The background round, at app start, on return to the foreground and after each list change: only for the
    /// other member devices with no remembered answer.
    public func askSilent(in log: MembershipLog, device: String, station: any RemoteVerifierReportTransport,
        origin: String, current: () throws -> Void) async throws {
        guard covers(log) else { return }
        let saved = try load()
        let silent = others(than: device, in: log).filter { Self.answer(of: $0, in: saved) == nil }.map(\.deviceId)
        if !silent.isEmpty { _ = try await ask(silent, in: log, station: station, origin: origin, current: current) }
    }

    /// How many of the list's devices can read what this app itself reads, by the remembered answers: `device`,
    /// this one, and the other members. Hosts aren't counted, and nothing is asked.
    public func ready(in log: MembershipLog, device: String) throws -> (ready: Int, all: Int) {
        guard covers(log) else { throw RemoteVerifierGateError.staleMembership }
        let saved = try load(), own = verifierInventory(), others = others(than: device, in: log)
        let ready = others.filter { member in
            Self.answer(of: member, in: saved).map { $0.version >= own.version && Set(own.actions).isSubset(of: $0.actions) } == true
        }
        return (ready.count + 1, others.count + 1)
    }

    /// One round: asks `members` what they read and collects at 5, 10 and 15 s. A device's one verified report
    /// replaces its remembered answer. The devices that answered from two app copies come back, nothing
    /// remembered for them.
    func ask(_ members: [String], in log: MembershipLog, station: any RemoteVerifierReportTransport, origin: String,
        current: () throws -> Void) async throws -> Set<String> {
        let head = log.head(), genesis = genesis, issued = wall(), started = clock()
        var waiting: [String: String] = [:]
        for member in members {
            let challenge = try verifierReportChallenge(signer: "member:" + member, slot: Self.slot, origin: origin,
                connection: 1, issuedAt: issued, expiresAt: issued + Self.lease)
            _ = try await Self.asked {
                try await station.submitVerifierChallenge(genesisHash: genesis, challengeJSON: challenge, expected: head)
            }
            try current()
            waiting[member] = challenge
        }
        var twice = Set<String>()
        for due in [5_000, 10_000, 15_000] as [UInt64] where !waiting.isEmpty {
            let elapsed = clock() - started
            if elapsed < due { try await wait(.milliseconds(due - elapsed)) }
            try current()
            for (member, challenge) in waiting.sorted(by: { $0.key < $1.key }) {
                let reports = try await Self.asked {
                    try await station.verifierReports(genesisHash: genesis, challengeJSON: challenge, expected: head).reports
                }
                try current()
                // The core refuses a report after its challenge ended on the wall clock, which can be set back.
                let time = wall()
                guard time >= issued, clock() - started < Self.lease else { return twice }
                let verified = reports.compactMap {
                    try? verifyVerifierReport(log: log, reportJson: $0, expectedChallengeJson: challenge, nowMs: time)
                }
                if Set(verified.map(\.process)).count > 1 { twice.insert(member) }
                else if let report = verified.first(where: \.atHead) { try remember(report.inventory, of: member, in: log) }
                else { continue }
                waiting[member] = nil
            }
        }
        return twice
    }

    /// What stops `need` by the remembered answers, in the order the owner is told: hosts, then member devices.
    func blockers(_ need: VerifierRequirement, in log: MembershipLog, device: String, twice: Set<String> = []) throws -> [Blocker] {
        let (hosts, devices) = try unconfirmed(need, in: log, device: device)
        let quiet = devices.filter { !twice.contains($0.id) }
        var found = hosts.filter { !$0.old }.map { Blocker.hostSilent($0.id) } + hosts.filter(\.old).map { .hostOld($0.id) }
        found += quiet.filter { !$0.old }.map { .deviceSilent($0.id) } + quiet.filter(\.old).map { .deviceOld($0.id) }
        // The signing app answers for itself with what it is.
        let own = verifierInventory()
        if own.version < need.minimumVersion || !own.actions.contains(need.action) { found.append(.deviceOld(device)) }
        return found + devices.filter { twice.contains($0.id) }.map { .twoCopies($0.id) }
    }

    /// The current hosts and the other member devices with no remembered answer that confirms `need`: `old`
    /// with one that doesn't.
    private func unconfirmed(_ need: VerifierRequirement, in log: MembershipLog, device: String) throws
        -> (hosts: [(id: String, old: Bool)], devices: [(id: String, old: Bool)]) {
        let saved = try load()
        func row(_ id: String, _ answer: Answer?) -> (id: String, old: Bool)? {
            answer?.confirms(need) == true ? nil : (id, answer != nil)
        }
        let hosts = try RemoteMembershipCheckpoint.hosts(in: log).sorted { $0.hostId < $1.hostId }.compactMap { host in
            row(host.hostId, saved.hosts[host.hostId].flatMap { $0.bound == String(host.hostTrustGen) ? $0 : nil })
        }
        return (hosts, others(than: device, in: log).compactMap { row($0.deviceId, Self.answer(of: $0, in: saved)) })
    }

    private func others(than device: String, in log: MembershipLog) -> [MemberInfo] {
        log.members().filter { $0.kind == "native" && $0.status == .active && $0.deviceId != device }
            .sorted { $0.deviceId < $1.deviceId }
    }

    private static func answer(of member: MemberInfo, in saved: Remembered) -> Answer? {
        saved.members[member.deviceId].flatMap { $0.bound == bound(member.authKey) ? $0 : nil }
    }

    private static func bound(_ key: PublicKeyData) -> String {
        String(describing: key.alg) + ":" + key.raw.base64EncodedString()
    }

    private func remember(_ inventory: VerifierInventory, of member: String, in log: MembershipLog) throws {
        let before = try load()
        var saved = before
        let listed = Dictionary(uniqueKeysWithValues: log.members().filter { $0.kind == "native" && $0.status == .active }
            .map { ($0.deviceId, Self.bound($0.authKey)) })
        saved.members = saved.members.filter { listed[$0.key] == $0.value.bound }
        saved.members[member] = listed[member].flatMap { Answer(inventory, bound: $0) }
        if saved != before { try save(saved) }
    }

    private func covers(_ log: MembershipLog) -> Bool {
        log.accountId() == account && log.genesisHash() == genesis && log.frozen() == nil
    }

    private func load() throws -> Remembered {
        // Answers that don't read are collected again.
        try read().flatMap { try? JSONDecoder().decode(Remembered.self, from: $0) } ?? Remembered()
    }

    private func save(_ saved: Remembered) throws { try write(JSONEncoder().encode(saved)) }

    /// A Station call that fails is the Station not answering. A cancelled call and a sign-in that ran out stay
    /// what they are.
    private static func asked<T>(_ call: () async throws -> T) async throws -> T {
        do { return try await call() } catch {
            try Task.checkCancellation()
            if error is AccountLoginError { throw error }
            if case RemoteRecoveryTransportError.authenticationRequired = error { throw error }
            throw Blocker.station
        }
    }
}

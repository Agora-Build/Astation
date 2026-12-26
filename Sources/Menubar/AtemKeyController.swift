import AstationRemote
import AtemClient
import Foundation

/// What this Mac keeps of K rotation v2 for one account and genesis, in its protected identity record.
struct AtemKeyBook: Codable, Equatable {
    struct Signed: Codable, Equatable {
        let statement: Data
        let signature: Data
    }

    var genesis: String
    /// v2 states this Mac signed, or a current manager's read from the Station and checked.
    var states: [Signed] = []
    /// Kids a verified `on` retired for good. A host's `key_info` claim alone never lands here.
    var retired: Set<String> = []
    /// Kids with a verified `on`: this Mac's the Station keeps, or a current manager's checked.
    var on: Set<String> = []
    /// The kid of the `k_backup` this Mac committed last: the only kid it signs `enabling` for.
    var committed: String?
    /// Hashes of this Mac's states the Station kept (or answered superseded for).
    var stored: Set<String> = []
    /// Hosts whose latest `key_info` counted `on` for `hostsOnKid`, at the trust generation each had then: for the
    /// status only.
    var hostsOn: [String: UInt64] = [:]
    var hostsOnKid: String?
    /// Why the last rotation stopped; cleared by the next commit.
    var failure: String?
    /// The last rotation waits for this Mac to hold every listed key; cleared by the next commit.
    var waitingForKeys = false
    /// How many rows this Mac found that nobody can seal under `unreadableKid`: for the status only.
    var unreadable: Int?
    var unreadableKid: String?

    init(genesis: String) { self.genesis = genesis }

    /// The book sits in the identity record beside the device pins: a field it lacks, or a status field of another
    /// shape, must not make that record unreadable.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        genesis = try values.decode(String.self, forKey: .genesis)
        states = try values.decodeIfPresent([Signed].self, forKey: .states) ?? []
        retired = try values.decodeIfPresent(Set<String>.self, forKey: .retired) ?? []
        on = try values.decodeIfPresent(Set<String>.self, forKey: .on) ?? []
        committed = try values.decodeIfPresent(String.self, forKey: .committed)
        stored = try values.decodeIfPresent(Set<String>.self, forKey: .stored) ?? []
        hostsOn = (try? values.decodeIfPresent([String: UInt64].self, forKey: .hostsOn)) ?? [:]
        hostsOnKid = try values.decodeIfPresent(String.self, forKey: .hostsOnKid)
        failure = try values.decodeIfPresent(String.self, forKey: .failure)
        waitingForKeys = try values.decodeIfPresent(Bool.self, forKey: .waitingForKeys) ?? false
        unreadable = try values.decodeIfPresent(Int.self, forKey: .unreadable)
        unreadableKid = try values.decodeIfPresent(String.self, forKey: .unreadableKid)
    }

    var known: [RemoteKeyCustodian.KnownState] {
        states.compactMap { try? RemoteKeyCustodian.KnownState(statement: $0.statement, signature: $0.signature) }
    }

    func own(_ mode: KeyModeKind, kid: String, device: String) -> RemoteKeyCustodian.KnownState? {
        known.first { $0.mode == mode && $0.kid == kid && $0.signer == device }
    }

    /// Keeps `state`, and only states for kids `listed` still names (at most 16).
    mutating func keep(_ state: RemoteKeyCustodian.KnownState, listed: [String]) {
        let signed = Signed(statement: state.statement, signature: state.signature)
        if !states.contains(signed) { states.append(signed) }
        let live = Set(listed)
        states = Array(states.filter { (try? keyStateParse(statement: $0.statement)).map { live.contains($0.kid) } == true }.suffix(16))
        stored = stored.filter { hash in known.contains { $0.stateHash == hash } }
    }

    mutating func hostOn(_ host: String, kid: String, generation: UInt64) {
        if hostsOnKid != kid { hostsOnKid = kid; hostsOn = [:] }
        hostsOn[host] = generation
    }

    /// The hosts on `kid` at the trust generation `log` lists for each now: a re-paired host counts again only
    /// once it reports `on` again.
    func hostsOn(kid: String, log: MembershipLog) -> Set<String> {
        guard hostsOnKid == kid else { return [] }
        return Set(hostsOn.filter { log.host(hostId: $0.key)?.hostTrustGen == $0.value }.keys)
    }

    mutating func verifiedOn(_ kid: String, listed: [String]) {
        on.insert(kid)
        retired.formUnion(RemoteKeyCustodian.retired(byOn: kid, listed: listed))
    }
}

/// Where the account key stands, for Settings.
enum AtemKeyStatus: Equatable {
    case unavailable
    case noKey
    case on(kid: String)
    /// `unreadable`: the rows nobody can seal under the new key, which keep the change from finishing.
    case rotating(kid: String, hostsOn: Int, hosts: Int, unreadable: Int = 0)
    case rotationDue
    case rotationWaitsForKeys
    case rotationFailed(String)

    /// `hosts` are the hosts current in `log`; `due` is the coordinator's rotation check.
    static func read(log: MembershipLog, book: AtemKeyBook?, hosts: [String], due: Bool) -> AtemKeyStatus {
        guard let current = keyCurrentKid(log: log) else { return .noKey }
        if due, book?.waitingForKeys == true { return .rotationWaitsForKeys }
        if let failure = book?.failure, due { return .rotationFailed(failure) }
        if due { return .rotationDue }
        let listed = keyListedKids(log: log)
        if listed.count == 1 { return .on(kid: current) }
        let on = (book?.hostsOn(kid: current, log: log) ?? []).intersection(hosts)
        if book?.on.contains(current) == true, on.count == hosts.count { return .on(kid: current) }
        return .rotating(kid: current, hostsOn: on.count, hosts: hosts.count,
            unreadable: book?.unreadableKid == current ? book?.unreadable ?? 0 : 0)
    }

    static func items(_ count: Int) -> String { "\(count) unreadable \(count == 1 ? "item" : "items")" }

    static let staleRecoveryKeyText = "The key changed. Save the new one."

    /// Only a key the owner was shown can be out of date.
    static func recoveryKeyStale(shown: String?, current: String?) -> Bool {
        RemoteKeyRotation.recoveryKeyStale(shown: shown, current: current)
    }

    /// The key every host uses or is moving to; nil while there is none, or while it still has to change.
    var kid: String? {
        switch self {
        case .on(let kid), .rotating(let kid, _, _, _): return kid
        default: return nil
        }
    }

    /// Hosts are moving to a new key, or Astation is about to make one.
    var changing: Bool {
        switch self {
        case .rotating, .rotationDue: return true
        default: return false
        }
    }

    /// The line under "Account key", for an account with `hosts` hosts.
    func detail(hosts: Int) -> String {
        switch self {
        case .unavailable: return "The key status is unavailable."
        case .noKey: return "No key yet. Astation makes one when it backs up your account keys."
        case .on(let kid):
            switch hosts {
            case 0: return "Key \(kid). No hosts are paired yet."
            case 1: return "Key \(kid), used by your host"
            default: return "Key \(kid), used by all \(hosts) hosts"
            }
        case let .rotating(kid, on, hosts, unreadable):
            let changing = "Changing to \(kid). \(on) of \(hosts) \(hosts == 1 ? "host uses" : "hosts use") it so far."
            if unreadable == 0 { return changing }
            return changing + " \(Self.items(unreadable)) can’t move to the new key."
        case .rotationDue: return "A device or host was removed, so the key needs to change. Astation does it by itself."
        case .rotationWaitsForKeys: return "The key change waits for this Mac to receive every account key."
        case .rotationFailed(let reason): return "The key change failed. \(reason) Astation tries again."
        }
    }
}

/// How often the hub tries a rotation by rule, whether a commit or a poll asks: at once, then not again before
/// `AtemKeyController.retryDelay` after an attempt that didn't rotate.
struct AtemKeyRotationPacing {
    private var triedAt: UInt64?

    func mayTry(now: UInt64) -> Bool { triedAt.map { now >= $0 + AtemKeyController.retryDelay } ?? true }
    mutating func tried(at now: UInt64) { triedAt = now }
    /// A rotation finished, or the lock was held: the next ask may try at once.
    mutating func clear() { triedAt = nil }
}

/// What the key status and the rotation check read from the list, once per head: both ask at every render and
/// poll, `RemoteKeyRotation.due` verifies a prefix per demotion, and the hosts come from every entry.
struct AtemKeyListCache {
    typealias Reading = (due: Bool, hosts: [String])
    private var cached: (head: String, reading: Reading)?
    private let compute: (MembershipLog) -> Reading

    init(compute: @escaping (MembershipLog) -> Reading = { log in
        (RemoteKeyRotation.due(log, now: AstationRecoveryCoordinator.clock()), AtemKeyListCache.hosts(log))
    }) {
        self.compute = compute
    }

    mutating func reading(_ log: MembershipLog) -> Reading {
        let head = log.head().hash
        if let cached, cached.head == head { return cached.reading }
        let reading = compute(log)
        cached = (head, reading)
        return reading
    }

    /// The hosts an `add_host` brought that the list still has.
    static func hosts(_ log: MembershipLog) -> [String] {
        let added = log.entries().compactMap { entry -> String? in
            guard let body = (try? signedObjectInfo(json: entry)).flatMap({
                try? JSONSerialization.jsonObject(with: Data($0.bodyJcs.utf8)) as? [String: Any]
            }), body["action"] as? String == "add_host" else { return nil }
            return (body["host"] as? [String: Any])?["host_id"] as? String
        }
        return Set(added).filter { log.host(hostId: $0) != nil }.sorted()
    }
}

/// This Mac as a key custodian of K rotation v2 (e2e-encryption.md "K rotation v2 (#234)"). A host that lacks a
/// grant, a state or `on` hints `key_needed`; the Mac answers at once in the background, with no notification, over
/// the host's r9 channel: `key_get`, then `key_put`, then `key_get` again. Signing is routine (no Touch ID).
/// A state of this Mac's goes to the Station before any host gets it; an `on` the Station refuses for now goes to
/// no host.
@MainActor
final class AtemKeyController {
    typealias Scope = AtemCustodyController.Scope

    struct Environment {
        var scope: @MainActor () -> Scope?
        var log: @MainActor () throws -> MembershipLog
        /// `K` by kid: every key this Mac holds for the account.
        var keys: @MainActor (Scope) throws -> [String: Data]
        var readBook: @MainActor (Scope) throws -> AtemKeyBook?
        var writeBook: @MainActor (Scope, AtemKeyBook) throws -> Void
        var signer: @MainActor (Scope) throws -> RemoteKeySigner
        var station: @MainActor (Scope) throws -> RemoteKeyStation
        /// Opens the sealed part of a hint (this Mac's `enc` key).
        var hintKeys: @MainActor (Scope) throws -> AppKeyProvider
        /// A `host.keys` operation on `host`'s ready r9 channel: its id, or nil when none is ready.
        var send: @MainActor (_ host: String, RemoteAgentOperation) -> String?
        /// Hosts with a ready r9 channel that lists `host.keys`.
        var ready: @MainActor () -> [String]
        /// Seals again under the account key of that kid what no host did, before this Mac signs that key's `on`: every
        /// live project's repos document of the list, and each row under an older key it names. No key in `retired` opens
        /// anything. Answers how many rows nobody can seal; at most `deleting` of them are deleted instead.
        var reseal: @MainActor (Scope, MembershipLog, _ kid: String, _ retired: Set<String>, _ deleting: Int) async throws -> Int
        var changed: @MainActor () -> Void = {}
        var wall: () -> UInt64 = AtemCustodyController.wallMs
    }

    /// A refused or held-back step waits this long before `key_get` again.
    static let retryDelay: UInt64 = 60_000
    /// While rows are left that nobody can seal, the whole account is read again only this often.
    static let unreadableDelay: UInt64 = 600_000

    private struct Host {
        var exchange = RemoteKeyCustodian.Exchange()
        var get: String?
        var put: (id: String, put: RemoteKeyCustodian.Put)?
        /// A state of this Mac's is on its way to the Station first.
        var storing = false
        var retryAt: UInt64?
    }

    @MainActor
    private final class Session {
        let scope: Scope
        let hints: RemoteKeyHints
        var hosts: [String: Host] = [:]
        /// Open needs by host, until they expire or resolve.
        var needs: [String: UInt64] = [:]
        var announcing = false
        /// The Station's copies were read once this session.
        var synced = false
        /// Kids that nothing was left under an older key than.
        var resealed: Set<String> = []
        var resealing: Task<Void, Never>?
        var resealAt: UInt64 = 0

        init(scope: Scope, hints: RemoteKeyHints) { self.scope = scope; self.hints = hints }
    }

    private let env: Environment
    private var session: Session?

    init(environment: Environment) { env = environment }

    // MARK: Hints and channels

    /// A `key_needed` hint from the Station's list. True for a new open need this Mac took.
    @discardableResult
    func receiveHint(_ json: String) -> Bool {
        guard let session = current(), let log = try? env.log() else { return false }
        let event: RemoteKeyHints.Event?
        do { event = try session.hints.receive(json, log: log, now: env.wall()) }
        catch { Log.warn("[Keys] A key hint didn't verify or open; ignored"); return false }
        switch event {
        case let .open(need, kid, kind, expires)?:
            session.needs[need.hostId] = expires
            Log.info("[Keys] \(need.hostId) needs \(kind) for key \(kid)")
            start(need.hostId, session: session)
            return true
        case .resolved(let need, _)?:
            session.needs[need.hostId] = nil
            return false
        case nil:
            return false
        }
    }

    /// The custody poll: its key hints, then any host whose wait is over and the Mac's own pending announcement.
    func poll(hints: [String]) {
        guard let session = current() else { return }
        for json in hints { receiveHint(json) }
        let now = env.wall()
        session.needs = session.needs.filter { $0.value > now }
        for (host, entry) in session.hosts where entry.retryAt.map({ $0 <= now }) == true {
            session.hosts[host]?.retryAt = nil
            start(host, session: session)
        }
        if !session.synced {
            session.synced = true
            Task { [weak self] in
                await self?.learn(session, own: true)
                self?.announce(session)
            }
        } else {
            announce(session)
        }
    }

    /// The custodian started or the list changed: this Mac's state goes to the Station again unless the Station
    /// still keeps it, and the other managers' states are read again.
    func resync() {
        guard let session = current() else { return }
        session.synced = true
        Task { [weak self] in
            await self?.learn(session, own: true)
            self?.announce(session)
        }
    }

    /// An r9 channel to `host` that lists `host.keys` became ready: a new exchange starts with `key_get`.
    func channelReady(host: String) {
        guard let session = current() else { return }
        session.hosts[host] = Host()
        start(host, session: session)
    }

    /// `key_info` or `key_put_result` from `host`'s channel.
    func channelReply(host: String, _ reply: RemoteKeyCustodian.Reply) {
        guard let session = current() else { return }
        switch reply {
        case .info(let info): received(info, host: host, session: session)
        case .result(let result): received(result, host: host, session: session)
        }
    }

    /// The host refused a `key_get` or `key_put` this Mac sent as `re`.
    func channelRefused(host: String, re: String, code: String) {
        guard let session = current(), var entry = session.hosts[host], entry.get == re || entry.put?.id == re else { return }
        entry.get = nil
        entry.put = nil
        Log.warn("[Keys] \(host) refused a key operation (\(code))")
        if RemoteKeyCustodian.Refusal(code: code) == .busy { entry.retryAt = env.wall() + Self.retryDelay }
        session.hosts[host] = entry
    }

    /// A `k_backup` this Mac committed names `kid` first. Only now may it sign `enabling` for it (or `on`, when the
    /// list names one kid); the state goes to the Station, then every ready host gets `key_get`. True once that is
    /// durably recorded: the coordinator keeps offering the kid until then.
    @discardableResult
    func committed(kid: String) -> Bool {
        guard let session = current() else { return false }
        do {
            var book = try self.book(session)
            book.committed = kid
            book.failure = nil
            book.waitingForKeys = false
            try env.writeBook(session.scope, book)
        } catch {
            Log.error("[Keys] The key record is unavailable: \(error.localizedDescription)")
            return false
        }
        env.changed()
        announce(session)
        return true
    }

    /// A rotation stopped; Settings shows why until the next commit. Missing keys aren't a failure: the rotation
    /// waits for them.
    func rotationStopped(_ error: Error) {
        guard let session = current(), var book = try? self.book(session) else { return }
        book.waitingForKeys = error as? AstationKeyRotationError == .keysMissing
        book.failure = book.waitingForKeys ? nil : error.localizedDescription
        try? env.writeBook(session.scope, book)
        env.changed()
    }

    /// The kids with a verified `on`, after reading the other current managers' states from the Station: what a
    /// rotation keeps after the new key.
    func onKids() async -> Set<String> {
        guard let session = current() else { return [] }
        await learn(session, own: false)
        guard self.session === session, let book = try? self.book(session) else { return [] }
        return book.on
    }

    /// What a pairing at `log` (after the new host's `add_host`) hands the host.
    func pairingKeys(account: String, log: MembershipLog) throws -> AtemPairingKeys? {
        guard let session = current(), session.scope.account == account, log.genesisHash() == session.scope.genesis,
              let current = keyCurrentKid(log: log) else { return nil }
        let book = try self.book(session)
        let on = book.own(.on, kid: current, device: session.scope.device).flatMap { book.stored.contains($0.stateHash) ? $0.wire : nil }
        return AtemPairingKeys(log: log, signer: session.scope.device, keys: try env.keys(session.scope),
            retired: book.retired, on: on)
    }

    func status(log: MembershipLog, hosts: [String], due: Bool) -> AtemKeyStatus {
        guard let session = current() else { return .unavailable }
        return AtemKeyStatus.read(log: log, book: try? book(session), hosts: hosts, due: due)
    }

    // MARK: The exchange

    private func start(_ host: String, session: Session) {
        var entry = session.hosts[host] ?? Host()
        guard entry.get == nil, entry.put == nil, !entry.storing else { return }
        guard let id = env.send(host, .keyGet) else { return }
        entry.get = id
        session.hosts[host] = entry
    }

    private func custodian(_ session: Session, book: AtemKeyBook) throws -> RemoteKeyCustodian {
        RemoteKeyCustodian(device: session.scope.device, keys: try env.keys(session.scope), states: book.known,
            retired: book.retired, committed: book.committed)
    }

    private func received(_ info: KeyInfoMessage, host: String, session: Session) {
        guard session.hosts[host]?.get == info.re else { return }
        session.hosts[host]?.get = nil
        do {
            let log = try env.log()
            var book = try self.book(session)
            let custodian = try custodian(session, book: book)
            let head = custodian.head(log, host: host)
            // The host's claim counts for its status only; `answer` reads what it retires for this answer alone.
            // Its latest `key_info` decides: `on` for the current kid at its trust generation, or it isn't counted.
            let before = book
            if let state = info.state, state.mode == .on, state.kid == head.currentKid, head.hosts.contains(host),
               let generation = log.host(hostId: host)?.hostTrustGen {
                book.hostOn(host, kid: state.kid, generation: generation)
            } else {
                book.hostsOn[host] = nil
            }
            if book != before {
                try env.writeBook(session.scope, book)
                env.changed()
            }
            try answer(info, host: host, session: session)
        } catch {
            Log.warn("[Keys] Answering \(host) failed: \(error.localizedDescription)")
            session.hosts[host]?.retryAt = env.wall() + Self.retryDelay
        }
    }

    /// Puts to `host` what its `key_info` calls for. Before this Mac's `on` for a new key, what no host sealed under it is
    /// sealed again. While something is left (`on` false) the grants go alone.
    private func answer(_ info: KeyInfoMessage, host: String, session: Session, on: Bool = true) throws {
        let log = try env.log()
        var book = try self.book(session)
        let custodian = try custodian(session, book: book)
        var answer = custodian.answer(info, host: host, head: custodian.head(log, host: host))
        if case .put(let state?, let grants) = answer, case .state(.on, let kid) = state.item,
           needsReseal(kid, book: book, session: session) {
            if on {
                session.hosts[host]?.storing = true
                Task { [weak self] in await self?.resealThenAnswer(info, kid: kid, host: host, session: session) }
                return
            }
            answer = grants.isEmpty ? .nothing(.waiting) : .put(state: nil, grants: grants)
        }
        guard var entry = session.hosts[host] else { return }
        answer = entry.exchange.next(answer)
        session.hosts[host] = entry
        guard case .put = answer else {
            if case .nothing(let reason) = answer, reason != .satisfied, reason != .waiting {
                Log.info("[Keys] Nothing to put to \(host) yet (\(reason))")
            }
            return
        }
        guard let put = try custodian.put(answer, info: info, log: log, signer: env.signer(session.scope)) else { return }
        if put.signed, let known = put.known {
            book.keep(known, listed: keyListedKids(log: log))
            try env.writeBook(session.scope, book)
        }
        if let known = put.known, known.signer == session.scope.device, !book.stored.contains(known.stateHash) {
            session.hosts[host]?.storing = true
            Task { [weak self] in await self?.storeThenPut(put, known: known, host: host, session: session) }
        } else {
            send(put, host: host, session: session)
        }
    }

    private func resealThenAnswer(_ info: KeyInfoMessage, kid: String, host: String, session: Session) async {
        let resealed = await reseal(kid, session: session)
        session.hosts[host]?.storing = false
        guard self.session === session else { return }
        if !resealed { session.hosts[host]?.retryAt = session.resealAt }
        do { try answer(info, host: host, session: session, on: resealed) } catch {
            Log.warn("[Keys] Answering \(host) failed: \(error.localizedDescription)")
            session.hosts[host]?.retryAt = env.wall() + Self.retryDelay
        }
    }

    /// The Station keeps this Mac's state before any host gets it (only after its 200). A state it doesn't keep
    /// goes to no host: the grants go alone, and the host is asked again later.
    private func storeThenPut(_ put: RemoteKeyCustodian.Put, known: RemoteKeyCustodian.KnownState, host: String,
                              session: Session) async {
        let outcome = await store(known, session: session)
        session.hosts[host]?.storing = false
        guard self.session === session else { return }
        if outcome == .stored {
            send(put, host: host, session: session)
            return
        }
        session.hosts[host]?.retryAt = env.wall() + Self.retryDelay
        if let grants = put.grantsOnly { send(grants, host: host, session: session) }
    }

    private func send(_ put: RemoteKeyCustodian.Put, host: String, session: Session) {
        guard let id = env.send(host, .keyPut(state: put.state, grants: put.grants)) else { return }
        session.hosts[host]?.put = (id, put)
    }

    private func received(_ result: KeyPutResultInfo, host: String, session: Session) {
        guard var entry = session.hosts[host], let sent = entry.put, sent.id == result.re else { return }
        entry.put = nil
        do {
            let log = try env.log()
            var book = try self.book(session)
            let custodian = try custodian(session, book: book)
            guard let outcome = custodian.outcome(result, put: sent.put, id: sent.id, head: custodian.head(log, host: host)) else {
                session.hosts[host] = entry
                return
            }
            for item in outcome.results where [.applied, .duplicate].contains(item.outcome) {
                // The put's state is one this Mac signed or checked.
                if case .state(.on, let kid) = item.item, kid == keyCurrentKid(log: log) {
                    if let generation = log.host(hostId: host)?.hostTrustGen {
                        book.hostOn(host, kid: kid, generation: generation)
                    }
                    book.verifiedOn(kid, listed: keyListedKids(log: log))
                }
            }
            for item in outcome.refused { Log.warn("[Keys] \(host) refused \(item.item) (\(item.code ?? "refused"))") }
            entry.exchange.record(outcome)
            try env.writeBook(session.scope, book)
            session.hosts[host] = entry
            env.changed()
        } catch {
            Log.warn("[Keys] \(host)'s key result couldn't be kept: \(error.localizedDescription)")
            session.hosts[host] = entry
        }
        start(host, session: session)
    }

    // MARK: Announcing

    /// This Mac's state for the current kid goes to the Station until it keeps it, then every ready host gets
    /// `key_get`: after a commit its `enabling` for the new kid (`on` when the list names one kid), signed only then;
    /// later its `on`, once a host's report verified. Retried at each poll.
    private func announce(_ session: Session) {
        guard !session.announcing, let log = try? env.log(), let current = keyCurrentKid(log: log),
              var book = try? self.book(session) else { return }
        let device = session.scope.device
        let listed = keyListedKids(log: log)
        var state = book.own(.on, kid: current, device: device)
            ?? (book.on.contains(current) ? nil : book.own(.enabling, kid: current, device: device))
        let signs = state == nil && book.committed == current && !book.on.contains(current)
        let mode: KeyModeKind = state?.mode ?? (listed.count == 1 ? .on : .enabling)
        if mode == .on, signs || state != nil, needsReseal(current, book: book, session: session) {
            session.announcing = true
            Task { [weak self] in
                guard let self else { return }
                let resealed = await self.reseal(current, session: session)
                session.announcing = false
                if resealed, self.session === session { self.announce(session) }
            }
            return
        }
        if signs {
            do {
                guard case .state(let signed) = try env.signer(session.scope).sign(keyStateRequest(log: log,
                    signer: device, mode: mode, kid: current)) else { return }
                let known = try RemoteKeyCustodian.KnownState(signed)
                book.keep(known, listed: listed)
                try env.writeBook(session.scope, book)
                state = known
            } catch {
                Log.warn("[Keys] This Mac's \(mode) for key \(current) wasn't signed: \(error.localizedDescription)")
                return
            }
        }
        guard let state, !book.stored.contains(state.stateHash) else { return }
        session.announcing = true
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.store(state, session: session)
            session.announcing = false
            guard self.session === session else { return }
            guard outcome == .stored || outcome == .superseded else { return }
            for host in self.env.ready() { self.start(host, session: session) }
        }
    }

    /// Stores this Mac's `state` at the Station, recording it; nil when the Station couldn't be reached.
    private func store(_ state: RemoteKeyCustodian.KnownState, session: Session) async -> RemoteKeyStateStore? {
        do {
            let outcome = try await env.station(session.scope).storeKeyState(state.wire, genesis: session.scope.genesis,
                signer: session.scope.device)
            guard self.session === session else { return nil }
            switch outcome {
            case .stored, .superseded:
                var book = try self.book(session)
                book.stored.insert(state.stateHash)
                if outcome == .stored, state.mode == .on {
                    book.verifiedOn(state.kid, listed: keyListedKids(log: try env.log()))
                }
                try env.writeBook(session.scope, book)
                env.changed()
                // An `on` beat this `enabling`: the Station keeps it, so read it.
                if outcome == .superseded { await learn(session, own: false) }
            case .notYet(let code):
                if code == "migration_incomplete" {
                    session.resealed.remove(state.kid)
                    session.resealAt = env.wall() + Self.unreadableDelay
                }
                Log.info("[Keys] The Station can't take this Mac's \(state.mode) for \(state.kid) yet (\(code))")
            case .listChanged:
                Log.info("[Keys] The Station's list moved; this Mac's \(state.mode) for \(state.kid) waits")
            }
            return outcome
        } catch {
            Log.warn("[Keys] The Station didn't keep this Mac's \(state.mode) for \(state.kid): \(error.localizedDescription)")
            return nil
        }
    }

    /// Each other current manager's states at the Station, checked at this Mac's head as a host would. A checked
    /// `on` retires the kids listed after it; a state that doesn't check is ignored. With `own`, a state of this
    /// Mac's the Station no longer keeps is sent again by `announce`. False when one couldn't be read.
    @discardableResult
    private func learn(_ session: Session, own: Bool) async -> Bool {
        guard let log = try? env.log(), log.genesisHash() == session.scope.genesis else { return false }
        let listed = keyListedKids(log: log)
        guard !listed.isEmpty, let station = try? env.station(session.scope) else { return false }
        let device = session.scope.device
        let managers = log.members().map(\.deviceId).filter {
            $0 != device && custodyStanding(log: log, deviceId: $0) == .custodian
        }
        var found: [RemoteKeyCustodian.KnownState] = [], all = true
        for manager in managers {
            guard let kept = try? await station.keyStates(genesis: session.scope.genesis, signer: manager) else {
                all = false
                continue
            }
            found += kept.compactMap { wire in
                guard let known = try? RemoteKeyCustodian.KnownState.verified(statement: wire.statement,
                          signature: wire.signature, log: log),
                      known.signer == manager, listed.contains(known.kid) else { return nil }
                return known
            }
        }
        var mine: [KeySignedState]?
        if own { mine = try? await station.keyStates(genesis: session.scope.genesis, signer: device) }
        guard self.session === session, var book = try? self.book(session) else { return false }
        let before = book
        for known in found {
            book.keep(known, listed: listed)
            if known.mode == .on { book.verifiedOn(known.kid, listed: listed) }
        }
        if let mine {
            let kept = Set(mine.compactMap { try? RemoteKeyCustodian.KnownState($0).stateHash })
            book.stored = book.stored.filter { hash in
                kept.contains(hash) || !book.known.contains { $0.stateHash == hash && $0.signer == device }
            }
        }
        guard book != before else { return all }
        do { try env.writeBook(session.scope, book) } catch { return false }
        env.changed()
        return all
    }

    // MARK: Sealing again

    /// `kid` has no verified `on` yet and what no host sealed under it wasn't sealed again this session.
    private func needsReseal(_ kid: String, book: AtemKeyBook, session: Session) -> Bool {
        !book.on.contains(kid) && !session.resealed.contains(kid)
    }

    /// Whether nothing is left under an older key than `kid`. After a pass that failed or that left rows it says no
    /// until `resealAt`.
    private func reseal(_ kid: String, session: Session) async -> Bool {
        while let running = session.resealing { await running.value }
        if !session.resealed.contains(kid), session.resealAt <= env.wall() { _ = try? await reseal(kid, deleting: 0, session: session) }
        return session.resealed.contains(kid)
    }

    private func reseal(_ kid: String, deleting count: Int, session: Session) async throws -> Int {
        while let running = session.resealing { await running.value }
        session.resealAt = env.wall() + Self.retryDelay
        let pass = Task {
            // Before it ends: waiting for an ended one returns at once, so the loops above would never let go.
            defer { session.resealing = nil }
            let left = try await self.resealPass(kid, deleting: count, session: session)
            if left == 0 { session.resealed.insert(kid) } else { session.resealAt = env.wall() + Self.unreadableDelay }
            return left
        }
        session.resealing = Task { _ = try? await pass.value }
        do { return try await pass.value } catch {
            Log.warn("[Keys] What is under an older key than \(kid) wasn't sealed again, so its on waits: \(error.localizedDescription)")
            throw error
        }
    }

    private func resealPass(_ kid: String, deleting count: Int, session: Session) async throws -> Int {
        // Another manager's `on` may have retired a key since.
        guard await learn(session, own: false), self.session === session else { throw RemoteRowsError.unavailable(.memory) }
        let known = try self.book(session)
        // With an `on` for it, nothing is under an older key.
        let left = known.on.contains(kid) ? 0
            : try await env.reseal(session.scope, env.log(), kid, known.retired, count)
        guard self.session === session else { throw AccountLoginError.changed }
        var book = try self.book(session)
        if book.unreadableKid != kid || book.unreadable != left {
            book.unreadableKid = kid
            book.unreadable = left
            Log.info("[Keys] \(left) rows can't be sealed under key \(kid)")
            try env.writeBook(session.scope, book)
            env.changed()
        }
        return left
    }

    /// The owner confirmed deleting the `count` rows nobody can seal under `kid`, the current key; then `on` goes on.
    /// Throws when more are found, with nothing deleted.
    func deleteUnreadable(kid: String, count: Int) async throws {
        guard let session = current(), try keyCurrentKid(log: env.log()) == kid,
              try await reseal(kid, deleting: count, session: session) == 0 else { throw RemoteRowsError.rowsLeft }
        guard self.session === session else { return }
        announce(session)
        for host in env.ready() { start(host, session: session) }
    }

    // MARK: Session

    private func book(_ session: Session) throws -> AtemKeyBook {
        if let book = try env.readBook(session.scope), book.genesis == session.scope.genesis { return book }
        return AtemKeyBook(genesis: session.scope.genesis)
    }

    private func current() -> Session? {
        guard let scope = env.scope() else { session = nil; return nil }
        if let session, session.scope == scope { return session }
        do {
            let made = Session(scope: scope, hints: RemoteKeyHints(device: scope.device,
                encKeyID: AstationCustodyKeyProvider.encKeyID, provider: try env.hintKeys(scope)))
            session = made
            return made
        } catch {
            Log.error("[Keys] This Mac's keys are unavailable: \(error.localizedDescription)")
            return nil
        }
    }
}

import AtemClient
import Foundation

/// A phone as a key custodian of K rotation v2 (e2e-encryption.md "K rotation v2 (#234)"), the Mac's
/// `AtemKeyController` on native-remote. A host that lacks a grant, a state or `on` hints `key_needed`; the phone
/// answers while Astation is in front, with no notification, over the host's r9 channel: `key_get`, then `key_put`,
/// then `key_get` again. Signing is routine (no Face ID). A state of this phone's goes to the Station before any host
/// gets it; an `on` the Station refuses for now goes to no host.
@MainActor
public final class RemoteKeyController {
    public typealias Scope = RemotePhoneCustody.Scope

    public struct Environment {
        public var scope: @MainActor () -> Scope?
        public var log: @MainActor () throws -> MembershipLog
        /// `K` by kid: every key this phone holds for the account.
        public var keys: @MainActor (Scope) throws -> [String: Data]
        public var readBook: @MainActor (Scope) throws -> RemoteKeyBook?
        public var writeBook: @MainActor (Scope, RemoteKeyBook) throws -> Void
        public var signer: @MainActor (Scope) throws -> RemoteKeySigner
        public var station: @MainActor (Scope) throws -> RemoteKeyStation
        /// Opens the sealed part of a hint (this phone's `enc` key), under `encKeyID`.
        public var hintKeys: @MainActor (Scope) throws -> AppKeyProvider
        public var encKeyID: String
        /// A `host.keys` operation on `host`'s ready r9 channel: its id, or nil when none is ready.
        public var send: @MainActor (_ host: String, RemoteAgentOperation) -> String?
        /// Hosts with a ready r9 channel that lists `host.keys`.
        public var ready: @MainActor () -> [String]
        /// A hinted host with no ready channel: open one if that needs no owner prompt.
        public var reach: @MainActor (_ host: String) -> Void
        public var changed: @MainActor () -> Void
        /// Seals again under the account key of that kid what no host did, before this phone signs that key's `on`: every
        /// live project's repos document of the list, and each row under an older key it names. No key in `retired` opens
        /// anything. Answers how many rows nobody can seal; at most `deleting` of them are deleted instead.
        /// None: `on` is signed without it.
        public var reseal: (@MainActor (Scope, MembershipLog, _ kid: String, _ retired: Set<String>, _ deleting: Int) async throws -> Int)?
        public var wall: () -> UInt64

        public init(scope: @escaping @MainActor () -> Scope?, log: @escaping @MainActor () throws -> MembershipLog,
            keys: @escaping @MainActor (Scope) throws -> [String: Data],
            readBook: @escaping @MainActor (Scope) throws -> RemoteKeyBook?,
            writeBook: @escaping @MainActor (Scope, RemoteKeyBook) throws -> Void,
            signer: @escaping @MainActor (Scope) throws -> RemoteKeySigner,
            station: @escaping @MainActor (Scope) throws -> RemoteKeyStation,
            hintKeys: @escaping @MainActor (Scope) throws -> AppKeyProvider, encKeyID: String,
            send: @escaping @MainActor (String, RemoteAgentOperation) -> String?,
            ready: @escaping @MainActor () -> [String], reach: @escaping @MainActor (String) -> Void = { _ in },
            changed: @escaping @MainActor () -> Void = {},
            reseal: (@MainActor (Scope, MembershipLog, _ kid: String, _ retired: Set<String>, _ deleting: Int) async throws -> Int)? = nil,
            wall: @escaping () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }) {
            self.scope = scope; self.log = log; self.keys = keys; self.readBook = readBook; self.writeBook = writeBook
            self.signer = signer; self.station = station; self.hintKeys = hintKeys; self.encKeyID = encKeyID
            self.send = send; self.ready = ready; self.reach = reach; self.changed = changed
            self.reseal = reseal; self.wall = wall
        }
    }

    /// A refused or held-back step waits this long before `key_get` again.
    public static let retryDelay: UInt64 = 60_000
    /// While rows are left that nobody can seal, the whole account is read again only this often.
    static let unreadableDelay: UInt64 = 600_000

    private struct Host {
        var exchange = RemoteKeyCustodian.Exchange()
        var get: String?
        var put: (id: String, put: RemoteKeyCustodian.Put)?
        /// A state of this phone's is on its way to the Station first.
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

    public init(environment: Environment) { env = environment }

    // MARK: Hints and channels

    /// A `key_needed` hint from the Station's list. True for a new open need this phone took.
    @discardableResult
    public func receiveHint(_ json: String) -> Bool {
        guard let session = current(), let log = try? env.log() else { return false }
        let event: RemoteKeyHints.Event?
        do { event = try session.hints.receive(json, log: log, now: env.wall()) } catch { return false }
        switch event {
        case let .open(need, _, _, expires)?:
            session.needs[need.hostId] = expires
            start(need.hostId, session: session)
            return true
        case .resolved(let need, _)?:
            session.needs[need.hostId] = nil
            return false
        case nil:
            return false
        }
    }

    /// The custody poll: its key hints, then any host whose wait is over and the phone's own pending announcement.
    public func poll(hints: [String]) {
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

    /// The list changed or this phone just became a manager: its state goes to the Station again unless the Station
    /// still keeps it, and the other managers' states are read again.
    public func resync() {
        guard let session = current() else { return }
        session.synced = true
        Task { [weak self] in
            await self?.learn(session, own: true)
            self?.announce(session)
        }
    }

    /// Hosts with an open need this phone took: the ones a channel is opened for.
    public var needed: Set<String> {
        guard let session, session.scope == env.scope() else { return [] }
        let now = env.wall()
        return Set(session.needs.filter { $0.value > now }.keys)
    }

    /// Whether an exchange with `host` waits for its reply or the Station: its channel stays open meanwhile.
    public func busy(_ host: String) -> Bool {
        guard let entry = session?.hosts[host] else { return false }
        return entry.get != nil || entry.put != nil || entry.storing
    }

    /// An r9 channel to `host` that lists `host.keys` became ready: a new exchange starts with `key_get`.
    public func channelReady(host: String) {
        guard let session = current() else { return }
        session.hosts[host] = Host()
        start(host, session: session)
    }

    /// The channel to `host` closed: whatever it waited for is asked again on the next one.
    public func channelClosed(host: String) {
        guard let session, var entry = session.hosts[host] else { return }
        entry.get = nil
        entry.put = nil
        session.hosts[host] = entry
    }

    /// `key_info` or `key_put_result` from `host`'s channel.
    public func channelReply(host: String, _ reply: RemoteKeyCustodian.Reply) {
        guard let session = current() else { return }
        switch reply {
        case .info(let info): received(info, host: host, session: session)
        case .result(let result): received(result, host: host, session: session)
        }
    }

    /// The host refused a `key_get` or `key_put` this phone sent as `re`. True when it was one of this phone's.
    @discardableResult
    public func channelRefused(host: String, re: String, code: String) -> Bool {
        guard let session = current(), var entry = session.hosts[host], entry.get == re || entry.put?.id == re else { return false }
        entry.get = nil
        entry.put = nil
        if RemoteKeyCustodian.Refusal(code: code) == .busy { entry.retryAt = env.wall() + Self.retryDelay }
        session.hosts[host] = entry
        return true
    }

    /// A `k_backup` this phone committed names `kid` first. Only now may it sign `enabling` for it (or `on`, when the
    /// list names one kid); the state goes to the Station, then every ready host gets `key_get`.
    public func committed(kid: String) {
        guard let session = current() else { return }
        do {
            var book = try self.book(session)
            book.committed = kid
            book.failure = nil
            book.waitingForKeys = false
            try env.writeBook(session.scope, book)
        } catch { return }
        env.changed()
        announce(session)
    }

    /// A rotation stopped; the Account screen shows why while it stays due. Missing keys aren't a failure: the
    /// rotation waits for them.
    public func rotationStopped(_ error: Error) {
        guard let session = current(), var book = try? self.book(session) else { return }
        book.waitingForKeys = error as? RemoteKeyRotationError == .keysMissing
        book.failure = book.waitingForKeys ? nil : error.localizedDescription
        try? env.writeBook(session.scope, book)
        env.changed()
    }

    /// The kids with a verified `on`, after reading the other current managers' states from the Station: what a
    /// rotation keeps after the new key.
    public func onKids() async -> Set<String> {
        guard let session = current() else { return [] }
        await learn(session, own: false)
        guard self.session === session, let book = try? self.book(session) else { return [] }
        return book.on
    }

    /// What a pairing at `log` (after the new host's `add_host`) hands `host`.
    public func pairingItems(log: MembershipLog, host: KeyHost) throws -> (state: KeySignedState?, grants: [KeyGrantWire]) {
        guard let session = current(), session.scope.account == log.accountId(), log.genesisHash() == session.scope.genesis
        else { return (nil, []) }
        let book = try self.book(session)
        let on = keyCurrentKid(log: log).flatMap { current in
            book.own(.on, kid: current, device: session.scope.device).flatMap { book.stored.contains($0.stateHash) ? $0.wire : nil }
        }
        return try RemotePairingKeyItems.build(log: log, host: host, keys: env.keys(session.scope), retired: book.retired,
            on: on, signer: env.signer(session.scope))
    }

    public func status(log: MembershipLog, hosts: [String], due: Bool) -> RemoteKeyStatus {
        guard let session = current() else { return .unavailable }
        return RemoteKeyStatus.read(log: log, book: try? book(session), hosts: hosts, due: due)
    }

    /// The account, list or device changed, or the phone signed out.
    public func reset() { session = nil }

    // MARK: The exchange

    private func start(_ host: String, session: Session) {
        var entry = session.hosts[host] ?? Host()
        guard entry.get == nil, entry.put == nil, !entry.storing else { return }
        guard let id = env.send(host, .keyGet) else {
            if session.needs[host].map({ $0 > env.wall() }) == true { env.reach(host) }
            return
        }
        entry.get = id
        session.hosts[host] = entry
    }

    private func custodian(_ session: Session, book: RemoteKeyBook) throws -> RemoteKeyCustodian {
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
            let before = book
            if let state = info.state, state.mode == .on, state.kid == head.currentKid, head.hosts.contains(host),
               let generation = log.host(hostId: host)?.hostTrustGen {
                book.hostOn(host, kid: state.kid, generation: generation)
            } else {
                book.hostNotOn(host)
            }
            if book != before {
                try env.writeBook(session.scope, book)
                env.changed()
            }
            try answer(info, host: host, session: session)
        } catch {
            session.hosts[host]?.retryAt = env.wall() + Self.retryDelay
        }
    }

    /// Puts to `host` what its `key_info` calls for. Before this phone's `on` for a new key, what no host sealed under it
    /// is sealed again. While something is left (`on` false) the grants go alone.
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
        guard case .put = answer else { return }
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
            session.hosts[host]?.retryAt = env.wall() + Self.retryDelay
        }
    }

    /// The Station keeps this phone's state before any host gets it (only after its 200). A state it doesn't keep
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
                // The put's state is one this phone signed or checked.
                if case .state(.on, let kid) = item.item, kid == keyCurrentKid(log: log),
                   let generation = log.host(hostId: host)?.hostTrustGen {
                    book.hostOn(host, kid: kid, generation: generation)
                    book.verifiedOn(kid, listed: keyListedKids(log: log))
                }
            }
            entry.exchange.record(outcome)
            try env.writeBook(session.scope, book)
            session.hosts[host] = entry
            env.changed()
        } catch {
            session.hosts[host] = entry
        }
        start(host, session: session)
    }

    // MARK: Announcing

    /// This phone's state for the current kid goes to the Station until it keeps it, then every ready host gets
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

    /// Stores this phone's `state` at the Station, recording it; nil when the Station couldn't be reached.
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
            case .notYet("migration_incomplete"):
                session.resealed.remove(state.kid)
                session.resealAt = env.wall() + Self.unreadableDelay
            case .notYet, .listChanged:
                break
            }
            return outcome
        } catch {
            return nil
        }
    }

    /// Each other current manager's states at the Station, checked at this phone's head as a host would. A checked
    /// `on` retires the kids listed after it; a state that doesn't check is ignored. With `own`, a state of this
    /// phone's the Station no longer keeps is sent again by `announce`. False when one couldn't be read.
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
    private func needsReseal(_ kid: String, book: RemoteKeyBook, session: Session) -> Bool {
        env.reseal != nil && !book.on.contains(kid) && !session.resealed.contains(kid)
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
        return try await pass.value
    }

    private func resealPass(_ kid: String, deleting count: Int, session: Session) async throws -> Int {
        // Another manager's `on` may have retired a key since.
        guard await learn(session, own: false), self.session === session else { throw RemoteRowsError.unavailable(.memory) }
        let known = try self.book(session)
        // With an `on` for it, nothing is under an older key.
        let left = known.on.contains(kid) ? 0
            : try await (env.reseal ?? { _, _, _, _, _ in 0 })(session.scope, env.log(), kid, known.retired, count)
        guard self.session === session else { throw AccountLoginError.changed }
        var book = try self.book(session)
        if book.unreadableKid != kid || book.unreadable != left {
            book.unreadableKid = kid
            book.unreadable = left
            try env.writeBook(session.scope, book)
            env.changed()
        }
        return left
    }

    /// The owner confirmed deleting the `count` rows nobody can seal under `kid`, the current key; then `on` goes on.
    /// Throws when more are found, with nothing deleted.
    public func deleteUnreadable(kid: String, count: Int) async throws {
        guard let session = current(), try keyCurrentKid(log: env.log()) == kid,
              try await reseal(kid, deleting: count, session: session) == 0 else { throw RemoteRowsError.rowsLeft }
        guard self.session === session else { return }
        announce(session)
        for host in env.ready() { start(host, session: session) }
    }

    // MARK: Session

    private func book(_ session: Session) throws -> RemoteKeyBook {
        if let book = try env.readBook(session.scope), book.genesis == session.scope.genesis { return book }
        return RemoteKeyBook(genesis: session.scope.genesis)
    }

    private func current() -> Session? {
        guard let scope = env.scope() else { session = nil; return nil }
        if let session, session.scope == scope { return session }
        do {
            let made = Session(scope: scope, hints: RemoteKeyHints(device: scope.device, encKeyID: env.encKeyID,
                provider: try env.hintKeys(scope)))
            session = made
            return made
        } catch {
            return nil
        }
    }
}

import AstationRemote
import AtemClient
import Foundation

/// This Mac's custody keys: `enc` opens the copies sealed to it, and the auth key signs reads (routine)
/// and grants (only with the owner's approval from the unlock prompt).
protocol AstationCustodyKeys: AppKeyProvider {
    var keyID: String { get }
    var approval: RemoteUnlockGrantApproval { get }
    func signRead(_ input: Data) throws -> Data
    func signLock(_ request: SignRequest, confirmed: Bool) throws -> Data
}

final class AstationCustodyKeyProvider: AstationCustodyKeys, @unchecked Sendable {
    static let encKeyID = "enc"
    let keyID: String
    let approval = RemoteUnlockGrantApproval()
    private let identity: AtemE2EIdentity
    private let signing: Data
    private let encryption: Data

    init(identity: AtemE2EIdentity, keyID: String) throws {
        let keys = try identity.remotePublicKeys(create: false)
        self.identity = identity
        self.keyID = keyID
        signing = keys.signing
        encryption = keys.encryption
    }

    func publicKey(keyId: String) throws -> PublicKeyData {
        switch keyId {
        case keyID: return PublicKeyData(alg: .p256, raw: signing)
        case Self.encKeyID: return PublicKeyData(alg: .x25519, raw: encryption)
        default: throw ProviderError.UnknownKey
        }
    }

    func sign(request: SignRequest) throws -> Data {
        guard request.keyId == keyID else { throw ProviderError.UnknownKey }
        do {
            return try identity.signUnlockGrant(request, approval: approval, expectedPublicKey: signing)
        } catch { throw ProviderError.Failed(reason: error.localizedDescription) }
    }

    func signRead(_ input: Data) throws -> Data { try identity.signCustodyRead(input, expectedPublicKey: signing) }

    func signLock(_ request: SignRequest, confirmed: Bool) throws -> Data {
        try identity.signHostLock(request, keyID: keyID, expectedPublicKey: signing, confirmed: confirmed)
    }

    func x25519(keyId: String, peer: Data) throws -> Data { throw ProviderError.UnknownKey }

    func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        guard keyId == Self.encKeyID else { throw ProviderError.UnknownKey }
        do { return try identity.openCustody(enc: enc, ct: ct, info: info, aad: aad, expectedEncryptionKey: encryption) }
        catch ProviderError.OpenFailed { throw ProviderError.OpenFailed }
        catch { throw ProviderError.Failed(reason: error.localizedDescription) }
    }
}

/// The Mac as an unlock custodian (e2e-encryption.md "Unlock custody (#234)"). Requests arrive on the
/// Mac link (`unlockRequest` with `unlock_id`) and, from the Station's hints, through `unlock_get` on a
/// host's r9 channel, or with none on one opened for the unlock alone (`RemoteUnlockChannels`); each `unlock_id` gets
/// one prompt, several at once.
@MainActor
final class AtemCustodyController {
    struct Scope: Equatable {
        let account: String
        let genesis: String
        let device: String
        let station: String
    }

    struct Environment {
        var scope: @MainActor () -> Scope?
        var log: @MainActor () throws -> MembershipLog
        var refreshLog: @MainActor () async throws -> MembershipLog
        var station: @MainActor (Scope) throws -> RemoteHostLockStation
        var keys: @MainActor (Scope) throws -> AstationCustodyKeys
        var store: @MainActor (Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void)
        var sendLink: @MainActor (AstationMessage, AtemVerificationRoute) -> Void
        /// The operation's id, or nil with no channel to `host`.
        var sendChannel: @MainActor (_ host: String, RemoteAgentOperation) -> String?
        /// Whether `sendChannel` reaches `host`.
        var hasChannel: @MainActor (_ host: String) -> Bool
        /// A channel that only answers an unlock, opened with nobody asked.
        var openForUnlock: RemoteUnlockChannels.Open
        var present: @MainActor (RemoteUnlockCustodian.Prompt, @escaping @MainActor (RemoteUnlockCustodian.Decision) -> Void) -> (() -> Void)
        var revoke: @MainActor (_ host: String, _ generation: UInt64) -> Void
        var notify: @MainActor (RemoteUnlockCustodian.Notice) -> Void
        /// The host's own report of its lock, while a channel to it says.
        var cred: @MainActor (_ host: String) -> CredState? = { _ in nil }
        var sendLock: @MainActor (_ host: String, RemoteCredentialSigned) -> Void = { _, _ in }
        /// A host's lock statement or second copy changed.
        var lockChanged: @MainActor (_ host: String) -> Void = { _ in }
        /// Agents' requests, over the channels this Mac has.
        var requests = RemoteAgentRequests.Environment.none
        /// A custodian session began (sign-in, a list or account change, wake).
        var started: @MainActor () -> Void = {}
        /// A verified, opened hint about one of this Mac's own tasks.
        var taskHinted: @MainActor (RemoteTaskHint) -> Void = { _ in }
        /// This custodian's `key_needed` hints from each poll (empty when the read failed), for K rotation v2.
        var keyHints: @MainActor ([String]) -> Void = { _ in }
        var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
        }
        var wall: () -> UInt64 = AtemCustodyController.wallMs
    }

    @MainActor
    private final class Session {
        let scope: Scope
        let keys: AstationCustodyKeys
        let custodian: RemoteCustodian
        let station: RemoteHostLockStation
        let hints: RemoteUnlockHints
        let tasks: RemoteTaskHints
        let messages: RemoteAstationMessages
        let asked: RemoteCredRequestHints
        let requests: RemoteAgentRequests
        var flow: RemoteUnlockCustodian!
        var locks: RemoteHostLocks!
        var routes: [String: AtemVerificationRoute] = [:]
        var waiting = HintedUnlocks()
        /// The channels opened for a waiting unlock with nobody asked. Nothing else uses them.
        var unlocks: RemoteUnlockChannels!
        /// Hints for this Mac whose sealed part didn't open, by `unlock_id`: failures in a row.
        var unopened: [String: Int] = [:]

        init(scope: Scope, keys: AstationCustodyKeys, custodian: RemoteCustodian, station: RemoteHostLockStation,
            requests: RemoteAgentRequests) {
            self.scope = scope; self.keys = keys; self.custodian = custodian; self.station = station
            hints = RemoteUnlockHints(device: scope.device, encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys)
            tasks = RemoteTaskHints(device: scope.device, encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys)
            messages = RemoteAstationMessages(device: scope.device, encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys)
            asked = RemoteCredRequestHints(device: scope.device, encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys)
            self.requests = requests
        }
    }

    static let pollInterval: TimeInterval = 5
    static let maximumPollInterval: TimeInterval = 60
    private let env: Environment
    private var session: Session?
    /// The scope custody last started in: a rebuild there leaves the removal it offered as it is.
    private var offered: Scope?
    private var polling: Task<Void, Never>?
    private var pollFailures = 0

    init(environment: Environment) { env = environment }

    nonisolated static func wallMs() -> UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }

    // MARK: Requests

    func linkRequest(_ request: AtemCustodyUnlockRequest, route: AtemVerificationRoute) {
        guard let session = current() else { return }
        let path = Self.path(route)
        session.routes[path] = route
        session.flow.request(unlockID: request.unlockID, statement: request.request, signature: request.signature,
            ask: request.ask, via: .link(path))
    }

    func linkLost(clientId: String) {
        guard let session else { return }
        for (path, route) in session.routes where route.clientId == clientId {
            session.routes[path] = nil
            session.flow.pathLost(.link(path))
        }
    }

    /// An r9 channel to `host` became ready: fetch its hinted unlocks again. The host answers by `unlock_id`
    /// on any channel, so a reconnect keeps the prompt; a resend after the answer gets the same answer.
    func channelReady(host: String) {
        guard let session = current() else { return }
        session.waiting.prune(now: env.wall())
        for (unlockID, entry) in session.waiting[host] {
            _ = env.sendChannel(host, .unlockGet(unlockID: unlockID, hinted: entry.hinted))
        }
    }

    /// `unlock_pending` and `unlock_result` from `host`'s channel. False for any other event.
    func channelEvent(host: String, op: String, json: String) -> Bool {
        switch op {
        case "unlock_pending":
            guard let session = current(), let pending = try? unlockPendingRead(messageJson: json) else { return true }
            session.flow.pending(pending, host: host)
            return true
        case "unlock_result":
            guard let session, let result = try? unlockResultRead(messageJson: json) else { return true }
            session.flow.result(unlockID: result.unlockId, outcome: result.outcome, host: host)
            return true
        default:
            return false
        }
    }

    /// The host refused the unlock operation `re`.
    func channelRefused(re: String, code: String) -> Bool { session?.flow.refused(re, code: code) == true }

    // MARK: Agents' requests

    /// What agents wait for from the owner, while this Mac's custody runs.
    func requests() -> RemoteAgentRequests? { current()?.requests }

    // MARK: Host locks

    /// The hosts' lock statements, while this Mac's custody runs.
    func locks() -> RemoteHostLocks? { current()?.locks }

    /// The owner's approval of the unlock `present` showed (`RemoteUnlockCustodian.approve`).
    func approve(_ unlockID: String, confirm: @MainActor () async throws -> [UnlockConfirmation]) async throws {
        guard let session = current() else { throw RemoteRecoveryError.confirmationRequired }
        try await session.flow.approve(unlockID, confirm: confirm)
    }

    /// Whether the owner's answer to `unlockID` needs a channel to its host (`RemoteUnlockCustodian.answersOverChannel`).
    func answersOverChannel(_ unlockID: String) -> Bool { session?.flow.answersOverChannel(unlockID) == true }

    /// Unlock Host, and Until Locked on a session's request (`RemoteUnlockCustodian.unlock`), over the channel to `host`.
    func unlock(_ host: String, confirm: @MainActor (RemoteUnlockCustodian.Prompt) async throws -> [UnlockConfirmation]) async throws {
        guard let session = current() else { throw RemoteRecoveryError.confirmationRequired }
        try await session.flow.unlock(host, begin: {
            guard let id = env.sendChannel(host, .unlockBegin) else { throw RemoteChannelError.notReady }
            return id
        }, confirm: confirm)
    }

    /// The host's `cred`, from its welcome or `cred_changed`.
    func credChanged(host: String, _ cred: CredState) { current()?.locks.reported(cred, host: host) }

    /// Station's hosts with a second copy connected, at each presence answer for `genesis`.
    func secondCopies(_ hosts: Set<String>, genesis: String) {
        guard let session = current(), session.scope.genesis == genesis else { return }
        Task { await session.locks.secondCopies(hosts) }
    }

    /// The owner has just approved `host`'s pairing.
    func paired(host: String, account: String, genesis: String) {
        guard let session = current(), session.scope.account == account, session.scope.genesis == genesis else { return }
        Task { await session.locks.paired(host) }
    }

    // MARK: Hints

    /// A signed `unlock_requested` hint, from the Station's list or a push. True only for a new open
    /// unlock this Mac accepted.
    @discardableResult
    func receiveHint(_ json: String) -> Bool {
        guard let session = current(), let log = try? env.log() else { return false }
        let now = env.wall()
        session.waiting.prune(now: now)
        let event: RemoteUnlockHints.Event?
        do { event = try session.hints.receive(json, log: log, now: now) }
        catch let failed as RemoteUnlockHints.OpenFailed {
            // Opened again on the hint's next copy; a lasting failure is shown once.
            let failures = (session.unopened[failed.unlock.unlockId] ?? 0) + 1
            if session.unopened.count >= 128 { session.unopened.removeAll() }
            session.unopened[failed.unlock.unlockId] = failures
            if failures == RemoteUnlockCustodian.failuresBeforeNotice {
                env.notify(.checkFailing(host: failed.unlock.hostId, reason: failed.underlying.localizedDescription))
            }
            return false
        } catch { Log.warn("[Custody] An unlock hint didn't verify; ignored"); return false }
        switch event {
        case .open(let unlock, let hinted, let expires)?:
            session.unopened[unlock.unlockId] = nil
            session.waiting.add(host: unlock.hostId, unlockID: unlock.unlockId, hinted: hinted, expires: expires, now: now)
            if env.sendChannel(unlock.hostId, .unlockGet(unlockID: unlock.unlockId, hinted: hinted)) == nil {
                session.unlocks.update(unlock.hostId)
            }
            return true
        case .resolved(let unlock)?:
            session.unopened[unlock.unlockId] = nil
            session.waiting.remove(host: unlock.hostId, unlockID: unlock.unlockId)
            session.flow.resolved(unlockID: unlock.unlockId)
            session.unlocks.update(unlock.hostId)
            return false
        case nil:
            return false
        }
    }

    /// Hinted unlocks still waiting to be fetched, by host.
    var hintedUnlocks: HintedUnlocks { session?.waiting ?? HintedUnlocks() }

    /// Polls the Station's hint list while running and awake (designs/custody-station.md), backing off
    /// while it fails.
    func startPolling() {
        guard polling == nil else { return }
        pollFailures = 0
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    func stopPolling() {
        polling?.cancel()
        polling = nil
        session?.unlocks.closeAll()
    }

    /// One poll; returns the delay before the next. Failures double it up to a minute and are logged once a streak.
    @discardableResult
    func poll() async -> TimeInterval {
        guard let session = current() else { return Self.pollInterval }
        session.waiting.prune(now: env.wall())
        guard let log = try? env.log() else { return Self.pollInterval }
        await readTaskHints(session, log: log)
        await readMessageHints(session, log: log)
        guard self.session === session, custodyStanding(log: log, deviceId: session.scope.device) == .custodian else {
            return Self.pollInterval
        }
        await readKeyHints(session)
        guard self.session === session else { return Self.pollInterval }
        do {
            let hints = try await session.station.unlockHints(genesis: session.scope.genesis, device: session.scope.device)
            if pollFailures > 0 { Log.info("[Custody] Unlock hints are available again") }
            pollFailures = 0
            guard self.session === session else { return Self.pollInterval }
            for hint in hints { receiveHint(hint) }
            for host in Set(session.waiting.hosts.keys).union(session.unlocks.hosts) { session.unlocks.update(host) }
            await readRequestHints(session, log: log)
            return Self.pollInterval
        } catch {
            pollFailures += 1
            if pollFailures == 1 { Log.warn("[Custody] Unlock hints are unavailable: \(error.localizedDescription)") }
            return min(Self.pollInterval * pow(2, Double(min(pollFailures, 8))), Self.maximumPollInterval)
        }
    }

    /// A sender's task hints ride the same poll; a failure here leaves the unlock poll as it is.
    private func readTaskHints(_ session: Session, log: MembershipLog) async {
        guard let member = log.member(deviceId: session.scope.device), member.status == .active,
              member.roles.contains("control"),
              let hints = try? await session.station.taskHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session else { return }
        for json in hints { receiveTaskHint(json) }
    }

    /// A manager's message hints ride the same poll; a failure here leaves the unlock poll as it is.
    private func readMessageHints(_ session: Session, log: MembershipLog) async {
        guard let member = log.member(deviceId: session.scope.device), member.status == .active,
              member.roles.contains("manage"),
              let hints = try? await session.station.messageHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session else { return }
        for json in hints { receiveMessageHint(json) }
    }

    /// The hints of agents' requests ride the same poll; a failure here leaves the unlock poll as it is.
    private func readRequestHints(_ session: Session, log: MembershipLog) async {
        guard let hints = try? await session.station.credRequestHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session else { return }
        for json in hints {
            if let hint = try? session.asked.receive(json, log: log, now: env.wall()) { session.requests.hinted(hint) }
        }
    }

    /// Key hints ride the same poll and are answered at once, with no notification; a failure here leaves the
    /// unlock poll as it is.
    private func readKeyHints(_ session: Session) async {
        let hints = (try? await session.station.keyHints(genesis: session.scope.genesis, device: session.scope.device)) ?? []
        guard self.session === session else { return }
        env.keyHints(hints)
    }

    /// A task hint from the Station's list or a provider's `r9_hint`; false when it isn't one this Mac takes.
    @discardableResult
    func receiveTaskHint(_ json: String) -> Bool {
        guard let session = current(), let log = try? env.log(),
              let hint = try? session.tasks.receive(json, log: log, now: env.wall()) else { return false }
        env.taskHinted(hint)
        return true
    }

    /// A message hint from the Station's list; false when it isn't one this Mac takes.
    @discardableResult
    func receiveMessageHint(_ json: String) -> Bool {
        guard let session = current(), let log = try? env.log(),
              let hint = try? session.messages.receive(json, log: log, now: env.wall()) else { return false }
        session.requests.hinted(hint)
        return true
    }

    // MARK: Manager handoffs

    /// This Mac's custody copies for the manager handoffs at `log`'s head (the bridge), each current host's
    /// read from the Station now. Nil when it has none to hand: it isn't a custodian there, or its custody isn't
    /// running yet. The handoff then goes without them and is tried again. Throws only for a locked key store.
    /// `quiet` logs a copy that doesn't open instead of alerting: every read finds it again, so nothing is lost. A
    /// release alarm is raised once, by the read that finds it, so it is always shown.
    func handover(log: MembershipLog, quiet: Bool = false) async throws -> RemoteCustodyHandover? {
        guard let session = current(), session.scope.genesis == log.genesisHash() else {
            Log.info("[Custody] Custody isn't running: a manager handoff goes without this Mac's copies for now")
            return nil
        }
        guard custodyStanding(log: log, deviceId: session.scope.device) == .custodian else { return nil }
        let scope = session.scope
        return try await session.custodian.handover(log: log, fetch: { host in
            try await RemoteCustodyRead.copy(station: session.station, genesis: scope.genesis, host: host,
                device: scope.device, sign: session.keys.signRead)
        }, notify: { notice in
            if quiet, case .hostCopyUnreadable(let host, let code) = notice {
                Log.warn("[Custody] \(host)'s copy for this Mac doesn't open (\(code)); it isn't handed on")
            } else { env.notify(notice) }
        })
    }

    /// The account, list or device changed, or the Mac signed out: every prompt closes unanswered.
    func reset() { end(keepOffers: false) }

    /// Ends the session: its prompts close unanswered. A rebuild in the same scope keeps what custody offered.
    private func end(keepOffers: Bool) {
        session?.flow.closeAll()
        session?.unlocks.closeAll()
        session = nil
        if !keepOffers { offered = nil }
    }

    // MARK: Session

    private func current() -> Session? {
        guard let scope = env.scope() else { reset(); return nil }
        if let session, session.scope == scope, !session.custodian.storageUncertain { return session }
        // A custodian whose write failed is read again from its store, so its floor and clock never go back.
        // Its open unlocks close and hosts resend; a pending removal and the notices shown stay.
        end(keepOffers: offered == scope)
        do {
            let keys = try env.keys(scope)
            let store = try env.store(scope)
            let custodian = try RemoteCustodian(account: scope.account, genesis: scope.genesis, device: scope.device,
                encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys, checkpoint: store.read(),
                persist: store.write, wall: env.wall)
            var asking = env.requests
            asking.now = env.wall
            let made = Session(scope: scope, keys: keys, custodian: custodian, station: try env.station(scope),
                requests: RemoteAgentRequests(device: scope.device, environment: asking))
            made.locks = RemoteHostLocks(custodian: custodian, environment: locksEnvironment(made))
            made.flow = RemoteUnlockCustodian(custodian: custodian, environment: flowEnvironment(made))
            made.unlocks = RemoteUnlockChannels(environment: unlocksEnvironment(made))
            session = made
            if offered != scope {
                offered = scope
                env.started()
            }
            for host in (try? env.log()).map(RemoteCredentialHostCheck.hosts) ?? [] { made.requests.channelReady(host) }
            return made
        } catch {
            Log.error("[Custody] The custodian state is unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    private func flowEnvironment(_ session: Session) -> RemoteUnlockCustodian.Environment {
        let env = self.env
        let scope = session.scope
        return RemoteUnlockCustodian.Environment(
            log: { try env.log() },
            refreshLog: { try await env.refreshLog() },
            fetchCopy: { [weak session] host, _ in
                guard let session else { throw RemoteChannelError.staleLink }
                return try await RemoteCustodyRead.copy(station: session.station, genesis: scope.genesis, host: host,
                    device: scope.device, sign: session.keys.signRead)
            },
            keyID: session.keys.keyID,
            sign: { [weak session] request, confirmed, log in
                guard let session else { throw RemoteChannelError.staleLink }
                // The decision that calls this came from the prompt's Touch ID: approve exactly this grant. An
                // automatic unlock's is routine.
                if request.signRequest().freshConfirmation { try session.keys.approval.approve(request.signRequest()) }
                defer { session.keys.approval.withdraw() }
                return try signUnlockGrant(provider: session.keys, request: request, confirmed: confirmed, log: log,
                    clock: session.custodian)
            },
            present: { [weak session] prompt, decide in
                // It needs a person now, so the channel that read it with nobody asked closes.
                Task { @MainActor in session?.unlocks.release(prompt.hostID) }
                return env.present(prompt, decide)
            },
            send: { [weak self, weak session] path, unlockID, body in
                guard let self, let session, self.session === session else { return }
                self.send(path, unlockID: unlockID, body: body, session: session)
            },
            revoke: env.revoke,
            notify: env.notify,
            after: env.after,
            locks: session.locks)
    }

    private func unlocksEnvironment(_ session: Session) -> RemoteUnlockChannels.Environment {
        let env = self.env
        return RemoteUnlockChannels.Environment(
            open: env.openForUnlock,
            waiting: { [weak session] host in
                guard let session else { return [:] }
                session.waiting.prune(now: env.wall())
                return session.waiting[host].filter { session.flow.needsChannel($0.key) }.mapValues(\.hinted)
            },
            hasChannel: env.hasChannel,
            pending: { [weak session] pending, host in session?.flow.pending(pending, host: host) },
            result: { [weak session] result, host in
                guard let session else { return }
                session.flow.result(unlockID: result.unlockId, outcome: result.outcome, host: host)
                if result.outcome != .refused { session.waiting.remove(host: host, unlockID: result.unlockId) }
            },
            lost: { [weak session] host in
                guard !env.hasChannel(host) else { return }
                session?.flow.pathLost(.channel(host))
            },
            wall: env.wall)
    }

    private func locksEnvironment(_ session: Session) -> RemoteHostLocks.Environment {
        let env = self.env
        // Nothing is signed or sent for a session that ended.
        let current: @MainActor () throws -> Void = { [weak self, weak session] in
            guard let self, let session, self.session === session else { throw RemoteChannelError.staleLink }
        }
        return RemoteHostLocks.Environment(
            log: { try current(); return try env.log() },
            refreshLog: { try current(); return try await env.refreshLog() },
            station: session.station, genesis: session.scope.genesis, keyID: session.keys.keyID,
            sign: { [keys = session.keys] request, confirmed in
                try current()
                return try keys.signLock(request, confirmed: confirmed)
            },
            signReport: { [keys = session.keys] input in
                try current()
                return try keys.signRead(input)
            },
            send: env.sendLock, cred: env.cred,
            unlocking: { [weak session] host in session?.flow.isOpen(host: host) ?? false },
            changed: env.lockChanged)
    }

    private func send(_ path: RemoteUnlockCustodian.Path, unlockID: String, body: UnlockAnswerBody, session: Session) {
        switch path {
        case .link(let key):
            guard let route = session.routes[key] else { return }
            switch body {
            case .grant(let grant): env.sendLink(.custodyUnlockGrant(.init(grant, unlockID: unlockID)), route)
            case .denied(let denied): env.sendLink(.custodyUnlockDenied(.init(denied, unlockID: unlockID)), route)
            }
        case .channel(let host):
            if env.sendChannel(host, .unlockAnswer(unlockID: unlockID, body: body)) == nil,
               !session.unlocks.answer(host, unlockID: unlockID, body) {
                Log.warn("[Custody] The answer to \(host)'s unlock couldn't be sent: its channel closed")
            }
        }
    }

    private static func path(_ route: AtemVerificationRoute) -> String {
        route.clientId + "\u{0}" + route.connectionId
    }
}

extension AtemCustodyController {
    /// Hinted unlocks to fetch with `unlock_get`, by host, until their hint expires. A host keeps at most
    /// `RemoteUnlockCustodian.maximumOpenPerPath`, the ones expiring last: its newest request is the one
    /// its owner is waiting on, and the flow opens no more for one path.
    @MainActor
    struct HintedUnlocks {
        struct Entry: Equatable {
            let hinted: UnlockPlain
            let expires: UInt64
        }

        private(set) var hosts: [String: [String: Entry]] = [:]

        subscript(host: String) -> [String: Entry] { hosts[host] ?? [:] }

        mutating func prune(now: UInt64) {
            hosts = hosts.compactMapValues { entries in
                let live = entries.filter { $0.value.expires > now }
                return live.isEmpty ? nil : live
            }
        }

        mutating func add(host: String, unlockID: String, hinted: UnlockPlain, expires: UInt64, now: UInt64) {
            prune(now: now)
            guard expires > now else { return }
            var entries = hosts[host] ?? [:]
            entries[unlockID] = Entry(hinted: hinted, expires: expires)
            while entries.count > RemoteUnlockCustodian.maximumOpenPerPath,
                  let soonest = entries.min(by: { ($0.value.expires, $0.key) < ($1.value.expires, $1.key) })?.key {
                entries[soonest] = nil
            }
            hosts[host] = entries
        }

        mutating func remove(host: String, unlockID: String) {
            hosts[host]?[unlockID] = nil
            if hosts[host]?.isEmpty == true { hosts[host] = nil }
        }
    }
}

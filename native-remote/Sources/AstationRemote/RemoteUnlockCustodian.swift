import AtemClient
import Foundation

/// A custodian's unlocks (e2e-encryption.md "Unlock requests: the carrier"): one prompt per
/// `unlock_id`, however many paths carry it, and any number of hosts at once. Platform code supplies
/// the Station read, the owner's prompt, the signer and the transports.
@MainActor
public final class RemoteUnlockCustodian {
    /// Where an unlock arrived and where its answer goes.
    public enum Path: Hashable, Sendable {
        /// The paired host's Astation link (`unlockRequest`), by route.
        case link(String)
        /// The r9 `host.unlock` ops on a channel to the host.
        case channel(String)
    }

    public enum Decision: Equatable, Sendable {
        /// The owner gave these confirmations, in order (Touch ID, Face ID or the passcode each time).
        case approve([UnlockConfirmation])
        case deny
        /// `owner_denied` with `revoked`, then `remove_host`.
        case denyAndRevoke
    }

    /// Why the host's own request after its start wasn't granted by itself: the condition of an automatic unlock that
    /// failed, by the pages' names.
    public enum Change: String, Sendable {
        /// Its link comes from another network than at its last unlock.
        case network
        /// Another link claims to be this host.
        case copy
        /// Its machine proof is missing or doesn't verify.
        case machine
        /// The key copy is older than 7 days, so a stale-key confirmation is due.
        case oldKey
        /// A condition that couldn't be checked.
        case unchecked
    }

    public struct Prompt: Equatable, Sendable {
        public let unlockID: String
        public let hostID: String
        public let bootID: String
        /// The request's own time, Unix seconds.
        public let requestTime: UInt64
        /// The held copy's `created_at`, ms.
        public let copyCreatedAt: UInt64
        public let lastRelease: UInt64?
        /// The second, distinct confirmation's facts when the copy is older than W.
        public let staleKey: UnlockStaleKey?
        public let confirmations: [UnlockConfirmation]
        /// Who asks. The host doesn't sign it.
        public let ask: UnlockAsk
        /// Only with the host's own request.
        public let change: Change?

        public init(unlockID: String, hostID: String, bootID: String, requestTime: UInt64, copyCreatedAt: UInt64,
                    lastRelease: UInt64?, staleKey: UnlockStaleKey?, confirmations: [UnlockConfirmation], ask: UnlockAsk,
                    change: Change? = nil) {
            self.unlockID = unlockID
            self.hostID = hostID
            self.bootID = bootID
            self.requestTime = requestTime
            self.copyCreatedAt = copyCreatedAt
            self.lastRelease = lastRelease
            self.staleKey = staleKey
            self.confirmations = confirmations
            self.ask = ask
            self.change = change
        }
    }

    /// Unlock Host didn't unlock the host.
    public enum Failure: Error, Equatable, LocalizedError {
        /// The host's code.
        case refused(String)
        /// This custodian's checks refused the host's request.
        case denied(String)
        case ended

        public var errorDescription: String? {
            switch self {
            case .refused(let code): return "Atem refused the unlock (\(code))."
            case .denied(let reason): return reason
            case .ended: return "The unlock ended. Try again."
            }
        }
    }

    public enum Notice: Equatable, Sendable {
        case releaseAlarm(UnlockReleaseAlarm)
        /// A signed copy that doesn't open: a host bug, or someone holding its channel key.
        case hostCopyUnreadable(host: String, code: String)
        /// The host refused the key this custodian sent; the unlock stays open.
        case grantRefused(host: String)
        /// The unlock's checks keep failing (the Station, the list or the key store); they run again until
        /// the request expires.
        case checkFailing(host: String, reason: String)
        case failed(host: String, reason: String)
    }

    public struct Environment {
        public var log: @MainActor () throws -> MembershipLog
        public var refreshLog: @MainActor () async throws -> MembershipLog
        public var fetchCopy: @MainActor (_ host: String, _ log: MembershipLog) async throws -> String?
        /// The custodian's `auth_key` id in the provider.
        public var keyID: String
        /// `sign_unlock_grant` through the platform provider, after the owner's confirmations.
        public var sign: @MainActor (UnlockGrantRequest, [UnlockConfirmation], MembershipLog) throws -> UnlockGrantWire
        public var present: @MainActor (Prompt, @escaping @MainActor (Decision) -> Void) -> (() -> Void)
        public var send: @MainActor (Path, String, UnlockAnswerBody) -> Void
        public var revoke: @MainActor (_ host: String, _ generation: UInt64) -> Void
        public var notify: @MainActor (Notice) -> Void
        public var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
        /// The hosts' lock statements: a person's grant clears a lock by hand first, and one the host took is reported.
        public var locks: RemoteHostLocks?

        public init(log: @escaping @MainActor () throws -> MembershipLog,
            refreshLog: @escaping @MainActor () async throws -> MembershipLog,
            fetchCopy: @escaping @MainActor (String, MembershipLog) async throws -> String?, keyID: String,
            sign: @escaping @MainActor (UnlockGrantRequest, [UnlockConfirmation], MembershipLog) throws -> UnlockGrantWire,
            present: @escaping @MainActor (Prompt, @escaping @MainActor (Decision) -> Void) -> (() -> Void),
            send: @escaping @MainActor (Path, String, UnlockAnswerBody) -> Void,
            revoke: @escaping @MainActor (String, UInt64) -> Void, notify: @escaping @MainActor (Notice) -> Void,
            after: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
            }, locks: RemoteHostLocks? = nil) {
            self.log = log; self.refreshLog = refreshLog; self.fetchCopy = fetchCopy; self.keyID = keyID
            self.sign = sign; self.present = present; self.send = send; self.revoke = revoke
            self.notify = notify; self.after = after; self.locks = locks
        }
    }

    private enum Phase {
        case checking
        /// A check failed: the next request for the unlock, or the backoff, checks again.
        case retrying
        case prompting(cancel: () -> Void)
        /// The owner is confirming it, or the statement that clears a lock is on its way to the Station.
        case approving(cancel: () -> Void)
        case answered(UnlockAnswerBody)
        case closed

        var cancel: (() -> Void)? {
            switch self {
            case .prompting(let cancel), .approving(let cancel): return cancel
            default: return nil
            }
        }
    }

    private final class Unlock {
        let id: String
        let statement: Data
        let signature: Data
        var ask: UnlockAsk
        var paths: Set<Path>
        /// It came as the answer of a request this app sent on its own channel to the host.
        var isOwn: Bool
        /// The owner opened it here, so nothing asks them to review it.
        let begun: Bool
        var phase = Phase.checking {
            didSet {
                if case .checking = phase { return }
                for waiter in waiting { waiter.resume() }
                waiting = []
            }
        }
        /// Those waiting for its check.
        var waiting: [CheckedContinuation<Void, Never>] = []
        var prompt: Prompt?
        var failure: Error?
        var held: RemoteCustodyHeld?
        var grant: UnlockGrantRequest?
        var host: String?
        var failures = 0
        var finishedAt = Date.distantFuture

        var isOpen: Bool {
            switch phase {
            case .answered, .closed: return false
            default: return true
            }
        }

        init(id: String, statement: Data, signature: Data, ask: UnlockAsk, path: Path, begun: Bool) {
            self.id = id; self.statement = statement; self.signature = signature; self.ask = ask; paths = [path]
            if case .channel = path { isOwn = true } else { isOwn = false }
            self.begun = begun
        }
    }

    /// The host's request window: a prompt never outlives it.
    public static let window: TimeInterval = 300
    /// Answers kept for resends, as the host keeps its outcomes (`expires_at` + 300 s).
    public static let memory: TimeInterval = 600
    /// Open unlocks one path may hold, so one host can't crowd out the others.
    public static let maximumOpenPerPath = 8
    /// Unlocks kept in all; finished ones make room for new requests.
    public static let maximumKept = 256
    public static let failuresBeforeNotice = 3
    /// How long Unlock Host waits for the host's answer.
    static let patience: TimeInterval = 15

    private let custodian: RemoteCustodian
    private let env: Environment
    private var unlocks: [String: Unlock] = [:]
    /// The `unlock_begin`s the host hasn't answered, by their `id`. Nil answers one for a host that is unlocked.
    private var begun: [String: CheckedContinuation<String?, Error>] = [:]
    private var listFetchedAt: [String: Date] = [:]

    public init(custodian: RemoteCustodian, environment: Environment) {
        self.custodian = custodian
        env = environment
    }

    public var openUnlocks: [String] { unlocks.filter { $0.value.isOpen }.map(\.key) }
    public func isOpen(host: String) -> Bool { unlocks.values.contains { $0.host == host && $0.isOpen } }
    public func isPrompting(_ unlockID: String) -> Bool {
        if case .prompting = unlocks[unlockID]?.phase { return true }
        return false
    }

    /// Whether `re` is an `unlock_begin` of this app that its host has yet to answer.
    public func isBeginning(_ re: String) -> Bool { begun[re] != nil }

    /// An `unlock_pending` on this app's own channel to `host`.
    public func pending(_ pending: UnlockPendingInfo, host: String) {
        let beginning = begun.removeValue(forKey: pending.re)
        if beginning != nil, let old = unlocks[pending.unlockId], case .closed = old.phase { unlocks[pending.unlockId] = nil }
        request(unlockID: pending.unlockId, statement: pending.request, signature: pending.signature, ask: pending.ask,
            via: .channel(host), begun: beginning != nil)
        beginning?.resume(returning: pending.unlockId)
    }

    /// The host refused the request `re`. False when it isn't an `unlock_begin` of this app.
    public func refused(_ re: String, code: String) -> Bool {
        guard let beginning = begun.removeValue(forKey: re) else { return false }
        if code == "stale_target" { beginning.resume(returning: nil) } else { beginning.resume(throwing: Failure.refused(code)) }
        return true
    }

    /// Unlock Host, and Until Locked on a session's request: the host's unlock for the whole host, which the owner
    /// approves with `confirm`. `begin` sends `unlock_begin` on this app's own channel and returns its `id`. Returns at
    /// once for a host that is unlocked.
    public func unlock(_ host: String, begin: @MainActor () throws -> String,
        confirm: @MainActor (Prompt) async throws -> [UnlockConfirmation]) async throws {
        let id = try begin()
        let answer = try await withCheckedThrowingContinuation { answer in
            begun[id] = answer
            env.after(Self.patience) { [weak self] in
                self?.begun.removeValue(forKey: id)?.resume(throwing: RemoteChannelError.deadlineExceeded)
            }
        }
        guard let unlockID = answer else { return }
        guard let unlock = unlocks[unlockID], unlock.host == host else { throw Failure.ended }
        if case .checking = unlock.phase { await withCheckedContinuation { unlock.waiting.append($0) } }
        switch unlock.phase {
        case .answered(.grant), .approving: return
        case .answered(.denied(let denied)): throw Failure.denied(denied.reason)
        case .prompting:
            guard let prompt = unlock.prompt else { throw Failure.ended }
            do { try await approve(unlockID) { try await confirm(prompt) } } catch {
                // The owner asks for it again with Unlock Host.
                if unlock.begun { close(unlock) }
                throw error
            }
        case .checking, .retrying, .closed:
            let failure = unlock.failure
            if unlock.begun { close(unlock) }
            throw failure ?? Failure.ended
        }
    }

    /// A host's request, on either path. A second path for the same unlock joins the first prompt;
    /// a resend after the answer gets the same answer.
    public func request(unlockID: String, statement: Data, signature: Data, ask: UnlockAsk, via path: Path) {
        request(unlockID: unlockID, statement: statement, signature: signature, ask: ask, via: path, begun: false)
    }

    private func request(unlockID: String, statement: Data, signature: Data, ask: UnlockAsk, via path: Path, begun: Bool) {
        guard Self.uuid(unlockID) else { return }
        if let unlock = unlocks[unlockID] {
            guard unlock.statement == statement, unlock.signature == signature else { return }
            unlock.paths.insert(path)
            if case .channel = path, !unlock.isOwn {
                unlock.isOwn = true
                unlock.ask = ask
                // What came over the Astation link always asks the owner. Over this app's own channel it may need nobody.
                if ask.by == .auto, case .prompting(let cancel) = unlock.phase {
                    cancel()
                    unlock.phase = .checking
                    Task { @MainActor [weak self] in await self?.check(unlock) }
                }
            }
            switch unlock.phase {
            case .answered(let body): env.send(path, unlockID, body)
            case .retrying: recheck(unlock)
            default: break
            }
            return
        }
        guard unlocks.values.filter({ $0.isOpen && $0.paths.contains(path) }).count < Self.maximumOpenPerPath else { return }
        if unlocks.count >= Self.maximumKept {
            for finished in unlocks.values.filter({ !$0.isOpen }).sorted(by: { $0.finishedAt < $1.finishedAt })
                .prefix(unlocks.count - Self.maximumKept + 1) {
                unlocks.removeValue(forKey: finished.id)
            }
            guard unlocks.count < Self.maximumKept else { return }
        }
        let unlock = Unlock(id: unlockID, statement: statement, signature: signature, ask: ask, path: path, begun: begun)
        unlock.host = (try? unlockRequestParse(statement: statement))?.deviceId
        unlocks[unlockID] = unlock
        env.after(Self.window) { [weak self, weak unlock] in
            guard let self, let unlock, self.unlocks[unlockID] === unlock else { return }
            self.close(unlock)
        }
        Task { @MainActor [weak self] in await self?.check(unlock) }
    }

    /// The host's resolved hint, or its `ended`: close the prompt.
    public func resolved(unlockID: String) {
        guard let unlock = unlocks[unlockID] else { return }
        close(unlock)
    }

    /// The account, list or device changed: every open prompt closes unanswered.
    public func closeAll() {
        for unlock in unlocks.values { close(unlock) }
        for (id, beginning) in begun {
            begun[id] = nil
            beginning.resume(throwing: Failure.ended)
        }
    }

    public func knows(_ unlockID: String) -> Bool { unlocks[unlockID] != nil }

    /// Whether a hinted unlock may still be answered with nobody asked: it is yet to be read over this app's own
    /// channel, or read there and not decided. Once a person has to approve it, it doesn't.
    public func needsChannel(_ unlockID: String) -> Bool {
        guard let unlock = unlocks[unlockID] else { return true }
        switch unlock.phase {
        case .checking, .retrying: return unlock.isOwn || unlock.ask.by == .auto
        // Over the Astation link everything asks the owner, but over this app's own channel this one may need nobody.
        case .prompting: return !unlock.isOwn && unlock.ask.by == .auto
        case .approving, .answered, .closed: return false
        }
    }

    /// Whether the owner's answer to an open unlock needs this app's own channel to its host: no Astation link asked.
    public func answersOverChannel(_ unlockID: String) -> Bool {
        guard let unlock = unlocks[unlockID], unlock.isOpen else { return false }
        return !unlock.paths.contains { if case .link = $0 { return true }; return false }
    }

    /// A path closed. An unlock no path can answer stops prompting and is forgotten, so the host's
    /// resend on a new path starts it again.
    public func pathLost(_ path: Path) {
        for unlock in unlocks.values where unlock.paths.remove(path) != nil && unlock.paths.isEmpty && unlock.isOpen {
            close(unlock)
            unlocks.removeValue(forKey: unlock.id)
        }
    }

    /// The `unlock_result` on `host`'s channel: only that host's own unlock.
    public func result(unlockID: String, outcome: UnlockOutcome, host: String) {
        guard let unlock = unlocks[unlockID], unlock.host == host else { return }
        switch outcome {
        case .refused:
            env.locks?.ended(host)
            env.notify(.grantRefused(host: unlock.host ?? ""))
        case .ended:
            env.locks?.ended(host)
            close(unlock)
        case .accepted: env.locks?.accepted(host)
        case .recorded: break
        }
    }

    private func check(_ unlock: Unlock) async {
        do {
            var log = try env.log()
            var held: RemoteCustodyHeld?
            var station: (evidence: AutoUnlockEvidence, link: RemoteHostLink)?
            let isOwn = unlock.isOwn
            if let host = unlock.host, log.frozen() == nil, custodyStanding(log: log, deviceId: custodian.device) == .custodian {
                (held, log) = try await read(host: host, log: log)
                if isOwn, unlock.ask.by == .auto { station = try? await env.locks?.automatic(host) }
                // The flags the owner approves over. One that can't be read now is read again before the grant.
                else { _ = try? await env.locks?.read(host) }
            }
            guard isChecking(unlock) else { return }
            // It came on this app's own channel meanwhile.
            if isOwn != unlock.isOwn, unlock.ask.by == .auto { return await check(unlock) }
            switch try custodian.check(statement: unlock.statement, signature: unlock.signature, held: held, log: log) {
            case .deny(let denied): answer(unlock, .denied(denied: denied))
            case .prompt(let checked):
                guard let held else { return close(unlock) }
                var automatic: CheckedUnlockRequest?, change: Change?
                if unlock.ask.by == .auto { (automatic, change) = self.automatic(unlock, held: held, log: log, station: station) }
                do {
                    unlock.grant = try UnlockGrantRequest(log: log, checked: automatic ?? checked, storageKey: held.storageKey,
                        nowMs: try custodian.now(), keyId: env.keyID)
                } catch AtemError.Custody(_, _, let denied?) { return answer(unlock, .denied(denied: denied)) }
                unlock.held = held
                if automatic != nil {
                    do { try grant(unlock, []) } catch { failed(unlock, error) }
                    return
                }
                let request = checked.request()
                let staleKey: UnlockStaleKey? = { if case .staleKeyPrompt(let stale) = checked.verdict() { return stale }; return nil }()
                // Over the Astation link the rest isn't checked, but this much is known.
                if change == .unchecked, staleKey != nil { change = .oldKey }
                else if change == .unchecked, env.locks?.isCopied(request.deviceId) == true { change = .copy }
                let prompt = Prompt(unlockID: unlock.id, hostID: request.deviceId, bootID: request.bootId,
                    requestTime: request.time, copyCreatedAt: checked.held().rotation.createdAt,
                    lastRelease: custodian.lastRelease(host: request.deviceId), staleKey: staleKey,
                    confirmations: checked.confirmations(), ask: unlock.ask, change: change)
                unlock.prompt = prompt
                guard !unlock.begun else { unlock.phase = .prompting(cancel: {}); return }
                let cancel = env.present(prompt) { [weak self, weak unlock] decision in
                    guard let self, let unlock else { return }
                    self.decide(unlock, decision)
                }
                if isChecking(unlock) { unlock.phase = .prompting(cancel: cancel) } else { cancel() }
            }
        } catch let error as AtemError {
            // The core refused without an answer: checking again decides the same.
            guard isChecking(unlock) else { return }
            unlock.failure = error
            if !unlock.begun { env.notify(.failed(host: unlock.host ?? "", reason: error.localizedDescription)) }
            close(unlock)
        } catch {
            guard isChecking(unlock) else { return }
            retry(unlock, after: error)
        }
    }

    /// Whether the host's own request is granted with nobody asked (credentials.md "Automatic unlock"), else why not.
    private func automatic(_ unlock: Unlock, held: RemoteCustodyHeld, log: MembershipLog,
        station: (evidence: AutoUnlockEvidence, link: RemoteHostLink)?) -> (CheckedUnlockRequest?, Change?) {
        guard let (evidence, link) = station, let verdict = try? custodian.checkAutomatic(statement: unlock.statement,
            signature: unlock.signature, ask: unlock.ask, held: held, log: log, evidence: evidence) else { return (nil, .unchecked) }
        switch verdict {
        case .release(let checked): return (checked, nil)
        case .askPerson(let condition, _):
            switch condition {
            case 3 where link.copies: return (nil, .copy)
            case 3 where link.connected && link.network == .changed: return (nil, .network)
            case 4: return (nil, .machine)
            case 5: return (nil, .oldKey)
            default: return (nil, .unchecked)
            }
        }
    }

    /// A check that failed on the Station, the list or the key store runs again: at once on the host's
    /// next request, else after a backoff, until the window closes the unlock. A lasting failure is shown once.
    private func retry(_ unlock: Unlock, after error: Error) {
        unlock.failure = error
        unlock.phase = .retrying
        unlock.failures += 1
        if unlock.failures == Self.failuresBeforeNotice {
            env.notify(.checkFailing(host: unlock.host ?? "", reason: error.localizedDescription))
        }
        env.after(Self.retryDelay(failures: unlock.failures)) { [weak self, weak unlock] in
            guard let self, let unlock else { return }
            self.recheck(unlock)
        }
    }

    private func recheck(_ unlock: Unlock) {
        guard unlocks[unlock.id] === unlock, case .retrying = unlock.phase else { return }
        unlock.phase = .checking
        Task { @MainActor [weak self] in await self?.check(unlock) }
    }

    static func retryDelay(failures: Int) -> TimeInterval { min(2 * pow(2, Double(max(failures, 1) - 1)), 30) }

    /// Reads the copy now, fetching the list once a minute per host when the copy is ahead of it. With no copy of
    /// its own at the Station, a promoted custodian answers from the copy a manager handoff bridged.
    private func read(host: String, log: MembershipLog) async throws -> (RemoteCustodyHeld?, MembershipLog) {
        var log = log
        for attempt in 0..<2 {
            guard let copy = try await env.fetchCopy(host, log) else { return (custodian.bridged(host: host), log) }
            switch try custodian.read(copy, log: log) {
            case .held(let held, let alarm):
                if let alarm { env.notify(.releaseAlarm(alarm)) }
                return (held, log)
            case .fallback(let held, let code, let fault):
                if fault { env.notify(.hostCopyUnreadable(host: host, code: code)) }
                return (held, log)
            case .refused: return (nil, log)
            case .listBehind:
                guard attempt == 0, (listFetchedAt[host].map { Date().timeIntervalSince($0) >= 60 } ?? true) else { return (nil, log) }
                log = try await env.refreshLog()
                listFetchedAt[host] = Date()
            }
        }
        return (nil, log)
    }

    /// The owner approves a prompted unlock. `confirm` asks for its confirmations, and one of them covers clearing a
    /// lock by hand, which the Station has to take before the grant is signed. When either fails, the unlock stays open.
    public func approve(_ unlockID: String, confirm: @MainActor () async throws -> [UnlockConfirmation]) async throws {
        guard let unlock = unlocks[unlockID], let host = unlock.host, case .prompting(let cancel) = unlock.phase else {
            throw RemoteRecoveryError.confirmationRequired
        }
        unlock.phase = .approving(cancel: cancel)
        let confirmed: [UnlockConfirmation]
        do {
            await env.locks?.settled(host)
            guard case .approving = unlock.phase else { throw RemoteRecoveryError.confirmationRequired }
            let shown = env.locks?.statement(host)
            confirmed = try await confirm()
            guard case .approving = unlock.phase else { throw RemoteRecoveryError.confirmationRequired }
            try await env.locks?.clear(host, shown: shown)
        } catch {
            if case .approving = unlock.phase { unlock.phase = .prompting(cancel: cancel) }
            throw error
        }
        guard case .approving = unlock.phase else { throw RemoteRecoveryError.confirmationRequired }
        try grant(unlock, confirmed)
    }

    private func decide(_ unlock: Unlock, _ decision: Decision) {
        guard case .prompting = unlock.phase else { return }
        let held = unlock.held
        let reason = "The owner denied this unlock."
        switch decision {
        case .deny:
            unlock.phase = .checking
            answer(unlock, .denied(denied: UnlockDenied(code: .ownerDenied, reason: reason, revoked: nil, held: nil)))
            if let host = unlock.host { env.locks?.review(host) }
        case .denyAndRevoke:
            unlock.phase = .checking
            answer(unlock, .denied(denied: UnlockDenied(code: .ownerDenied,
                reason: "The owner denied this unlock and is removing the host.", revoked: true, held: nil)))
            if let rotation = held?.body.rotation { env.revoke(rotation.hostId, rotation.hostTrustGen) }
        case .approve(let confirmed):
            guard env.locks != nil else {
                unlock.phase = .checking
                do { try grant(unlock, confirmed) } catch { failed(unlock, error) }
                return
            }
            // Its prompt has closed itself.
            unlock.phase = .prompting(cancel: {})
            Task { @MainActor in
                do { try await approve(unlock.id) { confirmed } } catch {
                    failed(unlock, error)
                    close(unlock)
                }
            }
        }
    }

    /// A refusal answers the host, and `cancelled` leaves the unlock to the other custodians: neither is told.
    private func failed(_ unlock: Unlock, _ error: Error) {
        if case AtemError.Custody(let code, _, let denied) = error {
            if denied == nil, code != "cancelled" { env.notify(.failed(host: unlock.host ?? "", reason: code)) }
        } else { env.notify(.failed(host: unlock.host ?? "", reason: error.localizedDescription)) }
    }

    private func grant(_ unlock: Unlock, _ confirmed: [UnlockConfirmation]) throws {
        guard let grant = unlock.grant, let held = unlock.held else {
            close(unlock)
            throw RemoteRecoveryError.confirmationRequired
        }
        do {
            let wire = try env.sign(grant, confirmed, try env.log())
            try custodian.released(held)
            env.locks?.granted(held.body.rotation.hostId)
            answer(unlock, .grant(grant: wire))
        } catch AtemError.Custody(let code, let detail, let denied) {
            if let denied { answer(unlock, .denied(denied: denied)) } else { close(unlock) }
            throw AtemError.Custody(code: code, detail: detail, denied: denied)
        } catch {
            close(unlock)
            throw error
        }
    }

    private func answer(_ unlock: Unlock, _ body: UnlockAnswerBody) {
        unlock.phase.cancel?()
        unlock.phase = .answered(body)
        unlock.finishedAt = Date()
        unlock.grant = nil
        unlock.held = nil
        for path in unlock.paths { env.send(path, unlock.id, body) }
        // A request that doesn't parse names no host: its refusal isn't kept for resends.
        guard unlock.host != nil else {
            if unlocks[unlock.id] === unlock { unlocks.removeValue(forKey: unlock.id) }
            return
        }
        forgetLater(unlock)
    }

    private func isChecking(_ unlock: Unlock) -> Bool {
        guard unlocks[unlock.id] === unlock, case .checking = unlock.phase else { return false }
        return true
    }

    private func close(_ unlock: Unlock) {
        unlock.phase.cancel?()
        guard unlock.isOpen else { return }
        unlock.phase = .closed
        unlock.finishedAt = Date()
        unlock.grant = nil
        unlock.held = nil
        forgetLater(unlock)
    }

    private func forgetLater(_ unlock: Unlock) {
        env.after(Self.memory) { [weak self, weak unlock] in
            guard let self, let unlock, self.unlocks[unlock.id] === unlock, !unlock.isOpen else { return }
            self.unlocks.removeValue(forKey: unlock.id)
        }
    }

    static func uuid(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }
}

/// Verified `unlock_requested` hints for this custodian, deduplicated by the core's book. A resolved
/// hint dominates its opens whatever order they arrive in.
@MainActor
public final class RemoteUnlockHints {
    public enum Event: Equatable, Sendable {
        /// Fetch the request with `unlock_get`, checked against `hinted`.
        case open(UnlockRef, hinted: UnlockPlain, expiresAt: UInt64)
        case resolved(UnlockRef)
    }

    /// A verified open hint for this device whose sealed part didn't open; the next copy tries again.
    public struct OpenFailed: Error {
        public let unlock: UnlockRef
        public let underlying: Error
    }

    private let book = PushHintBook()
    private let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider
    /// Accepted opens whose sealed part didn't open yet, by `unlock_id`, until the hint expires.
    private var unopened: [String: UInt64] = [:]

    public init(device: String, encKeyID: String, provider: AppKeyProvider) {
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
    }

    /// Nil for a repeat, an open after its resolved hint, or an open for another device.
    public func receive(_ json: String, log: MembershipLog, now: UInt64) throws -> Event? {
        let hint = try verifyUnlockHint(hintJson: json, log: log, nowMs: now, verifier: .client)
        book.prune(nowMs: now)
        unopened = unopened.filter { $0.value + 300_000 > now }
        let offer = try book.offerUnlock(hint: hint)
        let unlock = hint.unlock()
        switch hint.state() {
        case .open(let recipient, _, _):
            guard recipient == device,
                  offer == .accepted || (offer == .idempotent && unopened[unlock.unlockId] != nil) else { return nil }
            let hinted: UnlockPlain
            do { hinted = try hint.open(provider: provider, encKeyId: encKeyID, deviceId: device) }
            catch {
                unopened[unlock.unlockId] = hint.expiresAt()
                throw OpenFailed(unlock: unlock, underlying: error)
            }
            unopened[unlock.unlockId] = nil
            return .open(unlock, hinted: hinted, expiresAt: hint.expiresAt())
        case .resolved:
            unopened[unlock.unlockId] = nil
            guard offer == .accepted else { return nil }
            return .resolved(unlock)
        }
    }

    public func isResolved(_ unlock: UnlockRef) -> Bool {
        (try? book.isUnlockResolved(unlock: unlock)) == true
    }
}

/// The owner's approval of one exact unlock grant (its statement and `body_json`), given in the prompt
/// and spent by the first signature within 30 s. A request without `body_json` is never signed. The routine grant of an
/// automatic unlock, which the core builds only once every condition holds, needs none.
public final class RemoteUnlockGrantApproval: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: () -> UInt64
    private var approved: (request: SignRequest, deadline: UInt64)?

    public init(clock: @escaping () -> UInt64 = { RemoteSystemClock.now().monoMs }) { self.clock = clock }

    public static func check(_ request: SignRequest) throws {
        guard request.purpose == .unlockGrant, request.freshConfirmation, isGrant(request) else { throw RemoteChannelError.invalidInput }
    }

    private static func isGrant(_ request: SignRequest) -> Bool {
        request.label == "atem-unlock-grant-v2" && request.bodyJson?.isEmpty == false && !request.input.isEmpty
    }

    public func approve(_ request: SignRequest) throws {
        try Self.check(request)
        lock.lock(); defer { lock.unlock() }
        approved = (request, clock() + 30_000)
    }

    public func consume(_ request: SignRequest) throws {
        if request.purpose == .unlockGrantRoutine, !request.freshConfirmation, Self.isGrant(request) { return }
        try Self.check(request)
        lock.lock(); defer { lock.unlock() }
        defer { approved = nil }
        guard let approved, approved.request == request, clock() < approved.deadline else {
            throw RemoteRecoveryError.confirmationRequired
        }
    }

    public func withdraw() {
        lock.lock(); defer { lock.unlock() }
        approved = nil
    }
}

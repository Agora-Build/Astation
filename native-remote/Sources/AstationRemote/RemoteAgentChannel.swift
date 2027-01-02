import AtemClient
import Foundation

public enum RemoteChannelError: Error, Equatable {
    case invalidInput
    case staleLink
    case notReady
    case alreadyStarted
    case deadlineExceeded
    /// The channel only answers an unlock (`RemoteAgentChannel.unlockOnly`).
    case unlockOnly
}

public struct RemoteChannelRoute: Equatable, Sendable {
    public let linkGeneration: UUID
    public let handle: String

    public init(linkGeneration: UUID, handle: String) throws {
        guard Self.isValidHandle(handle) else { throw RemoteChannelError.invalidInput }
        self.linkGeneration = linkGeneration
        self.handle = handle
    }

    public static func isValidHandle(_ handle: String) -> Bool {
        (1...64).contains(handle.utf8.count) && handle.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || $0 == 45 || $0 == 95
        })
    }
}

public enum RemoteAgentOperation: Equatable, Sendable {
    /// Validated session/terminal/chat messages built by a platform presentation adapter.
    case message(String)
    case membership([String])
    case list
    case chatOpen(session: String, conversation: String)
    case terminalSubscribe(session: String)
    case acquire(session: String, takeover: Bool)
    case renew(session: String)
    case release(session: String)
    case prompt(session: String, request: String, text: String)
    /// Only to a host listing `session.model`, with a name from the session's `models`.
    case model(session: String, request: String, model: String)
    case interrupt(session: String, request: String)
    case stop(session: String, request: String)
    case approval(session: String, request: String, approval: String, decision: ApprovalChoice, rule: String?, message: String?)
    case revokeRule(session: String, request: String, rule: String)
    case approvalSeen(session: String, approval: String)
    /// `process` is the one they were sent to, for a session the host no longer lists.
    case receipts(session: String, requests: [String], process: String? = nil)
    /// `host.unlock`: fetch the request an `unlock_requested` hint named, checked against the hint.
    case unlockGet(unlockID: String, hinted: UnlockPlain)
    /// `host.unlock`: a custodian's grant or denial.
    case unlockAnswer(unlockID: String, body: UnlockAnswerBody)
    /// `host.creds`: Unlock Host, answered by an `unlock_pending` for the whole host.
    case unlockBegin
    /// `host.creds`: the newest lock statement, after the Station took it.
    case hostLock(RemoteCredentialSigned)
    /// `host.creds`: the access requests the host has open.
    case credRequests
    /// `host.creds`: the owner's answer to one, on an approval after its commit was stored.
    case credAnswer(request: String, answer: CredAnswer)
    /// `host.keys`: what the host holds and needs, answered by `key_info`.
    case keyGet
    /// `host.keys`: a custodian's state and grants, answered by `key_put_result`.
    case keyPut(state: KeySignedState?, grants: [KeyGrantWire])
    /// `host.activity`: the host's activity entries after `after`, of one group or of all, answered by a
    /// `host_work_result`. The host then sends this channel `activity_changed`.
    case activityList(group: String?, after: UInt64)
    /// `host.work`: one more attempt at a task Paused with its turn over. `request` again changes nothing more.
    case workResume(task: String, request: String)
    /// `host.work`: a task Paused with its turn over is done as it stands.
    case workDone(task: String, request: String)
    /// `host.work`: cancels a task, or a message by its ID.
    case workCancel(item: String)
    /// `host.work`: a task's status.
    case workQuery(task: String)
    /// `host.messages`: a message's status, and one to Astation with its content.
    case messageQuery(id: String)
    /// `host.schedules`: every schedule of the host. It then sends this channel `schedule_changed`.
    case scheduleList
    case scheduleGet(id: String)
    /// `host.schedules`: a new one with `rev` 0, for `session`, or a change.
    case schedulePut(id: String, request: String, rev: UInt64, text: String, run: UInt64, timing: ScheduleTiming?, session: ScheduleSession?)
    case scheduleAct(id: String, request: String, rev: UInt64, act: ScheduleAct)
    /// `host.commands`: the switch, on with the owner's signature and off without one, answered by `commands`.
    case commandsSet(on: CredSigned?)
    /// `host.commands`: a session's runs, answered by `command_runs`. The host then sends this channel their changes,
    /// until the next one; nil ends them.
    case commandOpen(session: String?)
    /// `host.commands`: a command the owner has just confirmed, answered by its run.
    case commandRun(CredSigned)
    case commandStop(session: String, run: String)
    /// `host.commands`: a run's output from this byte on, answered by `command_text`.
    case commandRead(session: String, run: String, from: UInt64)
}

/// What a channel its owner wasn't asked for may carry: reading an unlock that waits on the host, answering it, and the
/// host's replies to those. `RemoteAgentChannel` sends and passes on nothing else over one.
enum RemoteUnlockOnly {
    static func allows(_ operation: RemoteAgentOperation) -> Bool {
        switch operation {
        case .unlockGet, .unlockAnswer: return true
        default: return false
        }
    }

    static func allows(_ event: ClientEvent) -> Bool {
        switch event {
        case .family("session", let op?, _): return op == "unlock_pending" || op == "unlock_result"
        case .error(_, let re, _, _): return re != nil
        default: return false
        }
    }
}

/// The router supplies inner frames only. Closing here closes one virtual channel, never its host socket.
@MainActor
public final class RemoteAgentChannel {
    public enum Phase: Equatable { case new, awaitingAccept, signing, awaitingWelcome, ready, closed }
    public enum Event {
        case phase(Phase)
        case ready(WelcomeInfo)
        case update(ClientEvent)
        case closed(Error?)
    }

    public let route: RemoteChannelRoute
    /// Opened with nobody asked, to answer an unlock: `RemoteUnlockOnly` is all it carries.
    public let unlockOnly: Bool
    public private(set) var phase = Phase.new
    public func advertises(_ feature: String) -> Bool? {
        guard phase == .ready, let deadline, clock() < deadline else { return nil }
        return core.welcomeFeatures?.contains(feature)
    }
    public var sessions: [SessionInfo] { phase == .ready && !unlockOnly ? core.sessions : [] }
    private let core: RemoteChannelCore
    private var verifierWelcome: (info: WelcomeInfo, receivedAt: UInt64)?
    private let welcomed: ((WelcomeInfo) -> Void)?
    private let clock: () -> UInt64
    private let sign: (SignRequest) async throws -> Data
    private let send: (RemoteChannelRoute, Data) throws -> Void
    private let closeTransport: (RemoteChannelRoute) -> Void
    private let observe: (Event) -> Void
    private var deadline: UInt64?
    private var timer: Task<Void, Never>?
    private var signer: Task<Void, Never>?
    private let automaticTimer: Bool

    public convenience init(
        route: RemoteChannelRoute, hostID: String, identity: ClientIdentity, log: MembershipLog,
        needBefore: UInt64? = nil,
        deviceCheck: RemoteDeviceCheck? = nil,
        unlockOnly: Bool = false,
        clock: @escaping () -> UInt64 = { RemoteVerifierSigningGate.evidenceTimeMilliseconds() },
        sign: @escaping (SignRequest) async throws -> Data,
        send: @escaping (RemoteChannelRoute, Data) throws -> Void,
        close: @escaping (RemoteChannelRoute) -> Void,
        observe: @escaping (Event) -> Void
    ) throws {
        let core = try SharedRemoteChannelCore(hostID: hostID, identity: identity, log: log, needBefore: needBefore)
        self.init(route: route, core: core, unlockOnly: unlockOnly, clock: clock,
            welcomed: deviceCheck.map { check in { check.remember($0, in: log) } },
            sign: sign, send: send, close: close, observe: observe)
    }

    init(
        route: RemoteChannelRoute, core: RemoteChannelCore, unlockOnly: Bool = false, clock: @escaping () -> UInt64,
        automaticTimer: Bool = true, welcomed: ((WelcomeInfo) -> Void)? = nil,
        sign: @escaping (SignRequest) async throws -> Data,
        send: @escaping (RemoteChannelRoute, Data) throws -> Void,
        close: @escaping (RemoteChannelRoute) -> Void, observe: @escaping (Event) -> Void
    ) {
        self.route = route
        self.core = core
        self.unlockOnly = unlockOnly
        self.welcomed = unlockOnly ? nil : welcomed
        self.clock = clock
        self.automaticTimer = automaticTimer
        self.sign = sign
        self.send = send
        closeTransport = close
        self.observe = observe
    }

    deinit { timer?.cancel(); signer?.cancel() }

    public func start() throws {
        guard phase == .new else { throw RemoteChannelError.alreadyStarted }
        do {
            let frame = try core.start(now: clock())
            deadline = core.acceptDeadline
            transition(.awaitingAccept)
            try transmit(frame)
            if automaticTimer && phase != .closed {
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                        guard let self, self.phase != .closed else { return }
                        self.checkDeadline()
                    }
                }
            }
        } catch { finish(error); throw error }
    }

    public func receive(_ frame: Data, from route: RemoteChannelRoute) {
        guard route == self.route, phase != .closed else { return }
        checkDeadline()
        guard phase != .closed else { return }
        do {
            switch phase {
            case .awaitingAccept:
                let request = try core.accept(frame, now: clock())
                deadline = try addingDeadline(10_000)
                transition(.signing)
                guard phase == .signing else { return }
                signer = Task { [weak self, sign] in
                    do {
                        let signature = try await sign(request)
                        guard let self, !Task.isCancelled, self.phase == .signing else { return }
                        self.checkDeadline()
                        guard self.phase == .signing else { return }
                        let finish = try self.core.finish(signature, now: self.clock())
                        self.transition(.awaitingWelcome)
                        try self.transmit(finish)
                    } catch {
                        guard let self, self.phase != .closed else { return }
                        self.finish(error)
                    }
                }
            case .awaitingWelcome:
                let receivedAt = clock()
                let welcome = try core.welcome(frame, now: receivedAt)
                guard welcome.authorizationMsLeft > 0 else { throw RemoteChannelError.deadlineExceeded }
                deadline = try addingDeadline(welcome.authorizationMsLeft)
                if !unlockOnly { verifierWelcome = (welcome, receivedAt) }
                welcomed?(welcome)
                transition(.ready)
                if phase == .ready { observe(.ready(welcome)) }
            case .ready:
                for event in try core.receive(frame, now: clock()) {
                    guard phase == .ready else { break }
                    if unlockOnly, !RemoteUnlockOnly.allows(event) {
                        if case .fenced = event { finish(nil) }
                        continue
                    }
                    switch event {
                    case .outgoing(let outgoing): try transmit(outgoing)
                    case .fenced:
                        verifierWelcome = nil
                        observe(.update(event))
                        finish(nil)
                    case .membershipHead(_, let head, _):
                        if head != verifierWelcome?.info.head { verifierWelcome = nil }
                        observe(.update(event))
                    default: observe(.update(event))
                    }
                }
            default: throw RemoteChannelError.notReady
            }
        } catch { finish(error) }
    }

    /// The host's welcome while it stands: still open, for `member` at `log`'s head and inside its authorization.
    func authenticatedWelcome(hostID: String, member: String, log: MembershipLog) -> WelcomeInfo? {
        let now = clock()
        guard phase == .ready, let (welcome, receivedAt) = verifierWelcome, log.frozen() == nil,
              welcome.clientKind == "native", welcome.principal == "member:" + member,
              let deadline = RemoteVerifierSigningGate.hostDeadline(welcome, id: hostID, account: log.accountId(),
                head: log.head(), trust: log.host(hostId: hostID)?.hostTrustGen, receivedAt: receivedAt, current: now),
              now < deadline else { return nil }
        return welcome
    }

    /// Caller retains request IDs durably before submitting; this adapter never retries a command.
    @discardableResult
    public func perform(_ operation: RemoteAgentOperation) throws -> String {
        checkDeadline()
        guard phase == .ready else { throw RemoteChannelError.notReady }
        guard !unlockOnly || RemoteUnlockOnly.allows(operation) else { throw RemoteChannelError.unlockOnly }
        let outgoing: Outgoing
        do { outgoing = try core.perform(operation, now: clock()) }
        catch {
            if core.isClosed { finish(error) }
            throw error
        }
        do { try transmit(outgoing.frame) }
        catch { finish(error); throw error }
        return outgoing.id
    }

    /// What the owner confirms to turn commands on for this host. It fits this channel only, and for five minutes.
    public func commandsOnRequest() throws -> any CommandRequestProtocol { try commanding().commandsOnRequest(now: clock()) }

    /// What the owner confirms to run `text` in the session's folder. It fits this channel only, and for five minutes.
    public func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        try commanding().commandRunRequest(session: session, text: text, now: clock())
    }

    /// The same for the prompt `text`, which begins with `!`, in the session's chat.
    public func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        try commanding().chatCommandRequest(session: session, text: text, now: clock())
    }

    private func commanding() throws -> RemoteChannelCore {
        checkDeadline()
        guard phase == .ready else { throw RemoteChannelError.notReady }
        guard !unlockOnly else { throw RemoteChannelError.unlockOnly }
        return core
    }

    public func linkLost(generation: UUID) {
        guard generation == route.linkGeneration else { return }
        finish(RemoteChannelError.staleLink)
    }

    public func disconnect() { finish(nil) }

    func checkDeadline() {
        if let deadline, clock() >= deadline { finish(RemoteChannelError.deadlineExceeded) }
    }

    private func addingDeadline(_ interval: UInt64) throws -> UInt64 {
        let (result, overflow) = clock().addingReportingOverflow(interval)
        guard !overflow else { throw RemoteChannelError.deadlineExceeded }
        return result
    }

    private func transmit(_ frame: Data) throws {
        guard phase != .closed else { throw RemoteChannelError.notReady }
        try send(route, frame)
    }

    private func transition(_ phase: Phase) {
        self.phase = phase
        observe(.phase(phase))
    }

    private func finish(_ error: Error?) {
        guard phase != .closed else { return }
        phase = .closed
        verifierWelcome = nil
        timer?.cancel(); timer = nil
        signer?.cancel(); signer = nil
        core.disconnect()
        deadline = nil
        closeTransport(route)
        observe(.phase(.closed))
        observe(.closed(error))
    }
}

@MainActor
protocol RemoteChannelCore: AnyObject {
    var sessions: [SessionInfo] { get }
    var acceptDeadline: UInt64? { get }
    var isClosed: Bool { get }
    var welcomeFeatures: [String]? { get }
    func start(now: UInt64) throws -> Data
    func accept(_ frame: Data, now: UInt64) throws -> SignRequest
    func finish(_ signature: Data, now: UInt64) throws -> Data
    func welcome(_ frame: Data, now: UInt64) throws -> WelcomeInfo
    func receive(_ frame: Data, now: UInt64) throws -> [ClientEvent]
    func perform(_ operation: RemoteAgentOperation, now: UInt64) throws -> Outgoing
    func commandsOnRequest(now: UInt64) throws -> any CommandRequestProtocol
    func commandRunRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol
    func chatCommandRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol
    func disconnect()
}

extension RemoteChannelCore {
    var sessions: [SessionInfo] { [] }
    var welcomeFeatures: [String]? { nil }
    func commandsOnRequest(now: UInt64) throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
    func commandRunRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
    func chatCommandRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
}

@MainActor
private final class SharedRemoteChannelCore: RemoteChannelCore {
    private let connection: ClientConnection
    private let log: MembershipLog

    init(hostID: String, identity: ClientIdentity, log: MembershipLog, needBefore: UInt64?) throws {
        connection = try ClientConnection(hostId: hostID, identity: identity, needBefore: needBefore)
        self.log = log
    }

    var acceptDeadline: UInt64? { connection.acceptDeadlineMs() }
    var sessions: [SessionInfo] { connection.sessions() }
    var isClosed: Bool { connection.isClosed() }
    var welcomeFeatures: [String]? { connection.welcome()?.features }
    func start(now: UInt64) throws -> Data { try connection.start(log: log, nowMs: now) }
    func accept(_ frame: Data, now: UInt64) throws -> SignRequest {
        try connection.onAcceptDeferred(frame: frame, log: log, nowMs: now)
    }
    func finish(_ signature: Data, now: UInt64) throws -> Data {
        try connection.finishWithSignature(signature: signature, nowMs: now)
    }
    func welcome(_ frame: Data, now: UInt64) throws -> WelcomeInfo {
        try connection.onWelcome(frame: frame, log: log, nowMs: now)
    }
    func receive(_ frame: Data, now: UInt64) throws -> [ClientEvent] { try connection.onFrame(frame: frame, nowMs: now) }
    func commandsOnRequest(now: UInt64) throws -> any CommandRequestProtocol { try connection.commandsOnRequest(log: log, nowMs: now) }
    func commandRunRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol {
        try connection.commandRunRequest(log: log, sessionId: session, text: text, nowMs: now)
    }
    func chatCommandRequest(session: String, text: String, now: UInt64) throws -> any CommandRequestProtocol {
        try connection.chatCommandRequest(log: log, sessionId: session, text: text, nowMs: now)
    }
    func disconnect() { connection.disconnect() }

    func perform(_ operation: RemoteAgentOperation, now: UInt64) throws -> Outgoing {
        switch operation {
        case let .message(json):
            return Outgoing(id: "", frame: try connection.sendJson(messageJson: json, nowMs: now))
        case let .membership(entries): return try connection.sendMembership(entries: entries, nowMs: now)
        case .list: return try connection.list(nowMs: now)
        case let .chatOpen(session, conversation): return try connection.chatOpen(sessionId: session, conversationId: conversation, nowMs: now)
        case let .terminalSubscribe(session): return try connection.terminalSubscribe(sessionId: session, nowMs: now)
        case let .acquire(session, takeover): return try connection.acquire(sessionId: session, takeover: takeover, nowMs: now)
        case let .renew(session): return try connection.renew(sessionId: session, nowMs: now)
        case let .release(session): return try connection.release(sessionId: session, nowMs: now)
        case let .prompt(session, request, text): return try connection.submitPrompt(sessionId: session, requestId: request, text: text, files: [], deliver: nil, nowMs: now)
        case let .model(session, request, model): return try connection.submitModel(sessionId: session, requestId: request, model: model, nowMs: now)
        case let .interrupt(session, request): return try connection.submitInterrupt(sessionId: session, requestId: request, nowMs: now)
        case let .stop(session, request): return try connection.submitStop(sessionId: session, requestId: request, nowMs: now)
        case let .approval(session, request, approval, decision, rule, message):
            return try connection.submitApproval(sessionId: session, requestId: request, approvalId: approval, decision: decision, ruleId: rule, message: message, answers: nil, nowMs: now)
        case let .revokeRule(session, request, rule): return try connection.submitRuleRevoke(sessionId: session, requestId: request, ruleId: rule, nowMs: now)
        case let .approvalSeen(session, approval): return try connection.approvalSeen(sessionId: session, approvalId: approval, nowMs: now)
        case let .receipts(session, requests, process):
            return try connection.receiptQuery(sessionId: session, requestIds: requests, nowMs: now, processGen: process)
        case let .unlockGet(unlock, hinted): return try connection.sendUnlockGet(unlockId: unlock, hinted: hinted, nowMs: now)
        case let .unlockAnswer(unlock, body): return try connection.sendUnlockAnswer(unlockId: unlock, body: body, nowMs: now)
        case .unlockBegin: return try connection.sendUnlockBegin(nowMs: now)
        case let .hostLock(lock): return try connection.sendHostLock(lock: lock.cred, nowMs: now)
        case .credRequests: return try connection.sendCredRequests(nowMs: now)
        case let .credAnswer(request, answer): return try connection.sendCredAnswer(requestId: request, answer: answer, nowMs: now)
        case .keyGet: return try connection.sendKeyGet(nowMs: now)
        case let .keyPut(state, grants): return try connection.sendKeyPut(state: state, grants: grants, nowMs: now)
        case let .activityList(group, after): return try connection.sendActivityList(groupId: group, after: after, nowMs: now)
        case let .workResume(task, request): return try connection.sendWorkResume(taskId: task, requestId: request, nowMs: now)
        case let .workDone(task, request): return try connection.sendWorkDone(taskId: task, requestId: request, nowMs: now)
        case let .workCancel(item): return try connection.sendWorkCancel(itemId: item, nowMs: now)
        case let .workQuery(task): return try connection.sendWorkQuery(taskId: task, nowMs: now)
        case let .messageQuery(id): return try connection.sendMessageQuery(messageId: id, nowMs: now)
        case .scheduleList: return try connection.sendScheduleList(nowMs: now)
        case let .scheduleGet(id): return try connection.sendScheduleGet(scheduleId: id, nowMs: now)
        case let .schedulePut(id, request, rev, text, run, timing, session):
            return try connection.sendSchedulePut(scheduleId: id, requestId: request, rev: rev, text: text, runMs: run, timing: timing, session: session, nowMs: now)
        case let .scheduleAct(id, request, rev, act):
            return try connection.sendScheduleAct(scheduleId: id, requestId: request, rev: rev, act: act, nowMs: now)
        case let .commandsSet(signed): return try connection.sendCommandsSet(on: signed, nowMs: now)
        case let .commandOpen(session): return try connection.sendCommandOpen(sessionId: session, nowMs: now)
        case let .commandRun(signed): return try connection.sendCommandRun(command: signed, nowMs: now)
        case let .commandStop(session, run): return try connection.sendCommandStop(sessionId: session, runId: run, nowMs: now)
        case let .commandRead(session, run, from):
            return try connection.sendCommandRead(sessionId: session, runId: run, from: from, nowMs: now)
        }
    }
}

/// A hello refused `busy` by a host paired during the account's recovery (Atem #304, session-v1 R9.5).
public enum RemoteHostRecoveryWait {
    public static func message(for error: Error?) -> String? {
        guard case .Refused(_, _, _, let next)? = error as? AtemError,
              case .hostWaitsForRecovery(_, let effectiveAt) = next else { return nil }
        return message(effectiveAt: effectiveAt)
    }

    /// `effective_at` is the host's clock; an approval ends the wait earlier.
    public static func message(effectiveAt: UInt64) -> String {
        let time = Date(timeIntervalSince1970: TimeInterval(effectiveAt) / 1000).formatted(date: .abbreviated, time: .shortened)
        return "This host is waiting for the account's recovery. It can be used from \(time), or sooner once a trusted manager approves the recovery."
    }
}

/// A host that answered `busy` before its welcome, with nothing to wait for: it takes one new channel a second, and this
/// account's devices often open theirs together. The app opens the channel again by itself.
public enum RemoteHostBusy {
    /// Refusals in a row, the last of which is a failure.
    public static let limit = 5

    public static func refused(_ error: Error?) -> Bool {
        switch error as? AtemError {
        case .Channel(code: "busy", _): return true
        case .Refused(code: "busy", _, _, let next): return next == .retryLater
        default: return false
        }
    }

    /// Seconds until the next try. Random, so that the devices don't meet again. Tests shorten it.
    nonisolated(unsafe) public static var pause: () -> TimeInterval = { .random(in: 1...3) }
}

/// A host whose device list is held at a change its Atem doesn't know. It serves no client until its Atem is
/// updated, so nothing retries it on a timer.
public enum RemoteHostNeedsUpdate {
    /// A refused hello.
    public static func message(for error: Error?, host: String) -> String? {
        guard case .Refused(_, _, _, .hostNeedsUpdate)? = error as? AtemError else { return nil }
        return message(host: host)
    }

    /// The session error a held host sends on a channel that was open when the hold began, before it closes it.
    public static func message(errorJSON: String, host: String) -> String? {
        guard case .hostNeedsUpdate? = try? refusedNextStep(errorJson: errorJSON) else { return nil }
        return message(host: host)
    }

    public static func message(host: String) -> String {
        "\(host) can't read the latest change on your device list. Update Atem on it, then reconnect."
    }
}

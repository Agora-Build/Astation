import AtemClient
import AstationRemote
import Foundation

/// One verified host link, with no older-protocol transport path.
@MainActor
final class AstationR9Connection {
    let context: AtemSessionContext
    let generation: UUID
    var isClosed: Bool { closed }
    var isCurrent: Bool { !closed && current() }
    var isWelcomed: Bool { welcomeReceivedAt != nil }
    var advertisesHostMessaging: Bool? {
        guard isCurrent, welcomeReceivedAt != nil else { return nil }
        return channel?.advertises("host.senders")
    }
    private var welcomeReceivedAt: Date?
    private let messagingQuery = HostMessagingStatusQuery()
    var reportsMessagingStatus: Bool { isCurrent && welcomeReceivedAt != nil && channel?.advertises("host.senders.status") == true }
    var messagingStatusFailed: Bool { messagingQuery.phase == .failed }
    var messagingObservation: HostMessagingObservation? {
        guard let advertised = advertisesHostMessaging, let welcomeReceivedAt else { return nil }
        if reportsMessagingStatus {
            guard case .received(let observation) = messagingQuery.phase else { return nil }
            return observation
        }
        return HostMessagingObservation(state: advertised ? .advertised : .unavailable, observedAt: welcomeReceivedAt)
    }

    func checkMessagingStatus(review: UUID) {
        guard reportsMessagingStatus, let channel else { return }
        messagingQuery.check(review: review, send: { try channel.perform(.hostSendersStatus) }, timedOut: { [weak self] in
            guard let self, isCurrent else { return }
            NotificationCenter.default.post(name: Self.messagingConnectionChanged, object: self)
        })
    }

    var advertisesKeys: Bool { isCurrent && channel?.advertises("host.keys") == true }

    var canEnrollMessaging: Bool {
        guard advertisesHostMessaging == true, reportsMessagingStatus else { return false }
        return messagingObservation?.state == .enabled
    }
    static let messagingConnectionChanged = Notification.Name("AstationR9MessagingConnectionChanged")
    private var router: RemoteChannelRouter!
    private var queue: RemoteSocketQueue!
    private var channel: RemoteAgentChannel?
    private var controlCarriage: RemoteControlCarriage?
    private(set) var membershipHead: LogHead?
    private var membershipLog: MembershipLog?
    private var preparation: Task<Void, Never>?
    private var keyRequest: (id: String, reply: CheckedContinuation<RemotePairingHostKey, Error>, timer: Task<Void, Never>)?
    private var closed = false
    private let current: () -> Bool
    private let welcomed: (AtemSessionMessage) -> Void
    private let receiveMessage: (AstationMessage) -> Void
    private let failed: (String, AtemSessionClient.ChannelFailure) -> Void
    private let refreshMembership: (LogHead) -> Void
    private let authorizationChanged: (AstationChannelSigner.PreparationStage) -> Void
    private let handshakeStarted: () -> Void
    private let hostWorkEvent: (String) -> Bool
    private let unlockEvent: (UnlockEvent) -> Bool
    private var unlockOperations = UnlockOperations()
    private let keyEvent: (KeyEvent) -> Void
    private var keyOperations = UnlockOperations()
    /// The host's messages and tasks, from its welcome until the channel closes.
    private(set) var items: RemoteHostItems?
    private let activityChanged: (AtemClient.ActivityEntry) -> Void
    private let verifierGate: RemoteVerifierSigningGate?
    private let signedHostControls: ((MembershipLog) throws -> [String])?

    deinit { preparation?.cancel() }

    init(context: AtemSessionContext, current: @escaping () -> Bool,
         write: @escaping (Data, @escaping (Error?) -> Void) -> Void,
         welcomed: @escaping (AtemSessionMessage) -> Void,
         receive: @escaping (AstationMessage) -> Void,
         failed: @escaping (String, AtemSessionClient.ChannelFailure) -> Void,
         refreshMembership: @escaping (LogHead) -> Void,
         authorizationChanged: @escaping (AstationChannelSigner.PreparationStage) -> Void = { _ in },
         handshakeStarted: @escaping () -> Void = {},
         hostWorkEvent: @escaping (String) -> Bool = { _ in false },
         unlockEvent: @escaping (UnlockEvent) -> Bool = { _ in false },
         keyEvent: @escaping (KeyEvent) -> Void = { _ in },
         activityChanged: @escaping (AtemClient.ActivityEntry) -> Void = { _ in },
         verifierGate: RemoteVerifierSigningGate? = nil,
         signedHostControls: ((MembershipLog) throws -> [String])? = nil,
         transport: RemoteChannelTransport? = nil,
         generation: UUID = UUID()) {
        self.context = context
        self.generation = generation
        self.current = current
        self.welcomed = welcomed
        receiveMessage = receive
        self.failed = failed
        self.refreshMembership = refreshMembership
        self.authorizationChanged = authorizationChanged
        self.handshakeStarted = handshakeStarted
        self.hostWorkEvent = hostWorkEvent
        self.unlockEvent = unlockEvent
        self.keyEvent = keyEvent
        self.activityChanged = activityChanged
        self.verifierGate = verifierGate
        self.signedHostControls = signedHostControls
        queue = RemoteSocketQueue(write: write, failed: { [weak self] _ in
            self?.finish("The r9 connection was interrupted. Reconnect to query pending requests.")
        })
        router = RemoteChannelRouter(generation: generation,
            transport: transport ?? (context.route.clientId.hasPrefix("relay-") ? .relay : .direct)) { [weak self] bytes in
                guard let self, !self.closed, self.current() else { throw RemoteChannelError.staleLink }
                try self.queue.enqueue(bytes)
            }
    }

    func start(identity: ClientIdentity, log: MembershipLog, signer: AstationChannelSigner) throws {
        guard preparation == nil, channel == nil, !closed, current() else { throw RemoteChannelError.staleLink }
        membershipHead = log.head()
        membershipLog = log.snapshot()
        preparation = Task { [weak self] in
            do {
                try await signer.prepare(isCurrent: { self?.current() == true && self?.closed == false },
                    stageChanged: { [weak self] stage in
                        guard let self, !closed, current() else { return }
                        authorizationChanged(stage)
                    })
                guard let self, !Task.isCancelled, !closed, current() else { return }
                preparation = nil
                handshakeStarted()
                guard !closed, current() else { return }
                Log.info("[R9] Opening encrypted channel to \(context.device) with membership seq \(log.head().seq)")
                channel = try router.open(hostID: context.device, identity: identity, log: log,
                    verifierGate: verifierGate,
                    sign: { [weak self] request in
                        try await signer.sign(request, isCurrent: { self?.current() == true && self?.closed == false })
                    }, observe: { [weak self] event in self?.observe(event) })
            } catch {
                guard let self, !closed, current() else { return }
                preparation = nil
                if let failure = error as? RemoteOwnerAuthenticationError {
                    Log.warn("[R9] Owner authentication stopped before channel init: \(failure.rawValue)")
                }
                finish(Self.connectionFailureMessage(error), kind: Self.failureKind(error))
            }
        }
    }

    func receive(_ bytes: Data) {
        guard !closed, current() else { return }
        router.receive(bytes, generation: generation)
    }

    func hasLiveVerifierReport(in gate: RemoteVerifierSigningGate, requirement: VerifierRequirement?) -> Bool {
        guard isCurrent, let membershipLog, (try? gate.requireMembership(membershipLog)) != nil else { return false }
        return channel?.hasLiveVerifierReport(hostID: context.device, in: gate, requirement: requirement) == true
    }

    func matchesOutcomeNotification(_ notification: OutcomePushHint) -> Bool {
        guard isCurrent, let membershipLog else { return false }
        return notification.matches(membershipLog)
    }

    func send(_ message: AstationMessage) -> Bool {
        guard !closed, current(), let channel, channel.phase == .ready, message.isPrivateAgentTraffic,
              let bytes = try? JSONEncoder().encode(message), let json = String(data: bytes, encoding: .utf8) else { return false }
        do { try channel.perform(.message(json)); return true }
        catch { return false }
    }

    /// Unlock custody's `unlock_get` and `unlock_answer`, to a host whose welcome lists `host.unlock`.
    func sendUnlock(_ operation: RemoteAgentOperation) -> Bool {
        guard !closed, current(), let channel, channel.phase == .ready, channel.advertises("host.unlock") == true else { return false }
        switch operation {
        case .unlockGet, .unlockAnswer:
            guard let id = try? channel.perform(operation) else { return false }
            unlockOperations.insert(id, now: ProcessInfo.processInfo.systemUptime)
            return true
        default: return false
        }
    }

    /// K rotation v2's `key_get` and `key_put`, to a host whose welcome lists `host.keys`: the operation's id.
    func sendKeys(_ operation: RemoteAgentOperation) -> String? {
        guard !closed, current(), let channel, channel.phase == .ready, channel.advertises("host.keys") == true else { return nil }
        switch operation {
        case .keyGet, .keyPut:
            guard let id = try? channel.perform(operation) else { return nil }
            keyOperations.insert(id, now: ProcessInfo.processInfo.systemUptime)
            return id
        default: return nil
        }
    }

    func sendHostWork(_ json: String) -> Bool {
        guard !closed, current(), let channel, channel.phase == .ready else { return false }
        do { try channel.perform(.message(json)); return true }
        catch { return false }
    }

    func requestMessagingKey() async throws -> RemotePairingHostKey {
        guard isCurrent, keyRequest == nil, channel?.phase == .ready else { throw RemoteChannelError.staleLink }
        let id = UUID().uuidString.lowercased()
        let message = #"{"type":"session","data":{"v":1,"op":"host_enc_key_get","id":"\#(id)"}}"#
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    self?.finishKeyRequest(id, .failure(URLError(.timedOut)))
                }
                keyRequest = (id, reply, timer)
                if !sendHostWork(message) { finishKeyRequest(id, .failure(RemoteChannelError.staleLink)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishKeyRequest(id, .failure(CancellationError())) }
        }
    }

    private func finishKeyRequest(_ id: String, _ result: Result<RemotePairingHostKey, Error>) {
        guard let pending = keyRequest, pending.id == id else { return }
        keyRequest = nil
        pending.timer.cancel()
        pending.reply.resume(with: result)
    }

    func refreshControlRecords() {
        guard !closed, current() else { return }
        controlCarriage?.refresh()
    }

    /// Ends the item requests the host hasn't answered.
    func tick() { items?.tick() }

    func disconnect(sendClose: Bool = true) {
        guard !closed else { return }
        closed = true
        messagingQuery.reset()
        if let pending = keyRequest { finishKeyRequest(pending.id, .failure(RemoteChannelError.staleLink)) }
        preparation?.cancel(); preparation = nil
        controlCarriage?.disconnect(); controlCarriage = nil
        items?.disconnected(); items = nil
        let wasWelcomed = welcomeReceivedAt != nil
        welcomeReceivedAt = nil
        if !sendClose { queue.drain() }
        else if current(), let channel { queue.finish(with: RemoteChannelEnvelope.close(route: channel.route)) }
        else { queue.disconnect() }
        router.linkLost()
        channel = nil
        if wasWelcomed { NotificationCenter.default.post(name: Self.messagingConnectionChanged, object: self) }
    }

    enum UnlockEvent {
        case ready
        case message(op: String, json: String)
    }

    enum KeyEvent {
        case ready
        case reply(RemoteKeyCustodian.Reply)
        case refused(re: String, code: String)
    }

    private func observe(_ event: RemoteAgentChannel.Event) {
        guard !closed, current() else { return }
        switch event {
        case .ready(let info):
            guard info.revision == 9, info.clientKind == "native", info.accountId == context.account,
                  info.atemDeviceId == context.device else { finish("Upgrade Atem to a supported r9 build.", kind: .unsupported); return }
            if let membershipHead, info.head.seq > membershipHead.seq {
                refresh(head: info.head); return
            }
            guard let membershipLog else { finish("Account membership is unavailable."); return }
            Log.info("[R9] Encrypted channel to \(context.device) ready; local membership seq \(membershipLog.head().seq), host seq \(info.head.seq)")
            welcomeReceivedAt = Date()
            let items = RemoteHostItems(host: RemoteWorkHost(account: info.accountId, device: info.atemDeviceId, trust: info.hostTrustGen)) {
                [weak self] operation in
                guard let self, !closed, current(), let channel else { throw RemoteChannelError.staleLink }
                return try channel.perform(operation)
            }
            items.onChanged = activityChanged
            self.items = items
            welcomed(.authenticatedWelcome(info))
            NotificationCenter.default.post(name: Self.messagingConnectionChanged, object: self)
            if !closed, current() {
                let carriage = RemoteControlCarriage(log: membershipLog, hostID: context.device,
                    records: { [signedHostControls] in try signedHostControls?(membershipLog) ?? [] }, send: { [weak self] operation in
                        guard let self, !closed, current(), let channel else { throw RemoteChannelError.staleLink }
                        return try channel.perform(operation)
                    }, failed: { [weak self] in
                        self?.finish("The signed device list or a saved host stop could not be delivered. Reconnect to retry.")
                    })
                controlCarriage = carriage
                carriage.welcomed(info)
            }
            if !closed, current(), unlockAllowed(features: info.features) { _ = unlockEvent(.ready) }
            if !closed, current(), keysAllowed(features: info.features) { keyEvent(.ready) }
        case .update(let update):
            if controlCarriage?.receiveVerified(update) == true { return }
            if items?.receive(update) == true { return }
            switch update {
            case .family(let family, let op, let json) where family == "session" && op == "host_work_result":
                _ = hostWorkEvent(json)
            case .family("session", let op?, let json) where op == "unlock_pending" || op == "unlock_result":
                if let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   let re = (root["data"] as? [String: Any])?["re"] as? String { _ = unlockOperations.remove(re) }
                _ = unlockEvent(.message(op: op, json: json))
            case .family("session", let op?, _) where op == "key_info" || op == "key_put_result":
                guard let reply = try? RemoteKeyCustodian.Reply.read(update) else {
                    Log.warn("[Keys] \(context.device) sent an unreadable \(op)"); return
                }
                switch reply {
                case .info(let info): _ = keyOperations.remove(info.re)
                case .result(let result): _ = keyOperations.remove(result.re)
                }
                keyEvent(.reply(reply))
            case .error(let code, let re?, _, _) where keyOperations.contains(re):
                _ = keyOperations.remove(re)
                keyEvent(.refused(re: re, code: code))
            case .error(let code, let re?, _, _) where unlockOperations.contains(re):
                _ = unlockOperations.remove(re)
                Log.warn("[Custody] \(context.device) refused an unlock operation (\(code))")
            case let .hostSendersStatus(re, state):
                if messagingQuery.finish(id: re, state: state) {
                    NotificationCenter.default.post(name: Self.messagingConnectionChanged, object: self)
                }
            case .family("session", "host_enc_key", let json):
                if let pending = keyRequest,
                   let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   (root["data"] as? [String: Any])?["re"] as? String == pending.id {
                    finishKeyRequest(pending.id, Result { try RemotePairingHostKey(sessionReply: json, requestID: pending.id) })
                }
            case .error(_, let re?, _, _) where keyRequest?.id == re:
                finishKeyRequest(re, .failure(RemoteChannelError.staleLink))
            case .error(_, let re?, _, _) where messagingQuery.phase == .waiting(re):
                messagingQuery.finish(id: re, state: nil)
                NotificationCenter.default.post(name: Self.messagingConnectionChanged, object: self)
            case .session(_, _, _, let json), .family(_, _, let json), .error(_, _, _, let json):
                if case .error = update, hostWorkEvent(json) { return }
                guard let message = try? AstationMessage.decodePacket(Data(json.utf8)) else {
                    finish("Atem sent an invalid r9 application message."); return
                }
                receiveMessage(message)
            case .fenced:
                finish("Atem revoked or reset this channel. Reconnect to verify current membership.")
            case .membershipHead(_, let head, _):
                if let relation = try? membershipLog?.relation(head: head), relation == .same || relation == .hostBehind { return }
                if head != membershipHead { refresh(head: head) }
            default: break
            }
        case .closed(let error):
            Log.warn("[R9] Channel to \(context.device) closed: \(error.map { String(describing: $0) } ?? "no error")")
            let kind = Self.failureKind(error)
            finish(kind == .unsupported ? "Upgrade Atem to a supported r9 build."
                : Self.connectionFailureMessage(error), kind: kind, sendClose: false)
        default: break
        }
    }

    static func failureKind(_ error: Error?) -> AtemSessionClient.ChannelFailure {
        if let error = error as? AtemError, case .Refused(let code, _, _, _) = error, code == "unsupported_version" { return .unsupported }
        if error is RemoteOwnerAuthenticationError || error as? RemoteRecoveryError == .confirmationRequired { return .confirmation }
        return .error
    }

    static func connectionFailureMessage(_ error: Error?) -> String {
        if let waiting = RemoteHostRecoveryWait.message(for: error) { return waiting }
        if let error = error as? AtemError, case .Invalid(_, let detail) = error {
            return "Atem sent a message this Astation can't read (\(detail)). Update Astation and Atem to matching versions, then retry."
        }
        if let error = error as? AtemError, case .Channel(let code, _) = error, code == "stale_target" {
            return "Check that this is the paired Atem host. Run atem status on that host. If it has no pinned device list, run atem pair verify, then retry the connection."
        }
        if let error = error as? AtemError, case .Custody(let code, let detail, _) = error {
            return code == "cancelled" ? "The unlock was cancelled."
                : detail.isEmpty ? "The host's key custody refused this (\(code))." : "The host's key custody refused this: \(detail)"
        }
        if let error = error as? RemoteOwnerAuthenticationError {
            switch error {
            case .notForeground:
                return "Bring Astation to the foreground, then retry. The encrypted connection has not started."
            case .denied:
                return "Touch ID or password confirmation was not completed. Retry to confirm access."
            case .expired:
                return "Your owner confirmation expired. Retry to confirm access."
            case .cancelled, .invalidated, .staleContext:
                return "Connection confirmation was interrupted. Retry to confirm access."
            }
        }
        if error as? RemoteRecoveryError == .confirmationRequired {
            return "Open Astation and confirm with Touch ID or your password, then retry the connection."
        }
        if error as? RemoteChannelError == .deadlineExceeded {
            return "The encrypted r9 connection timed out. Retry the connection."
        }
        return "The encrypted r9 channel closed. Retry the connection to verify current account access."
    }

    private func refresh(head: LogHead) {
        finish("Account membership changed. Verifying the signed update before reconnecting.")
        refreshMembership(head)
    }

    private func finish(_ message: String, kind: AtemSessionClient.ChannelFailure = .error, sendClose: Bool = true) {
        guard !closed else { return }
        Log.warn("[R9] Channel to \(context.device) ended: \(message)")
        disconnect(sendClose: sendClose)
        failed(message, kind)
    }
}

extension AstationR9Connection {
    /// Sent `unlock_get` and `unlock_answer` ids awaiting their reply, so a refusal is read as custody's.
    /// A host answers at once; ids it never answers leave after the custodian's answer memory, and at
    /// most `limit` are kept, the oldest leaving first.
    @MainActor
    struct UnlockOperations {
        static let limit = 64
        static let lifetime = RemoteUnlockCustodian.memory
        private var sent: [String: TimeInterval] = [:]

        var count: Int { sent.count }

        func contains(_ id: String) -> Bool { sent[id] != nil }

        mutating func insert(_ id: String, now: TimeInterval) {
            sent = sent.filter { now - $0.value < Self.lifetime }
            if sent[id] == nil, sent.count >= Self.limit,
               let oldest = sent.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key {
                sent[oldest] = nil
            }
            sent[id] = now
        }

        mutating func remove(_ id: String) -> Bool { sent.removeValue(forKey: id) != nil }
    }
}

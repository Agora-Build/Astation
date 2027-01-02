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

    var advertisesKeys: Bool { isCurrent && channel?.advertises("host.keys") == true }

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
    /// The host's own report of its lock, from its welcome and each `cred_changed`.
    private(set) var hostCred: CredState?
    private let credChanged: () -> Void
    private(set) var hostLoad: HostLoad?
    private let loadChanged: () -> Void
    private var lockOperations = UnlockOperations()
    /// The host's messages and tasks, from its welcome until the channel closes.
    private(set) var items: RemoteHostItems?
    private let activityChanged: (AtemClient.ActivityEntry) -> Void
    private var offersSchedules = false
    private let scheduleChanged: (ScheduleInfo) -> Void
    /// The host's shell commands, which outlive this connection.
    private let commands: () -> AtemSessionCommands?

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
         credChanged: @escaping () -> Void = {},
         loadChanged: @escaping () -> Void = {},
         activityChanged: @escaping (AtemClient.ActivityEntry) -> Void = { _ in },
         scheduleChanged: @escaping (ScheduleInfo) -> Void = { _ in },
         commands: @escaping () -> AtemSessionCommands? = { nil },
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
        self.credChanged = credChanged
        self.loadChanged = loadChanged
        self.activityChanged = activityChanged
        self.scheduleChanged = scheduleChanged
        self.commands = commands
        queue = RemoteSocketQueue(write: write, failed: { [weak self] _ in
            self?.finish("The r9 connection was interrupted. Reconnect to query pending requests.")
        })
        router = RemoteChannelRouter(generation: generation) { [weak self] bytes in
            guard let self, !self.closed, self.current() else { throw RemoteChannelError.staleLink }
            try self.queue.enqueue(bytes)
        }
    }

    /// `deviceCheck` remembers what the host's welcome says it reads (designs/groups §5.2). `quietly`: under the owner's
    /// confirmation of the try before, without asking again.
    func start(identity: ClientIdentity, log: MembershipLog, signer: AstationChannelSigner,
               deviceCheck: RemoteDeviceCheck? = nil, quietly: Bool = false) throws {
        guard preparation == nil, channel == nil, !closed, current() else { throw RemoteChannelError.staleLink }
        membershipHead = log.head()
        membershipLog = log.snapshot()
        preparation = Task { [weak self] in
            do {
                try await signer.prepare(isCurrent: { self?.current() == true && self?.closed == false }, quietly: quietly,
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
                    deviceCheck: deviceCheck,
                    sign: { [weak self] request in
                        try await signer.sign(request, isCurrent: { self?.current() == true && self?.closed == false }, quietly: quietly)
                    }, observe: { [weak self] event in self?.observe(event) })
            } catch {
                guard let self, !closed, current() else { return }
                preparation = nil
                if let failure = error as? RemoteOwnerAuthenticationError {
                    Log.warn("[R9] Owner authentication stopped before channel init: \(failure.rawValue)")
                }
                finish(Self.connectionFailureMessage(error, host: context.device), kind: Self.failureKind(error))
            }
        }
    }

    func receive(_ bytes: Data) {
        guard !closed, current() else { return }
        router.receive(bytes, generation: generation)
    }

    func send(_ message: AstationMessage) -> Bool {
        guard !closed, current(), let channel, channel.phase == .ready, message.isPrivateAgentTraffic,
              let bytes = try? JSONEncoder().encode(message), let json = String(data: bytes, encoding: .utf8) else { return false }
        do { try channel.perform(.message(json)); return true }
        catch { return false }
    }

    /// Whether `sendUnlock` reaches the host.
    var takesUnlocks: Bool { !closed && current() && channel?.phase == .ready && channel?.advertises("host.unlock") == true }

    /// Unlock custody's `unlock_get` and `unlock_answer`, to a host whose welcome lists `host.unlock`, and its
    /// `unlock_begin`: the operation's id.
    func sendUnlock(_ operation: RemoteAgentOperation) -> String? {
        guard takesUnlocks, let channel else { return nil }
        switch operation {
        case .unlockBegin where channel.advertises("host.creds") != true: return nil
        case .unlockGet, .unlockAnswer, .unlockBegin:
            guard let id = try? channel.perform(operation) else { return nil }
            unlockOperations.insert(id, now: ProcessInfo.processInfo.systemUptime)
            return id
        default: return nil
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

    /// `host_lock`, to a host whose welcome lists `host.creds`.
    func sendHostLock(_ lock: RemoteCredentialSigned) {
        guard !closed, current(), let channel, channel.phase == .ready, channel.advertises("host.creds") == true else { return }
        do {
            lockOperations.insert(try channel.perform(.hostLock(lock)), now: ProcessInfo.processInfo.systemUptime)
        } catch { Log.warn("[Custody] \(context.device) reads its lock from the Station: the channel didn't take it") }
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

    /// Agents' requests, on a host whose welcome lists `host.creds`.
    var requestItems: RemoteHostItems? { isCurrent && channel?.advertises("host.creds") == true ? items : nil }

    /// While the host has schedules for this Mac.
    var scheduleItems: RemoteHostItems? { isCurrent && offersSchedules ? items : nil }

    /// Ends the item requests the host hasn't answered.
    func tick() { items?.tick() }

    func disconnect(sendClose: Bool = true) {
        guard !closed else { return }
        closed = true
        if let pending = keyRequest { finishKeyRequest(pending.id, .failure(RemoteChannelError.staleLink)) }
        preparation?.cancel(); preparation = nil
        controlCarriage?.disconnect(); controlCarriage = nil
        items?.disconnected(); items = nil
        welcomeReceivedAt = nil
        if !sendClose { queue.drain() }
        else if current(), let channel { queue.finish(with: RemoteChannelEnvelope.close(route: channel.route)) }
        else { queue.disconnect() }
        router.linkLost()
        channel = nil
        if hostCred != nil { hostCred = nil; credChanged() }
        loaded(nil)
        commands()?.disconnected(self)
    }

    enum UnlockEvent {
        case ready
        case message(op: String, json: String)
        case refused(re: String, code: String)
    }

    enum KeyEvent {
        case ready
        case reply(RemoteKeyCustodian.Reply)
        case refused(re: String, code: String)
    }

    func observe(_ event: RemoteAgentChannel.Event) {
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
            items.onSchedule = scheduleChanged
            offersSchedules = info.features.contains("host.schedules") && info.permissions.contains("control")
            self.items = items
            let device = String(info.principal.dropFirst("member:".count))
            // Before the session client, which asks for receipts at once.
            commands()?.connected(self, runtime: info.runtimeGen,
                offered: info.features.contains("host.commands") && info.permissions.contains("control"),
                manages: membershipLog.member(deviceId: device)?.roles.contains("manage") == true)
            welcomed(.authenticatedWelcome(info))
            if !closed, current() {
                let carriage = RemoteControlCarriage(log: membershipLog, hostID: context.device,
                    send: { [weak self] operation in
                        guard let self, !closed, current(), let channel else { throw RemoteChannelError.staleLink }
                        return try channel.perform(operation)
                    }, failed: { [weak self] in
                        self?.finish("The signed device list could not be delivered. Reconnect to retry.")
                    })
                controlCarriage = carriage
                carriage.welcomed(info)
            }
            if !closed, current(), let cred = info.cred { reported(cred) }
            if !closed, current(), unlockAllowed(features: info.features) { _ = unlockEvent(.ready) }
            if !closed, current(), keysAllowed(features: info.features) { keyEvent(.ready) }
        case .update(let update):
            // A host held at a change its Atem doesn't know answers so and closes; nothing here asks it again.
            if case .error(_, _, _, let json) = update,
               let held = RemoteHostNeedsUpdate.message(errorJSON: json, host: context.device) { finish(held); return }
            if controlCarriage?.receiveVerified(update) == true { return }
            if items?.receive(update) == true { return }
            switch update {
            case .family(let family, let op, let json) where family == "session" && op == "host_work_result":
                _ = hostWorkEvent(json)
            case .family("session", let op?, let json) where op == "unlock_pending" || op == "unlock_result":
                if let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   let re = (root["data"] as? [String: Any])?["re"] as? String { _ = unlockOperations.remove(re) }
                _ = unlockEvent(.message(op: op, json: json))
            case .credChanged(let cred): reported(cred)
            case .family("session", let op, let json) where commands()?.receive(op: op, json: json) == true: break
            case .error(let code, let re?, let detail, _) where commands()?.refused(re: re, code: code, detail: detail) == true: break
            case .family("session", "load", let json): if let load = try? loadRead(messageJson: json) { loaded(HostLoad(load)) }
            case .family("session", "host_lock_result", let json):
                if let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   let re = (root["data"] as? [String: Any])?["re"] as? String { _ = lockOperations.remove(re) }
            case .error(let code, let re?, _, _) where lockOperations.contains(re):
                _ = lockOperations.remove(re)
                Log.warn("[Custody] \(context.device) refused a lock statement (\(code))")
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
                _ = unlockEvent(.refused(re: re, code: code))
            case .family("session", "host_enc_key", let json):
                if let pending = keyRequest,
                   let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   (root["data"] as? [String: Any])?["re"] as? String == pending.id {
                    finishKeyRequest(pending.id, Result { try RemotePairingHostKey(sessionReply: json, requestID: pending.id) })
                }
            case .error(_, let re?, _, _) where keyRequest?.id == re:
                finishKeyRequest(re, .failure(RemoteChannelError.staleLink))
            case .session(_, _, _, let json), .family(_, _, let json), .error(_, _, _, let json):
                if case .error = update, hostWorkEvent(json) { return }
                guard let message = try? AstationMessage.decodePacket(Data(json.utf8)) else {
                    // An op this build doesn't read, such as one a newer Atem adds, is left out as on the phones.
                    if case .family("session", let op, _) = update {
                        Log.warn("[R9] \(context.device) sent a session message this Astation doesn't read (\(op ?? "no op"))")
                        return
                    }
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
                : Self.connectionFailureMessage(error, host: context.device), kind: kind, sendClose: false)
        default: break
        }
    }

    private func reported(_ cred: CredState) {
        guard cred != hostCred else { return }
        hostCred = cred
        credChanged()
    }

    func loaded(_ load: HostLoad?) {
        guard load != hostLoad else { return }
        hostLoad = load
        loadChanged()
    }

    static func failureKind(_ error: Error?) -> AtemSessionClient.ChannelFailure {
        if let error = error as? AtemError, case .Refused(let code, _, _, _) = error, code == "unsupported_version" { return .unsupported }
        if error is RemoteOwnerAuthenticationError || error as? RemoteRecoveryError == .confirmationRequired { return .confirmation }
        if RemoteHostBusy.refused(error) { return .busy }
        return .error
    }

    static func connectionFailureMessage(_ error: Error?, host: String = "This host") -> String {
        if let waiting = RemoteHostRecoveryWait.message(for: error) { return waiting }
        if let held = RemoteHostNeedsUpdate.message(for: error, host: host) { return held }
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

extension AstationR9Connection: AtemSessionCommandLink {
    private func ready() throws -> RemoteAgentChannel {
        guard isCurrent, let channel else { throw RemoteChannelError.staleLink }
        return channel
    }
    func commandsOnRequest() throws -> any CommandRequestProtocol { try ready().commandsOnRequest() }
    func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        try ready().commandRunRequest(session: session, text: text)
    }
    func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol {
        try ready().chatCommandRequest(session: session, text: text)
    }
    func perform(_ operation: RemoteAgentOperation) throws -> String { try ready().perform(operation) }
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

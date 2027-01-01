import AstationRemote
import AtemClient
import Foundation

struct RemoteTerminalConnection: Hashable {
    let clientId: String
    let connectionId: String
}

struct AtemSessionContext: Equatable {
    let route: RemoteTerminalConnection
    let account: String
    let device: String
    let pairingSession: String
    let transportGeneration: String

    init(route: RemoteTerminalConnection, account: String, device: String, pairingSession: String,
         transportGeneration: String? = nil) {
        self.route = route
        self.account = account
        self.device = device
        self.pairingSession = pairingSession
        self.transportGeneration = transportGeneration ?? route.connectionId
    }
}

/// Presentation and durable request state for an authenticated r9 channel.
/// This adapter never opens a plaintext session or negotiates an older protocol.
final class AtemSessionClient {
    enum Phase: Equatable { case offline, connecting, reconnecting, ready, failed }
    /// Why a channel ended: the owner's confirmation never completing leaves the host as it was, and a host that was `busy`
    /// is tried again.
    enum ChannelFailure: Equatable { case error, unsupported, confirmation, busy }
    private enum WelcomeFailure: Error {
        enum Field: String {
            case account = "account_id", device = "atem_device_id", clientKind = "client_kind"
            case permissions, authorization = "authorization_ms_left", hostError = "host_error"
        }
        case invalid(Field)
        case trustRollback(received: UInt64, minimum: UInt64)
        case storage

        var diagnostic: String {
            switch self {
            case .invalid(let field): return "welcome.\(field.rawValue)"
            case .trustRollback(let received, let minimum):
                return "welcome.host_trust_gen_rollback received=\(received) minimum=\(minimum)"
            case .storage: return "welcome.journal_storage"
            }
        }

        var message: String {
            switch self {
            case .invalid(let field):
                return "Atem's session welcome failed validation (\(field.rawValue)). Reconnect the verified Atem."
            case .trustRollback(let received, let minimum):
                return "Atem reported an older trust generation (\(received); previously accepted \(minimum)). Resolve its trust state before reconnecting."
            case .storage:
                return "Could not save the session's verification state. Check this Mac's local storage before reconnecting."
            }
        }
    }
    struct ConnectionStatus: Equatable {
        let phase: Phase
        let message: String
        let hasRegistrySnapshot: Bool
        let canReconnect: Bool
        let unsupportedVersion: Bool
        var confirmationIncomplete = false
    }
    private(set) var phase: Phase = .offline
    static let viewing = "Viewing. Select a session and take control explicitly."
    private(set) var status = "Connect a verified Atem to use sessions."
    private(set) var context: AtemSessionContext?
    private(set) var welcome: AtemSessionMessage?
    private(set) var features: Set<String> = []
    private(set) var unsupportedVersion = false
    private var confirmationFailed = false
    private(set) var registry: [String: AtemSessionDescriptor] = [:]
    private(set) var latestReceipt: AtemSessionReceipt?
    private(set) var approvals: [String: AtemApprovalRequest] = [:]
    private var reportedSeen: Set<String> = []
    private(set) var closedApprovals: [String: String] = [:]
    private(set) var approvalRules: [String: [AtemApprovalRule]] = [:]
    private var regrantedAfterRevoke: Set<String> = []
    var approvalActivities: [AtemApprovalActivity] { canReviewApprovals ? chat.activities : [] }
    var onChange: (() -> Void)?
    /// Counts what `onChange` reported, so a view knows there is something new to read here.
    private(set) var changes: UInt64 = 0
    var onDiagnostic: ((String) -> Void)?

    private struct Pending {
        let message: AtemSessionMessage
        let sent: TimeInterval
        let previousDeadline: TimeInterval?
        let owner: String
        var mayAdoptControl = true
    }
    private struct Lease {
        let target: AtemSessionTarget
        let epoch: UInt64
        let deadline: TimeInterval
        let renewAt: TimeInterval
        let owner: String
    }
    private let currentContext: () -> AtemSessionContext?
    private let sendMessage: (AtemSessionMessage, RemoteTerminalConnection) -> Bool
    private let reconnectTransport: (AtemSessionContext) -> Bool
    private let now: () -> TimeInterval
    private let makeID: () -> String
    private let sendChat: (AgentChatWire, RemoteTerminalConnection) -> Bool
    private let openChannel: (AtemSessionContext) -> Void
    private let closeChannel: (AtemSessionContext) -> Void
    private var connectingSince: TimeInterval = 0
    private var awaitingChannelAuthorization = false
    private var retriedAfterVerification = false
    /// How often in a row the host answered `busy` in place of a welcome, and when it is tried again.
    private var busy: (refusals: Int, retryAt: TimeInterval?) = (0, nil)
    /// The channel that opens now follows one the host was too busy for, so the owner isn't asked again.
    var retriesBusyHost: Bool { busy.refusals > 0 }
    private lazy var chat = AtemSessionChat(now: now, features: { [weak self] in self?.features ?? [] }) { [weak self] message in
        guard let self, let context = self.context, context == self.currentContext(),
              message.binding?.attachment_gen == self.welcome?.attachment_gen else { return false }
        return self.sendChat(message, context.route)
    }
    let journal: AtemSessionJournal
    private let files: ChatFileSender?
    /// Whether a message sent with files may leave this device in control: only while its chat is in front.
    var keepsControl: (AtemSessionTarget) -> Bool = { _ in true }
    private var pending: [String: Pending] = [:]
    /// Who waits to hear what became of Send Anyway.
    private var anyways: [AtemSessionTarget: (since: TimeInterval, done: (Anyway?) -> Void)] = [:]
    private var leases: [String: Lease] = [:]
    private var highestLeaseEpoch: [String: UInt64] = [:]
    private var revokedLeaseEpoch: [String: UInt64] = [:]
    private var authorizationDeadline: TimeInterval = 0
    private(set) var runtimeEpoch: UInt64?
    private var runtimeGeneration: String?
    private(set) var sequence: UInt64?
    private var resyncing = true
    private let observeAllChats: Bool
    private var selectedChat: AtemSessionTarget?
    /// Whether a discussion on the iPhone is or was about a chat. It is followed while another one is open too: the
    /// discussion waits for its answers.
    var isDiscussed: (AtemSessionTarget) -> Bool = { _ in false }
    private var tombstones: [String: Set<String>] = [:]
    private var started = false
    private var lastReceiptQuery: TimeInterval = 0
    var hasRegistrySnapshot: Bool { phase == .ready && !resyncing }
    var connectionStatus: ConnectionStatus {
        ConnectionStatus(phase: phase, message: status, hasRegistrySnapshot: hasRegistrySnapshot,
            canReconnect: phase == .failed && context != nil && context == currentContext() && !journal.loadFailed,
            unsupportedVersion: unsupportedVersion, confirmationIncomplete: phase == .failed && confirmationFailed)
    }
    var canReviewApprovals: Bool {
        hasRegistrySnapshot && context == currentContext() && now() < authorizationDeadline
            && welcome?.permissions?.contains("control") == true
    }

    /// The host takes a task from this device for this running agent. That needs no lease, unlike a prompt.
    func canSendTask(_ target: AtemSessionTarget) -> Bool {
        canReviewApprovals && features.contains("host.work") && registry[target.session_id]?.state == "running"
            && self.target(sessionId: target.session_id, process: target.process_gen) == target
    }

    init(context: @escaping () -> AtemSessionContext?,
         send: @escaping (AtemSessionMessage, RemoteTerminalConnection) -> Bool,
         journal: AtemSessionJournal = AtemSessionJournal(),
         makeID: @escaping () -> String = { UUID().uuidString.lowercased() },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         observeAllChats: Bool = true,
         files: ChatFileSender? = nil,
         reconnect: @escaping (AtemSessionContext) -> Bool = { _ in false },
         sendChat: @escaping (AgentChatWire, RemoteTerminalConnection) -> Bool = { _, _ in false },
         openChannel: @escaping (AtemSessionContext) -> Void,
         closeChannel: @escaping (AtemSessionContext) -> Void = { _ in }) {
        currentContext = context
        sendMessage = send
        reconnectTransport = reconnect
        self.journal = journal
        self.now = now
        self.observeAllChats = observeAllChats
        self.files = files
        self.makeID = makeID
        self.sendChat = sendChat
        self.openChannel = openChannel
        self.closeChannel = closeChannel
    }

    func start() { started = true; connectionChanged() }

    func connectionChanged() {
        guard started else { return }
        let current = currentContext()
        guard current != context else { return }
        let previous = context
        context = current
        if let previous { closeChannel(previous) }
        clearAttachment()
        phase = current == nil ? .offline : .connecting
        status = current == nil ? "Atem is offline. Unconfirmed requests will only be queried, never replayed."
            : "Opening an encrypted r9 channel..."
        guard let current else { changed(); return }
        guard !journal.loadFailed else {
            fail("Session recovery metadata is unreadable. Remote control is disabled."); changed(); return
        }
        connectingSince = now()
        openChannel(current)
        changed()
    }

    /// Verification changes require a new encrypted channel; no plaintext hello is sent.
    func verificationDidComplete(context verified: AtemSessionContext) {
        guard welcome == nil, [.connecting, .failed].contains(phase),
              context == verified, verified == currentContext(), !journal.loadFailed, !retriedAfterVerification else { return }
        retriedAfterVerification = true
        busy = (0, nil)
        closeChannel(verified)
        phase = .connecting
        connectingSince = now()
        openChannel(verified)
    }

    func channelFailed(_ text: String, kind: ChannelFailure = .error) {
        guard context == currentContext() else { return }
        if kind == .unsupported { failUnsupportedVersion(); return }
        if kind == .busy, phase == .connecting, busy.refusals + 1 < RemoteHostBusy.limit {
            busy = (busy.refusals + 1, now() + RemoteHostBusy.pause())
            return
        }
        fail(text)
        confirmationFailed = kind == .confirmation
        changed()
    }

    func channelAuthorizationStarted(context preparing: AtemSessionContext, waitingForForeground: Bool = false) {
        guard phase == .connecting, context == preparing, preparing == currentContext() else { return }
        awaitingChannelAuthorization = true
        status = waitingForForeground
            ? "Open Astation to confirm access. The session will connect automatically."
            : "Confirm access with Touch ID or your password..."
        changed()
    }

    func channelHandshakeStarted(context prepared: AtemSessionContext) {
        guard phase == .connecting, awaitingChannelAuthorization,
              context == prepared, prepared == currentContext() else { return }
        awaitingChannelAuthorization = false
        connectingSince = now()
        status = "Opening an encrypted r9 channel..."
        changed()
    }

    func channelMembershipRefreshed(context refreshed: AtemSessionContext,
                                   reopenChannel: ((AtemSessionContext) -> Void)? = nil) {
        guard [.connecting, .ready, .failed].contains(phase),
              context == refreshed, refreshed == currentContext(), !journal.loadFailed else { return }
        reopenVerifiedChannel(refreshed, message: "Account membership changed; opening a fresh encrypted r9 channel...",
            open: reopenChannel ?? openChannel)
    }

    func retryFailedChannel() {
        guard connectionStatus.canReconnect, !unsupportedVersion, let context else { return }
        reopenVerifiedChannel(context, message: "Opening an encrypted r9 channel...", open: openChannel)
    }

    private func reopenVerifiedChannel(_ context: AtemSessionContext, message: String, open: (AtemSessionContext) -> Void) {
        closeChannel(context)
        clearAttachment()
        retriedAfterVerification = true
        phase = .connecting
        status = message
        connectingSince = now()
        open(context)
        changed()
    }

    /// Only the shared r9 verifier's welcome may enter here, never a socket's decoded JSON.
    func channelWelcomed(_ message: AtemSessionMessage, from source: RemoteTerminalConnection) {
        guard phase == .connecting, context?.route == source, context == currentContext() else { return }
        do {
            try message.validate()
            guard message.revision == AtemSessionWire.revision else { failUnsupportedVersion(); return }
            try acceptWelcome(message)
        } catch let error as WelcomeFailure { fail(error.message) }
        catch { fail("Atem's encrypted welcome failed validation. Reconnect or verify this host with r9.") }
        changed()
    }

    private func clearAttachment() {
        selectedChat = nil
        awaitingChannelAuthorization = false
        retriedAfterVerification = false
        busy = (0, nil)
        chat.reset(sendClose: false)
        endAnyways()
        approvalRules = [:]
        regrantedAfterRevoke = []
        welcome = nil
        features = []
        unsupportedVersion = false
        registry = [:]
        approvals = [:]
        reportedSeen = []
        closedApprovals = [:]
        latestReceipt = nil
        leases = [:]
        highestLeaseEpoch = [:]
        revokedLeaseEpoch = [:]
        pending = [:]
        sequence = nil
        runtimeEpoch = nil
        runtimeGeneration = nil
        tombstones = [:]
        resyncing = true
        authorizationDeadline = 0
    }

    private func reconnect() {
        guard let context, context == currentContext(), !journal.loadFailed else { return }
        clearAttachment()
        closeChannel(context)
        phase = .reconnecting
        status = "Session reset; reconnecting..."
        changed()
        if !reconnectTransport(context) {
            fail("Session reset. Reconnect this Atem to open a fresh session connection.")
            changed()
        }
    }

    func reconnectForHostWorkRecovery() {
        guard phase == .ready else { return }
        reconnect()
    }

    func target(sessionId: String, process: String) -> AtemSessionTarget? {
        guard phase == .ready, context == currentContext(), now() < authorizationDeadline, !resyncing,
              let context, let welcome, let trust = welcome.host_trust_gen,
              let descriptor = registry[sessionId], descriptor.process_gen == process, descriptor.state != "removed" else { return nil }
        return AtemSessionTarget(account_id: context.account, atem_device_id: context.device,
                                 host_trust_gen: trust, session_id: sessionId, process_gen: process)
    }

    /// The agent with the process it has now.
    func target(of agent: String) -> AtemSessionTarget? { registry[agent].flatMap { target(sessionId: agent, process: $0.process_gen) } }

    func binding(for target: AtemSessionTarget, mutation: Bool, owner: String = "native") -> AtemSessionBinding? {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen),
              let attachment = welcome?.attachment_gen else { return nil }
        if mutation {
            guard welcome?.permissions?.contains("control") == true, registry[target.session_id]?.state == "running",
                  let lease = leases[target.session_id], lease.target == target, lease.owner == owner, now() < lease.deadline else { return nil }
            return AtemSessionBinding(target: target, attachment_gen: attachment, lease_epoch: lease.epoch)
        }
        return AtemSessionBinding(target: target, attachment_gen: attachment)
    }

    func controls(_ target: AtemSessionTarget) -> Bool { binding(for: target, mutation: true) != nil }
    func controlOwner(for target: AtemSessionTarget) -> String? {
        guard let lease = leases[target.session_id], lease.target == target, now() < lease.deadline else { return nil }
        return lease.owner
    }
    func controlDeadline(for target: AtemSessionTarget) -> TimeInterval? { leases[target.session_id]?.deadline }

    /// A message can go to this agent now, without taking control of it first.
    func takesMessages(_ target: AtemSessionTarget) -> Bool {
        registry[target.session_id]?.capabilities.contains("chat-v1") == true && canReviewApprovals
            && (controls(target) || features.contains("chat.send_acquire")) && controlOwner(for: target).map { $0 == "native" } != false
    }

    func acquiring(_ target: AtemSessionTarget) -> Bool {
        pending.values.contains { $0.message.op == "acquire" && $0.message.binding?.target == target }
    }

    @discardableResult
    func acquire(_ target: AtemSessionTarget, takeover: Bool = true, owner: String = "native") -> Bool {
        guard pending.count < 64, welcome?.permissions?.contains("control") == true, let binding = binding(for: target, mutation: false),
              registry[target.session_id]?.state == "running", !acquiring(target),
              controlOwner(for: target).map({ $0 == owner }) != false,
              !otherOwnerPending(target, owner: owner) else { return false }
        if let old = leases[target.session_id], now() >= old.deadline {
            leases.removeValue(forKey: target.session_id)
            pending = pending.filter { $0.value.message.binding?.target != target || !["acquire", "renew"].contains($0.value.message.op) }
        }
        var message = AtemSessionMessage(op: "acquire")
        message.binding = binding
        message.takeover = takeover
        _ = request(message, deadline: leases[target.session_id]?.deadline, owner: owner)
        status = "Requesting control of this session..."
        changed()
        return true
    }

    @discardableResult
    func release(_ target: AtemSessionTarget, owner: String = "native") -> Bool {
        guard controlOwner(for: target).map({ $0 == owner }) != false else { return false }
        let binding = binding(for: target, mutation: true, owner: owner)
        if leases[target.session_id]?.target == target { leases.removeValue(forKey: target.session_id) }
        pending = pending.filter { $0.value.owner != owner || $0.value.message.binding?.target != target
            || !["acquire", "renew"].contains($0.value.message.op) }
        // Keep receipt recovery, but a reply to a closed/backgrounded view
        // must never restore its authority.
        for (id, operation) in pending where operation.owner == owner && operation.message.binding?.target == target {
            pending[id]?.mayAdoptControl = false
        }
        var sent = false
        if let binding {
            var message = AtemSessionMessage(op: "release")
            message.binding = binding
            sent = request(message, owner: owner)
        }
        status = binding != nil && !sent ? "Viewing. Atem may retain control until the lease expires." : "Viewing. Control has been released."
        changed()
        return sent
    }

    func releaseAll() {
        let targets = Set(leases.values.filter { $0.owner == "native" }.map(\.target)
            + pending.values.filter { $0.owner == "native" }.compactMap { $0.message.binding?.target })
        for target in targets { release(target) }
    }

    private func otherOwnerPending(_ target: AtemSessionTarget, owner: String) -> Bool {
        pending.values.contains { $0.mayAdoptControl && $0.owner != owner && $0.message.binding?.target == target
            && ($0.message.op == "acquire" || ($0.message.op == "submit" && $0.message.kind == "prompt")) }
    }

    @discardableResult
    func renew(_ target: AtemSessionTarget, owner: String = "native") -> Bool {
        guard let binding = binding(for: target, mutation: true, owner: owner),
              !pending.values.contains(where: { $0.message.op == "renew" && $0.message.binding?.target == target }),
              let deadline = leases[target.session_id]?.deadline else { return false }
        var message = AtemSessionMessage(op: "renew")
        message.binding = binding
        _ = request(message, deadline: deadline, owner: owner)
        return true
    }

    /// A host listing `session.model` switches only to a name in the session's `models`, under the
    /// held lease and never mid-turn; it also refuses while an approval is open.
    func canSubmitModel(_ target: AtemSessionTarget, model: String? = nil, owner: String = "native") -> Bool {
        guard features.contains("session.model"), target == self.target(sessionId: target.session_id, process: target.process_gen),
              let descriptor = registry[target.session_id], descriptor.state == "running", !["working", "waiting"].contains(descriptor.activity),
              let models = descriptor.models, models.count > 1 else { return false }
        return model.map(models.contains) != false
    }

    /// One of a message's file operations, sent without the lease: its ID, or nil when it can't go now.
    @discardableResult
    func sendFile(_ op: String, to target: AtemSessionTarget, _ fill: (inout AtemSessionMessage) -> Void) -> String? {
        guard op == "file_get" || welcome?.permissions?.contains("control") == true,
              let binding = binding(for: target, mutation: false) else { return nil }
        var message = AtemSessionMessage(op: op)
        message.binding = binding
        fill(&message)
        let id = makeID()
        guard deliver(message, id: id) else { pending.removeValue(forKey: id); return nil }
        return id
    }

    /// `text` is the prompt, or the model name for `model`. `files` are already on the host. `again` sends a request
    /// that got no answer once more; the host answers the same request with its first receipt. `command` is the owner's yes
    /// to a prompt that is a shell command.
    @discardableResult
    func submit(_ target: AtemSessionTarget, kind: String, text: String? = nil, files: [String] = [], command: CredSigned? = nil,
                requestID: String = UUID().uuidString.lowercased(), takeover: AtemSessionController? = nil,
                again: Bool = false, owner: String = "native") -> String? {
        guard pending.count < 64, welcome?.permissions?.contains("control") == true,
              registry[target.session_id]?.state == "running", ["prompt", "interrupt", "stop", "model"].contains(kind),
              kind != "model" || canSubmitModel(target, model: text ?? "", owner: owner),
              controlOwner(for: target).map({ $0 == owner }) != false,
              !otherOwnerPending(target, owner: owner) else { return nil }
        if kind == "prompt", registry[target.session_id]?.capabilities.contains("chat-v1") != true {
            status = "This agent accepts terminal input only. Type or paste in its terminal."
            changed()
            return nil
        }
        var prompt: AtemSessionJSON.Object = ["text": .string(text ?? "")]
        if !files.isEmpty { prompt["files"] = .array(files.map { .string($0) }) }
        if let command {
            prompt["command"] = .object(["statement": .string(command.statement.base64EncodedString()), "signature": .string(command.signature.base64EncodedString())])
        }
        let payload: AtemSessionJSON = kind == "prompt" ? .object(prompt)
            : kind == "model" ? .object(["model": .string(text ?? "")]) : .object([:])
        let held = binding(for: target, mutation: true, owner: owner)
        guard let binding = held ?? (kind == "prompt" && features.contains("chat.send_acquire")
            ? binding(for: target, mutation: false) : nil), kind == "prompt" || takeover == nil else { return nil }
        var message = AtemSessionMessage(op: "submit")
        message.binding = binding
        message.request_id = requestID
        message.kind = kind
        message.payload = payload
        // A command goes at once or not at all.
        if kind == "prompt", features.contains("chat.queue"), ![UInt8(ascii: "/"), UInt8(ascii: "!")].contains(text?.utf8.first) { message.deliver = "queue" }
        if held == nil {
            message.acquire = true
            if let takeover { message.takeover = true; message.expected_controller = takeover }
        } else if takeover != nil { return nil }
        return submitDurably(message, again: again, adopt: owner != "native" || keepsControl(target), owner: owner)
    }

    func stop(_ target: AtemSessionTarget) -> String? {
        guard binding(for: target, mutation: true) != nil else { return nil }
        if let previous = journal.snapshot.requests.last(where: { $0.target == target && $0.kind == "stop" }),
           !previous.canEvict || previous.receipt?.state == .completed {
            refreshReceipt(previous.requestId, target: target)
            return previous.requestId
        }
        return submit(target, kind: "stop")
    }

    func canAnswer(_ approval: AtemApprovalRequest) -> Bool {
        guard canReviewApprovals, features.contains("approval.lease_free"), approvals[approval.approval_id] == approval,
              let target = target(sessionId: approval.session_id, process: approval.process_gen),
              registry[approval.session_id]?.state == "running" else { return false }
        return !journal.snapshot.requests.contains {
            $0.target == target && $0.approvalID == approval.approval_id && $0.receipt?.state != .rejected
                // A refused answer to a question or a plan can be given again: the host took nothing.
                && !(approval.isAsk && $0.receipt == nil && $0.refusal != nil)
        }
    }

    /// Own words to a question need what a message needs.
    func canSendWords(to session: String) -> Bool {
        canReviewApprovals && registry[session]?.capabilities.contains("chat-v1") == true
    }

    /// Call only for an actually visible card in a focused window with recent
    /// user input. This read-form binding neither acquires nor renews a lease.
    @discardableResult
    func markApprovalSeen(_ approval: AtemApprovalRequest) -> Bool {
        guard canReviewApprovals, features.contains("approval.seen"), approvals[approval.approval_id] == approval,
              let target = target(sessionId: approval.session_id, process: approval.process_gen),
              registry[approval.session_id]?.state == "running", let binding = binding(for: target, mutation: false) else { return false }
        let key = seenKey(approval.approval_id, target)
        if reportedSeen.contains(key) { return true }
        guard !pending.values.contains(where: { $0.message.op == "approval_seen"
            && $0.message.approval_id == approval.approval_id && $0.message.binding?.target == target }) else { return false }
        var message = AtemSessionMessage(op: "approval_seen")
        message.binding = binding; message.approval_id = approval.approval_id
        return request(message)
    }

    private func seenKey(_ approval: String, _ target: AtemSessionTarget) -> String {
        [target.account_id, target.atem_device_id, String(target.host_trust_gen), target.session_id,
         target.process_gen, approval].joined(separator: "\u{0}")
    }

    @discardableResult
    func answerApproval(_ approval: AtemApprovalRequest, decision: AtemApprovalAnswer.Decision,
                        ruleID: String? = nil, message: String? = nil, answers: [AtemAnswer]? = nil,
                        requestID: String = UUID().uuidString.lowercased()) -> String? {
        let answer = AtemApprovalAnswer(approvalID: approval.approval_id, decision: decision, ruleID: ruleID, message: message, answers: answers)
        guard pending.count < 64, canAnswer(approval), answer.fits(approval),
              answers?.contains(where: { $0.text != nil }) != true || canSendWords(to: approval.session_id),
              let target = target(sessionId: approval.session_id, process: approval.process_gen),
              let binding = binding(for: target, mutation: false) else { return nil }
        var submit = AtemSessionMessage(op: "submit")
        submit.binding = binding
        submit.request_id = requestID
        submit.kind = "approval"
        submit.payload = answer.payload
        return submitDurably(submit, approvalID: approval.approval_id)
    }

    func hasRule(_ rule: AtemApprovalRule, target: AtemSessionTarget) -> Bool {
        canReviewApprovals && features.contains("approval.session_rules") && target == self.target(sessionId: target.session_id, process: target.process_gen)
            && registry[target.session_id]?.state == "running" && approvalRules[target.session_id]?.contains(rule) == true
    }

    func revokeRecord(_ rule: AtemApprovalRule, target: AtemSessionTarget) -> AtemSessionRequestRecord? {
        guard let digest = try? AtemSessionJSON.object(["rule_id": .string(rule.rule_id)]).digest() else { return nil }
        let record = journal.snapshot.requests.last { $0.target == target && $0.kind == "approval_rule_revoke" && $0.digest == digest }
        return record.flatMap { regrantedAfterRevoke.contains($0.requestId) ? nil : $0 }
    }

    func canRevoke(_ rule: AtemApprovalRule, target: AtemSessionTarget) -> Bool {
        hasRule(rule, target: target)
            && revokeRecord(rule, target: target).map { $0.receipt?.state == .rejected } != false
    }

    @discardableResult
    func revokeRule(_ rule: AtemApprovalRule, target: AtemSessionTarget,
                    requestID: String = UUID().uuidString.lowercased()) -> String? {
        guard pending.count < 64, canRevoke(rule, target: target), let binding = binding(for: target, mutation: false) else { return nil }
        var message = AtemSessionMessage(op: "submit")
        message.binding = binding
        message.request_id = requestID
        message.kind = "approval_rule_revoke"
        message.payload = .object(["rule_id": .string(rule.rule_id)])
        return submitDurably(message)
    }

    func receiveChat(_ event: AgentChatWire, from source: RemoteTerminalConnection) {
        guard hasRegistrySnapshot, context == currentContext(), now() < authorizationDeadline, source == context?.route,
              let descriptor = registry[event.agentId], descriptor.state == "running",
              descriptor.capabilities.contains("chat-v1") else { return }
        if let generation = event.generation, generation != descriptor.process_gen,
           let target = target(sessionId: descriptor.session_id, process: descriptor.process_gen),
           chat.snapshot(target)?.chat_id == event.conversationId {
            refresh()
            changed()
            return
        }
        guard chat.receive(event) else { return }
        if event.op == "message", event.role == "user", let request = event.requestId { files?.arrived(request: request) }
        if let target = target(sessionId: descriptor.session_id, process: descriptor.process_gen) { followWaiting(event, target) }
        if !chat.fillsPage(event) { changed() }
    }

    // MARK: - Messages that wait (session-v1 §J)

    private func followWaiting(_ event: AgentChatWire, _ target: AtemSessionTarget) {
        switch event.op {
        case "opened": files?.keeps(only: chat.waiting(target).map(\.requestId), of: target)
        case "waiting":
            guard let kept = chat.waiting(target).first(where: { $0.requestId == event.requestId }) else { return }
            files?.keeps(kept, of: target, isOwn: journal.snapshot.requests.contains { $0.requestId == kept.requestId && $0.isAPI != true })
        case "waiting_gone":
            files?.keeps(only: chat.waiting(target).map(\.requestId), of: target)
            // The receipt says why. This connection isn't told of what went out on another one.
            if event.outcome != "given" { queryUnresolvedReceipts() }
        case "cancel_result", "error": files?.answered(askedBack: event.requestId, cancelled: event.outcome == "cancelled")
        case "send_anyway_result":
            finishAnyway(target, event.draft == "set_aside" ? .setAside
                : event.outcome == "done" || chat.waiting(target).isEmpty ? .done : .notPossible)
        default: break
        }
    }

    /// A message that waits on the host, in a chat that is open.
    func keptMessage(_ request: String) -> (AtemSessionTarget, AgentChatKept)? {
        for descriptor in registry.values {
            if let target = target(sessionId: descriptor.session_id, process: descriptor.process_gen),
               let kept = chat.waiting(target).first(where: { $0.requestId == request }) { return (target, kept) }
        }
        return nil
    }

    func openChat(_ target: AtemSessionTarget) -> String? { chat.openID(target) }

    func askChat(_ op: String, _ target: AtemSessionTarget, request: String? = nil) -> Bool {
        welcome?.permissions?.contains("control") == true && chat.ask(op, target, request: request)
    }

    /// What became of the text typed in the terminal, and of the messages that waited for it.
    enum Anyway { case done, setAside, notPossible }

    /// Send Anyway: everything that waits goes in spite of the text typed in the terminal. Nil when no answer came.
    func sendAnyway(_ target: AtemSessionTarget, done: @escaping (Anyway?) -> Void) {
        guard anyways[target] == nil, askChat("send_anyway", target) else { done(nil); return }
        anyways[target] = (now(), done)
        changed()
    }

    func isSendingAnyway(_ target: AtemSessionTarget) -> Bool { anyways[target] != nil }

    private func finishAnyway(_ target: AtemSessionTarget, _ outcome: Anyway?) { anyways.removeValue(forKey: target)?.done(outcome) }

    /// The connection is gone, and its answers with it.
    func endAnyways() { anyways.keys.forEach { finishAnyway($0, nil) } }

    func chatSnapshot(_ target: AtemSessionTarget) -> AtemSessionChat.Snapshot? {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen),
              features.contains("chat.history_end") else { return nil }
        return chat.snapshot(target)
    }

    /// Native Activity shows the retained timeline; the API keeps its smaller snapshot budget.
    func activitySnapshot(_ target: AtemSessionTarget) -> AtemSessionChat.Snapshot? {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen),
              features.contains("chat.history_end") else { return nil }
        return chat.snapshot(target, maximumMessages: 500, maximumBytes: 8_388_608)
    }

    /// The iPhone's chat shows these.
    func activityRequests(_ target: AtemSessionTarget) -> [AtemSessionRequestRecord] {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen) else { return [] }
        return journal.snapshot.requests.filter { $0.target == target }.reversed()
    }

    func hasChat(_ target: AtemSessionTarget) -> Bool {
        features.contains("chat.history_end") && registry[target.session_id]?.state == "running"
            && registry[target.session_id]?.capabilities.contains("chat-v1") == true
    }

    func readChat(_ target: AtemSessionTarget, retryFailed: Bool = false) -> AtemSessionChat.Snapshot? {
        guard hasChat(target), let binding = binding(for: target, mutation: false) else { return nil }
        if !observeAllChats && selectedChat != target {
            selectedChat = target
            syncChats()
        }
        let isNew = chat.snapshot(target) == nil
        chat.requestView(binding, retryFailed: retryFailed)
        if isNew { changed() }
        return chat.snapshot(target)
    }

    func chatHistory(_ target: AtemSessionTarget, before: String? = nil, next: String? = nil,
                     turn: String? = nil, request: String? = nil, replacing: String? = nil) -> String? {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen) else { return nil }
        return chat.history(target, before: before, next: next, turn: turn, request: request, replacing: replacing, features: features)
    }

    func leaveChat(_ target: AtemSessionTarget) {
        guard !observeAllChats, selectedChat == target else { return }
        selectedChat = nil
        syncChats()
        release(target)
    }

    /// Only these are followed. Also called when the discussion is over.
    func syncChats() {
        chat.sync(features.contains("chat.history_end") ? registry.values.compactMap { descriptor in
            guard descriptor.state == "running", descriptor.capabilities.contains("chat-v1"),
                  let target = target(sessionId: descriptor.session_id, process: descriptor.process_gen),
                  observeAllChats || selectedChat == target || isDiscussed(target) else { return nil }
            return binding(for: target, mutation: false)
        } : [])
    }

    func chatPage(_ target: AtemSessionTarget, pageID: String) -> AtemSessionChat.HistoryReply? {
        guard target == self.target(sessionId: target.session_id, process: target.process_gen) else { return nil }
        return chat.reply(target, pageID: pageID)
    }

    private func submitDurably(_ message: AtemSessionMessage, approvalID: String? = nil, again: Bool = false,
                               adopt: Bool = true, owner: String = "native") -> String? {
        guard let target = message.binding?.target, var payload = message.payload, let kind = message.kind else { return nil }
        // The journal is on the disk, and nothing of a shell command's statement or signature goes there.
        if case .object(var fields) = payload, fields["command"] != nil { fields["command"] = nil; payload = .object(fields) }
        do {
            try message.validate()
            let record = AtemSessionRequestRecord(requestId: message.request_id!, target: target, kind: kind,
                digest: try payload.digest(), approvalID: approvalID, isAPI: owner == "native" ? nil : true)
            if let previous = journal.snapshot.requests.first(where: { $0.requestId == record.requestId }) {
                guard previous.target == record.target, previous.kind == record.kind,
                      previous.digest == record.digest, previous.approvalID == record.approvalID else { return nil }
                // Only an explicit retry of a definitive ownership refusal may
                // send again. Uncertain delivery always recovers the receipt.
                guard previous.receipt == nil, previous.refusal?.code == "lease_held"
                        ? message.takeover == true && message.expected_controller == previous.refusal?.controller
                        : again && [nil, "files_not_ready"].contains(previous.refusal?.code) else { return previous.requestId }
                try journal.update { state in
                    if let index = state.requests.firstIndex(where: { $0.requestId == record.requestId }) {
                        state.requests[index].refusal = nil
                    }
                }
            } else {
                try journal.update { state in
                    state.requests.append(record)
                }
            }
            // Persist the identity before sending. Reconnect uses receipt_query;
            // prompt text is never stored or automatically submitted again.
        } catch { status = "Could not save this request safely. Nothing was sent."; changed(); return nil }
        let delivered = request(message, deadline: leases[target.session_id]?.deadline, owner: owner, adopt: adopt)
        latestReceipt = nil
        status = delivered ? "Submitted. Waiting for a durable receipt."
            : "Delivery is uncertain. Reconnect will query the request without resending it."
        changed()
        return message.request_id
    }

    func refresh() {
        if connectionStatus.canReconnect {
            reconnect()
            return
        }
        guard phase == .ready else { return }
        approvalRules = [:]
        chat.reset()
        resyncing = true
        requestSessionList()
    }

    func requestSessionList() {
        guard phase == .ready, now() < authorizationDeadline,
              !pending.values.contains(where: { $0.message.op == "list" }) else { return }
        _ = request(AtemSessionMessage(op: "list"))
    }

    func receive(_ message: AtemSessionMessage, from source: RemoteTerminalConnection) {
        guard context?.route == source, context == currentContext(), phase != .failed, phase != .reconnecting else { return }
        do {
            try message.validate()
            // Welcome is admitted only by channelWelcomed after shared-core authentication.
            guard message.op != "welcome" else { return }
            if message.op == "error", message.re == nil {
                if message.code == "unsupported_version" { failUnsupportedVersion(); return }
                if message.code == "unauthorized", welcome != nil { reconnect(); return }
                fail("Atem: " + AtemSessionWire.diagnosticErrorCode(message.code))
                changed(); return
            }
            guard phase == .ready, now() < authorizationDeadline else { return }
            switch message.op {
            case "sessions", "session_changed": try acceptRegistry(message)
            case "file_state", "file_data":
                guard let re = message.re, let operation = pending.removeValue(forKey: re) else { return }
                files?.answered(operation.message, by: message, through: self)
                return
            case "approval_rules":
                guard canReviewApprovals, features.contains("approval.session_rules"), let id = message.session_id, let process = message.process_gen,
                      target(sessionId: id, process: process) != nil, registry[id]?.state == "running", let rules = message.rules else { return }
                approvalRules[id] = rules
                // A fresh host list may grant the same command again after a
                // completed revoke. Do not let the old receipt disable it forever.
                if let target = target(sessionId: id, process: process) {
                    for rule in rules {
                        if let record = revokeRecord(rule, target: target), record.receipt?.state == .completed {
                            regrantedAfterRevoke.insert(record.requestId)
                        }
                    }
                }
            case "approval_request":
                guard canReviewApprovals, let approval = message.approval,
                      target(sessionId: approval.session_id, process: approval.process_gen) != nil,
                      registry[approval.session_id]?.state == "running",
                      closedApprovals[approval.approval_id] == nil else { return }
                if let previous = approvals[approval.approval_id] {
                    try AtemSessionWire.check(previous.session_id == approval.session_id && previous.process_gen == approval.process_gen)
                }
                try AtemSessionWire.check(approvals.count < 64 || approvals[approval.approval_id] != nil)
                approvals[approval.approval_id] = approval
            case "approval_closed":
                guard canReviewApprovals, let id = message.approval_id, let reason = message.reason else { return }
                try AtemSessionWire.check(closedApprovals.count < 4096 || closedApprovals[id] != nil)
                closedApprovals[id] = reason
                approvals.removeValue(forKey: id)
            case "seen":
                if let re = message.re, let operation = pending[re],
                   operation.message.op == "approval_seen", let id = operation.message.approval_id,
                   let target = operation.message.binding?.target {
                    pending.removeValue(forKey: re)
                    reportedSeen.insert(seenKey(id, target))
                }
            case "lease": acceptLease(message)
            case "lease_changed": acceptLeaseChange(message)
            case "lease_released":
                if let re = message.re, let operation = pending.removeValue(forKey: re), operation.message.op == "release" { break }
            case "receipt":
                if let re = message.re {
                    guard let operation = pending[re], operation.message.op == "submit",
                          operation.message.request_id == message.request_id,
                          operation.message.binding?.target == message.target,
                          operation.message.kind == message.kind else { return }
                    if let lease = message.lease, message.state == .accepted, operation.message.kind == "prompt" {
                        acceptSendLease(lease, operation: operation)
                    }
                    pending.removeValue(forKey: re)
                }
                if let receipt = message.receipt { try acceptReceipt(receipt) }
            case "receipts":
                guard let re = message.re, let operation = pending.removeValue(forKey: re), operation.message.op == "receipt_query" else { return }
                for receipt in message.receipts ?? [] {
                    guard operation.message.binding?.target == receipt.target,
                          operation.message.request_ids?.contains(receipt.request_id) == true else { throw AtemSessionJSON.Invalid.json }
                    try acceptReceipt(receipt)
                }
                // The host doesn't know the rest, so an answer among them never arrived. A question can be answered again then,
                // and a shell command confirmed again.
                let lost = Set(operation.message.request_ids ?? []).subtracting((message.receipts ?? []).map(\.request_id))
                let commands = files?.neverArrived(lost, through: self) ?? []
                for index in journal.snapshot.requests.indices {
                    let record = journal.snapshot.requests[index]
                    guard record.approvalID != nil || commands.contains(record.requestId), record.receipt == nil, record.refusal == nil,
                          lost.contains(record.requestId) else { continue }
                    try journal.update { $0.requests[index].refusal = AtemSessionRefusal(code: "invalid_request") }
                }
            case "error":
                guard let re = message.re, let operation = pending.removeValue(forKey: re) else { return }
                if operation.message.op.hasPrefix("file_") { files?.answered(operation.message, by: message, through: self); return }
                // A refusal for a released epoch can arrive after a new owner has acquired control.
                if operation.message.op == "release", message.code == "stale_lease" { return }
                // A receipt can outlive its process. Its lookup cannot invalidate a different live target.
                if operation.message.op == "receipt_query", let queried = operation.message.binding?.target,
                   ["unknown_session", "session_closed", "stale_target"].contains(message.code ?? ""),
                   target(sessionId: queried.session_id, process: queried.process_gen) != queried {
                    if registry[queried.session_id] == nil { files?.forgotten(queried) }
                    return
                }
                if operation.message.op == "submit", let requestID = operation.message.request_id,
                   let index = journal.snapshot.requests.firstIndex(where: { $0.requestId == requestID }) {
                    let refusal = AtemSessionRefusal(code: message.code ?? "invalid_request", controller: message.controller,
                        detail: message.detail)
                    if refusal.valid { try journal.update { $0.requests[index].refusal = refusal } }
                }
                if let target = operation.message.binding?.target,
                   ["acquire", "renew"].contains(operation.message.op) { leases.removeValue(forKey: target.session_id) }
                status = "Atem: " + AtemSessionWire.diagnosticErrorCode(message.code)
                if !["approval", "approval_rule_revoke"].contains(operation.message.kind ?? "")
                    || ["unauthorized", "forbidden", "paused", "unsupported_version"].contains(message.code ?? "") {
                    handleRefusal(code: message.code ?? "request failed", target: operation.message.binding?.target)
                }
                if operation.message.kind == "prompt", ["busy", "lease_held"].contains(message.code) {
                    // The chat says so under the message.
                    status = Self.viewing
                } else if message.code == "busy", operation.message.op == "submit" {
                    status = "Atem refused this request as busy. It will not be resent automatically."
                } else if message.code == "lease_held" {
                    status = "Another controller holds this session."
                }
                if message.code == "stale_target", operation.message.kind == "approval",
                   let id = operation.message.payload?["approval_id"]?.string {
                    approvals.removeValue(forKey: id)
                }
            default: break
            }
        } catch let failure as WelcomeFailure {
            // Only fixed check names and bounded counters belong in diagnostics.
            onDiagnostic?("[Sessions] Rejected \(failure.diagnostic)")
            fail(failure.message)
        } catch {
            onDiagnostic?("[Sessions] Rejected session message: validation_or_consistency")
            fail("Atem sent an invalid or inconsistent session message. Reconnect to continue.")
        }
        changed()
    }

    func tick() {
        connectionChanged()
        guard phase == .ready else {
            if let retryAt = busy.retryAt {
                guard now() >= retryAt, let context else { return }
                busy.retryAt = nil
                connectingSince = now()
                openChannel(context)
            } else if phase == .connecting, !awaitingChannelAuthorization, now() - connectingSince >= 25 {
                if let context { closeChannel(context) }
                fail("Atem did not complete the encrypted r9 connection. Check its status or upgrade Atem, then reconnect.")
                changed()
            }
            return
        }
        let time = now()
        if chat.tick() { changed() }
        if time >= authorizationDeadline { fail("Session authorization expired. Reconnect the verified Atem."); changed(); return }
        for (session, lease) in leases {
            if time >= lease.deadline {
                leases.removeValue(forKey: session)
                status = "Control expired. Take Control explicitly to type again."
                changed()
            } else if lease.owner == "native", time >= lease.renewAt, !pending.values.contains(where: { $0.message.op == "renew" && $0.message.binding?.target == lease.target }) {
                renew(lease.target)
            }
        }
        files?.advance(self)
        for (target, asked) in anyways where time - asked.since >= 15 { finishAnyway(target, nil); changed() }
        // The files' sender has its own patience.
        let timedOut = pending.filter { time - $0.value.sent >= ($0.value.message.op.hasPrefix("file_") ? 60 : 15) }
        for (id, operation) in timedOut {
            pending.removeValue(forKey: id)
            if operation.message.op == "submit" { status = "Receipt delayed. The request will not be replayed." }
        }
        if time - lastReceiptQuery >= 5 { queryUnresolvedReceipts() }
    }

    private func acceptWelcome(_ message: AtemSessionMessage) throws {
        guard phase == .connecting, let context,
              let trust = message.host_trust_gen, message.revision == AtemSessionWire.revision,
              let remaining = message.authorization_ms_left else { throw AtemSessionJSON.Invalid.json }
        guard message.account_id == context.account else { throw WelcomeFailure.invalid(.account) }
        guard message.atem_device_id == context.device else { throw WelcomeFailure.invalid(.device) }
        guard message.client_kind == "native" else { throw WelcomeFailure.invalid(.clientKind) }
        guard message.permissions?.contains("view") == true else { throw WelcomeFailure.invalid(.permissions) }
        guard remaining > 0, remaining <= 86_400_000 else { throw WelcomeFailure.invalid(.authorization) }
        guard message.host_error == nil else { throw WelcomeFailure.invalid(.hostError) }
        do {
            try journal.update { state in
                if let index = state.hosts.firstIndex(where: { $0.account == context.account && $0.device == context.device }) {
                    let previous = state.hosts[index]
                    guard trust >= previous.trust else { throw WelcomeFailure.trustRollback(received: trust, minimum: previous.trust) }
                    if trust > previous.trust { state.hosts[index] = AtemSessionHostFence(account: context.account, device: context.device, trust: trust) }
                } else { state.hosts.append(AtemSessionHostFence(account: context.account, device: context.device, trust: trust)) }
            }
        } catch let failure as WelcomeFailure {
            throw failure
        } catch {
            throw WelcomeFailure.storage
        }
        if let fence = journal.snapshot.hosts.first(where: { $0.account == context.account && $0.device == context.device }) {
            runtimeEpoch = fence.runtimeEpoch
            runtimeGeneration = fence.runtimeGeneration
        }
        authorizationDeadline = min(connectingSince + Double(remaining) / 1000, now() + Double(remaining) / 1000)
        guard now() < authorizationDeadline else { throw WelcomeFailure.invalid(.authorization) }
        welcome = message
        features = Set(message.features ?? []).intersection(AtemSessionWire.features)
        // Sequence numbers, removals and authority belong to this attachment;
        // only the durable trust/runtime floor survives a new welcome.
        registry = [:]
        sequence = nil
        tombstones = [:]
        leases = [:]
        highestLeaseEpoch = [:]
        revokedLeaseEpoch = [:]
        resyncing = true
        latestReceipt = nil
        phase = .ready
        status = Self.viewing
        refresh()
        queryUnresolvedReceipts()
    }

    private func acceptRegistry(_ message: AtemSessionMessage) throws {
        guard let epoch = message.runtime_epoch, let generation = message.runtime_gen, let incoming = message.seq else { return }
        if let runtimeEpoch, epoch < runtimeEpoch { return }
        if epoch == runtimeEpoch, let runtimeGeneration, generation != runtimeGeneration { throw AtemSessionJSON.Invalid.json }
        if generation != welcome?.runtime_gen {
            if let runtimeEpoch, epoch > runtimeEpoch {
                try persistRuntime(epoch: epoch, generation: generation)
                // The old attachment cannot be welcomed again. Wait for the
                // host's replacement authenticated connection before hello.
                registry = [:]
                sequence = nil
                tombstones = [:]
                resyncing = true
                fail("Atem restarted. Reconnect to open a fresh session attachment.")
            }
            return
        }
        let previousRegistry = registry
        let newEpoch = epoch != runtimeEpoch
        if newEpoch {
            try persistRuntime(epoch: epoch, generation: generation)
            sequence = nil
            leases = [:]
            highestLeaseEpoch = [:]
            revokedLeaseEpoch = [:]
            pending = pending.filter { !["acquire", "renew", "release"].contains($0.value.message.op) }
            registry = [:]
            tombstones = [:]
            resyncing = true
        }
        if message.op == "sessions" {
            guard sequence.map({ incoming >= $0 }) != false else { return }
            let descriptors = message.sessions ?? []
            try AtemSessionWire.check(Set(descriptors.map(\.session_id)).count == descriptors.count)
            var next: [String: AtemSessionDescriptor] = [:]
            for descriptor in descriptors {
                if tombstones[descriptor.session_id]?.contains(descriptor.process_gen) == true { continue }
                if descriptor.state == "removed" { tombstones[descriptor.session_id, default: []].insert(descriptor.process_gen) }
                else { next[descriptor.session_id] = descriptor }
            }
            registry = next
            approvalRules = [:]
            sequence = incoming
            resyncing = false
            pending = pending.filter { $0.value.message.op != "list" }
        } else {
            guard !newEpoch, !resyncing, let previous = sequence else { refresh(); return }
            guard incoming > previous else { return }
            guard incoming == previous + 1 else { refresh(); return }
            guard let descriptor = message.descriptor else { return }
            sequence = incoming
            if descriptor.state == "removed" {
                registry.removeValue(forKey: descriptor.session_id)
                tombstones[descriptor.session_id, default: []].insert(descriptor.process_gen)
            } else if tombstones[descriptor.session_id]?.contains(descriptor.process_gen) != true { registry[descriptor.session_id] = descriptor }
        }
        for (id, lease) in leases where target(sessionId: id, process: lease.target.process_gen) != lease.target
            || registry[id]?.state != "running" || registry[id]?.controller?.controller_session != welcome?.controller_session
            || registry[id]?.controller?.lease_epoch != lease.epoch {
            leases.removeValue(forKey: id)
            revokedLeaseEpoch[id] = max(revokedLeaseEpoch[id] ?? 0, lease.epoch)
        }
        for (id, descriptor) in previousRegistry where registry[id]?.process_gen != descriptor.process_gen {
            highestLeaseEpoch.removeValue(forKey: id)
            revokedLeaseEpoch.removeValue(forKey: id)
            pending = pending.filter { $0.value.message.binding?.target.session_id != id || !["acquire", "renew"].contains($0.value.message.op) }
        }
        approvals = approvals.filter { _, approval in
            registry[approval.session_id]?.process_gen == approval.process_gen && registry[approval.session_id]?.state == "running"
        }
        approvalRules = approvalRules.filter { id, _ in
            registry[id]?.state == "running" && previousRegistry[id]?.process_gen == registry[id]?.process_gen
        }
        syncChats()
        try AtemSessionWire.check(tombstones.values.reduce(0) { $0 + $1.count } <= 4096)
    }

    private func persistRuntime(epoch: UInt64, generation: String) throws {
        guard let context, let trust = welcome?.host_trust_gen else { throw AtemSessionJSON.Invalid.json }
        try journal.update { state in
            guard let index = state.hosts.firstIndex(where: { $0.account == context.account && $0.device == context.device && $0.trust == trust }) else { throw AtemSessionJSON.Invalid.json }
            state.hosts[index].runtimeEpoch = epoch
            state.hosts[index].runtimeGeneration = generation
        }
        runtimeEpoch = epoch
        runtimeGeneration = generation
    }

    private func acceptLease(_ message: AtemSessionMessage) {
        guard let re = message.re, let operation = pending.removeValue(forKey: re), ["acquire", "renew"].contains(operation.message.op),
              let binding = message.binding, binding.attachment_gen == welcome?.attachment_gen,
              binding.target == operation.message.binding?.target,
              binding.target == target(sessionId: binding.target.session_id, process: binding.target.process_gen),
              let epoch = binding.lease_epoch, epoch >= (highestLeaseEpoch[binding.target.session_id] ?? 0),
              revokedLeaseEpoch[binding.target.session_id].map({ epoch > $0 }) != false,
              operation.message.op != "renew" || epoch == operation.message.binding?.lease_epoch else { return }
        if let previous = operation.previousDeadline, now() >= previous {
            leases.removeValue(forKey: binding.target.session_id)
            status = "Control confirmation arrived after expiry. Take Control again."
            return
        }
        var deadline = min(operation.sent + Double(message.ms_left ?? 0) / 1000, authorizationDeadline)
        if operation.message.op == "acquire", let previous = operation.previousDeadline { deadline = min(previous, deadline) }
        guard now() < deadline else { leases.removeValue(forKey: binding.target.session_id); return }
        highestLeaseEpoch[binding.target.session_id] = epoch
        leases[binding.target.session_id] = Lease(target: binding.target, epoch: epoch, deadline: deadline, renewAt: operation.sent + 5, owner: operation.owner)
        status = "Controlling this session. Local input on Atem takes priority."
    }

    private func acceptLeaseChange(_ message: AtemSessionMessage) {
        guard let id = message.session_id, let epoch = message.lease_epoch,
              registry[id]?.process_gen == message.process_gen, epoch >= (highestLeaseEpoch[id] ?? 0) else { return }
        highestLeaseEpoch[id] = epoch
        if message.controller?.controller_session != welcome?.controller_session {
            revokedLeaseEpoch[id] = epoch
            pending = pending.filter { $0.value.message.binding?.target.session_id != id || !["acquire", "renew"].contains($0.value.message.op) }
        }
        if let lease = leases[id], epoch > lease.epoch || message.controller?.controller_session != welcome?.controller_session {
            leases.removeValue(forKey: id)
            pending = pending.filter { $0.value.message.binding?.target.session_id != id || !["acquire", "renew"].contains($0.value.message.op) }
            status = "Viewing. Control changed on Atem."
        }
    }

    private func acceptSendLease(_ lease: AtemSessionSendLease, operation: Pending) {
        guard operation.mayAdoptControl, features.contains("chat.send_acquire"), lease.valid,
              operation.message.binding?.attachment_gen == welcome?.attachment_gen,
              let target = operation.message.binding?.target,
              target == self.target(sessionId: target.session_id, process: target.process_gen),
              lease.lease_epoch >= (highestLeaseEpoch[target.session_id] ?? 0),
              revokedLeaseEpoch[target.session_id].map({ lease.lease_epoch > $0 }) != false,
              controlOwner(for: target).map({ $0 == operation.owner }) != false,
              operation.previousDeadline.map({ now() < $0 }) != false else { return }
        var deadline = min(operation.sent + Double(lease.ms_left) / 1000, authorizationDeadline)
        if let old = leases[target.session_id], old.epoch == lease.lease_epoch { deadline = min(deadline, old.deadline) }
        guard now() < deadline else { return }
        highestLeaseEpoch[target.session_id] = lease.lease_epoch
        leases[target.session_id] = Lease(target: target, epoch: lease.lease_epoch, deadline: deadline,
            renewAt: operation.sent + 5, owner: operation.owner)
    }

    private func acceptReceipt(_ incoming: AtemSessionReceipt) throws {
        var receipt = incoming
        if !features.contains("receipt.result") { receipt.result = nil }
        guard let context, receipt.target.account_id == context.account, receipt.target.atem_device_id == context.device,
              receipt.target.host_trust_gen == welcome?.host_trust_gen,
              let index = journal.snapshot.requests.firstIndex(where: { $0.requestId == receipt.request_id }) else { return }
        let record = journal.snapshot.requests[index]
        try AtemSessionWire.check(record.target == receipt.target && record.kind == receipt.kind)
        if let previous = record.receipt {
            if receipt.updated_at < previous.updated_at { return }
            try AtemSessionWire.check(previous.state.permits(receipt.state))
            if previous.state.final {
                try AtemSessionWire.check(previous.state == receipt.state && previous.detail == receipt.detail
                    && previous.updated_at == receipt.updated_at
                    && (previous.result == nil || receipt.result == nil
                        || receipt.result.map { previous.result!.sameOutcome(as: $0) } == true))
                if receipt.result == nil { receipt.result = previous.result }
            }
        }
        try journal.update { $0.requests[index].receipt = receipt }
        guard journal.snapshot.requests.last(where: { $0.target == receipt.target })?.requestId == receipt.request_id else { return }
        latestReceipt = receipt
        status = receipt.state == .outcome_unknown ? "Outcome unknown. Inspect the agent before submitting another request."
            : "Request " + receipt.state.rawValue.replacingOccurrences(of: "_", with: " ") + "."
    }

    func handleRefusal(code: String, target: AtemSessionTarget?) {
        if let target, ["forbidden", "session_closed", "stale_lease", "stale_target", "unknown_session"].contains(code) {
            leases.removeValue(forKey: target.session_id)
            pending = pending.filter { $0.value.message.binding?.target != target || !["acquire", "renew"].contains($0.value.message.op) }
        }
        status = "Atem: " + AtemSessionWire.diagnosticErrorCode(code)
        if code == "unauthorized", welcome != nil {
            reconnect()
        } else if ["unauthorized", "paused", "unsupported_version"].contains(code) {
            fail("Session access refused (" + code + "). Reconnect the verified Atem with matching builds.")
        } else if ["session_closed", "stale_target", "unknown_session"].contains(code) { refresh() }
        changed()
    }

    private func queryUnresolvedReceipts() {
        guard let context, let trust = welcome?.host_trust_gen, let attachment = welcome?.attachment_gen else { return }
        lastReceiptQuery = now()
        let unresolved = journal.snapshot.requests.filter {
            $0.target.account_id == context.account && $0.target.atem_device_id == context.device
                && $0.target.host_trust_gen == trust && $0.receipt?.state.final != true && $0.refusal?.code != "lease_held"
        }
        for (target, records) in Dictionary(grouping: unresolved, by: \.target) {
            // Atem answers for sessions out of its registry too. Only a message that still waits here needs that.
            if hasRegistrySnapshot, registry[target.session_id] == nil,
               files?.messages.contains(where: { message in records.contains { $0.requestId == message.requestID } }) != true { continue }
            if pending.values.contains(where: { $0.message.op == "receipt_query" && $0.message.binding?.target == target }) { continue }
            for offset in stride(from: 0, to: records.count, by: 64) {
                var message = AtemSessionMessage(op: "receipt_query")
                message.binding = AtemSessionBinding(target: target, attachment_gen: attachment)
                message.request_ids = Array(records[offset..<min(offset + 64, records.count)]).map(\.requestId)
                _ = request(message)
            }
        }
    }

    func refreshReceipt(_ id: String, target: AtemSessionTarget) {
        guard let binding = binding(for: target, mutation: false),
              journal.snapshot.requests.contains(where: { $0.requestId == id && $0.target == target && !$0.canEvict }),
              !pending.values.contains(where: { $0.message.op == "receipt_query" && $0.message.request_ids?.contains(id) == true }) else { return }
        var message = AtemSessionMessage(op: "receipt_query")
        message.binding = binding
        message.request_ids = [id]
        _ = request(message)
    }

    @discardableResult
    private func request(_ message: AtemSessionMessage, deadline: TimeInterval? = nil, owner: String = "native", adopt: Bool = true) -> Bool {
        deliver(message, id: makeID(), deadline: deadline, owner: owner, adopt: adopt)
    }

    private func deliver(_ original: AtemSessionMessage, id: String, deadline: TimeInterval? = nil, owner: String = "native",
                         adopt: Bool = true) -> Bool {
        var message = original
        message.id = id
        guard let context, context == currentContext(), pending.count < 64, (try? message.validate()) != nil else { return false }
        pending[message.id] = Pending(message: message, sent: now(), previousDeadline: deadline, owner: owner, mayAdoptControl: adopt)
        return sendMessage(message, context.route)
    }
    private func fail(_ text: String) {
        onDiagnostic?("[Sessions] Session to \(context?.device ?? "Atem") failed: \(text)")
        confirmationFailed = false
        awaitingChannelAuthorization = false
        busy = (0, nil)
        chat.reset()
        approvalRules = [:]
        features = []
        phase = .failed
        approvals = [:]
        leases = [:]
        pending = [:]
        endAnyways()
        status = text
    }
    private func failUnsupportedVersion() {
        unsupportedVersion = true
        fail("This Atem version is not supported. Upgrade Atem, then reconnect.")
        changed()
    }
    private func changed() { changes &+= 1; onChange?() }
}

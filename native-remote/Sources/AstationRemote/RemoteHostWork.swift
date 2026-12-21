import AtemClient
import Foundation

public struct RemoteWorkHost: Codable, Equatable, Hashable, Sendable {
    public let account_id: String
    public let atem_device_id: String
    public let host_trust_gen: UInt64

    public init(account: String, device: String, trust: UInt64) {
        account_id = account; atem_device_id = device; host_trust_gen = trust
    }
}

public struct RemoteLaunchProfile: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let revision: UInt64
    public let label: String
    public let provider: String
}

/// A profile's approved sign-in modes and models (`host.agent_options`). The first mode is preselected.
public struct RemoteAgentOptions: Decodable, Equatable, Sendable {
    public let profile_id: String
    public let profile_revision: UInt64
    public let auth: [String]
    public let model: String?
    public let models: [String]

    public func matches(_ profile: RemoteLaunchProfile) -> Bool {
        profile_id == profile.id && profile_revision == profile.revision
    }
}

/// The provider sign-in a launch waits on. `url` is checked by the shared core:
/// https, its host equal to `domain`, and `domain` on the provider's list.
public struct RemoteLaunchSignIn: Codable, Equatable, Sendable {
    public let provider: String
    public let state: String
    public let expires_at: UInt64
    public let kinds: [String]?
    public let url: String?
    public let domain: String?
    public let code: String?
    public let user_code: String?
}

public struct RemoteLaunchReport: Codable, Equatable, Sendable {
    public struct Auth: Codable, Equatable, Sendable {
        public let mode: String
        public let check: String
    }
    public let request_id: String
    public let auth: Auth
    public let model: String?
    public let refusal: String?
    public let sign_in: RemoteLaunchSignIn?
    /// The host has nothing more to say about this launch's sign-in.
    public var settled: Bool { !["pending", "signing_in"].contains(auth.check) }
}

public enum RemoteLaunchSignInAction: Equatable, Sendable {
    case start(kind: String)
    case code(String)
    case cancel
}

public struct RemoteHostRoute: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let revision: UInt64
    public let label: String
}

public enum RemoteHostRouteError: Error, Equatable {
    case unavailable, disconnected, timedOut, refused(String)
}

public struct RemoteLaunchStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case starting, started, failed, outcome_unknown }
    public let request_id: String
    public let session_id: String
    public let process_gen: String
    public let state: State
    /// Why a `failed` launch failed (host-work v1, Stage 2): a fixed host text naming no path.
    public var detail: String? = nil
}

/// Recovery metadata deliberately excludes message/context contents and credentials.
public struct RemoteLaunchRecord: Codable, Equatable, Identifiable, Sendable {
    public let host: RemoteWorkHost
    public let requestID: String
    public let profile: RemoteLaunchProfile
    public let expiresAt: UInt64
    public var status: RemoteLaunchStatus?
    public var refusal: String?
    /// The mode and model this launch asked for, and whether its host listed `host.agent_options`.
    public var auth: String?
    public var model: String?
    public var reportable: Bool?
    public var report: RemoteLaunchReport?
    public var id: String { requestID }
    fileprivate var awaitingResult: Bool { refusal == nil && (status == nil || status?.state == .starting) }
}

public struct RemoteWorkProgress: Codable, Equatable, Identifiable, Sendable {
    public struct Resolution: Codable, Equatable, Sendable {
        public let by: String
        public let at: UInt64
    }
    public let task_id: String
    public let receipt_id: String
    public let state: String
    public let detail: String
    public let result: RemoteWorkResult?
    public let resolved: Resolution?
    public var id: String { task_id }
}

public struct RemoteWorkResult: Codable, Equatable, Sendable {
    public let kind: String
    public let id: String
    public let version: UInt64
    public let digest: String
    public let text: String
}

public struct RemoteTaskReply: Decodable, Equatable, Sendable {
    public enum State: String, Decodable, Sendable { case publishing, submitted, refused }
    public let result_id: String
    public let state: State
    public let text: String
    public let context: [RemoteWorkResult]
    public let dropped: Bool
}

public struct RemoteReplyLookup: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case reading, answered(RemoteTaskReply?), failed(String)
    }
    public let taskID: String
    public let state: State
}

public struct RemoteOutcomeAlert: Decodable, Equatable, Identifiable, Sendable {
    public let alert_id: String
    public let seq: UInt64
    public let kind: String
    public let host_id: String
    public let session_id: String
    public let task_id: String
    public let sender: String
    public let reason: String
    public let created_at: UInt64
    public var id: String { alert_id }
}

public struct RemoteOutcomeReview: Equatable, Identifiable, Sendable {
    public let alert: RemoteOutcomeAlert
    public let id: UUID
    fileprivate let generation: UUID
    fileprivate let authority: UUID
}

public struct RemoteMessageProgress: Decodable, Equatable, Identifiable, Sendable {
    public struct Recipient: Decodable, Equatable, Identifiable, Sendable {
        public struct Delivery: Decodable, Equatable, Sendable {
            public let state: String
            public let code: String?
            public let work: RemoteWorkProgress?
        }
        public let recipient_id: String
        public let delivery: Delivery
        public var id: String { recipient_id }
    }
    public let message_id: String
    public let digest: String
    public let sender: String
    public let recipients: [Recipient]
    public var id: String { message_id }
}

/// UI adapter for the shared SDK's host-work Family events. Uncertain launches are queried by ID.
@MainActor
public final class RemoteHostWork {
    public private(set) var profiles: [RemoteLaunchProfile] = []
    /// Empty unless the host lists `host.agent_options`.
    public private(set) var agentOptions: [RemoteAgentOptions] = []
    public private(set) var agentOptionsFailed = false
    public private(set) var launches: [RemoteLaunchRecord]
    public private(set) var work: [RemoteWorkProgress] = []
    public private(set) var messages: [RemoteMessageProgress] = []
    public private(set) var status = "Connect a verified Atem to launch an agent."
    public var loadingProfiles: Bool { readingProfiles || readingOptions }
    public private(set) var available = false
    public private(set) var storageFailed = false
    public private(set) var needsReconnect = false
    public private(set) var trackingStatus: String?
    public private(set) var replyLookup: RemoteReplyLookup?
    public private(set) var alerts: [RemoteOutcomeAlert] = []
    public private(set) var loadingAlerts = false
    public private(set) var alertsLoaded = false
    public private(set) var alertStatus: String?
    public private(set) var resolutionStatus: String?
    public private(set) var signInStatus: String?
    /// Why Atem refused to cancel a task, by task ID: `busy` once its agent started it.
    public private(set) var cancelRefusals: [String: String] = [:]
    /// What a stop (`work_interrupt`) got, by task ID: `stopping`, `not running`, or Atem's refusal code.
    public private(set) var interruptResults: [String: String] = [:]
    /// The latest `task_status` hint per task ID, shown until the host answers `work_query` for it.
    public private(set) var taskHints: [String: RemoteTaskHint] = [:]
    public var awaitingResolution: Bool { pending.values.contains { $0.op == "work_resolve" } }
    public var onChange: (() -> Void)?
    public var onStarted: ((RemoteLaunchStatus) -> Void)?
    public var onTaskRefused: ((String, String) -> Void)?

    private struct Pending {
        let op: String
        let identity: String?
        let sent: UInt64
        let checkedRequest: String?
        let onRead: ((Result<[String: Any], RemoteHostRouteError>) -> Void)?
        let workspaceRetriesLeft: Int
    }
    private var readingProfiles = false
    private var readingOptions = false
    private var unreportable: Set<String> = []
    private var host: RemoteWorkHost?
    private var attachment: String?
    private var features: Set<String> = []
    private var hasControl = false
    private let resolutionAuthority: (RemoteWorkHost) -> UUID?
    private var alertScan: [RemoteOutcomeAlert] = []
    private var settledTasks: Set<String> = []
    private var lastAlertQuery: UInt64 = 0
    private var outcomeGeneration = UUID()
    private var pending: [String: Pending] = [:]
    private var waitingForWorkspace: (id: String, fields: [String: Any], due: UInt64, retriesLeft: Int)?
    private var lastQuery: UInt64 = 0
    private var trackedTasks: [RemoteWorkHost: Set<String>] = [:]
    private var selectedTask: String?
    private var trackedMessages: [RemoteWorkHost: Set<String>] = [:]
    private let save: ([RemoteLaunchRecord]) throws -> Void
    private let send: (String) -> Bool
    private let clock: () -> UInt64
    private let makeID: () -> String

    public convenience init(load: () throws -> [RemoteLaunchRecord], save: @escaping ([RemoteLaunchRecord]) throws -> Void,
                clock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
                makeID: @escaping () -> String = { UUID().uuidString.lowercased() },
                resolutionEnabled: Bool = false,
                send: @escaping (String) -> Bool) {
        let authority = resolutionEnabled ? UUID() : nil
        self.init(load: load, save: save, clock: clock, makeID: makeID, resolutionAuthority: { _ in authority }, send: send)
    }

    /// Return the current authority generation for this host, or nil to allow listing only.
    /// A review captures the generation and must still match when the owner confirms.
    public init(load: () throws -> [RemoteLaunchRecord], save: @escaping ([RemoteLaunchRecord]) throws -> Void,
                clock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
                makeID: @escaping () -> String = { UUID().uuidString.lowercased() },
                resolutionAuthority: @escaping (RemoteWorkHost) -> UUID?,
                send: @escaping (String) -> Bool) {
        self.save = save; self.send = send; self.clock = clock; self.makeID = makeID
        self.resolutionAuthority = resolutionAuthority
        do {
            let records = try load()
            guard records.count <= 4096, Set(records.map(\.requestID)).count == records.count,
                  records.allSatisfy({ Self.uuid($0.requestID) && $0.expiresAt <= 9_007_199_254_740_991
                      && ($0.status == nil || $0.status?.request_id == $0.requestID)
                      && ($0.report == nil || $0.report?.request_id == $0.requestID) }) else {
                throw RemoteChannelError.invalidInput
            }
            launches = records
        } catch {
            launches = []; storageFailed = true
            status = "Launch recovery data is unreadable. New launches are disabled."
        }
    }

    public func connected(host: RemoteWorkHost?, attachment: String?, features: Set<String>, control: Bool) {
        guard self.host != host || self.attachment != attachment || self.features != features
                || hasControl != control
                || available != (host != nil && attachment != nil && control && features.contains("host.launch")) else { return }
        self.host = host; self.attachment = attachment; self.features = features
        hasControl = control
        available = host != nil && attachment != nil && control && features.contains("host.launch")
        let retiredReads = pending.values.compactMap(\.onRead)
        waitingForWorkspace = nil
        pending = [:]; profiles = []; work = []; messages = []; readingProfiles = false; lastQuery = 0; needsReconnect = false
        agentOptions = []; agentOptionsFailed = false; readingOptions = false; unreportable = []; signInStatus = nil
        trackingStatus = nil; replyLookup = nil; selectedTask = nil; cancelRefusals = [:]; interruptResults = [:]
        alerts = []; alertScan = []; settledTasks = []; loadingAlerts = false; alertsLoaded = false; alertStatus = nil; lastAlertQuery = 0
        outcomeGeneration = UUID()
        resolutionStatus = nil
        if storageFailed { status = "Launch recovery data is unreadable. New launches are disabled." }
        else if available { status = "Choose a launch profile approved on this host." }
        else if host != nil { status = "Remote launch is unavailable. Enable hosting and approve a profile on Atem." }
        else { status = "Reconnect to check saved launches. Unconfirmed launches are never replayed." }
        for complete in retiredReads { complete(.failure(.disconnected)) }
        onChange?()
        if available { refreshProfiles() }
        if host != nil { refresh() }
        refreshAlerts()
    }

    public var currentLaunches: [RemoteLaunchRecord] { launches.filter { $0.host == host }.reversed().map(presentedLaunch) }

    private func presentedLaunch(_ record: RemoteLaunchRecord) -> RemoteLaunchRecord {
        guard record.requestID == waitingForWorkspace?.id else { return record }
        var waiting = record
        waiting.refusal = nil
        return waiting
    }
    public var canTrackMessages: Bool { canQueryReceipts && features.contains("host.messages") }
    public var canTrackTasks: Bool { canQueryReceipts && features.contains("host.work") }
    public var canSubmitDelegatedTask: Bool {
        canTrackTasks && hasControl && features.contains("host.delegated")
    }
    public var canReadReply: Bool { canQueryReceipts && features.contains("host.reply") }
    public var canDiscoverTaskRoutes: Bool { canSubmitDelegatedTask && features.contains("host.routes") }
    public var workspaceAttachment: String? {
        available && !needsReconnect && !storageFailed && features.contains("host.workspaces") ? attachment : nil
    }

    public func discoverTaskRoutes(for session: SessionInfo,
        completion: @escaping (Result<[RemoteHostRoute], RemoteHostRouteError>) -> Void) {
        guard session.state == "running" else { completion(.failure(.unavailable)); return }
        discoverTaskRoutes(session: session.sessionId, process: session.processGen, completion: completion)
    }

    /// The routes the host approved for one running session.
    public func discoverTaskRoutes(session: String, process: String,
        completion: @escaping (Result<[RemoteHostRoute], RemoteHostRouteError>) -> Void) {
        var fields: [String: Any] = ["session_id": session, "process_gen": process]
        if hostWorkWorkspaceRoutesAllowed(features: Array(features)) { fields["include_workspace"] = true }
        guard canDiscoverTaskRoutes,
              request("host_routes", fields: fields,
                      onRead: { reply in
                          completion(reply.flatMap { result in
                              guard let rows = result["routes"], let routes = try? Self.decode([RemoteHostRoute].self, rows) else {
                                  return .failure(.unavailable)
                              }
                              return .success(routes)
                          })
                      }) else {
            completion(.failure(.unavailable))
            return
        }
    }
    public func readWorkspaces(folder: (root: String, path: String)?,
        completion: @escaping (Result<[String: Any], RemoteHostRouteError>) -> Void) {
        guard workspaceAttachment != nil, !loadingProfiles, !profiles.isEmpty,
              request(folder == nil ? "workspace_list" : "workspace_browse",
                  fields: folder.map { ["root": $0.root, "path": $0.path] } ?? [:], onRead: completion) else {
            completion(.failure(.unavailable)); return
        }
    }
    public var canReviewOutcomes: Bool { canQueryReceipts && hasControl && features.contains("host.alerts") }
    private var currentResolutionAuthority: UUID? {
        guard canReviewOutcomes, features.contains("host.delegated"), let host else { return nil }
        return resolutionAuthority(host)
    }
    public var canResolveOutcomes: Bool { currentResolutionAuthority != nil }
    public func isCheckingOutcome(_ taskID: String) -> Bool {
        pending.values.contains { $0.identity == taskID && $0.op != "alert_list" && $0.op != "reply_query" }
    }
    public func canResolve(_ review: RemoteOutcomeReview) -> Bool {
        currentResolutionAuthority == review.authority && alertsLoaded && review.generation == outcomeGeneration && alerts.contains(review.alert)
            && !isCheckingOutcome(review.alert.task_id)
    }
    public func reviewOutcome(_ alert: RemoteOutcomeAlert) -> RemoteOutcomeReview? {
        guard let authority = currentResolutionAuthority, alertsLoaded, alerts.contains(alert),
              !isCheckingOutcome(alert.task_id) else { return nil }
        return RemoteOutcomeReview(alert: alert, id: UUID(), generation: outcomeGeneration, authority: authority)
    }
    private var canQueryReceipts: Bool { host != nil && attachment != nil && !storageFailed && !needsReconnect }

    public var supportsAgentOptions: Bool { features.contains("host.agent_options") }

    public func agentOptions(for profile: RemoteLaunchProfile) -> RemoteAgentOptions? {
        supportsAgentOptions ? agentOptions.first { $0.matches(profile) } : nil
    }

    public func refreshProfiles() {
        guard available, !loadingProfiles, !storageFailed, !needsReconnect else { return }
        readingProfiles = true
        if !request("host_profiles") {
            readingProfiles = false
            profiles = []
            status = "Could not request the agent profiles. Refresh to try again."
        } else if supportsAgentOptions {
            readingOptions = true
            agentOptionsFailed = false
            if !request("host_agent_options") { readingOptions = false; agentOptions = []; agentOptionsFailed = true }
        }
        onChange?()
    }

    /// A host listing `host.agent_options` needs `auth`, one of the profile's modes, and
    /// takes `model` only from its `models`. Any other host takes neither.
    @discardableResult
    public func launch(_ profile: RemoteLaunchProfile, workspace: [String: String],
                       auth: String? = nil, model: String? = nil) -> String? {
        guard workspaceAttachment != nil, let host, profiles.contains(profile), launches.count < 4096,
              !currentLaunches.contains(where: \.awaitingResult) else { return nil }
        if supportsAgentOptions {
            guard !readingOptions, let options = agentOptions(for: profile), let auth, options.auth.contains(auth),
                  model.map(options.models.contains) != false else { return nil }
        } else if auth != nil || model != nil { return nil }
        // A sign-in may take the host's full ten minutes before the agent is spawned.
        var record = RemoteLaunchRecord(host: host, requestID: makeID(), profile: profile,
            expiresAt: clock() + (auth == "oauth" ? 15 : 5) * 60_000, status: nil, refusal: nil)
        record.auth = auth; record.model = model
        if supportsAgentOptions { record.reportable = true }
        guard Self.uuid(record.requestID) else { return nil }
        var fields: [String: Any] = ["request_id": record.requestID, "profile_id": profile.id,
            "profile_revision": profile.revision, "expires_at": record.expiresAt, "workspace": workspace]
        if let auth { fields["auth"] = auth }
        if let model { fields["model"] = model }
        // Validate before journaling. Once persisted, even a failed write to the socket needs a lookup.
        var recorded = false
        _ = request("host_launch", identity: record.requestID, fields: fields, beforeSend: {
            recorded = self.persist(self.launches + [record])
            return recorded
        })
        guard recorded else { return nil }
        status = "Checking launch. A started process may still be preparing its chat."
        onChange?()
        return record.requestID
    }

    public func checkLaunch(requestID: String) -> RemoteLaunchRecord? {
        guard available, !storageFailed, !needsReconnect,
              let record = launches.first(where: { $0.host == host && $0.requestID == requestID }) else { return nil }
        queryIfPending(record)
        queryReportIfNeeded(record)
        return presentedLaunch(record)
    }

    private func queryIfPending(_ record: RemoteLaunchRecord) {
        if record.awaitingResult && waitingForWorkspace?.id != record.requestID &&
            !pending.values.contains(where: { $0.identity == record.requestID && Self.launchOps.contains($0.op) }) {
            _ = request("host_launch_query", identity: record.requestID, fields: ["request_id": record.requestID])
        }
    }

    /// A launch the host may still be checking or signing in, or a reportable one not yet reported.
    private func queryReportIfNeeded(_ record: RemoteLaunchRecord) {
        guard supportsAgentOptions, record.refusal == nil, waitingForWorkspace?.id != record.requestID,
              !unreportable.contains(record.requestID), isReporting(record.requestID) == false,
              // Ask only after the host has answered the launch: before that it may not know the request.
              record.report.map({ !$0.settled }) ?? (record.status != nil && (record.awaitingResult || record.reportable == true))
        else { return }
        _ = request("host_launch_report", identity: record.requestID, fields: ["request_id": record.requestID])
    }

    private func isReporting(_ requestID: String) -> Bool {
        pending.values.contains { $0.identity == requestID && Self.reportOps.contains($0.op) }
    }

    /// Whether a sign-in step fits the launch's reported sign-in and no other step is outstanding.
    public func canSignIn(requestID: String, _ action: RemoteLaunchSignInAction) -> Bool {
        guard available, supportsAgentOptions, !storageFailed, !needsReconnect,
              let record = launches.first(where: { $0.host == host && $0.requestID == requestID }),
              record.awaitingResult, let report = record.report, report.auth.check == "signing_in",
              let signIn = report.sign_in,
              !pending.values.contains(where: { $0.identity == requestID && $0.op == "host_launch_sign_in" }) else { return false }
        switch action {
        case .start(let kind): return signIn.state == "choose" && signIn.kinds?.contains(kind) == true
        case .code(let code):
            return signIn.state == "open" && signIn.code == "required" && Self.signInCode(code)
        case .cancel: return true
        }
    }

    public func isSigningIn(requestID: String) -> Bool {
        pending.values.contains { $0.identity == requestID && $0.op == "host_launch_sign_in" }
    }

    /// The code is never stored: it lives only in the outstanding exchange until the host answers.
    @discardableResult
    public func signIn(requestID: String, _ action: RemoteLaunchSignInAction) -> Bool {
        guard canSignIn(requestID: requestID, action) else { return false }
        var fields: [String: Any] = ["request_id": requestID]
        switch action {
        case .start(let kind): fields["action"] = "start"; fields["kind"] = kind
        case .code(let code): fields["action"] = "code"; fields["code"] = code
        case .cancel: fields["action"] = "cancel"
        }
        let sent = request("host_launch_sign_in", identity: requestID, fields: fields)
        signInStatus = sent ? nil : "Could not send the sign-in step. Check the connection and try again."
        onChange?()
        return sent
    }

    static func signInCode(_ code: String) -> Bool {
        (1...4096).contains(code.utf8.count) && !code.unicodeScalars.contains {
            $0.properties.isWhitespace || $0.properties.generalCategory == .control
        }
    }

    public func refresh() {
        guard let host, attachment != nil, !storageFailed, !needsReconnect else { return }
        if available {
            for record in currentLaunches {
                guard pending.count < 32 else { break }
                queryIfPending(record)
                guard pending.count < 32 else { break }
                queryReportIfNeeded(record)
            }
        }
        var taskIDs = trackedTasks[host] ?? []
        if let selectedTask { taskIDs.insert(selectedTask) }
        for id in taskIDs where features.contains("host.work") {
            guard pending.count < 32 else { break }
            if let progress = work.first(where: { $0.task_id == id }),
               ["completed", "failed", "cancelled", "expired"].contains(progress.state) { continue }
            if !pending.values.contains(where: { $0.identity == id }) {
                _ = request("work_query", identity: id, fields: ["task_id": id])
            }
        }
        for id in trackedMessages[host] ?? [] where features.contains("host.messages") {
            guard pending.count < 32 else { break }
            if let receipt = messages.first(where: { $0.message_id == id }), receipt.recipients.allSatisfy({ recipient in
                guard let work = recipient.delivery.work else { return ["stored", "refused"].contains(recipient.delivery.state) }
                return ["completed", "failed", "cancelled", "expired"].contains(work.state)
            }) { continue }
            if !pending.values.contains(where: { $0.identity == id }) {
                _ = request("message_query", identity: id, fields: ["message_id": id])
            }
        }
        lastQuery = clock()
    }

    /// Only a completed scan can remove old cards. A failed later page is not
    /// evidence that an outcome was resolved on the host.
    public func refreshAlerts() {
        guard canReviewOutcomes, !loadingAlerts else { return }
        alertScan = []; loadingAlerts = true; alertsLoaded = false; alertStatus = nil; lastAlertQuery = clock()
        if !request("alert_list") { loadingAlerts = false; alertStatus = "Could not check outcomes. Retry the host connection." }
        onChange?()
    }

    /// The caller must show an explicit review. The SDK validates the complete
    /// resolution and correlates the host's exact result; no operation is replayed.
    @discardableResult
    public func resolve(_ review: RemoteOutcomeReview, failed detail: String) -> Bool {
        resolve(review, resolution: ["kind": "failed", "detail": detail])
    }

    @discardableResult
    public func resolve(_ review: RemoteOutcomeReview, done snapshotJSON: String) -> Bool {
        guard snapshotJSON.utf8.count <= 1_048_576,
              let canonical = try? canonicalJson(json: snapshotJSON),
              let snapshot = try? JSONSerialization.jsonObject(with: Data(canonical.utf8)) as? [String: Any] else {
            setResolutionStatus("Paste a published memory or vault result snapshot.")
            onChange?()
            return false
        }
        return resolve(review, resolution: ["kind": "done", "result": snapshot])
    }

    private func resolve(_ review: RemoteOutcomeReview, resolution: [String: Any]) -> Bool {
        guard canResolve(review) else { return false }
        let sent = request("work_resolve", identity: review.alert.task_id,
            fields: ["task_id": review.alert.task_id, "resolution": resolution])
        setResolutionStatus(sent ? "Checking the host's resolution receipt."
            : "Resolution was not confirmed. Check the result snapshot and connection, then refresh outcomes.")
        onChange?(); return sent
    }

    private func setResolutionStatus(_ message: String) {
        resolutionStatus = message
        alertStatus = message
    }

    public func tick() {
        guard !storageFailed else { return }
        let time = clock()
        let expired = pending.filter { time >= $0.value.sent && time - $0.value.sent >= 15_000 }
        for (id, exchange) in expired {
            pending.removeValue(forKey: id)
            if exchange.op == "host_profiles" { readingProfiles = false }
            if exchange.op == "host_agent_options" { readingOptions = false; agentOptionsFailed = true }
            if exchange.op == "alert_list" { loadingAlerts = false; alertScan = [] }
            if exchange.op == "reply_query", let taskID = exchange.identity {
                replyLookup = .init(taskID: taskID, state: .failed("Reconnect to read the reply again."))
            }
        }
        if !expired.isEmpty {
            needsReconnect = true
            waitingForWorkspace = nil
            for exchange in expired.values { exchange.onRead?(.failure(.timedOut)) }
            status = "Response delayed. Reconnect to check the original request. No launch is replayed."
            if expired.values.contains(where: { ["message_query", "work_query"].contains($0.op) }) {
                trackingStatus = "Receipt response delayed. Reconnect to check again."
            }
            if expired.values.contains(where: { $0.op == "work_enqueue" }) {
                trackingStatus = "Task delivery is unconfirmed. Reconnect to check the original task ID."
            }
            if expired.values.contains(where: { ["alert_list", "work_resolve"].contains($0.op) }) {
                alertStatus = "Outcome response delayed. Reconnect to check host state. A resolution is never replayed."
                if expired.values.contains(where: { $0.op == "work_resolve" }) { resolutionStatus = alertStatus }
            }
            onChange?()
        }
        if let retry = waitingForWorkspace, time >= retry.due {
            waitingForWorkspace = nil
            if available, !needsReconnect, let index = launches.firstIndex(where: { $0.host == host && $0.requestID == retry.id }),
               launches[index].refusal == "busy", time < launches[index].expiresAt {
                var next = launches
                next[index].refusal = nil
                _ = request("host_launch", identity: retry.id, fields: retry.fields,
                    workspaceRetriesLeft: retry.retriesLeft, beforeSend: { self.persist(next) })
            }
            onChange?()
        }
        let signingIn = currentLaunches.contains { $0.awaitingResult && $0.report?.settled == false }
        if time >= lastQuery && time - lastQuery >= (signingIn ? 2_000 : 5_000) { refresh() }
        if time >= lastAlertQuery && time - lastAlertQuery >= 30_000 { refreshAlerts() }
    }

    /// Called only with an event already authenticated and correlated by atem-client.
    @discardableResult
    public func receive(_ json: String) -> Bool {
        guard !storageFailed, let raw = try? canonicalJson(json: json),
              let root = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              root["type"] as? String == "session", let data = root["data"] as? [String: Any],
              let re = data["re"] as? String, let exchange = pending[re] else { return false }
        if data["op"] as? String == "error" {
            pending.removeValue(forKey: re)
            if exchange.op == "host_profiles" { readingProfiles = false }
            let code = data["code"] as? String ?? "unknown_error"
            switch exchange.op {
            case "host_agent_options":
                readingOptions = false; agentOptions = []; agentOptionsFailed = true
                onChange?(); return true
            case "host_launch_report":
                // A busy host is asked again on the next refresh; any other refusal ends the reads for this launch.
                if code != "busy", let id = exchange.identity { unreportable.insert(id) }
                onChange?(); return true
            case "host_launch_sign_in":
                signInStatus = code == "invalid_request" ? "The sign-in moved on. Check the latest step and try again."
                    : "Atem refused the sign-in step (\(code))."
                if let id = exchange.identity, let record = launches.first(where: { $0.host == host && $0.requestID == id }) {
                    queryReportIfNeeded(record)
                }
                onChange?(); return true
            default: break
            }
            if let complete = exchange.onRead {
                complete(.failure(.refused(code)))
                return true
            }
            if exchange.op == "work_enqueue", let task = exchange.identity { onTaskRefused?(task, code) }
            if exchange.op == "work_cancel", let task = exchange.identity {
                cancelRefusals[task] = code
                onChange?(); return true
            }
            if exchange.op == "work_interrupt", let task = exchange.identity {
                interruptResults[task] = code
                onChange?(); return true
            }
            if exchange.op == "reply_query", let taskID = exchange.identity {
                replyLookup = .init(taskID: taskID, state: .failed("Atem refused the reply lookup (\(code))."))
                onChange?(); return true
            }
            if exchange.op == "alert_list" {
                loadingAlerts = false; alertScan = []
                alertStatus = "Atem could not list outcomes: \(code). Refresh to start a new scan."
            }
            if exchange.op == "work_resolve" {
                setResolutionStatus("Resolution was not confirmed: \(code). Refresh outcomes before deciding again.")
                alertsLoaded = false; outcomeGeneration = UUID()
                lastAlertQuery = 0
            }
            if ["message_query", "work_query", "work_enqueue"].contains(exchange.op) {
                if exchange.op != "message_query", selectedTask == exchange.identity { selectedTask = nil }
                trackingStatus = exchange.op == "work_enqueue" ? "Atem refused this task (\(code))." : "Atem refused the receipt lookup: \(code)."
            }
            if exchange.op == "host_launch", let index = launches.firstIndex(where: { $0.requestID == exchange.identity && $0.host == host }) {
                var next = launches
                next[index].refusal = code == "forbidden" && (data["detail"] as? String)?.hasSuffix(Self.settingsDetail) == true
                    ? Self.forbiddenSettings : code
                guard persist(next) else { return true }
                // The host reserved nothing. Keep the refusal durable until the next actual submission.
                if code == "busy", data["detail"] as? String == "reading the workspace's project",
                   exchange.workspaceRetriesLeft > 0, features.contains("host.workspaces"),
                   let wire = exchange.checkedRequest,
                   let original = try? JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any],
                   let fields = original["data"] as? [String: Any], fields["workspace"] != nil,
                   clock() < next[index].expiresAt {
                    waitingForWorkspace = (next[index].requestID, fields, clock() + 1_000, exchange.workspaceRetriesLeft - 1)
                    status = "Atem is reading the selected workspace."
                    onChange?(); return true
                }
            }
            status = "Atem refused \(exchange.op): \(code). Saved launches can be checked again."
            onChange?(); return true
        }
        guard data["op"] as? String == "host_work_result", data["attachment_gen"] as? String == attachment,
              let hostJSON = data["host"], let result = data["result"] as? [String: Any],
              (try? Self.decode(RemoteWorkHost.self, hostJSON)) == host else { return false }
        do {
            if let wire = exchange.checkedRequest,
               !hostWorkResultAnswers(requestJson: wire, resultJson: String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self)) {
                return false
            }
            if let complete = exchange.onRead {
                pending.removeValue(forKey: re)
                complete(.success(result))
                return true
            }
            switch result["kind"] as? String {
            case "reply" where exchange.op == "reply_query":
                guard let taskID = exchange.identity, let value = result["reply"] else { return false }
                if value is NSNull {
                    replyLookup = .init(taskID: taskID, state: .answered(nil))
                } else {
                    guard let body = value as? [String: Any] else { return false }
                    let reply = try Self.decode(RemoteTaskReply.self, body)
                    guard reply.result_id == hostWorkResultId(taskId: taskID) else { return false }
                    replyLookup = .init(taskID: taskID, state: .answered(reply))
                }
            case "agent_options" where exchange.op == "host_agent_options":
                let options = try Self.decode([RemoteAgentOptions].self, result["options"] as Any)
                readingOptions = false
                agentOptions = options
                agentOptionsFailed = false
            case "launch_report" where Self.reportOps.contains(exchange.op):
                let report = try Self.decode(RemoteLaunchReport.self, result["report"] as Any)
                guard report.request_id == exchange.identity,
                      let index = launches.firstIndex(where: { $0.host == host && $0.requestID == report.request_id }) else { return false }
                if exchange.op == "host_launch_sign_in" { signInStatus = nil }
                if launches[index].report != report {
                    var next = launches; next[index].report = report
                    guard persist(next) else { return true }
                }
            case "profiles" where exchange.op == "host_profiles":
                let choices = try Self.decode([RemoteLaunchProfile].self, result["profiles"] as Any)
                readingProfiles = false
                if Set(choices.map(\.id)).count == choices.count {
                    profiles = choices
                    status = profiles.isEmpty ? "No launch profiles are approved for this device on Atem." : "Choose a launch profile approved on this host."
                } else {
                    profiles = []
                    status = "Atem returned duplicate agent profiles. Refresh to try again."
                }
            case "launch" where ["host_launch", "host_launch_query"].contains(exchange.op):
                let launch = try Self.decode(RemoteLaunchStatus.self, result["launch"] as Any)
                guard launch.request_id == exchange.identity,
                      let index = launches.firstIndex(where: { $0.host == host && $0.requestID == launch.request_id }) else { return false }
                let previous = launches[index].status
                if let previous {
                    guard previous.session_id == launch.session_id, previous.process_gen == launch.process_gen,
                          previous.state == .starting || previous == launch else { return false }
                }
                var next = launches; next[index].status = launch
                guard persist(next) else { return true }
                status = launch.state == .started ? "Agent started. Attach when its session is ready."
                    : launch.state == .starting ? "Starting agent..."
                    : launch.state == .outcome_unknown ? "Launch outcome is unknown. Check the host before starting another agent."
                    : "Agent launch failed. Review the approved profile on the host."
                if launch.state == .started && previous?.state != .started { onStarted?(launch) }
                if previous == nil { queryReportIfNeeded(next[index]) }
            case "work" where exchange.op == "work_interrupt":
                // Its status is from before the stop, and `not running` holds for this answer only: neither is stored.
                let progress = try Self.decode(RemoteWorkProgress.self, result["work"] as Any)
                guard progress.task_id == exchange.identity else { return false }
                interruptResults[progress.task_id] = progress.detail == "not running" ? "not running" : "stopping"
            case "work" where ["work_query", "work_resolve", "work_enqueue", "work_cancel"].contains(exchange.op):
                let progress = try Self.decode(RemoteWorkProgress.self, result["work"] as Any)
                guard progress.task_id == exchange.identity else { return false }
                if let index = work.firstIndex(where: { $0.task_id == progress.task_id }) { work[index] = progress }
                else { work.append(progress) }
                if ["awaiting_result", "completed", "failed", "cancelled", "expired"].contains(progress.state) {
                    settledTasks.insert(progress.task_id)
                    alerts.removeAll { $0.task_id == progress.task_id }
                }
                if exchange.op == "work_resolve" { setResolutionStatus("Atem recorded the outcome: \(progress.state).") }
                trackingStatus = nil
            case "alerts" where exchange.op == "alert_list":
                let page = try Self.decode([RemoteOutcomeAlert].self, result["alerts"] as Any)
                guard let more = result["more"] as? Bool, page.count <= 64, !more || !page.isEmpty,
                      alertScan.count + page.count <= 256,
                      !more || alertScan.count + page.count < 256 else { return false }
                var previous = alertScan.last?.seq ?? 0
                var ids = Set(alertScan.map(\.id)), tasks = Set(alertScan.map(\.task_id))
                for alert in page {
                    guard alert.host_id == host?.atem_device_id, alert.seq > previous,
                          ids.insert(alert.id).inserted, tasks.insert(alert.task_id).inserted else { return false }
                    previous = alert.seq
                }
                alertScan += page
                pending.removeValue(forKey: re)
                if more, let after = page.last?.id {
                    if !request("alert_list", identity: after, fields: ["after": after]) {
                        loadingAlerts = false; alertScan = []
                        alertStatus = "Outcome scan was interrupted. Refresh to check again."
                    }
                } else {
                    alerts = alertScan.filter { !settledTasks.contains($0.task_id) }
                    alertScan = []; loadingAlerts = false; alertsLoaded = true
                    alertStatus = nil
                }
            case "message" where exchange.op == "message_query":
                let message = try Self.decode(RemoteMessageProgress.self, result["message"] as Any)
                guard message.message_id == exchange.identity else { return false }
                if let index = messages.firstIndex(where: { $0.message_id == message.message_id }) { messages[index] = message }
                else { messages.append(message) }
                trackingStatus = nil
            default: return false
            }
            pending.removeValue(forKey: re); onChange?(); return true
        } catch { return false }
    }

    public func readReply(taskID: String) {
        guard canReadReply, replyLookup?.state != .reading else { return }
        replyLookup = .init(taskID: taskID, state: .reading)
        if !request("reply_query", identity: taskID, fields: ["task_id": taskID]) {
            replyLookup = .init(taskID: taskID, state: .failed("Could not request the reply. Check the task ID and connection."))
        }
        onChange?()
    }

    /// Save the original task identity before its first possible socket write. Recovery only queries that identity.
    @discardableResult
    public func enqueue(session: SessionInfo, routeID: String, revision: UInt64, prompt: String,
        deadline: UInt64 = 3_600_000,
        remember: (RemoteWorkHost, String) throws -> Void) -> String? {
        guard session.state == "running" else { return nil }
        return enqueue(session: session.sessionId, process: session.processGen, routeID: routeID,
            revision: revision, prompt: prompt, deadline: deadline, remember: remember)
    }

    /// Sends a task to one running session; [remember] saves its ID before
    /// the first possible socket write.
    @discardableResult
    public func enqueue(session: String, process: String, routeID: String, revision: UInt64, prompt: String,
        deadline: UInt64 = 3_600_000,
        remember: (RemoteWorkHost, String) throws -> Void) -> String? {
        // Atem takes a deadline from 1 s to 24 h.
        guard canSubmitDelegatedTask, let host, (1_000...86_400_000).contains(deadline) else { return nil }
        let taskID = makeID()
        let target: [String: Any] = ["account_id": host.account_id, "atem_device_id": host.atem_device_id,
            "host_trust_gen": host.host_trust_gen, "session_id": session, "process_gen": process]
        let task: [String: Any] = ["task_id": taskID, "workflow_id": makeID(), "target": target,
            "expires_at": clock() + deadline, "prompt": prompt, "context": []]
        var saved = false
        var failure = "Check the route, revision, prompt and connection."
        let sent = request("work_enqueue", identity: taskID,
            fields: ["route_id": routeID, "route_revision": revision, "task": task]) {
            do { try remember(host, taskID); saved = true; return true }
            catch { failure = "Could not save the original task ID. " + error.localizedDescription; return false }
        }
        if sent {
            selectedTask = taskID
            trackingStatus = "Waiting for the task receipt."
        } else if saved { trackingStatus = "Delivery is unconfirmed. Reconnect to check the saved task ID." }
        else { trackingStatus = failure }
        onChange?()
        return saved ? taskID : nil
    }

    /// A verified hint about one of this sender's tasks. On a link to its host the task is read again
    /// with `work_query`, the authority; until then (or offline) the hint's state is what there is.
    public func taskHinted(_ hint: RemoteTaskHint) {
        guard Self.uuid(hint.taskID), taskHints[hint.taskID].map({ $0.createdAt < hint.createdAt }) ?? true else { return }
        if taskHints[hint.taskID] == nil, taskHints.count >= 64,
           let oldest = taskHints.values.min(by: { $0.createdAt < $1.createdAt }) {
            taskHints[oldest.taskID] = nil
        }
        taskHints[hint.taskID] = hint
        if hint.host == host, canTrackTasks, !pending.values.contains(where: { $0.identity == hint.taskID }) {
            _ = request("work_query", identity: hint.taskID, fields: ["task_id": hint.taskID])
        }
        onChange?()
    }

    /// The host's answer for a task when there is one, else its latest hint's state.
    public func taskState(_ taskID: String) -> (state: String, detail: String)? {
        if let progress = work.first(where: { $0.task_id == taskID }) { return (progress.state, progress.detail) }
        return taskHints[taskID].map { ($0.state, $0.detail) }
    }

    public func track(taskID: String) {
        guard let host, canTrackTasks else { return }
        guard Self.uuid(taskID), trackedTasks[host]?.contains(taskID) == true || (trackedTasks[host]?.count ?? 0) < 16 else {
            trackingStatus = "Enter a valid task UUID. Up to 16 tasks can be tracked per host."; onChange?(); return
        }
        trackingStatus = "Tracking task receipt."
        trackedTasks[host, default: []].insert(taskID)
        refresh()
        onChange?()
    }

    /// Withdraws a task its agent has not started (`work_cancel`); Atem answers
    /// `busy` for one that started, kept in [cancelRefusals].
    @discardableResult
    public func cancel(taskID: String) -> Bool {
        guard canSubmitDelegatedTask, Self.uuid(taskID),
              !pending.values.contains(where: { $0.op == "work_cancel" && $0.identity == taskID }) else { return false }
        cancelRefusals[taskID] = nil
        let sent = request("work_cancel", identity: taskID, fields: ["task_id": taskID])
        onChange?()
        return sent
    }

    /// Stops a task's running turn once (`work_interrupt`, `host.delegated`);
    /// the turn's end shows in later queries.
    @discardableResult
    public func interrupt(taskID: String) -> Bool {
        guard canSubmitDelegatedTask, Self.uuid(taskID), !isInterrupting(taskID) else { return false }
        interruptResults[taskID] = nil
        let sent = request("work_interrupt", identity: taskID, fields: ["task_id": taskID])
        onChange?()
        return sent
    }

    public func isInterrupting(_ taskID: String) -> Bool {
        pending.values.contains { $0.op == "work_interrupt" && $0.identity == taskID }
    }

    /// Stops following a task, as a user who no longer needs its result.
    public func untrack(taskID: String) {
        if let host { trackedTasks[host]?.remove(taskID) }
        if selectedTask == taskID { selectedTask = nil }
        work.removeAll { $0.task_id == taskID }
        cancelRefusals[taskID] = nil; interruptResults[taskID] = nil
        onChange?()
    }

    public func isCancelling(_ taskID: String) -> Bool {
        pending.values.contains { $0.op == "work_cancel" && $0.identity == taskID }
    }

    /// Follow the receipt currently displayed on the phone, including one restored from history.
    public func selectTaskReceipt(_ taskID: String?) {
        guard selectedTask != taskID else { return }
        selectedTask = nil
        guard let taskID, canTrackTasks, Self.uuid(taskID) else { return }
        selectedTask = taskID
        refresh()
    }

    public func track(messageID: String) {
        guard let host, canTrackMessages else { return }
        guard Self.uuid(messageID), trackedMessages[host]?.contains(messageID) == true || (trackedMessages[host]?.count ?? 0) < 16 else {
            trackingStatus = "Enter a valid message UUID. Up to 16 messages can be tracked per host."; onChange?(); return
        }
        trackingStatus = "Tracking message receipt."
        trackedMessages[host, default: []].insert(messageID)
        refresh()
        onChange?()
    }

    private func request(_ op: String, identity: String? = nil, fields: [String: Any] = [:], workspaceRetriesLeft: Int = 45,
        onRead: ((Result<[String: Any], RemoteHostRouteError>) -> Void)? = nil,
        beforeSend: () -> Bool = { true }) -> Bool {
        guard let host, attachment != nil, !needsReconnect, pending.count < 32 else { return false }
        let id = makeID()
        var data = fields
        data["v"] = 1; data["op"] = op; data["id"] = id
        data["host"] = ["account_id": host.account_id, "atem_device_id": host.atem_device_id, "host_trust_gen": host.host_trust_gen]
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["type": "session", "data": data]),
              let json = String(data: bytes, encoding: .utf8) else { return false }
        let checkResult = onRead != nil || ["host_launch", "host_launch_query", "work_resolve", "alert_list",
            "host_agent_options", "host_launch_report", "host_launch_sign_in"].contains(op)
        if (checkResult || ["reply_query", "work_enqueue", "work_cancel", "work_interrupt"].contains(op)),
           !hostWorkRequestValid(messageJson: json) { return false }
        guard beforeSend() else { return false }
        pending[id] = Pending(op: op, identity: identity, sent: clock(),
            checkedRequest: checkResult ? json : nil, onRead: onRead, workspaceRetriesLeft: workspaceRetriesLeft)
        if !send(json) { pending.removeValue(forKey: id); return false }
        return true
    }

    private func persist(_ records: [RemoteLaunchRecord]) -> Bool {
        do { try save(records); launches = records; return true }
        catch {
            storageFailed = true
            status = "Could not save launch recovery data. New launches are disabled."
            let reads = pending.filter { $0.value.onRead != nil }
            for (id, read) in reads {
                pending.removeValue(forKey: id)
                read.onRead?(.failure(.unavailable))
            }
            onChange?(); return false
        }
    }

    /// A launch's `forbidden` because the profile's args pass `--settings` (Atem agent-auth.md §2): no `oauth`
    /// or `credentials` launch for it. Recorded under this name so the sheet can say why.
    nonisolated public static let forbiddenSettings = "forbidden_settings"
    private static let settingsDetail = "is not available: the profile's args pass `--settings`"
    private static let launchOps: Set<String> = ["host_launch", "host_launch_query"]
    private static let reportOps: Set<String> = ["host_launch_report", "host_launch_sign_in"]

    private static func uuid(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }
}

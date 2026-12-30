import AtemClient
import Foundation

public enum StationIntegrationError: Error, LocalizedError {
    case hostSelectionRequired
    case invalidSessionRestriction
    case invalidSDKKey
    case sdkKeyInUse
    case hostWorkNotEnabled
    case renewalTooSoon(Date?)
    case hostSessionRequired(String)
    case hostUpgradeRequired

    public var errorDescription: String? {
        switch self {
        case .invalidSDKKey: return "Enter the SDK's R9 public signing key as JSON with alg and pub."
        case .sdkKeyInUse: return "This key already belongs to an account member. Use a dedicated service key for this integration."
        case .invalidSessionRestriction: return "Enter the session IDs to keep. They must narrow the integration's current access."
        case .renewalTooSoon(let date):
            if let date { return "This service can be renewed on or after \(date.formatted())." }
            return "This service can be renewed 24 hours after its last signed grant."
        case .hostSelectionRequired: return "Select at least one verified Atem host before reviewing access."
        case .hostWorkNotEnabled: return "Agent launch and messaging are not enabled on this Station yet."
        case .hostSessionRequired(let host):
            return "Approval needs a live control session with \(host). Open Connections, select that host, and reconnect its session. Then retry the approval."
        case .hostUpgradeRequired: return "Connect each selected host with Atem 0.8.2 or later, then retry. All devices that verify this account must also be upgraded before approving these permissions."
        }
    }
}

/// The response is untrusted until RemoteServiceApproval verifies the body on
/// the native account's independently anchored membership log.
public struct StationServiceDraft: Decodable, Sendable {
    public let integrationId: String
    public let ownerAccount: String
    public let issuer: String
    public let stationOrigin: String
    public let genesisHash: String
    public let bodyJSON: String
    public let fingerprint: String
}

public struct StationIntegrationHTTP: Sendable {
    private let origin: String
    private let http: AccountOIDCHTTP
    private let accessToken: @Sendable () async throws -> String

    public init(origin: String, http: AccountOIDCHTTP = AccountURLSessionHTTP(),
        accessToken: @escaping @Sendable () async throws -> String) throws {
        guard PortalIntegrationRecord.validOrigin(origin) else { throw AccountLoginError.configuration }
        self.origin = origin; self.http = http; self.accessToken = accessToken
    }

    @MainActor
    public func prepare(record: PortalIntegrationRecord, ownerAccount: String, issuer: String,
        log: MembershipLog, managerID: String, hosts: [String], sessions: [String]?, groups: [String]?,
        signedAt: UInt64, markTasks: Bool = false) async throws -> StationServiceDraft {
        try record.validate()
        guard record.stationOrigin == origin, record.role == "owner", record.state == "awaiting_approval",
              PortalIntegrationRecord.validID(record.id),
              hosts.count <= 64, Set(hosts).count == hosts.count else { throw AccountLoginError.changed }
        guard !hosts.isEmpty else { throw StationIntegrationError.hostSelectionRequired }
        guard !markTasks || Set(record.scopes).isSuperset(of: ["agent.view", "agent.prompt"]) else {
            throw AccountLoginError.changed
        }
        var fields: [String: Any] = ["hosts": hosts]
        if let sessions { fields["sessions"] = sessions }
        if let groups { fields["groups"] = groups }
        if markTasks { fields["markTasks"] = true }
        return try await draft(record: record, ownerAccount: ownerAccount, issuer: issuer, log: log,
            managerID: managerID, signedAt: signedAt, fields: fields)
    }

    @MainActor
    public func prepareRenewal(record: PortalIntegrationRecord, ownerAccount: String, issuer: String,
        log: MembershipLog, managerID: String, signedAt: UInt64) async throws -> StationServiceDraft {
        try record.validate()
        guard record.stationOrigin == origin, try record.extendsSignedService(in: log, at: signedAt)
        else { throw AccountLoginError.changed }
        let result = try await draft(record: record, ownerAccount: ownerAccount, issuer: issuer, log: log,
            managerID: managerID, signedAt: signedAt, fields: ["renewal": true])
        guard result.fingerprint == record.r9Svc,
              let body = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: result.bodyJSON).utf8)) as? [String: Any],
              body["signed_at"] as? UInt64 == signedAt else { throw AccountLoginError.changed }
        return result
    }

    @MainActor
    private func draft(record: PortalIntegrationRecord, ownerAccount: String, issuer: String,
        log: MembershipLog, managerID: String, signedAt: UInt64, fields: [String: Any]) async throws -> StationServiceDraft {
        var body = fields
        body["genesisHash"] = log.genesisHash()
        body["managerId"] = managerID
        body["expectedHead"] = ["seq": log.head().seq, "hash": log.head().hash] as [String: Any]
        body["signedAt"] = signedAt
        var request = URLRequest(url: URL(string: origin + "/agora-build/v1/integrations/\(record.id)/provision")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, code) = try await http.send(request)
        guard code == 200 else {
            if bytes.count <= 65_536, let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               let error = value["error"] as? [String: Any], let reason = error["code"] as? String {
                if code == 503 && reason == "host_work_not_verified" { throw StationIntegrationError.hostWorkNotEnabled }
                if code == 409 && reason == "service_renewal_too_soon" { throw StationIntegrationError.renewalTooSoon(nil) }
            }
            if code == 401 { throw AccountLoginError.signInRequired }
            if [403, 404, 409].contains(code) { throw AccountLoginError.changed }
            throw AccountLoginError.unavailable
        }
        guard bytes.count <= 65_536, let text = String(data: bytes, encoding: .utf8) else { throw AccountLoginError.invalidResponse }
        let draft = try JSONDecoder().decode(StationServiceDraft.self, from: Data(canonicalJson(json: text).utf8))
        guard draft.integrationId == record.id, draft.ownerAccount == ownerAccount, draft.issuer == issuer,
              draft.stationOrigin == origin, draft.genesisHash == log.genesisHash() else { throw AccountLoginError.changed }
        return draft
    }
}

extension PortalIntegrationRecord {
    public var canReviewAccess: Bool {
        role == "owner" && state == "awaiting_approval" && r9Svc == nil && stationRemoved != true && pendingHostRevocation != true
    }

    public var acceptsSDKViewKey: Bool {
        role == "owner" && state == "awaiting_approval" && scopes == ["agent.view"]
            && stationRemoved != true && pendingHostRevocation != true && r9Svc == nil
    }

    var renewableService: Bool {
        role == "owner" && stationRemoved != true && pendingHostRevocation != true && r9Svc != nil &&
            ["provisioning", "waiting_for_host", "ready"].contains(state)
    }

    var serviceOperations: Set<String> {
        let mapping: [String: [String]] = ["agent.view": ["view"], "agent.prompt": ["prompt"],
            "agent.approve": ["approval", "rule_revoke"], "agent.interrupt": ["interrupt", "stop"], "agent.terminal": ["terminal"],
            "agent.launch": ["launch"], "agent.message": ["message"], "agent.notify": ["notify"]]
        return Set(scopes.flatMap { mapping[$0] ?? [] }).union(["view"])
    }

    @MainActor
    public func extendsSignedService(in log: MembershipLog, at signedAt: UInt64) throws -> Bool {
        guard renewableService, signedAt <= 9_007_199_254_740_991, log.frozen() == nil,
              let expiry, expiry.timeIntervalSince1970 > 0,
              let member = log.member(deviceId: "svc-" + id), member.kind == "service", member.status == .active,
              let current = member.expiresAt, try RemoteServiceKeyFingerprint.compute(member.authKey) == r9Svc
        else { return false }
        let proposed = min(UInt64(expiry.timeIntervalSince1970) * 1_000, signedAt + 90 * 86_400_000)
        return proposed > current && proposed > signedAt
    }

    @MainActor
    public func canRestrictSessions(in log: MembershipLog, at signedAt: UInt64) throws -> Bool {
        let service = "svc-" + id
        guard renewableService, log.frozen() == nil, let member = log.member(deviceId: service),
              member.kind == "service", member.status == .active,
              try RemoteServiceKeyFingerprint.compute(member.authKey) == r9Svc,
              let grant = log.serviceGrant(deviceId: service), grant.expiresAt > signedAt,
              let expiry, Date(timeIntervalSince1970: Double(grant.expiresAt) / 1_000) <= expiry
        else { return false }
        return grant.scope.sessions.map { $0.count > 1 } ?? true
    }
}

public struct RemoteServiceReview: Equatable, Sendable {
    public let account: String
    public let serviceID: String
    public let manager: String
    public let predecessor: String
    public let hosts: [String]
    public let sessions: [String]?
    public let groups: [String]?
    public let operations: [String]
    public let expiresAt: Date

    public func check(record: PortalIntegrationRecord, hosts: [String], sessions: [String]?, groups: [String]?, now: Date = Date(), markTasks: Bool = false) throws {
        try record.validate()
        var expected = record.serviceOperations
        if markTasks {
            guard Set(record.scopes).isSuperset(of: ["agent.view", "agent.prompt"]) else { throw AccountLoginError.changed }
            expected.formUnion(["message", "notify"])
        }
        guard Set(self.hosts) == Set(hosts), self.sessions.map(Set.init) == sessions.map(Set.init),
              self.groups.map(Set.init) == groups.map(Set.init), Set(operations) == expected,
              let expiry = record.expiry, expiresAt <= expiry, expiresAt > now else { throw AccountLoginError.changed }
    }

    /// An agent's own commands (`/model`) can do what each of these allows, so a host takes one only with all of them.
    public var sendsCommands: Bool {
        Set(operations).isSuperset(of: ["prompt", "interrupt", "stop", "launch", "approval"])
    }

    public var requiredHostFeatures: Set<String> {
        let mapping = ["launch": "host.launch", "message": "host.messages", "notify": "host.work"]
        return Set(operations.compactMap { mapping[$0] })
    }

    public init(approval: RemoteServiceApproval) throws {
        guard let body = try JSONSerialization.jsonObject(with: Data(approval.bodyJSON.utf8)) as? [String: Any],
              let account = body["account_id"] as? String, let manager = body["signer"] as? String,
              let predecessor = body["prev_hash"] as? String else { throw AccountLoginError.invalidResponse }
        let subject = approval.previousExpiry == nil ? body["member"] as? [String: Any] : body
        guard let member = subject, let id = member["device_id"] as? String,
              let expiry = member["expires_at"] as? NSNumber, let scope = member["scope"] as? [String: Any],
              let hosts = scope["hosts"] as? [String], let operations = scope["ops"] as? [String]
        else { throw AccountLoginError.invalidResponse }
        self.account = account; self.serviceID = id; self.manager = manager; self.predecessor = predecessor
        self.hosts = hosts; self.operations = operations
        sessions = scope["sessions"] as? [String]; groups = scope["groups"] as? [String]
        expiresAt = Date(timeIntervalSince1970: expiry.doubleValue / 1000)
    }
}

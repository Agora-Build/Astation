import AtemClient
import Foundation

public enum RemoteServiceKeyFingerprint {
    public static func compute(_ key: PublicKeyData) throws -> String {
        return try serviceKeyFingerprint(authKey: key)
    }
}

public enum RemoteIntegrationChange: String {
    case approve, enrollSDK, renew, restrictSessions
}

/// Application consent context; only the existing R9 body is signed.
/// Persist it beside the publisher in the caller's protected checkpoint.
public struct RemoteServiceApproval: Codable, Equatable, Sendable {
    public var change: RemoteIntegrationChange {
        if sdkPublicKeyJSON != nil { return .enrollSDK }
        if restrictedSessions != nil { return .restrictSessions }
        return previousExpiry == nil ? .approve : .renew
    }
    public let operationID: String
    public let integrationID: String
    public let issuer: String
    public let ownerAccount: String
    public let stationOrigin: String
    public let genesisHash: String
    public let bodyJSON: String
    public let fingerprint: String
    /// Present when changing an existing signed grant.
    public let previousExpiry: UInt64?
    public let restrictedSessions: [String]?
    /// The public key supplied by an independent holder, retained with its review.
    public private(set) var sdkPublicKeyJSON: String?

    @MainActor
    public init(stationDraft draft: StationServiceDraft, record: PortalIntegrationRecord, issuer: String,
                owner: String, log: MembershipLog, manager: String, hosts: [String], sessions: [String]?,
                projects: [String]?, markTasks: Bool, signedAt: UInt64, now: HostClock) throws {
        let service = "svc-" + record.id
        guard draft.integrationId == record.id, draft.issuer == issuer, draft.ownerAccount == owner,
              draft.stationOrigin == record.stationOrigin, draft.genesisHash == log.genesisHash(),
              record.canReviewAccess,
              log.member(deviceId: service) == nil, (1...64).contains(hosts.count),
              Set(hosts).count == hosts.count, hosts.allSatisfy({ log.host(hostId: $0) != nil }),
              [sessions, projects].compactMap({ $0 }).allSatisfy({ (1...64).contains($0.count) && Set($0).count == $0.count })
        else { throw AccountLoginError.changed }
        try self.init(operationID: UUID().uuidString, integrationID: record.id, issuer: issuer, ownerAccount: owner,
            stationOrigin: record.stationOrigin, bodyJSON: draft.bodyJSON, log: log, managerID: manager, now: now)
        let review = try RemoteServiceReview(approval: self)
        try review.check(record: record, hosts: hosts, sessions: sessions, projects: projects,
            now: Date(timeIntervalSince1970: Double(now.wallMs) / 1000), markTasks: markTasks)
        guard review.serviceID == service, draft.fingerprint == fingerprint,
              let member = try Self.object(bodyJSON)["member"] as? [String: Any],
              let keyFields = member["auth_key"] as? [String: Any] else { throw AccountLoginError.changed }
        let key = try Self.signingKey(keyFields)
        guard !log.members().contains(where: { $0.authKey == key }) else { throw StationIntegrationError.sdkKeyInUse }
        let action = try serviceAddAction(deviceId: service, authKey: key, scope: ServiceScopeInfo(hosts: hosts.sorted(),
            projects: projects?.sorted(), sessions: sessions?.sorted(), ops: review.operations.sorted()),
            expiresAt: try Self.number(member["expires_at"]), signedAt: signedAt)
        guard try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: action) == bodyJSON
        else { throw AccountLoginError.changed }
    }

    @MainActor
    public init(sdkPublicKeyJSON: String, record: PortalIntegrationRecord, issuer: String, ownerAccount: String,
                hosts: [String], sessions: [String]?, projects: [String]?, log: MembershipLog,
                managerID: String, now: HostClock) throws {
        try record.validate()
        guard record.acceptsSDKViewKey, let limit = record.expiry, limit.timeIntervalSince1970 > 0,
              (1...64).contains(hosts.count), Set(hosts).count == hosts.count,
              hosts.allSatisfy({ log.host(hostId: $0) != nil }),
              [sessions, projects].compactMap({ $0 }).allSatisfy({ (1...64).contains($0.count) && Set($0).count == $0.count }),
              log.member(deviceId: "svc-" + record.id) == nil else { throw AccountLoginError.changed }
        guard sdkPublicKeyJSON.utf8.count <= 512 else { throw StationIntegrationError.invalidSDKKey }
        let encoded: String
        let key: PublicKeyData
        do {
            encoded = try canonicalJson(json: sdkPublicKeyJSON)
            key = try Self.signingKey(Self.object(encoded))
        } catch { throw StationIntegrationError.invalidSDKKey }
        // Portal identifies the service key by fingerprint throughout its lifecycle.
        guard !log.members().contains(where: { $0.authKey == key }) else { throw StationIntegrationError.sdkKeyInUse }
        let scope = ServiceScopeInfo(hosts: hosts.sorted(), projects: projects?.sorted(), sessions: sessions?.sorted(), ops: ["view"])
        let expiry = min(UInt64(limit.timeIntervalSince1970) * 1_000, now.wallMs + 90 * 86_400_000)
        let action = try serviceAddAction(deviceId: "svc-" + record.id, authKey: key, scope: scope,
            expiresAt: expiry, signedAt: now.wallMs)
        let body = try log.draftEntry(signer: managerID, signedAt: now.wallMs, actionJson: action)
        try self.init(operationID: UUID().uuidString, integrationID: record.id, issuer: issuer, ownerAccount: ownerAccount,
            stationOrigin: record.stationOrigin, bodyJSON: body, log: log, managerID: managerID, now: now)
        self.sdkPublicKeyJSON = encoded
        try checkSDKEnrollment(record: record, now: now.wallMs)
    }

    public func checkSDKEnrollment(record: PortalIntegrationRecord, now: UInt64) throws {
        try validateContext()
        try record.validate()
        let review = try RemoteServiceReview(approval: self)
        guard sdkPublicKeyJSON != nil, record.acceptsSDKViewKey, record.id == integrationID,
              record.stationOrigin == stationOrigin else { throw AccountLoginError.changed }
        try review.check(record: record, hosts: review.hosts, sessions: review.sessions, projects: review.projects,
            now: Date(timeIntervalSince1970: Double(now) / 1_000))
    }

    @MainActor
    public init(operationID: String, integrationID: String, issuer: String, ownerAccount: String, stationOrigin: String,
        bodyJSON: String, log: MembershipLog, managerID: String, now: HostClock, renewing record: PortalIntegrationRecord? = nil) throws {
        try self.init(operationID: operationID, integrationID: integrationID, issuer: issuer, ownerAccount: ownerAccount,
            stationOrigin: stationOrigin, bodyJSON: bodyJSON, log: log, managerID: managerID, now: now,
            changing: record, restrictedSessions: nil)
    }

    @MainActor
    public init(restrictingSessions sessions: [String], record: PortalIntegrationRecord, issuer: String, ownerAccount: String,
                log: MembershipLog, managerID: String, now: HostClock) throws {
        let action = try Self.sessionRestrictionAction(log: log, serviceID: "svc-" + record.id,
            sessions: sessions, signedAt: now.wallMs)
        let body = try log.draftEntry(signer: managerID, signedAt: now.wallMs, actionJson: action)
        try self.init(operationID: UUID().uuidString, integrationID: record.id, issuer: issuer, ownerAccount: ownerAccount,
            stationOrigin: record.stationOrigin, bodyJSON: body, log: log, managerID: managerID, now: now,
            changing: record, restrictedSessions: sessions.sorted())
    }

    @MainActor
    static func sessionRestrictionAction(log: MembershipLog, serviceID: String, sessions: [String], signedAt: UInt64) throws -> String {
        guard !sessions.isEmpty, Set(sessions).count == sessions.count, let grant = log.serviceGrant(deviceId: serviceID),
              grant.expiresAt > signedAt else { throw StationIntegrationError.invalidSessionRestriction }
        var scope = grant.scope
        scope.sessions = sessions.sorted()
        do { return try log.serviceNarrowingAction(deviceId: serviceID, scope: scope, expiresAt: nil, signedAt: signedAt) }
        catch { throw StationIntegrationError.invalidSessionRestriction }
    }

    @MainActor
    private init(operationID: String, integrationID: String, issuer: String, ownerAccount: String, stationOrigin: String,
        bodyJSON: String, log: MembershipLog, managerID: String, now: HostClock, changing record: PortalIntegrationRecord?,
        restrictedSessions: [String]?) throws {
        guard bodyJSON.utf8.count <= 65_536 else { throw RemoteChannelError.invalidInput }
        self.restrictedSessions = restrictedSessions
        self.operationID = operationID
        self.integrationID = integrationID
        self.issuer = issuer
        self.ownerAccount = ownerAccount
        self.stationOrigin = stationOrigin
        self.genesisHash = log.genesisHash()
        self.bodyJSON = try canonicalJson(json: bodyJSON)
        let body = try Self.object(self.bodyJSON)
        if let record {
            let id = "svc-" + integrationID
            guard let member = log.member(deviceId: id), member.kind == "service",
                  member.status == .active, let expiry = member.expiresAt else { throw AccountLoginError.changed }
            previousExpiry = expiry
            fingerprint = try RemoteServiceKeyFingerprint.compute(member.authKey)
            try checkExistingGrant(record: record, now: now.wallMs)
        } else {
            guard let member = body["member"] as? [String: Any] else { throw RemoteChannelError.invalidInput }
            previousExpiry = nil
            fingerprint = try Self.fingerprint(of: member)
        }
        try validateContext()
        _ = try checkedAction(log: log, managerID: managerID, now: now)
    }

    @MainActor
    public func prepare(publication: RemoteMembershipPublication, managerID: String, now: HostClock) throws -> SignRequest {
        try validateContext()
        let log = try publication.committedLog()
        guard log.genesisHash() == genesisHash else { throw RemoteChannelError.staleLink }
        let action = try checkedAction(log: log, managerID: managerID, now: now)
        let body = try Self.object(bodyJSON)
        let prepared = try publication.prepare(actionJSON: action, signer: managerID,
            signedAt: try Self.number(body["signed_at"]), operationContext: checkpoint())
        guard prepared == bodyJSON else { throw RemoteChannelError.invalidInput }
        return try RemoteConfirmedSigner.membershipRequest(bodyJSON: prepared, keyID: managerID)
    }

    @MainActor
    public func sign(publication: RemoteMembershipPublication, provider: AppKeyProvider,
        managerID: String, validationClock: HostClock, confirmedAt: UInt64, now: @escaping @Sendable () -> UInt64,
        current: () -> Bool) throws -> AppendRequest {
        try validateContext()
        guard current(), publication.operationContext == (try checkpoint()) else { throw RemoteChannelError.staleLink }
        let log = try publication.committedLog()
        guard log.genesisHash() == genesisHash else { throw RemoteChannelError.staleLink }
        _ = try checkedAction(log: log, managerID: managerID, now: validationClock)
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: bodyJSON, keyID: managerID)
        let signer = try RemoteConfirmedSigner(provider: provider, request: request, confirmedAt: confirmedAt, now: now)
        guard current() else { signer.invalidate(); throw RemoteChannelError.staleLink }
        let append = try publication.sign(provider: signer, keyID: managerID)
        guard try signedObjectInfo(json: append.entryJson).bodyJcs == bodyJSON else { throw RemoteChannelError.invalidInput }
        return append
    }

    public func checkpoint() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    private func validateContext() throws {
        _ = try AccountOIDCConfiguration.endpoint(issuer)
        guard (1...128).contains(operationID.utf8.count),
              let auth = URLComponents(string: issuer), auth.path.isEmpty, auth.url?.absoluteString == issuer,
              PortalIntegrationRecord.validAccountID(ownerAccount), RemoteRecoveryKit.validHash(genesisHash),
              operationID.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              PortalIntegrationRecord.validID(integrationID), PortalIntegrationRecord.validOrigin(stationOrigin),
              bodyJSON.utf8.count <= 65_536,
              try canonicalJson(json: bodyJSON) == bodyJSON, RemoteRecoveryKit.validHash(fingerprint)
        else { throw RemoteChannelError.invalidInput }
        let body = try Self.object(bodyJSON)
        if let sdkPublicKeyJSON {
            guard sdkPublicKeyJSON.utf8.count <= 512, previousExpiry == nil, restrictedSessions == nil,
                  let member = body["member"] as? [String: Any], member["device_id"] as? String == "svc-" + integrationID,
                  let scope = member["scope"] as? [String: Any], scope["ops"] as? [String] == ["view"],
                  try RemoteServiceKeyFingerprint.compute(Self.signingKey(Self.object(sdkPublicKeyJSON))) == fingerprint
            else { throw RemoteChannelError.invalidInput }
        }
        if previousExpiry != nil {
            guard body["action"] as? String == "set_roles", body["device_id"] as? String == "svc-" + integrationID
            else { throw RemoteChannelError.invalidInput }
        } else {
            guard restrictedSessions == nil, body["action"] as? String == "add", let member = body["member"] as? [String: Any],
                  try Self.fingerprint(of: member) == fingerprint else { throw RemoteChannelError.invalidInput }
        }
    }

    public func checkRenewal(record: PortalIntegrationRecord, now: UInt64) throws {
        guard restrictedSessions == nil else { throw AccountLoginError.changed }
        try checkExistingGrant(record: record, now: now)
    }

    public func checkExistingGrant(record: PortalIntegrationRecord, now: UInt64) throws {
        try record.validate()
        guard let previousExpiry, record.id == integrationID, record.stationOrigin == stationOrigin,
              record.renewableService, record.r9Svc == fingerprint, let limit = record.expiry,
              limit.timeIntervalSince1970 > 0 else { throw AccountLoginError.changed }
        let body = try Self.object(bodyJSON)
        let signedAt = try Self.number(body["signed_at"])
        let expires = try Self.number(body["expires_at"])
        guard expires > now else { throw AccountLoginError.changed }
        if restrictedSessions != nil {
            guard expires == previousExpiry, Date(timeIntervalSince1970: Double(expires) / 1_000) <= limit else {
                throw AccountLoginError.changed
            }
        } else {
            let policyLimit = UInt64(limit.timeIntervalSince1970) * 1_000
            guard expires == min(policyLimit, signedAt + 90 * 86_400_000) else { throw AccountLoginError.changed }
        }
        let review = try RemoteServiceReview(approval: self)
        var allowed = record.serviceOperations
        if Set(record.scopes).isSuperset(of: ["agent.view", "agent.prompt"]) {
            allowed.formUnion(["message", "notify"])
        }
        guard Set(review.operations).isSubset(of: allowed) else { throw AccountLoginError.changed }
    }

    @MainActor
    func checkedAction(log: MembershipLog, managerID: String, now: HostClock) throws -> String {
        let log = log.snapshot()
        _ = try log.advance(now: now)
        let body = try Self.object(bodyJSON)
        let signedAt = try Self.number(body["signed_at"])
        guard log.frozen() == nil, let manager = log.member(deviceId: managerID), manager.kind == "native",
              manager.status == .active, manager.roles.contains("manage"), signedAt <= now.wallMs,
              body["account_id"] as? String == log.accountId() else { throw RemoteChannelError.invalidInput }
        let action: String
        if let previousExpiry {
            let id = "svc-" + integrationID
            let expiry = try Self.number(body["expires_at"])
            guard expiry > now.wallMs, let member = log.member(deviceId: id),
                  member.status == .active, member.expiresAt == previousExpiry,
                  try RemoteServiceKeyFingerprint.compute(member.authKey) == fingerprint else { throw AccountLoginError.changed }
            // Rebuild the entire action from signed membership. A changed scope
            // or target in a Station draft cannot reach the owner's key.
            if let restrictedSessions {
                action = try Self.sessionRestrictionAction(log: log, serviceID: id, sessions: restrictedSessions, signedAt: signedAt)
            } else {
                action = try log.serviceRenewalAction(deviceId: id, expiresAt: expiry, signedAt: signedAt)
            }
            if let refusal = try log.checkChange(actionJson: action, nowMs: signedAt) {
                if case let .serviceChangeTooSoon(_, retryAt) = refusal {
                    throw StationIntegrationError.renewalTooSoon(Date(timeIntervalSince1970: Double(retryAt) / 1_000))
                }
                throw RemoteRecoveryError.requiresReview
            }
        } else {
            guard let member = body["member"] as? [String: Any], member["kind"] as? String == "service",
                  member["roles"] as? [String] == ["service"], member["enc_key"] == nil,
                  try Self.number(member["expires_at"]) > now.wallMs else { throw RemoteChannelError.invalidInput }
            action = try Self.json(["action": "add", "member": member])
        }
        let expected = try log.draftEntry(signer: managerID, signedAt: signedAt, actionJson: action)
        guard expected == bodyJSON else { throw RemoteRecoveryError.confirmationRequired }
        return action
    }

    private static func fingerprint(of member: [String: Any]) throws -> String {
        guard let key = member["auth_key"] as? [String: Any] else { throw RemoteChannelError.invalidInput }
        return try RemoteServiceKeyFingerprint.compute(signingKey(key))
    }

    private static func signingKey(_ key: [String: Any]) throws -> PublicKeyData {
        guard Set(key.keys) == ["alg", "pub"], let alg = key["alg"] as? String,
              let encoded = key["pub"] as? String, ["p256", "ed25519"].contains(alg),
              let bytes = RemoteRecoveryKit.decodeBase64URL(encoded, count: alg == "p256" ? 65 : 32)
        else { throw RemoteChannelError.invalidInput }
        let result = PublicKeyData(alg: alg == "p256" ? .p256 : .ed25519, raw: bytes)
        try checkPublicKey(key: result)
        return result
    }

    private static func object(_ value: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else {
            throw RemoteChannelError.invalidInput
        }
        return object
    }
    private static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: .sortedKeys), as: UTF8.self)
    }
    private static func number(_ value: Any?) throws -> UInt64 {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue >= 0, value.doubleValue <= 9_007_199_254_740_991,
              value.doubleValue.rounded(.towardZero) == value.doubleValue else { throw RemoteChannelError.invalidInput }
        return value.uint64Value
    }
}

import AtemClient
import Foundation

/// The target is the hash of the signed recovery_add, including the replacement's keys and roles.
public struct RemotePhoneRecoveryRequest: Equatable, Sendable {
    public let genesis: String
    public let head: String
    public let target: String
    public let device: String
    public let roles: [String]

    private init?(device: String, in log: MembershipLog) {
        guard log.frozen() == nil, let member = log.member(deviceId: device), member.kind == "native",
              member.status == .pending, let entry = member.pendingEntryHash else { return nil }
        self.device = device
        self.target = entry
        self.roles = member.roles
        self.genesis = log.genesisHash()
        self.head = log.head().hash
    }

    static func pending(in log: MembershipLog, now: HostClock) throws -> [Self] {
        guard log.frozen() == nil else { return [] }
        return try log.pendingRecovery(now: now).compactMap { request in
            guard request.action == "recovery_add", let row = Self(device: request.subject, in: log),
                  row.target == request.entryHash else { return nil }
            return row
        }.sorted { $0.device < $1.device }
    }

    func body(in log: MembershipLog, manager: String, allow: Bool, signedAt: UInt64) throws -> String {
        guard Self(device: device, in: log) == self, let signer = log.member(deviceId: manager),
              signer.status == .active, signer.kind == "native", signer.roles.contains("manage"),
              manager != device, RemoteRecoveryKit.validHash(target) else { throw RemoteRecoveryError.requiresReview }
        let action = allow ? "recovery_approve" : "recovery_veto"
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["action": action, "target": target]), as: UTF8.self)
        let body = try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: json)
        guard try membershipRequiredVersion(bodyJson: body) == nil else { throw RemoteRecoveryError.requiresReview }
        return body
    }
}

/// A role change is reviewed separately from the QR invitation that enrolled the device.
public struct RemotePhoneTrustedDevice: Sendable {
    public enum Role: String, Codable, Sendable { case control, manage }

    public let device: String
    public let roles: [String]
    public let genesis: String
    public let head: String

    public static func active(in log: MembershipLog, excluding manager: String) -> [Self] {
        guard log.frozen() == nil else { return [] }
        return log.members().filter { $0.kind == "native" && $0.status == .active && $0.deviceId != manager }
            .map { Self(device: $0.deviceId, roles: $0.roles.sorted(), genesis: log.genesisHash(), head: log.head().hash) }
            .sorted { $0.device < $1.device }
    }
}

/// Removing a native member: the refusals a manager sees before anything is signed. The core's
/// `last_manager` stays the backstop.
public enum RemoteTrustedDeviceRemoval {
    public enum Refusal: LocalizedError, Equatable {
        case thisDevice, lastManager, notListed, notManager

        public var errorDescription: String? {
            switch self {
            case .thisDevice: return "A device can't remove itself. Remove it from another manager."
            case .lastManager:
                return "This is the account's only manager, so it can't be removed. Add another manager first. "
                    + "If every manager is lost, restore from the Recovery Kit on a replacement device."
            case .notListed: return "That device is no longer an active member. Refresh the device list."
            case .notManager: return "Only a current manager can remove devices. Refresh the device list."
            }
        }
    }

    /// The `remove` action `signer` may sign for `device`, or why not.
    public static func action(removing device: String, signer: String, in log: MembershipLog) throws -> String {
        guard log.frozen() == nil, let manager = log.member(deviceId: signer), manager.kind == "native",
              manager.status == .active, manager.roles.contains("manage") else { throw Refusal.notManager }
        if device == signer {
            let managers = log.members().filter { $0.kind == "native" && $0.status == .active && $0.roles.contains("manage") }
            throw managers.count == 1 ? Refusal.lastManager : Refusal.thisDevice
        }
        guard let member = log.member(deviceId: device), member.kind == "native", member.status == .active else {
            throw Refusal.notListed
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["action": "remove", "device_id": device],
            options: [.sortedKeys]), as: UTF8.self)
    }
}

enum RemotePhoneMemberDecision: Equatable {
    case recovery(target: String, allow: Bool)
    case setRoles(device: String, roles: [String], changing: RemotePhoneTrustedDevice.Role = .manage)
    case removeDevice(String)
    case removeService(RemoteServiceRemoval)
    case removeHost(String)
    case hostSending(String, RemoteHostSenderReview.Operation)
    case hostKey(RemotePairingHostKey, replacing: String? = nil, retirePrevious: Bool = false)
    case project(RemoteMessagingProjectChange)
    case service(RemotePhoneIntegrationGrant)

    init(fields: [String: Any], projectKind: RemoteMessagingProjectChange.Kind? = nil, rotationFrom: String? = nil,
         changedRole: RemotePhoneTrustedDevice.Role? = nil) throws {
        switch fields["action"] as? String {
        case "project_set":
            guard let projectKind, projectKind != .remove, let project = fields["project"] as? [String: Any],
                  let name = project["name"] as? String, let hosts = project["hosts"] as? [String],
                  let operations = project["ops"] as? [String] else { throw RemoteRecoveryError.invalidCheckpoint }
            self = try .project(.init(kind: projectKind, name: name, hosts: hosts, operations: operations))
        case "project_remove":
            guard projectKind == .remove, let name = fields["name"] as? String else { throw RemoteRecoveryError.invalidCheckpoint }
            self = try .project(.init(kind: .remove, name: name, hosts: [], operations: []))
        case "recovery_approve", "recovery_veto":
            guard let target = fields["target"] as? String, RemoteRecoveryKit.validHash(target) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            self = .recovery(target: target, allow: fields["action"] as? String == "recovery_approve")
        case "set_roles":
            guard let device = fields["device_id"] as? String, RemoteRecoveryKit.validID(device),
                  let roles = fields["roles"] as? [String], roles == Array(Set(roles)).sorted(),
                  roles.contains("view"), Set(roles).isSubset(of: ["view", "control", "manage"]) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            self = .setRoles(device: device, roles: roles, changing: changedRole ?? .manage)
        case "remove":
            guard let device = fields["device_id"] as? String, RemoteRecoveryKit.validID(device) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            self = .removeDevice(device)
        case "remove_host":
            guard let host = fields["host_id"] as? String, RemoteRecoveryKit.validID(host) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            self = .removeHost(host)
        case "host_enc_key":
            let retire = fields["retire_previous"] != nil
            if retire {
                guard rotationFrom != nil, let value = fields["retire_previous"] as? NSNumber,
                      CFGetTypeID(value) == CFBooleanGetTypeID(), value.boolValue else { throw RemoteRecoveryError.invalidCheckpoint }
            }
            self = try .hostKey(RemotePairingHostKey(fields: fields.filter { ["host_id", "host_trust_gen", "enc_key", "enc_sig"].contains($0.key) }),
                replacing: rotationFrom, retirePrevious: retire)
        case "host_sender_revoke", "host_sender_readmit":
            guard let host = fields["host_id"] as? String, RemoteRecoveryKit.validID(host) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            if fields["action"] as? String == "host_sender_revoke" {
                guard let interrupt = fields["interrupt_running"] as? NSNumber, CFGetTypeID(interrupt) == CFBooleanGetTypeID()
                else { throw RemoteRecoveryError.invalidCheckpoint }
                self = .hostSending(host, .revoke(interruptRunning: interrupt.boolValue))
            } else { self = .hostSending(host, .readmit) }
        default: throw RemoteRecoveryError.invalidCheckpoint
        }
    }

    @MainActor
    func body(in log: MembershipLog, manager: String, signedAt: UInt64, now: HostClock) throws -> String {
        switch self {
        case .service(let grant):
            let approval = grant.approval
            guard log.genesisHash() == approval.genesisHash,
                  grant.record.id == approval.integrationID,
                  grant.record.stationOrigin == approval.stationOrigin else { throw AccountLoginError.changed }
            if approval.change == .enrollSDK { try approval.checkSDKEnrollment(record: grant.record, now: now.wallMs) }
            else if approval.previousExpiry != nil { try approval.checkExistingGrant(record: grant.record, now: now.wallMs) }
            else {
                guard grant.record.canReviewAccess else { throw AccountLoginError.changed }
                let review = try RemoteServiceReview(approval: approval)
                let marks = !grant.record.serviceOperations.isSuperset(of: review.operations)
                try review.check(record: grant.record, hosts: review.hosts, sessions: review.sessions, projects: review.projects,
                    now: Date(timeIntervalSince1970: Double(now.wallMs) / 1000), markTasks: marks)
            }
            _ = try approval.checkedAction(log: log, managerID: manager, now: now)
            return approval.bodyJSON
        case .project(let change):
            guard let signer = log.member(deviceId: manager), signer.status == .active, signer.kind == "native",
                  signer.roles.contains("manage"), log.frozen() == nil, signedAt <= now.wallMs else { throw RemoteRecoveryError.requiresReview }
            let action = try change.action(in: log, signedAt: signedAt)
            guard try log.checkChange(actionJson: action, nowMs: signedAt) == nil else { throw RemoteRecoveryError.requiresReview }
            let body = try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: action)
            guard try membershipRequiredVersion(bodyJson: body)?.action == (change.kind == .remove ? "project_remove" : "project_set")
            else { throw RemoteVerifierGateError.unsupportedEntry }
            return body
        case .recovery(let target, let allow):
            guard let row = try RemotePhoneRecoveryRequest.pending(in: log, now: now).first(where: { $0.target == target }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return try row.body(in: log, manager: manager, allow: allow, signedAt: signedAt)
        case .setRoles(let device, let roles, let role):
            guard let member = log.member(deviceId: device), roles == Array(Set(roles)).sorted() else {
                throw RemoteRecoveryError.requiresReview
            }
            let changed = Set(member.roles).symmetricDifference(roles)
            // An approved manager request promotes as the Mac does: manage comes with control, and nothing is dropped.
            let promotion = role == .manage && changed == ["control", "manage"] && Set(roles).isSuperset(of: member.roles)
            guard changed == [role.rawValue] || promotion else { throw RemoteRecoveryError.requiresReview }
            return try deviceBody(["action": "set_roles", "roles": roles], for: device, manager: manager, log: log, signedAt: signedAt)
        case .removeDevice(let device):
            _ = try RemoteTrustedDeviceRemoval.action(removing: device, signer: manager, in: log)
            return try deviceBody(["action": "remove"], for: device, manager: manager, log: log, signedAt: signedAt)
        case .removeService(let removal):
            guard try RemoteServiceRemoval.activeServices(in: log)[removal.fingerprint] == [removal.device] else {
                throw RemoteRecoveryError.requiresReview
            }
            return try deviceBody(["action": "remove"], for: removal.device, kind: "service", manager: manager, log: log, signedAt: signedAt)
        case .removeHost(let host):
            guard log.frozen() == nil, signedAt <= now.wallMs, log.host(hostId: host) != nil,
                  let signer = log.member(deviceId: manager), signer.kind == "native", signer.status == .active,
                  signer.roles.contains("manage") else { throw RemoteRecoveryError.requiresReview }
            let action = String(decoding: try JSONSerialization.data(withJSONObject: ["action": "remove_host", "host_id": host]), as: UTF8.self)
            let body = try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: action)
            guard try membershipRequiredVersion(bodyJson: body) == nil else { throw RemoteVerifierGateError.unsupportedEntry }
            return body
        case .hostKey(let key, let previous, let retire):
            guard log.frozen() == nil, signedAt <= now.wallMs, let signer = log.member(deviceId: manager),
                  signer.kind == "native", signer.status == .active, signer.roles.contains("manage") else {
                throw RemoteRecoveryError.requiresReview
            }
            let action = try key.action(in: log, replacing: previous, retirePrevious: retire, signedAt: signedAt)
            guard try log.checkChange(actionJson: action, nowMs: signedAt) == nil else { throw RemoteRecoveryError.requiresReview }
            return try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: action)
        case .hostSending(let host, let operation):
            guard let signer = log.member(deviceId: manager), signer.status == .active, signer.kind == "native",
                  signer.roles.contains("manage"), log.frozen() == nil, signedAt <= now.wallMs else {
                throw RemoteRecoveryError.requiresReview
            }
            let action = try RemoteHostSenderReview.action(hostID: host, operation: operation, signedAt: signedAt, log: log)
            return try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: action)
        }
    }

    private func deviceBody(_ fields: [String: Any], for device: String, kind: String = "native", manager: String, log: MembershipLog, signedAt: UInt64) throws -> String {
        guard let signer = log.member(deviceId: manager), signer.status == .active, signer.kind == "native",
              signer.roles.contains("manage"), let member = log.member(deviceId: device), member.status == .active,
              member.kind == kind, device != manager, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        var action = fields
        action["device_id"] = device
        let json = String(decoding: try JSONSerialization.data(withJSONObject: action), as: UTF8.self)
        let body = try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: json)
        guard try membershipRequiredVersion(bodyJson: body) == nil else { throw RemoteRecoveryError.requiresReview }
        return body
    }
}

// Create and restrict sign the same wire action. Keep the reviewed intent alongside the original bytes.
struct RemotePhoneIntegrationGrant: Codable, Equatable {
    let approval: RemoteServiceApproval
    let record: PortalIntegrationRecord

    @MainActor
    func checkCommitted(in log: MembershipLog, now: Date) throws {
        if approval.previousExpiry == nil {
            try PortalIntegrationHTTP.checkCommitted(approval, in: log, now: now)
            return
        }
        // A later owner decision may have changed access again. The receipt proves this change was recorded.
        guard log.frozen() == nil, log.genesisHash() == approval.genesisHash,
              try log.entries().contains(where: { try signedObjectInfo(json: $0).bodyJcs == approval.bodyJSON })
        else { throw AccountLoginError.changed }
    }

    @MainActor
    func finish(_ latest: PortalIntegrationRecord, in log: MembershipLog, now: Date,
        acknowledge: () async throws -> Void) async throws {
        try checkCommitted(in: log, now: now)
        guard approval.previousExpiry == nil else { return }
        guard latest.id == approval.integrationID, latest.role == "owner", latest.stationOrigin == approval.stationOrigin,
              latest.stationRemoved != true, latest.pendingHostRevocation != true else { throw AccountLoginError.changed }
        if latest == record && latest.canReviewAccess { try await acknowledge() }
        else {
            guard ["provisioning", "waiting_for_host", "ready"].contains(latest.state),
                  latest.r9Svc == approval.fingerprint else { throw AccountLoginError.changed }
        }
    }
}

private struct RemoteSignedDecision: Codable {
    var changedRole: RemotePhoneTrustedDevice.Role?
    var rotationFrom: String?
    var kind: RemoteMessagingProjectChange.Kind?
    var service: RemotePhoneIntegrationGrant?
    var removal: RemoteServiceRemoval?
    let entry: String
}

public struct RemotePendingHostChange {
    public let entryHash: String
    public let host: String
    public let action: String
    public let keyID: String?
}

private struct RemoteSignedMemberDecision {
    let request: AppendRequest
    let decision: RemotePhoneMemberDecision

    func hostChange() throws -> RemotePendingHostChange? {
        switch decision {
        case .hostSending(let host, let operation):
            let action: String
            switch operation {
            case .readmit: action = "readmit"
            case .revoke(let interrupt): action = interrupt ? "revokeAndInterrupt" : "revoke"
            }
            return .init(entryHash: request.entryHash, host: host, action: action, keyID: nil)
        case .hostKey(let key, let previous, let retire):
            let action = previous == nil ? "confirmKey" : (retire ? "rotateAndRetire" : "rotateKey")
            return try .init(entryHash: request.entryHash, host: key.hostID, action: action, keyID: encKid(encKey: key.publicKey))
        default: return nil
        }
    }

    init(_ data: Data, in log: MembershipLog, managerID: String) throws {
        let details = data.starts(with: Data("bplist00".utf8)) ? try PropertyListDecoder().decode(RemoteSignedDecision.self, from: data) : nil
        guard let entry = details?.entry ?? String(data: data, encoding: .utf8) else { throw RemoteRecoveryError.invalidCheckpoint }
        let info = try signedObjectInfo(json: entry)
        let body = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any]
        guard let hash = info.entryHash, let body, let sequence = body["seq"] as? UInt64,
              (2...9_007_199_254_740_991).contains(sequence),
              log.genesisHash() == body["genesis_hash"] as? String, log.accountId() == body["account_id"] as? String,
              body["signer"] as? String == managerID, let previous = body["prev_hash"] as? String, RemoteRecoveryKit.validHash(previous) else { throw RemoteRecoveryError.invalidCheckpoint }
        request = AppendRequest(entryJson: entry, entryHash: hash, expected: LogHead(seq: sequence - 1, hash: previous))
        if let removal = details?.removal {
            guard details?.kind == nil, details?.service == nil, body["action"] as? String == "remove",
                  body["device_id"] as? String == removal.device, PortalIntegrationRecord.validID(removal.integration),
                  RemoteRecoveryKit.validHash(removal.fingerprint) else { throw RemoteRecoveryError.invalidCheckpoint }
            decision = .removeService(removal)
        } else if let grant = details?.service {
            guard details?.kind == nil, grant.approval.bodyJSON == info.bodyJcs, grant.approval.genesisHash == log.genesisHash(),
                  grant.record.id == grant.approval.integrationID else { throw RemoteRecoveryError.invalidCheckpoint }
            decision = .service(grant)
        } else {
            if let previous = details?.rotationFrom {
                guard body["action"] as? String == "host_enc_key", details?.kind == nil,
                      previous.utf8.count == 16, previous.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw RemoteRecoveryError.invalidCheckpoint }
            }
            if details?.changedRole != nil, body["action"] as? String != "set_roles" { throw RemoteRecoveryError.invalidCheckpoint }
            decision = try RemotePhoneMemberDecision(fields: body, projectKind: details?.kind, rotationFrom: details?.rotationFrom,
                changedRole: details?.changedRole)
        }
    }
}

private enum RemotePhoneDecisionError: LocalizedError {
    case previousDecisionPending
    var errorDescription: String? { "Retry your previously confirmed device decision before choosing another." }
}

@MainActor
struct RemotePhoneDecisionPublisher {
    let identity: RemoteAppleDeviceIdentity
    let appendEntry: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply
    let now: () -> HostClock
    let read: () throws -> Data?
    let write: (Data) throws -> Void
    let readServiceReceipt: () throws -> Data?
    let writeServiceReceipt: (Data) throws -> Void
    let archiveSupersededHostEntry: (Data) throws -> Void

    // Keep the Portal receipt after the append slot becomes available to other manager actions.
    func pendingService(in log: MembershipLog) throws -> RemotePhoneIntegrationGrant? {
        if let data = try read(), !data.isEmpty {
            let signed = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
            if case .removeService = signed.decision, signed.request.expected != log.head() {
                _ = try reconcile(signed.request, decision: signed.decision, in: log)
            } else if case .service(let grant) = signed.decision {
                if signed.request.expected == log.head() { return grant }
                _ = try reconcile(signed.request, decision: signed.decision, in: log)
            }
        }
        guard let data = try readServiceReceipt(), !data.isEmpty else { return nil }
        let grant = try PropertyListDecoder().decode(RemotePhoneIntegrationGrant.self, from: data)
        guard log.genesisHash() == grant.approval.genesisHash, log.frozen() == nil,
              try log.entries().contains(where: { try signedObjectInfo(json: $0).bodyJcs == grant.approval.bodyJSON })
        else { throw RemoteRecoveryError.requiresReview }
        return grant
    }

    func finishReceipt(_ grant: RemotePhoneIntegrationGrant) throws {
        guard let data = try readServiceReceipt(),
              try PropertyListDecoder().decode(RemotePhoneIntegrationGrant.self, from: data) == grant
        else { throw RemoteRecoveryError.requiresReview }
        try writeServiceReceipt(Data())
    }

    func pendingProject(in log: MembershipLog) throws -> (change: RemoteMessagingProjectChange, head: String)? {
        guard let data = try read(), !data.isEmpty else { return nil }
        let saved = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        guard case .project(let change) = saved.decision else { return nil }
        return (change, saved.request.expected.hash)
    }

    func pendingHostChange(in log: MembershipLog) throws -> RemotePendingHostChange? {
        guard let data = try read(), !data.isEmpty else { return nil }
        return try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID).hostChange()
    }

    func resumeHostChange(entryHash: String, verified: () async throws -> MembershipLog, check: () throws -> Void) async throws -> Bool {
        let log = try await verified()
        guard let data = try read(), !data.isEmpty else { throw RemoteRecoveryError.requiresReview }
        let saved = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        guard saved.request.entryHash == entryHash, try saved.hostChange() != nil else { throw RemoteRecoveryError.requiresReview }
        return try await finishSigned(saved.request, decision: saved.decision, in: log, verified: verified, check: check)
    }

    /// A signed `remove_host` still waiting at `log`'s head.
    func pendingHostRemoval(in log: MembershipLog) throws -> String? {
        guard let data = try read(), !data.isEmpty else { return nil }
        let saved = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        guard saved.request.expected == log.head(), case .removeHost(let host) = saved.decision else { return nil }
        return host
    }

    /// The owner gave up on a signed `remove_host`. It is kept as evidence: the Station may hold it.
    func cancelHostRemoval(_ host: String, in log: MembershipLog) throws {
        guard let data = try read(), !data.isEmpty else { return }
        let saved = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        guard case .removeHost(host) = saved.decision else { throw RemoteRecoveryError.requiresReview }
        try archiveSupersededHostEntry(Data(saved.request.entryJson.utf8))
        try write(Data())
    }

    func savedHostKey(host: String, head: String, in log: MembershipLog) throws -> RemotePairingHostKey? {
        guard let data = try read(), !data.isEmpty else { return nil }
        let saved = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        guard saved.request.expected.hash == head, case .hostKey(let key, nil, false) = saved.decision, key.hostID == host else { return nil }
        return key
    }

    func hasOutstanding(in log: MembershipLog) throws -> Bool {
        guard let data = try read(), !data.isEmpty else { return false }
        let signed = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        if signed.request.expected == log.head() { return true }
        _ = try Self.contains(signed.request, in: log)
        return false
    }

    /// An owner confirmation of the action an entry completes also covers the entry within 25 seconds, as on the Mac.
    /// Signing must still follow it within 30.
    static func covers(_ confirmation: HostClock, now: HostClock) -> Bool {
        now.bootId == confirmation.bootId && now.monoMs >= confirmation.monoMs && now.monoMs - confirmation.monoMs < 25_000
    }

    /// `reusing`: the owner's confirmation of the action this entry completes, asked again once it no longer `covers`.
    func publish(head: String, decision: RemotePhoneMemberDecision,
        verified: () async throws -> MembershipLog, check: () throws -> Void,
        collect: ((SignRequest, MembershipLog) async throws -> RemoteHostMembershipEvidence)? = nil,
        validatePolicy: () async throws -> Void = {},
        reusing confirmation: HostClock? = nil,
        confirm: (MembershipLog) async throws -> Bool) async throws {
        let deviceID = identity.publicIdentity.deviceID
        var log = try await verified()
        if case .service(let grant) = decision {
            if let pending = try pendingService(in: log) {
                guard pending == grant else { throw RemotePhoneDecisionError.previousDecisionPending }
                if try readServiceReceipt()?.isEmpty == false { return }
            }
        }
        var request: AppendRequest?
        if let data = try read(), !data.isEmpty {
            let saved = try RemoteSignedMemberDecision(data, in: log, managerID: deviceID)
            let pending = saved.request
            let same = saved.decision == decision && pending.expected.hash == head
            if log.head() == pending.expected {
                guard same, log.head().hash == head else { throw RemotePhoneDecisionError.previousDecisionPending }
                request = pending
            } else {
                let satisfied = try reconcile(pending, decision: saved.decision, in: log)
                if satisfied && same { return }
            }
        }
        guard log.head().hash == head else {
            throw RemoteRecoveryError.requiresReview
        }
        let append: AppendRequest
        if let request { append = request }
        else {
            let stamp = now().wallMs
            let body = try decision.body(in: log, manager: deviceID, signedAt: stamp, now: now())
            let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: deviceID)
            let before: RemoteHostMembershipEvidence?
            if try membershipRequiredVersion(bodyJson: body) != nil {
                guard let collect else { throw RemoteVerifierGateError.unconfirmedVerifiers }
                before = try await collect(request, log)
                try before?.check(request, log)
            } else { before = nil }
            try check()
            try await validatePolicy()
            let confirmed: HostClock
            if let confirmation, Self.covers(confirmation, now: now()) { confirmed = confirmation }
            else {
                guard try await confirm(log) else { throw RemoteRecoveryError.confirmationRequired }
                confirmed = now()
            }
            log = try await verified()
            let authorize = try await before?.refresh(log)
            try await validatePolicy()
            if case .removeService = decision { log = try await verified() }
            else if case .service = decision { log = try await verified() }
            else if authorize != nil { log = try await verified() }
            try check()
            let publisher = EntryPublisher()
            try publisher.prepare(log: log, bodyJson: body)
            let signer = try identity.signMemberDecision(decision, signedAt: stamp, confirmed: confirmed, now: now,
                log: log, expected: body, authorize: authorize, check: check)
            append = try publisher.sign(provider: signer, keyId: deviceID, cosignKit: nil)
            if case .hostKey(_, .some(let previous), _) = decision {
                try write(PropertyListEncoder().encode(RemoteSignedDecision(rotationFrom: previous, entry: append.entryJson)))
            } else if case .setRoles(_, _, .control) = decision {
                try write(PropertyListEncoder().encode(RemoteSignedDecision(changedRole: .control, entry: append.entryJson)))
            } else if case .project(let change) = decision {
                try write(PropertyListEncoder().encode(RemoteSignedDecision(kind: change.kind, entry: append.entryJson)))
            } else if case .service(let grant) = decision {
                try write(PropertyListEncoder().encode(RemoteSignedDecision(service: grant, entry: append.entryJson)))
            } else if case .removeService(let removal) = decision {
                try write(PropertyListEncoder().encode(RemoteSignedDecision(removal: removal, entry: append.entryJson)))
            } else { try write(Data(append.entryJson.utf8)) }
        }
        try check()
        try await validatePolicy()
        guard try await finishSigned(append, decision: decision, in: log, verified: verified, check: check) else {
            throw RemoteRecoveryError.requiresReview
        }
    }

    private func finishSigned(_ request: AppendRequest, decision: RemotePhoneMemberDecision, in log: MembershipLog,
        verified: () async throws -> MembershipLog, check: () throws -> Void) async throws -> Bool {
        var latest = log
        try check()
        if latest.head() == request.expected {
            _ = try await appendEntry(latest.genesisHash(), request)
            latest = try await verified()
        }
        try check()
        guard latest.head().seq > request.expected.seq else { throw RemoteRecoveryError.notCommitted }
        return try reconcile(request, decision: decision, in: latest)
    }

    private func reconcile(_ request: AppendRequest, decision: RemotePhoneMemberDecision, in log: MembershipLog) throws -> Bool {
        let committed = try Self.contains(request, in: log)
        if committed, case .service(let grant) = decision {
            let data = try PropertyListEncoder().encode(grant)
            if let existing = try readServiceReceipt(), !existing.isEmpty {
                guard try PropertyListDecoder().decode(RemotePhoneIntegrationGrant.self, from: existing) == grant
                else { throw RemotePhoneDecisionError.previousDecisionPending }
            } else { try writeServiceReceipt(data) }
        }
        var satisfied = committed
        if !committed, case .removeService(let removal) = decision {
            try archiveSupersededHostEntry(Data(request.entryJson.utf8))
            if let member = log.member(deviceId: removal.device), member.kind == "service", member.status == .removed {
                satisfied = try RemoteServiceKeyFingerprint.compute(member.authKey) == removal.fingerprint
            }
        }
        if !committed, case .project = decision {
            try archiveSupersededHostEntry(Data(request.entryJson.utf8))
        }
        if !committed, case .hostKey(let key, let previous, _) = decision {
            try archiveSupersededHostEntry(Data(request.entryJson.utf8))
            let current = log.hostEncKey(hostId: key.hostID)?.current
            satisfied = try previous == nil && current?.hostTrustGen == key.generation && current?.key == key.publicKey
        }
        if !committed, case .hostSending(let host, let operation) = decision {
            try archiveSupersededHostEntry(Data(request.entryJson.utf8))
            switch (operation, log.hostSenderState(hostId: host)) {
            case (.revoke(interruptRunning: false), .revoked), (.readmit, .authorized): satisfied = true
            default: break
            }
        }
        try write(Data())
        return satisfied
    }

    private static func contains(_ request: AppendRequest, in log: MembershipLog) throws -> Bool {
        let expected = request.expected
        let entries = log.entries()
        guard expected.seq > 0, expected.seq < UInt64(entries.count),
              try signedObjectInfo(json: entries[Int(expected.seq) - 1]).entryHash == expected.hash else {
            throw RemoteRecoveryError.requiresReview
        }
        return try signedObjectInfo(json: entries[Int(expected.seq)]).entryHash == request.entryHash
    }
}

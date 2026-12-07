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
    public let device: String
    public let roles: [String]
    public let genesis: String
    public let head: String

    static func active(in log: MembershipLog, excluding manager: String) -> [Self] {
        guard log.frozen() == nil else { return [] }
        return log.members().filter { $0.kind == "native" && $0.status == .active && $0.deviceId != manager }
            .map { Self(device: $0.deviceId, roles: $0.roles.sorted(), genesis: log.genesisHash(), head: log.head().hash) }
            .sorted { $0.device < $1.device }
    }
}

enum RemotePhoneMemberDecision: Equatable {
    case recovery(target: String, allow: Bool)
    case setRoles(device: String, roles: [String])
    case removeDevice(String)

    init(fields: [String: Any]) throws {
        switch fields["action"] as? String {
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
            self = .setRoles(device: device, roles: roles)
        case "remove":
            guard let device = fields["device_id"] as? String, RemoteRecoveryKit.validID(device) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
            self = .removeDevice(device)
        default: throw RemoteRecoveryError.invalidCheckpoint
        }
    }

    func body(in log: MembershipLog, manager: String, signedAt: UInt64, now: HostClock) throws -> String {
        switch self {
        case .recovery(let target, let allow):
            guard let row = try RemotePhoneRecoveryRequest.pending(in: log, now: now).first(where: { $0.target == target }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return try row.body(in: log, manager: manager, allow: allow, signedAt: signedAt)
        case .setRoles(let device, let roles):
            guard let member = log.member(deviceId: device), Set(member.roles).symmetricDifference(roles) == ["manage"],
                  roles == Array(Set(roles)).sorted() else { throw RemoteRecoveryError.requiresReview }
            return try deviceBody(["action": "set_roles", "roles": roles], for: device, manager: manager, log: log, signedAt: signedAt)
        case .removeDevice(let device):
            return try deviceBody(["action": "remove"], for: device, manager: manager, log: log, signedAt: signedAt)
        }
    }

    private func deviceBody(_ fields: [String: Any], for device: String, manager: String, log: MembershipLog, signedAt: UInt64) throws -> String {
        guard let signer = log.member(deviceId: manager), signer.status == .active, signer.kind == "native",
              signer.roles.contains("manage"), let member = log.member(deviceId: device), member.status == .active,
              member.kind == "native", device != manager, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        var action = fields
        action["device_id"] = device
        let json = String(decoding: try JSONSerialization.data(withJSONObject: action), as: UTF8.self)
        let body = try log.draftEntry(signer: manager, signedAt: signedAt, actionJson: json)
        guard try membershipRequiredVersion(bodyJson: body) == nil else { throw RemoteRecoveryError.requiresReview }
        return body
    }
}

private struct RemoteSignedMemberDecision {
    let request: AppendRequest
    let decision: RemotePhoneMemberDecision

    init(_ data: Data, in log: MembershipLog, managerID: String) throws {
        guard let entry = String(data: data, encoding: .utf8) else { throw RemoteRecoveryError.invalidCheckpoint }
        let info = try signedObjectInfo(json: entry)
        let body = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any]
        guard let hash = info.entryHash, let body, let sequence = body["seq"] as? UInt64,
              (2...9_007_199_254_740_991).contains(sequence),
              log.genesisHash() == body["genesis_hash"] as? String, log.accountId() == body["account_id"] as? String,
              body["signer"] as? String == managerID, let previous = body["prev_hash"] as? String, RemoteRecoveryKit.validHash(previous) else { throw RemoteRecoveryError.invalidCheckpoint }
        request = AppendRequest(entryJson: entry, entryHash: hash, expected: LogHead(seq: sequence - 1, hash: previous))
        decision = try RemotePhoneMemberDecision(fields: body)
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

    func hasOutstanding(in log: MembershipLog) throws -> Bool {
        guard let data = try read(), !data.isEmpty else { return false }
        let signed = try RemoteSignedMemberDecision(data, in: log, managerID: identity.publicIdentity.deviceID)
        if signed.request.expected == log.head() { return true }
        _ = try Self.contains(signed.request, in: log)
        return false
    }

    func publish(head: String, decision: RemotePhoneMemberDecision,
        verified: () async throws -> MembershipLog, check: () throws -> Void,
        confirm: (MembershipLog) async throws -> Bool) async throws {
        let deviceID = identity.publicIdentity.deviceID
        var log = try await verified()
        var request: AppendRequest?
        if let data = try read(), !data.isEmpty {
            let saved = try RemoteSignedMemberDecision(data, in: log, managerID: deviceID)
            let pending = saved.request
            let same = saved.decision == decision && pending.expected.hash == head
            if log.head() == pending.expected {
                guard same, log.head().hash == head else { throw RemotePhoneDecisionError.previousDecisionPending }
                request = pending
            } else {
                let committed = try Self.contains(pending, in: log)
                try write(Data())
                if committed && same { return }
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
            guard try await confirm(log) else { throw RemoteRecoveryError.confirmationRequired }
            let confirmed = now()
            log = try await verified()
            let time = now()
            guard time.bootId == confirmed.bootId, time.monoMs >= confirmed.monoMs,
                  time.monoMs - confirmed.monoMs < 30_000 else { throw RemoteRecoveryError.confirmationRequired }
            let publisher = EntryPublisher()
            try publisher.prepare(log: log, bodyJson: body)
            let signer = try identity.signMemberDecision(decision, signedAt: stamp, now: time, log: log, expected: body)
            append = try publisher.sign(provider: signer, keyId: deviceID, cosignKit: nil)
            try write(Data(append.entryJson.utf8))
        }
        try check()
        _ = try await appendEntry(log.genesisHash(), append)
        log = try await verified()
        guard log.head().seq > append.expected.seq else { throw RemoteRecoveryError.notCommitted }
        let committed = try Self.contains(append, in: log)
        try write(Data())
        guard committed else { throw RemoteRecoveryError.requiresReview }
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

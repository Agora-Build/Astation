import AtemClient
import CryptoKit
import Foundation

/// Saved only on the requesting device. Station receives the signed envelope, never the display code.
struct RemoteManagerAccessRequest: Codable, Equatable {
    struct Body: Codable, Equatable {
        let station, account, genesis, head, id, target, name: String
        let created, expires: UInt64
        let commitments: [String: String]
    }

    struct Envelope: Codable, Equatable {
        let body: Body
        let sig: String
    }

    struct Answer: Codable, Equatable {
        let action: String
        let opening: String?
    }

    struct Decision: Codable, Equatable {
        struct Body: Codable, Equatable {
            let request, signer: String
            let answer: Answer
        }
        let body: Body
        let sig: String
    }

    let code: String
    let request: Envelope

    static let requestLabel = "astation-manager-request-v1"
    static let decisionLabel = "astation-manager-decision-v1"

    static func input<T: Encodable>(_ label: String, _ body: T) throws -> Data {
        encodeFields(fields: [Data(label.utf8), Data(try RemoteEnrollmentCoding.json(body).utf8)])
    }

    private static func managers(_ log: MembershipLog) -> [MemberInfo] {
        log.members().filter { $0.kind == "native" && $0.status == .active && $0.roles.contains("manage") }
    }

    static func opening(code: String, id: String, station: String, log: MembershipLog, target: String,
        manager: String, sharedSecret: Data) throws -> Data {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }),
              sharedSecret.count == 32, sharedSecret.contains(where: { $0 != 0 }) else {
            throw RemoteDeviceEnrollmentError.invalidProof
        }
        let fields = ["astation-manager-code-v1", station, log.accountId(), log.genesisHash(), log.head().hash,
                      target, manager, code].map { Data($0.utf8) }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: try RemoteEnrollmentCoding.bytes(id, count: 32), info: encodeFields(fields: fields), outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    static func commitment(_ opening: Data) -> String {
        hashFields(fields: [Data("astation-manager-code-opening-v1".utf8), opening])
    }

    @MainActor
    static func create(identity: RemoteAppleDeviceIdentity, station: String, name: String, log: MembershipLog,
        now: UInt64) throws -> Self {
        let target = identity.publicIdentity
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              PortalIntegrationRecord.validOrigin(station), now <= 9_007_199_254_740_991 - 300_000,
              log.frozen() == nil, let member = log.member(deviceId: target.deviceID),
              member.kind == "native", member.status == .active, !member.roles.contains("manage"),
              member.authKey == target.authKey, member.encKey == target.encryptionKey else {
            throw RemoteRecoveryError.requiresReview
        }
        let id = RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random())
        let digits = String(Int.random(in: 0..<1_000_000))
        let code = String(repeating: "0", count: 6 - digits.count) + digits
        var commitments = [String: String]()
        for manager in managers(log) {
            guard let peer = manager.encKey, peer.alg == .x25519 else { throw RemoteDeviceEnrollmentError.invalidProof }
            let shared = try identity.sharedSecret(peer: peer.raw)
            let opening = try opening(code: code, id: id, station: station, log: log, target: target.deviceID,
                manager: manager.deviceId, sharedSecret: shared)
            commitments[manager.deviceId] = commitment(opening)
        }
        guard !commitments.isEmpty else { throw RemoteRecoveryError.requiresReview }
        let body = Body(station: station, account: log.accountId(), genesis: log.genesisHash(), head: log.head().hash,
            id: id, target: target.deviceID, name: name, created: now, expires: now + 300_000, commitments: commitments)
        return try Self(code: code, request: Envelope(body: body, sig: identity.signManagerAccessRequest(body)))
    }

    var digest: String {
        get throws { hashFields(fields: [Data(Self.requestLabel.utf8), Data(try RemoteEnrollmentCoding.json(request.body).utf8)]) }
    }

    /// A decision can change the request UI. Only the signed membership and key handoff confer authority.
    func state(from data: Data, log: MembershipLog) throws -> RemoteManagerAccessState {
        guard data.count <= 65_536, let text = String(data: data, encoding: .utf8),
              let row = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: text).utf8)) as? [String: Any],
              Set(row.keys) == ["request", "decision"], let signed = row["request"] as? [String: Any], let decision = row["decision"],
              try Self.canonicalObject(signed) == RemoteEnrollmentCoding.json(request),
              log.accountId() == request.body.account, log.genesisHash() == request.body.genesis,
              log.head().hash == request.body.head, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
        if decision is NSNull { return .waiting(id: request.body.id, code: code, expires: request.body.expires) }
        guard let object = decision as? [String: Any] else { throw RemoteDeviceEnrollmentError.invalidMessage }
        let canonical = try Self.canonicalObject(object)
        let signedDecision = try RemoteEnrollmentCoding.parse(Decision.self, canonical)
        let body = signedDecision.body
        guard try body.request == digest, let signer = log.member(deviceId: body.signer),
              signer.kind == "native", signer.status == .active else { throw RemoteDeviceEnrollmentError.invalidProof }
        let valid: Bool
        let raw = try RemoteEnrollmentCoding.bytes(signedDecision.sig, count: 64)
        let input = try Self.input(Self.decisionLabel, body)
        switch signer.authKey.alg {
        case .p256:
            valid = try RemoteP256Signature.normalize(raw) == raw &&
                P256.Signing.PublicKey(x963Representation: signer.authKey.raw).isValidSignature(
                    P256.Signing.ECDSASignature(rawRepresentation: raw), for: input)
        case .ed25519:
            valid = try Curve25519.Signing.PublicKey(rawRepresentation: signer.authKey.raw).isValidSignature(raw, for: input)
        default: valid = false
        }
        guard valid else { throw RemoteDeviceEnrollmentError.invalidProof }
        switch body.answer.action {
        case "cancel" where body.signer == request.body.target && body.answer.opening == nil: return .cancelled
        case "deny" where signer.roles.contains("manage") && body.answer.opening == nil: return .denied
        case "approve" where signer.roles.contains("manage"):
            guard let text = body.answer.opening,
                  try request.body.commitments[body.signer] == Self.commitment(RemoteEnrollmentCoding.bytes(text, count: 32))
            else { throw RemoteDeviceEnrollmentError.invalidProof }
            return .approved
        default: throw RemoteDeviceEnrollmentError.invalidProof
        }
    }

    private enum Resolution: String, Codable {
        case approved, denied, cancelled, expired, changed
        var state: RemoteManagerAccessState {
            switch self {
            case .approved: return .approved
            case .denied: return .denied
            case .cancelled: return .cancelled
            case .expired: return .expired
            case .changed: return .changed
            }
        }
    }

    private enum Journal: Codable {
        case pending(RemoteManagerAccessRequest)
        case resolved(head: String, outcome: Resolution)
    }

    @MainActor
    static func update(_ action: RemoteManagerAccessAction, name: String, station: String, identity: RemoteAppleDeviceIdentity,
        log: MembershipLog, transport: RemoteRecoveryHTTP, store: RemoteRecoveryStore, now: () -> UInt64,
        check: () throws -> Void, confirm: () async -> Bool) async throws -> RemoteManagerAccessState {
        try check()
        func finish(_ outcome: Resolution) throws -> RemoteManagerAccessState {
            try check()
            // Discard the short code as soon as we know it can no longer be used.
            try store.write(PropertyListEncoder().encode(Journal.resolved(head: log.head().hash, outcome: outcome)))
            return outcome.state
        }
        var pending: Self?
        if let bytes = try store.read() {
            switch try PropertyListDecoder().decode(Journal.self, from: bytes) {
            case .resolved(let head, let outcome):
                let status: Resolution = head == log.head().hash ? outcome : .changed
                guard action == .request && status != .approved else { return status.state }
            case .pending(let saved):
                let body = saved.request.body
                guard body.target == identity.publicIdentity.deviceID, body.station == station,
                      body.account == log.accountId(), body.genesis == log.genesisHash() else {
                    throw RemoteRecoveryError.invalidCheckpoint
                }
                if body.head != log.head().hash {
                    if action != .request { return try finish(.changed) }
                } else { pending = saved }
            }
        }
        if pending == nil {
            guard action == .request else { return .available }
            guard await confirm() else { throw RemoteOwnerAuthenticationError.denied }
            try check()
            let created = try create(identity: identity, station: station, name: name, log: log, now: now())
            // Save before the PUT so a lost reply can be reconciled with the exact signed request.
            try store.write(PropertyListEncoder().encode(Journal.pending(created)))
            pending = created
        }
        guard let pending else { throw RemoteRecoveryError.invalidCheckpoint }
        let body = pending.request.body
        if case .cancel(let id) = action, id != body.id { throw RemoteRecoveryError.requiresReview }

        func readStatus() async throws -> RemoteManagerAccessState {
            let bytes: Data
            do { bytes = try await transport.managerAccess(pending, method: "GET") }
            catch RemoteDeviceEnrollmentTransportError.notFound {
                try check()
                guard now() < body.expires else { return .expired }
                bytes = try await transport.managerAccess(pending, method: "PUT")
            }
            try check()
            let state = try pending.state(from: bytes, log: log)
            if case .waiting = state, now() >= body.expires { return .expired }
            return state
        }
        do {
            var state = try await readStatus()
            if case .cancel = action, case .waiting = state {
                let decision = try identity.cancelManagerAccess(pending)
                do {
                    let bytes = try await transport.managerAccess(pending, method: "POST", cancellation: decision)
                    try check()
                    state = try pending.state(from: bytes, log: log)
                } catch RemoteDeviceEnrollmentTransportError.conflict {
                    // A manager or an earlier attempt won. Read its signed decision.
                    state = try await readStatus()
                }
            }
            switch state {
            case .approved: return try finish(.approved)
            case .denied: return try finish(.denied)
            case .cancelled: return try finish(.cancelled)
            case .expired: return try finish(.expired)
            default: return state
            }
        } catch RemoteDeviceEnrollmentTransportError.closed { return try finish(.expired) }
        catch RemoteDeviceEnrollmentTransportError.conflict { return try finish(.changed) }
    }

    private static func canonicalObject(_ value: [String: Any]) throws -> String {
        try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}

public enum RemoteManagerAccessState: Equatable {
    case available, waiting(id: String, code: String, expires: UInt64), approved, denied, cancelled, expired, changed
}

public enum RemoteManagerAccessAction: Equatable {
    case refresh, request, cancel(id: String)
}

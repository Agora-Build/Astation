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
        try opening(code: code, id: id, station: station, account: log.accountId(), genesis: log.genesisHash(),
            head: log.head().hash, target: target, manager: manager, sharedSecret: sharedSecret)
    }

    static func opening(code: String, id: String, station: String, account: String, genesis: String, head: String,
        target: String, manager: String, sharedSecret: Data) throws -> Data {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }),
              sharedSecret.count == 32, sharedSecret.contains(where: { $0 != 0 }) else {
            throw RemoteDeviceEnrollmentError.invalidProof
        }
        let fields = ["astation-manager-code-v1", station, account, genesis, head,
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

    var digest: String { get throws { try request.digest } }

    /// A decision can change the request UI. Only the signed membership and key handoff confer authority.
    func state(from data: Data, log: MembershipLog) throws -> RemoteManagerAccessState {
        let record = try Record(data)
        guard record.request == request else { throw RemoteRecoveryError.requiresReview }
        return try record.resolution(in: log) ?? .waiting(id: request.body.id, code: code, expires: request.body.expires)
    }

    struct Record {
        let request: Envelope
        let decision: Decision?

        init(_ data: Data) throws {
            guard data.count <= 131_072, let text = String(data: data, encoding: .utf8),
                  let row = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: text).utf8)) as? [String: Any],
                  Set(row.keys) == ["request", "decision"], let signed = row["request"] as? [String: Any],
                  let answer = row["decision"] else { throw RemoteDeviceEnrollmentError.invalidMessage }
            let canonical = try canonicalObject(signed)
            request = try JSONDecoder().decode(Envelope.self, from: Data(canonical.utf8))
            guard try RemoteEnrollmentCoding.json(request) == canonical else { throw RemoteDeviceEnrollmentError.invalidMessage }
            if answer is NSNull {
                decision = nil
            } else if let object = answer as? [String: Any] {
                decision = try RemoteEnrollmentCoding.parse(Decision.self, canonicalObject(object))
            } else { throw RemoteDeviceEnrollmentError.invalidMessage }
        }

        func resolution(in log: MembershipLog) throws -> RemoteManagerAccessState? {
            let body = request.body
            guard log.accountId() == body.account, log.genesisHash() == body.genesis,
                  log.head().hash == body.head, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
            guard let decision else { return nil }
            let answer = decision.body
            guard try answer.request == request.digest, let signer = log.member(deviceId: answer.signer),
                  signer.kind == "native", signer.status == .active else { throw RemoteDeviceEnrollmentError.invalidProof }
            try verify(key: signer.authKey, sig: decision.sig, input: input(decisionLabel, answer))
            switch answer.answer.action {
            case "cancel" where answer.signer == body.target && answer.answer.opening == nil: return .cancelled
            case "deny" where signer.roles.contains("manage") && answer.answer.opening == nil: return .denied
            case "approve" where signer.roles.contains("manage"):
                guard let text = answer.answer.opening,
                      try body.commitments[answer.signer] == commitment(RemoteEnrollmentCoding.bytes(text, count: 32))
                else { throw RemoteDeviceEnrollmentError.invalidProof }
                return .approved
            default: throw RemoteDeviceEnrollmentError.invalidProof
            }
        }
    }

    static func verify(key: PublicKeyData, sig: String, input: Data) throws {
        let raw = try RemoteEnrollmentCoding.bytes(sig, count: 64)
        let valid: Bool
        switch key.alg {
        case .p256:
            valid = try RemoteP256Signature.normalize(raw) == raw &&
                P256.Signing.PublicKey(x963Representation: key.raw).isValidSignature(
                    P256.Signing.ECDSASignature(rawRepresentation: raw), for: input)
        case .ed25519:
            valid = try Curve25519.Signing.PublicKey(rawRepresentation: key.raw).isValidSignature(raw, for: input)
        default: valid = false
        }
        guard valid else { throw RemoteDeviceEnrollmentError.invalidProof }
    }

    enum Resolution: String, Codable {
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

    enum Journal: Codable {
        case pending(RemoteManagerAccessRequest)
        case resolved(head: String, outcome: Resolution)
    }

    /// A display hint from a previously verified decision for this exact list head.
    static func isApproved(checkpoint: Data?, head: String) throws -> Bool {
        guard let checkpoint,
              case .resolved(let reviewedHead, .approved) = try PropertyListDecoder().decode(Journal.self, from: checkpoint)
        else { return false }
        return reviewedHead == head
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
                // Callers return before this once the role exists, so an approval seen here was never published,
                // for example by a manager build that predates promotion. A new request can replace it.
                guard action == .request else { return status.state }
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

extension RemoteManagerAccessRequest.Envelope {
    var digest: String {
        get throws {
            hashFields(fields: [Data(RemoteManagerAccessRequest.requestLabel.utf8), Data(try RemoteEnrollmentCoding.json(body).utf8)])
        }
    }
}

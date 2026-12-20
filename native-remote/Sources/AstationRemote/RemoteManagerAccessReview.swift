import AtemClient
import Foundation

/// Only an authenticated request for the selected Station and signed list can be presented for consent.
public struct RemoteManagerAccessReview: Equatable {
    let envelope: RemoteManagerAccessRequest.Envelope
    public let manager: String
    public let signingKey: String
    public let encryptionKey: String
    public var id: String { envelope.body.id }
    public var station: String { envelope.body.station }
    public var name: String { envelope.body.name }
    public var target: String { envelope.body.target }
    /// The list head the request was made at; an approval is valid only there.
    public var head: String { envelope.body.head }
    public var expires: UInt64 { envelope.body.expires }

    init(request: RemoteManagerAccessRequest.Envelope, id: String, station: String, manager: String,
         log: MembershipLog, now: UInt64) throws {
        let body = request.body
        guard body.id == id, body.station == station, PortalIntegrationRecord.validOrigin(station),
              RemoteRecoveryKit.decodeBase64URL(id, count: 32) != nil, body.account == log.accountId(),
              body.genesis == log.genesisHash(), body.head == log.head().hash, log.frozen() == nil,
              body.created <= now, body.created < body.expires, body.expires - body.created <= 300_000,
              body.expires <= 9_007_199_254_740_991 else { throw RemoteRecoveryError.requiresReview }
        guard now < body.expires else { throw RemoteDeviceEnrollmentTransportError.closed }
        guard !body.name.isEmpty, body.name.utf8.count <= 80,
              body.name.trimmingCharacters(in: .whitespacesAndNewlines) == body.name,
              !body.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let member = log.member(deviceId: body.target), member.kind == "native", member.status == .active,
              !member.roles.contains("manage"), let encKey = member.encKey, encKey.alg == .x25519 else { throw RemoteDeviceEnrollmentError.invalidMessage }
        let managers = Set(log.members().filter { $0.kind == "native" && $0.status == .active && $0.roles.contains("manage") }.map(\.deviceId))
        guard managers.contains(manager), Set(body.commitments.keys) == managers,
              body.commitments.values.allSatisfy(RemoteRecoveryKit.validHash) else { throw RemoteRecoveryError.requiresReview }
        try RemoteManagerAccessRequest.verify(key: member.authKey, sig: request.sig,
            input: RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.requestLabel, body))
        self.manager = manager
        signingKey = RemoteEnrollmentCoding.text(member.authKey.raw)
        encryptionKey = RemoteEnrollmentCoding.text(encKey.raw)
        self.envelope = request
    }

    public struct Decision {
        fileprivate let review: RemoteManagerAccessReview
        let body: RemoteManagerAccessRequest.Decision.Body
        public var manager: String { review.manager }
        public var signingInput: Data {
            get throws { try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.decisionLabel, body) }
        }
    }

    /// The code and the device's X25519 secret stay local; Station sees only the opening.
    public func prepare(code: String?, log: MembershipLog, now: UInt64,
                        sharedSecret: (Data) throws -> Data) throws -> Decision {
        _ = try Self(request: envelope, id: id, station: station, manager: manager, log: log, now: now)
        let answer: RemoteManagerAccessRequest.Answer
        if let code {
            guard let peer = log.member(deviceId: target)?.encKey else { throw RemoteRecoveryError.requiresReview }
            let opening = try RemoteManagerAccessRequest.opening(code: code, id: id, station: station, log: log,
                target: target, manager: manager, sharedSecret: sharedSecret(peer.raw))
            guard RemoteManagerAccessRequest.commitment(opening) == envelope.body.commitments[manager] else {
                throw RemoteDeviceEnrollmentError.invalidProof
            }
            answer = .init(action: "approve", opening: RemoteEnrollmentCoding.text(opening))
        } else {
            answer = .init(action: "deny", opening: nil)
        }
        return try Decision(review: self, body: .init(request: envelope.digest, signer: manager, answer: answer))
    }

    func signed(_ decision: Decision, signature: Data, log: MembershipLog) throws -> RemoteManagerAccessRequest.Decision {
        guard decision.review == self, let signer = log.member(deviceId: manager) else { throw RemoteRecoveryError.requiresReview }
        let sig = RemoteEnrollmentCoding.text(signature)
        try RemoteManagerAccessRequest.verify(key: signer.authKey, sig: sig, input: decision.signingInput)
        return .init(body: decision.body, sig: sig)
    }
}

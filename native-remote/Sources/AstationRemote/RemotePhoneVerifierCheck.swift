import AtemClient
import Foundation

public struct RemotePhoneHostVerifier {
    public let host: String
    public let inventory: VerifierInventory?
}

/// A phone answers for its own SDK process. The manager separately reviews the full verifier roster.
@MainActor
public final class RemotePhoneVerifierCheck {
    public nonisolated static let slot = "phone"
    public let id = UUID().uuidString
    public let member: String
    public let process = verifierReportProcess()
    public let version = verifierInventory().version
    let origin: String
    let anchor: RemoteVerifierReportAnchor
    let head: LogHead
    private var accepted = Set<String>()
    private var outstanding: [String: String] = [:]
    private var polling = false
    private var answered = 0

    init(log: MembershipLog, origin: String, identity: RemoteDevicePublicIdentity) throws {
        guard let device = log.member(deviceId: identity.deviceID), device.status == .active, device.kind == "native",
              device.authKey == identity.authKey, device.encKey == identity.encryptionKey else { throw RemoteVerifierGateError.staleMembership }
        self.origin = origin
        anchor = try RemoteVerifierReportAnchor(log: log)
        head = log.head()
        member = identity.deviceID
    }

    func answer(log: MembershipLog, transport: any RemoteVerifierReportTransport,
        now: () -> UInt64, current: () throws -> Void, sign: (String, UInt64) throws -> String) async throws -> Int {
        guard !polling else { throw RemoteRecoveryError.busy }
        polling = true
        defer { polling = false }
        try current()
        try anchor.require(log)
        guard head == log.head() else { throw RemoteVerifierGateError.staleMembership }
        let signer = "member:" + member
        let challenges = try await transport.verifierChallenges(genesisHash: anchor.genesisHash, signer: signer,
            slot: Self.slot, expected: head)
        try current()
        guard challenges.count <= 16 else { throw RemoteRecoveryTransportError.invalidResponse }
        let parsed = try challenges.map { try parseVerifierReportChallenge(challengeJson: $0) }
        let nonces = Set(parsed.map(\.nonce))
        guard nonces.count == parsed.count, parsed.allSatisfy({ $0.slot == Self.slot && $0.signer == signer && $0.origin == origin })
        else { throw RemoteRecoveryTransportError.invalidResponse }
        // Keep the exact signed answer until Station acknowledges it or the challenge disappears.
        accepted.formIntersection(challenges)
        outstanding = outstanding.filter { challenges.contains($0.key) }
        for (challenge, info) in zip(challenges, parsed) where !accepted.contains(challenge) {
            try current()
            let wall = now()
            guard wall < info.expiresAt else { continue }
            let report = try outstanding[challenge] ?? sign(challenge, wall)
            outstanding[challenge] = report
            let receipt = try await transport.publishVerifierReport(genesisHash: anchor.genesisHash,
                challengeJSON: challenge, expected: head, reportJSON: report)
            try current()
            let body = try signedObjectInfo(json: report).bodyJcs
            let received = now()
            guard receipt.reports.contains(where: { returned in
                guard let proof = try? verifyVerifierReport(log: log, reportJson: returned,
                    expectedChallengeJson: challenge, nowMs: received), proof.atHead else { return false }
                return (try? signedObjectInfo(json: returned).bodyJcs) == body
            }) else { throw RemoteRecoveryTransportError.invalidResponse }
            accepted.insert(challenge)
            outstanding.removeValue(forKey: challenge)
            answered += 1
        }
        return answered
    }
}

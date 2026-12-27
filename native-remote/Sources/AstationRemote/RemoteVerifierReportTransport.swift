import AtemClient
import Foundation

public protocol RemoteVerifierReportTransport: Sendable {
    func submitVerifierChallenge(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox
    func verifierReports(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox
    func verifierChallenges(genesisHash: String, signer: String, slot: String, expected: LogHead) async throws -> [String]
    func publishVerifierReport(genesisHash: String, challengeJSON: String, expected: LogHead, reportJSON: String) async throws -> RemoteVerifierReportMailbox
}

/// Strict carriage and correlation only. Every report still needs independent
/// shared-library verification against the consumer's anchored membership.
public struct RemoteVerifierReportMailbox: Sendable {
    public let challengeJSON: String
    public let reports: [String]

    public static func decode(_ data: Data, challengeJSON: String, expected: LogHead) throws -> Self {
        guard (1...9_007_199_254_740_991).contains(expected.seq), RemoteRecoveryKit.validHash(expected.hash),
              data.count <= 262_144, let text = String(data: data, encoding: .utf8) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        _ = try canonicalJson(json: text)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(value.keys) == ["challenge", "expected", "reports"],
              let challenge = value["challenge"] as? [String: Any], let head = value["expected"] as? [String: Any],
              Set(head.keys) == ["seq", "hash"],
              let seq = head["seq"] as? NSNumber, CFGetTypeID(seq) != CFBooleanGetTypeID(),
              seq.stringValue == String(expected.seq), head["hash"] as? String == expected.hash,
              let reports = value["reports"] as? [[String: Any]], reports.count <= 4 else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: challenge), as: UTF8.self)
        guard try parseVerifierReportChallenge(challengeJson: json) == parseVerifierReportChallenge(challengeJson: challengeJSON) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        let carried = try reports.map { report -> String in
            let data = try JSONSerialization.data(withJSONObject: report)
            guard data.count <= 16_384 else { throw RemoteRecoveryTransportError.invalidResponse }
            return try canonicalJson(json: String(decoding: data, as: UTF8.self))
        }
        return Self(challengeJSON: challengeJSON, reports: carried)
    }
}

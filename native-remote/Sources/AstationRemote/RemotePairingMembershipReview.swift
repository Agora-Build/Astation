import AtemClient
import Foundation

/// The second body can be reviewed before either signature. Its predecessor
/// hash covers the canonical add_host body and is independent of its signature.
public struct RemotePairingMembershipReview {
    public let addHost: SignRequest
    public let encryptionKey: SignRequest
    public let keyID: String
    public let keyAction: String
    public let signedAt: UInt64

    public init(addHost: SignRequest, commit: RemotePairingCommit, keys: RemotePairingKeys,
        reveal: RemotePairingReveal) throws {
        try reveal.verifyHostKey(commit: commit, keys: keys)
        guard let json = addHost.bodyJson,
              addHost == (try RemoteConfirmedSigner.membershipRequest(bodyJSON: json, keyID: addHost.keyId)),
              var fields = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              fields["action"] as? String == "add_host", fields["signer"] as? String == addHost.keyId,
              fields["account_id"] as? String == keys.accountID, fields["genesis_hash"] as? String == keys.genesisHash,
              let host = fields["host"] as? [String: Any], host["host_id"] as? String == commit.context.hostID,
              host["host_trust_gen"] as? UInt64 == commit.hostTrustGeneration,
              host["host_key"] as? [String: String] == ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(reveal.hostChannelPublicKey)],
              reveal.machineMatches(host),
              let seq = fields["seq"] as? UInt64, seq < 9_007_199_254_740_991,
              let at = fields["signed_at"] as? UInt64 else { throw RemoteChannelError.invalidInput }
        let binding = reveal.hostEncryptionKey
        let key = try binding.publicKey
        keyID = try encKid(encKey: key)
        keyAction = try hostEncKeyAction(hostId: binding.hostID, hostTrustGen: binding.generation, encKey: key,
            encSigB64u: binding.signature, retirePrevious: false, signedAt: at)
        let envelope = try JSONSerialization.data(withJSONObject: ["body": fields,
            "sig": RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))])
        guard let previous = try signedObjectInfo(json: String(decoding: envelope, as: UTF8.self)).entryHash,
              let action = try JSONSerialization.jsonObject(with: Data(keyAction.utf8)) as? [String: Any] else {
            throw RemoteChannelError.invalidInput
        }
        fields.removeValue(forKey: "host")
        fields.merge(action) { _, value in value }
        fields["seq"] = seq + 1
        fields["prev_hash"] = previous
        self.addHost = addHost
        self.signedAt = at
        encryptionKey = try RemoteConfirmedSigner.membershipRequest(bodyJSON: String(decoding:
            JSONSerialization.data(withJSONObject: fields), as: UTF8.self), keyID: addHost.keyId)
    }
}

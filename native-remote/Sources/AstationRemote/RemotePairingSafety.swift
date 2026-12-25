import AtemClient
import CryptoKit
import Foundation

public struct RemotePairingHostKey: Codable, Equatable, Sendable {
    public struct Key: Codable, Equatable, Sendable {
        public let alg: String
        public let pub: String
    }

    public let hostID: String
    public let generation: UInt64
    public let encKey: Key
    public let signature: String

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id", generation = "host_trust_gen", encKey = "enc_key", signature = "enc_sig"
    }

    public var publicKey: PublicKeyData {
        get throws {
            guard encKey.alg == "x25519", let bytes = RemoteRecoveryKit.decodeBase64URL(encKey.pub, count: 32) else {
                throw RemoteChannelError.invalidInput
            }
            return PublicKeyData(alg: .x25519, raw: bytes)
        }
    }

    init(fields: [String: Any]) throws {
        guard Set(fields.keys) == ["host_id", "host_trust_gen", "enc_key", "enc_sig"],
              let key = fields["enc_key"] as? [String: Any], Set(key.keys) == ["alg", "pub"] else {
            throw RemoteChannelError.invalidInput
        }
        self = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: fields))
        guard RemoteRecoveryKit.validID(hostID), (1...9_007_199_254_740_991).contains(generation),
              RemoteRecoveryKit.decodeBase64URL(signature, count: 64) != nil else { throw RemoteChannelError.invalidInput }
        try checkPublicKey(key: publicKey)
    }

    /// Called after the r9 SDK has authenticated the channel and correlated this get.
    public init(sessionReply raw: String, requestID: String, rotationID: String? = nil) throws {
        guard raw.utf8.count <= 65_536,
              let root = try JSONSerialization.jsonObject(with: Data(try canonicalJson(json: raw).utf8)) as? [String: Any],
              root["type"] as? String == "session", var fields = root["data"] as? [String: Any],
              fields.removeValue(forKey: "op") as? String == "host_enc_key",
              fields.removeValue(forKey: "re") as? String == requestID,
              let version = fields.removeValue(forKey: "v") as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version.stringValue == "1",
              fields.removeValue(forKey: "id") is String else { throw RemoteChannelError.invalidInput }
        if let rotationID {
            guard fields.removeValue(forKey: "request_id") as? String == rotationID,
                  fields.removeValue(forKey: "state") as? String == "pending" else { throw RemoteChannelError.invalidInput }
        }
        try self.init(fields: fields)
    }

    public func initialAction(in log: MembershipLog, signedAt: UInt64) throws -> String {
        try action(in: log, replacing: nil, retirePrevious: false, signedAt: signedAt)
    }

    func action(in log: MembershipLog, replacing currentKey: String?, retirePrevious: Bool, signedAt: UInt64) throws -> String {
        let installed = log.hostEncKey(hostId: hostID)?.current
        guard let host = log.host(hostId: hostID), host.hostTrustGen == generation,
              installed?.encKid == currentKey, installed == nil || installed?.hostTrustGen == generation,
              currentKey != nil || !retirePrevious,
              try currentKey != encKid(encKey: publicKey),
              try verifyHostEncSig(hostKey: host.hostKey, accountId: log.accountId(), genesisHash: log.genesisHash(),
                  hostId: hostID, hostTrustGen: generation, encKey: publicKey, encSigB64u: signature) else {
            throw RemoteRecoveryError.requiresReview
        }
        return try hostEncKeyAction(hostId: hostID, hostTrustGen: generation, encKey: publicKey,
            encSigB64u: signature, retirePrevious: retirePrevious, signedAt: signedAt)
    }
}

/// The machine proof a host may reveal when it pairs (Atem's projects.md, section 1). Only its form is checked here.
public struct RemotePairingMachine: Codable, Equatable, Sendable {
    public let kind: String
    public let key: RemotePairingHostKey.Key?
    public let value: String?

    init(fields: [String: Any]) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: fields))
        switch (kind, key, value) {
        case ("secure_enclave", let key?, nil), ("tpm2", let key?, nil):
            guard Set(fields.keys) == ["kind", "key"], (fields["key"] as? [String: Any])?.count == 2, key.alg == "p256",
                  let bytes = RemoteRecoveryKit.decodeBase64URL(key.pub, count: 65) else { throw RemoteChannelError.invalidInput }
            try checkPublicKey(key: PublicKeyData(alg: .p256, raw: bytes))
        case ("fingerprint", nil, let value?):
            guard Set(fields.keys) == ["kind", "value"], RemoteRecoveryKit.validHash(value) else {
                throw RemoteChannelError.invalidInput
            }
        default: throw RemoteChannelError.invalidInput
        }
    }
}

/// Required r9 reveal fields, and the machine proof a host may add. The older ceremony fields are base64; the
/// channel key is base64url.
public struct RemotePairingReveal: Equatable, Sendable {
    public let devicePublicKey: Data
    public let deviceSigningPublicKey: Data
    public let unlockAuthPublicKey: Data
    public let hostChannelPublicKey: Data
    public let hostEncryptionKey: RemotePairingHostKey
    /// Outside the commitment and the safety code; a manager copies it unchanged into the host's `add_host`.
    public let machine: RemotePairingMachine?
    public let nonce: Data

    public init(originalJSON: Data) throws {
        guard originalJSON.count <= 65_536, let raw = String(data: originalJSON, encoding: .utf8) else {
            throw RemoteChannelError.invalidInput
        }
        // The shared reader rejects duplicate keys before Foundation touches the object.
        let canonical = try canonicalJson(json: raw)
        guard let object = try JSONSerialization.jsonObject(with: Data(canonical.utf8)) as? [String: Any],
              object["type"] as? String == "verifyReveal", let fields = object["data"] as? [String: Any],
              Set(fields.keys).subtracting(["machine"]) == ["device_pub", "device_sign_pub", "unlock_auth_pub", "host_channel_pub", "nonce", "host_enc_key"],
              let encryptionKey = fields["host_enc_key"] as? [String: Any],
              let host = fields["host_channel_pub"] as? String,
              let hostKey = RemoteRecoveryKit.decodeBase64URL(host, count: 32) else { throw RemoteChannelError.invalidInput }
        devicePublicKey = try Self.base64(fields["device_pub"])
        deviceSigningPublicKey = try Self.base64(fields["device_sign_pub"])
        unlockAuthPublicKey = try Self.base64(fields["unlock_auth_pub"])
        hostChannelPublicKey = hostKey
        hostEncryptionKey = try RemotePairingHostKey(fields: encryptionKey)
        machine = try fields["machine"].map {
            guard let proof = $0 as? [String: Any] else { throw RemoteChannelError.invalidInput }
            return try RemotePairingMachine(fields: proof)
        }
        nonce = try Self.base64(fields["nonce"])
        try checkPublicKey(key: PublicKeyData(alg: .x25519, raw: devicePublicKey))
        _ = try Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePublicKey))
        for key in [deviceSigningPublicKey, unlockAuthPublicKey, hostChannelPublicKey] {
            try checkPublicKey(key: PublicKeyData(alg: .ed25519, raw: key))
        }
    }

    public func verifyHostKey(commit: RemotePairingCommit, keys: RemotePairingKeys) throws {
        let binding = hostEncryptionKey
        guard try commitment() == commit.commitment, keys.accountID == commit.context.accountID,
              binding.hostID == commit.context.hostID, binding.generation == commit.hostTrustGeneration,
              try verifyHostEncSig(hostKey: PublicKeyData(alg: .ed25519, raw: hostChannelPublicKey),
                accountId: keys.accountID, genesisHash: keys.genesisHash, hostId: binding.hostID,
                hostTrustGen: binding.generation, encKey: binding.publicKey, encSigB64u: binding.signature) else {
            throw RemoteChannelError.invalidInput
        }
    }

    /// Whether an `add_host`'s `host` carries exactly the machine proof revealed, or none when there was none.
    public func machineMatches(_ host: [String: Any]?) -> Bool {
        guard let listed = host?["machine"] else { return machine == nil }
        guard let fields = listed as? [String: Any], let proof = try? RemotePairingMachine(fields: fields) else { return false }
        return proof == machine
    }

    public func commitment() throws -> Data {
        try Self.hash([Data("atem-verify-commit-v1".utf8), devicePublicKey, deviceSigningPublicKey,
            unlockAuthPublicKey, hostChannelPublicKey, nonce])
    }

    public func safetyCode(keys: RemotePairingKeys) throws -> String {
        let digest = try Self.hash([Data("atem-safety-code-v2".utf8), devicePublicKey, deviceSigningPublicKey,
            unlockAuthPublicKey, hostChannelPublicKey, keys.signingPublicKey, keys.encryptionPublicKey,
            keys.recoverySigningPublicKey, Data(hexHash: keys.genesisHash), nonce, keys.nonce])
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var accumulator: UInt32 = 0
        var bits = 0
        var code = ""
        for byte in digest {
            accumulator = (accumulator << 8) | UInt32(byte)
            bits += 8
            while bits >= 5, code.count < 12 {
                bits -= 5
                code.append(alphabet[Int((accumulator >> bits) & 31)])
            }
            if code.count == 12 { break }
        }
        let raw = Array(code)
        return stride(from: 0, to: 12, by: 4).map { String(raw[$0..<$0 + 4]) }.joined(separator: "-")
    }

    public func transcript(keys: RemotePairingKeys) throws -> Data {
        try Self.hash([Data("atem-verify-transcript-v1".utf8), commitment(), nonce, keys.nonce])
    }

    private static func base64(_ value: Any?) throws -> Data {
        guard let text = value as? String, let data = Data(base64Encoded: text), data.count == 32,
              data.base64EncodedString() == text else { throw RemoteChannelError.invalidInput }
        return data
    }

    private static func hash(_ fields: [Data]) throws -> Data {
        return try Data(SHA256.hash(data: AtemE2ECrypto.encode(fields)))
    }
}

public struct RemotePairingKeys: Equatable, Sendable {
    public let accountID: String
    public let signingPublicKey: Data
    public let encryptionPublicKey: Data
    public let recoverySigningPublicKey: Data
    public let genesisHash: String
    public let nonce: Data

    public init(signingPublicKey: Data, encryptionPublicKey: Data, recoverySigningPublicKey: Data,
        genesisHash: String, nonce: Data, accountID: String) throws {
        guard (1...128).contains(accountID.utf8.count), RemoteRecoveryKit.validHash(genesisHash),
              nonce.count == 32 else { throw RemoteChannelError.invalidInput }
        self.accountID = accountID
        try checkPublicKey(key: PublicKeyData(alg: .p256, raw: signingPublicKey))
        try checkPublicKey(key: PublicKeyData(alg: .x25519, raw: encryptionPublicKey))
        _ = try Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: encryptionPublicKey))
        try checkPublicKey(key: PublicKeyData(alg: .ed25519, raw: recoverySigningPublicKey))
        self.signingPublicKey = signingPublicKey
        self.encryptionPublicKey = encryptionPublicKey
        self.recoverySigningPublicKey = recoverySigningPublicKey
        self.genesisHash = genesisHash
        self.nonce = nonce
    }

    public func wireJSON() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "verifyKeys", "data": [
            "sign_pub": signingPublicKey.base64EncodedString(), "enc_pub": encryptionPublicKey.base64EncodedString(),
            "recovery_sign_pub": recoverySigningPublicKey.base64EncodedString(), "genesis_hash": genesisHash,
            "nonce": nonce.base64EncodedString(), "account_id": accountID]])
    }

    /// The final chain must end at this attempt's exact host entry, signed by this manager.
    public func membershipEntries(log: MembershipLog, managerID: String, commit: RemotePairingCommit,
        reveal: RemotePairingReveal) throws -> [String] {
        try reveal.verifyHostKey(commit: commit, keys: self)
        guard accountID == log.accountId(), log.genesisHash() == genesisHash,
              log.frozen() == nil, let manager = log.member(deviceId: managerID), manager.status == .active,
              manager.authKey == PublicKeyData(alg: .p256, raw: signingPublicKey), manager.roles.contains("manage"),
              manager.encKey == PublicKeyData(alg: .x25519, raw: encryptionPublicKey),
              log.recoveryKey() == PublicKeyData(alg: .ed25519, raw: recoverySigningPublicKey),
              let host = log.host(hostId: commit.context.hostID), host.hostTrustGen == commit.hostTrustGeneration,
              host.hostKey == PublicKeyData(alg: .ed25519, raw: reveal.hostChannelPublicKey),
              let last = log.entries().last else {
            throw RemoteChannelError.invalidInput
        }
        func fields(_ entry: String) throws -> [String: Any] {
            let info = try signedObjectInfo(json: entry)
            guard let body = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any] else {
                throw RemoteChannelError.invalidInput
            }
            return body
        }
        var body = try fields(last)
        if body["action"] as? String == "host_enc_key" {
            let binding = reveal.hostEncryptionKey
            guard body["signer"] as? String == managerID, body["host_id"] as? String == binding.hostID,
                  body["host_trust_gen"] as? UInt64 == binding.generation,
                  body["enc_sig"] as? String == binding.signature,
                  body["enc_key"] as? [String: String] == ["alg": binding.encKey.alg, "pub": binding.encKey.pub],
                  let prior = log.entries().dropLast().last else { throw RemoteChannelError.invalidInput }
            body = try fields(prior)
        }
        let entryHost = body["host"] as? [String: Any]
        guard body["action"] as? String == "add_host", body["signer"] as? String == managerID,
              entryHost?["host_id"] as? String == commit.context.hostID, reveal.machineMatches(entryHost) else {
            throw RemoteChannelError.invalidInput
        }
        return log.entries()
    }
}

private extension Data {
    init(hexHash: String) {
        self.init(stride(from: 0, to: hexHash.count, by: 2).map { offset in
            let start = hexHash.index(hexHash.startIndex, offsetBy: offset)
            return UInt8(hexHash[start..<hexHash.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}

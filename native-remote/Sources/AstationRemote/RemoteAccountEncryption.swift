import CryptoKit
import Foundation

public enum AtemMigrationError: LocalizedError {
    case invalidCompletion, staleMigration, revokedDevice, keyUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidCompletion: return "The encryption migration completion is unsigned, invalid, or incomplete. Update Atem and retry migration."
        case .staleMigration: return "This completion belongs to a different encryption migration. Retry with Astation's current signed state."
        case .revokedDevice: return "The reporting device was revoked or verified again. A verified Atem must retry migration."
        case .keyUnavailable: return "The approved encryption key is unavailable. Unlock this device and retry."
        }
    }
}

public struct AtemMigrationCompletion {
    public let account: String
    public let deviceId: String
    public let target: String
    public let kid: String
    public let stateEpoch: UInt64
    public let proofInput: Data
    public let keyProof: Data

    public init(_ signed: AtemSignedWire) throws {
        let fields = try AtemStatementReader.fields(signed.statement, label: "atem-migration-complete-v1", count: 10)
        account = try AtemStatementReader.text(fields[1])
        deviceId = try AtemStatementReader.text(fields[3])
        target = try AtemStatementReader.text(fields[4])
        kid = try AtemStatementReader.text(fields[5])
        stateEpoch = try AtemStatementReader.number(fields[6])
        guard try AtemStatementReader.number(fields[2]) == 1,
              ["on", "off"].contains(target), AtemStatementReader.validKid(kid),
              try AtemStatementReader.number(fields[7]) == 7,
              try AtemStatementReader.number(fields[8]) == 0, fields[9].count == 32 else {
            throw AtemMigrationError.invalidCompletion
        }
        proofInput = try AtemE2ECrypto.encode(Array(fields.prefix(9)))
        keyProof = fields[9]
    }

    public func verifyKey(id: String?, bytes: Data?) throws {
        guard id == kid, let bytes, bytes.count == 32 else {
            throw AtemMigrationError.keyUnavailable
        }
        let proofKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes),
            salt: Data(), info: Data("atem-migration-proof-v1".utf8), outputByteCount: 32)
        guard HMAC<SHA256>.isValidAuthenticationCode(keyProof, authenticating: proofInput, using: proofKey) else {
            throw AtemMigrationError.invalidCompletion
        }
    }
}

public struct AtemGrantWire: Codable, Equatable {
    public let signed: AtemSignedWire
    public let encappedKey: Data
    public let ciphertext: Data

    public init(signed: AtemSignedWire, encappedKey: Data, ciphertext: Data) {
        self.signed = signed
        self.encappedKey = encappedKey
        self.ciphertext = ciphertext
    }

    public static func seal(account: String, device: String, recipient: Data, kid: String, key: Data,
        sign: (Data) throws -> AtemSignedWire) throws -> Self {
        guard AtemStatementReader.validKid(kid) else { throw AtemStorageKeyError.invalidStatement }
        let sealed = try AtemE2ECrypto.sealKey(key, to: recipient, info: RemotePairingStatements.grantInfo(
            account: account, deviceId: device, devicePub: recipient, kid: kid))
        let statement = try RemotePairingStatements.grant(account: account, deviceId: device, devicePub: recipient,
            kid: kid, sealedHash: AtemE2ECrypto.sealedKeyDigest(sealed))
        return try Self(signed: sign(statement), encappedKey: sealed.encapsulatedKey, ciphertext: sealed.ciphertext)
    }

    enum CodingKeys: String, CodingKey {
        case signed, ciphertext
        case encappedKey = "encapped_key"
    }
}

extension RemotePairingStatements {
    public static func grantInfo(account: String, deviceId: String, devicePub: Data, kid: String) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-grant-info-v1".utf8), Data(account.utf8), Data("K".utf8),
            Data(deviceId.utf8), devicePub, Data(kid.utf8), Data(),
        ])
    }

    public static func grant(
        account: String, deviceId: String, devicePub: Data, kid: String, sealedHash: Data
    ) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-grant-v1".utf8), Data(account.utf8), number(1), Data("K".utf8),
            Data(deviceId.utf8), devicePub, Data(kid.utf8), Data(), sealedHash,
        ])
    }
}

public enum RemoteAccountEncryptionMode: String, Codable {
    case off, enabling, on, disabling
}

/// A locally authorized migration keeps its starting epoch across host pairings.
struct RemotePhoneEncryptionRecord: Codable, Equatable {
    let mode: RemoteAccountEncryptionMode
    let operationKid: String
    let started: UInt64
    let epoch: UInt64
    let signed: AtemSignedWire
    var completion: AtemSignedWire? = nil

    var grantKid: String? { mode == .off ? nil : operationKid }

    func validate(account: String, signingKey: Data, through highest: UInt64) throws {
        guard started > 0, started <= epoch, epoch <= highest, AtemStatementReader.validKid(operationKid),
              signed.statement == (try RemotePairingStatements.accountState(account: account, mode: mode.rawValue, kid: grantKid, epoch: epoch)),
              AtemE2ECrypto.verifyP256Signature(signed.signature, message: signed.statement, publicKey: signingKey) else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
    }
}

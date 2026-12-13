import CryptoKit
import Foundation

public struct AtemSignedWire: Codable, Equatable {
    public let statement: Data
    public let signature: Data
    public init(statement: Data, signature: Data) {
        self.statement = statement
        self.signature = signature
    }
}

public struct AtemUnlockRequestWire: Codable, Equatable {
    public init(request: Data, signature: Data) {
        self.request = request
        self.signature = signature
    }

    public let request: Data
    public let signature: Data
    public var signed: AtemSignedWire { AtemSignedWire(statement: request, signature: signature) }
}

public struct AtemUnlockGrantWire: Codable, Equatable {
    public init(grant: AtemSignedWire, encappedKey: Data, ciphertext: Data) {
        self.grant = grant
        self.encappedKey = encappedKey
        self.ciphertext = ciphertext
    }

    public let grant: AtemSignedWire
    public let encappedKey: Data
    public let ciphertext: Data

    enum CodingKeys: String, CodingKey {
        case grant, ciphertext
        case encappedKey = "encapped_key"
    }
}

public struct AtemStorageRotateWire: Codable, Equatable {
    public init(rotate: AtemSignedWire, encappedKey: Data, ciphertext: Data) {
        self.rotate = rotate
        self.encappedKey = encappedKey
        self.ciphertext = ciphertext
    }

    public let rotate: AtemSignedWire
    public let encappedKey: Data
    public let ciphertext: Data

    enum CodingKeys: String, CodingKey {
        case rotate, ciphertext
        case encappedKey = "encapped_key"
    }

    public var sealed: AtemHPKESealedKey { AtemHPKESealedKey(encapsulatedKey: encappedKey, ciphertext: ciphertext) }
}

public enum AtemStorageKeyError: LocalizedError {
    case invalidStatement, invalidSignature, unverifiedDevice, wrongDevice, unavailableKey, staleRequest
    case replayedKey, wrongCurrentKey, pendingKey(String), identityChanged

    public var errorDescription: String? {
        switch self {
        case .invalidStatement: return "The storage-key request is invalid."
        case .invalidSignature: return "The device signature is invalid."
        case .unverifiedDevice: return "This device's verification was revoked or is unknown to Astation. Verify its safety code again."
        case .wrongDevice: return "The request names a different device or account."
        case .unavailableKey: return "This Astation does not hold the requested storage key."
        case .staleRequest: return "The unlock request time is outside the five-minute window."
        case .replayedKey: return "This storage key ID was already acknowledged."
        case .wrongCurrentKey: return "The rotation does not name the current storage key."
        case .pendingKey: return "A storage-key rotation is pending; confirm or abandon it first."
        case .identityChanged: return "The verified device or Astation identity changed; retry."
        }
    }

    public var pendingKid: String? {
        if case .pendingKey(let kid) = self { return kid }
        return nil
    }
}

public enum AtemStatementReader {
    public static func fields(_ bytes: Data, label: String, count: Int) throws -> [Data] {
        guard bytes.count <= 8192 else { throw AtemStorageKeyError.invalidStatement }
        let fields = try AtemE2ECrypto.decode(bytes, maximumFields: count)
        guard fields.count == count, fields.first == Data(label.utf8) else {
            throw AtemStorageKeyError.invalidStatement
        }
        return fields
    }

    public static func text(_ field: Data, maximum: Int = 256, allowEmpty: Bool = false) throws -> String {
        guard field.count <= maximum, allowEmpty || !field.isEmpty,
              let value = String(data: field, encoding: .utf8) else { throw AtemStorageKeyError.invalidStatement }
        return value
    }

    public static func number(_ field: Data) throws -> UInt64 {
        guard field.count == 8 else { throw AtemStorageKeyError.invalidStatement }
        return field.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    public static func validKid(_ kid: String) -> Bool {
        kid.utf8.count == 8 && kid.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func verify(_ signed: AtemSignedWire, publicKey: Data) throws {
        guard publicKey.count == 32, signed.signature.count == 64,
              signed.statement.count <= 8192,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              key.isValidSignature(signed.signature, for: signed.statement) else {
            throw AtemStorageKeyError.invalidSignature
        }
    }
}

public struct AtemUnlockRequest: Equatable {
    public let account: String
    public let deviceId: String
    public let bootId: String
    public let ephemeralPublicKey: Data
    public let nonce: Data
    public let time: UInt64
    public let storageKid: String

    public init(statement: Data) throws {
        let fields = try AtemStatementReader.fields(statement, label: "atem-unlock-request-v1", count: 9)
        account = try AtemStatementReader.text(fields[1])
        deviceId = try AtemStatementReader.text(fields[2])
        bootId = try AtemStatementReader.text(fields[3], maximum: 256, allowEmpty: true)
        guard fields[4].isEmpty, fields[5].count == 32, fields[6].count == 32 else {
            throw AtemStorageKeyError.invalidStatement
        }
        ephemeralPublicKey = fields[5]
        nonce = fields[6]
        time = try AtemStatementReader.number(fields[7])
        storageKid = try AtemStatementReader.text(fields[8])
        guard AtemStatementReader.validKid(storageKid) else { throw AtemStorageKeyError.invalidStatement }
    }
}

public struct AtemStorageRotate: Equatable {
    public let account: String
    public let deviceId: String
    public let oldKid: String
    public let newKid: String
    public let sealedHash: Data

    public init(statement: Data) throws {
        let fields = try AtemStatementReader.fields(statement, label: "atem-storage-rotate-v1", count: 6)
        account = try AtemStatementReader.text(fields[1])
        deviceId = try AtemStatementReader.text(fields[2])
        oldKid = try AtemStatementReader.text(fields[3], allowEmpty: true)
        newKid = try AtemStatementReader.text(fields[4])
        sealedHash = fields[5]
        guard (oldKid.isEmpty || AtemStatementReader.validKid(oldKid)), AtemStatementReader.validKid(newKid),
              oldKid != newKid, sealedHash.count == 32 else { throw AtemStorageKeyError.invalidStatement }
    }
}

public struct AtemStorageSettlement {
    public let account: String
    public let deviceId: String
    public let kid: String

    public init(statement: Data, abandoning: Bool) throws {
        let label = abandoning ? "atem-storage-abandon-v1" : "atem-storage-confirm-v1"
        let fields = try AtemStatementReader.fields(statement, label: label, count: 4)
        account = try AtemStatementReader.text(fields[1])
        deviceId = try AtemStatementReader.text(fields[2])
        kid = try AtemStatementReader.text(fields[3])
        guard AtemStatementReader.validKid(kid) else { throw AtemStorageKeyError.invalidStatement }
    }
}

extension RemotePairingStatements {
    public static func unlockRequest(
        account: String, deviceId: String, bootId: String, ticket: String = "",
        ephemeralPublicKey: Data, nonce: Data, time: UInt64, storageKid: String
    ) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-unlock-request-v1".utf8), Data(account.utf8), Data(deviceId.utf8),
            Data(bootId.utf8), Data(ticket.utf8), ephemeralPublicKey, nonce, number(time), Data(storageKid.utf8),
        ])
    }

    public static func unlockInfo(account: String, deviceId: String, kid: String, requestHash: Data) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-unlock-info-v1".utf8), Data(account.utf8), Data(deviceId.utf8), Data(kid.utf8), requestHash,
        ])
    }

    public static func unlockGrant(account: String, deviceId: String, kid: String, requestHash: Data, sealedHash: Data) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-unlock-grant-v1".utf8), Data(account.utf8), number(1),
            Data(deviceId.utf8), Data(kid.utf8), requestHash, sealedHash,
        ])
    }

    public static func storageKeyInfo(account: String, deviceId: String, kid: String) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-storage-key-info-v1".utf8), Data(account.utf8), Data(deviceId.utf8), Data(kid.utf8),
        ])
    }

    public static func storageRotate(account: String, deviceId: String, oldKid: String, newKid: String, sealedHash: Data) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-storage-rotate-v1".utf8), Data(account.utf8), Data(deviceId.utf8),
            Data(oldKid.utf8), Data(newKid.utf8), sealedHash,
        ])
    }

    public static func storageAck(account: String, deviceId: String, kid: String) throws -> Data {
        try AtemE2ECrypto.encode([
            Data("atem-storage-ack-v1".utf8), Data(account.utf8), number(1), Data(deviceId.utf8), Data(kid.utf8),
        ])
    }

    public static func storageSettlement(account: String, deviceId: String, kid: String, abandoning: Bool) throws -> Data {
        try AtemE2ECrypto.encode([
            Data((abandoning ? "atem-storage-abandon-v1" : "atem-storage-confirm-v1").utf8),
            Data(account.utf8), Data(deviceId.utf8), Data(kid.utf8),
        ])
    }
}

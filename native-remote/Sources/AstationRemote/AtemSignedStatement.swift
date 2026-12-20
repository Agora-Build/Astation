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

public enum AtemStatementError: LocalizedError {
    case invalidStatement, invalidSignature, unverifiedDevice

    public var errorDescription: String? {
        switch self {
        case .invalidStatement: return "The signed statement is invalid."
        case .invalidSignature: return "The device signature is invalid."
        case .unverifiedDevice: return "This device's verification was revoked or is unknown to Astation. Verify its safety code again."
        }
    }
}

public enum AtemStatementReader {
    public static func fields(_ bytes: Data, label: String, count: Int) throws -> [Data] {
        guard bytes.count <= 8192 else { throw AtemStatementError.invalidStatement }
        let fields = try AtemE2ECrypto.decode(bytes, maximumFields: count)
        guard fields.count == count, fields.first == Data(label.utf8) else {
            throw AtemStatementError.invalidStatement
        }
        return fields
    }

    public static func text(_ field: Data, maximum: Int = 256, allowEmpty: Bool = false) throws -> String {
        guard field.count <= maximum, allowEmpty || !field.isEmpty,
              let value = String(data: field, encoding: .utf8) else { throw AtemStatementError.invalidStatement }
        return value
    }

    public static func number(_ field: Data) throws -> UInt64 {
        guard field.count == 8 else { throw AtemStatementError.invalidStatement }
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
            throw AtemStatementError.invalidSignature
        }
    }
}

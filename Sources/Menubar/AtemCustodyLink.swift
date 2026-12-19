import AstationRemote
import AtemClient
import Foundation

/// The Mac link's unlock custody messages (Atem `websocket_client.rs`). A request names its `unlock_id`;
/// every answer echoes it, so a late denial never answers a newer request (row 10 M4).
struct AtemCustodyUnlockRequest: Equatable {
    let request: Data
    let signature: Data
    let unlockID: String
}

enum AtemCustodyLink {
    private struct Request: Decodable {
        let request: Data
        let signature: Data
        let unlockID: String
        enum CodingKeys: String, CodingKey { case request, signature, unlockID = "unlock_id" }
    }

    struct Grant: Codable, Equatable {
        let grant: AtemSignedWire
        let encappedKey: Data
        let ciphertext: Data
        let unlockID: String
        enum CodingKeys: String, CodingKey {
            case grant, ciphertext
            case encappedKey = "encapped_key"
            case unlockID = "unlock_id"
        }

        init(_ wire: UnlockGrantWire, unlockID: String) {
            grant = AtemSignedWire(statement: wire.statement, signature: wire.signature)
            encappedKey = wire.encappedKey
            ciphertext = wire.ciphertext
            self.unlockID = unlockID
        }

        var wire: UnlockGrantWire {
            UnlockGrantWire(statement: grant.statement, signature: grant.signature, encappedKey: encappedKey, ciphertext: ciphertext)
        }
    }

    struct Denied: Codable, Equatable {
        struct Held: Codable, Equatable {
            let storageKid: String
            let epoch: UInt64
            enum CodingKeys: String, CodingKey { case epoch, storageKid = "storage_kid" }
        }

        let reason: String
        let revoked: Bool?
        let code: String
        let held: Held?
        let unlockID: String
        enum CodingKeys: String, CodingKey { case reason, revoked, code, held, unlockID = "unlock_id" }

        init(_ denied: UnlockDenied, unlockID: String) {
            reason = denied.reason
            revoked = denied.revoked == true ? true : nil
            code = AtemCustodyLink.code(denied.code)
            held = denied.held.map { Held(storageKid: $0.storageKid, epoch: $0.epoch) }
            self.unlockID = unlockID
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(reason, forKey: .reason)
            if revoked == true { try container.encode(true, forKey: .revoked) }
            try container.encode(code, forKey: .code)
            try container.encodeIfPresent(held, forKey: .held)
            try container.encode(unlockID, forKey: .unlockID)
        }
    }

    /// Whether `data` names an `unlock_id`: the request is custody's.
    static func isCustody<K: CodingKey>(_ container: KeyedDecodingContainer<K>, key: K) -> Bool {
        (try? container.nestedContainer(keyedBy: AnyKey.self, forKey: key))?.contains(AnyKey("unlock_id")) == true
    }

    /// A request that doesn't read still reaches the custodian: under a valid id it is refused (`bad_request`).
    static func request<K: CodingKey>(_ container: KeyedDecodingContainer<K>, key: K) -> AtemCustodyUnlockRequest {
        if let value = try? container.decode(Request.self, forKey: key) {
            return AtemCustodyUnlockRequest(request: value.request, signature: value.signature, unlockID: value.unlockID)
        }
        let raw = try? container.nestedContainer(keyedBy: AnyKey.self, forKey: key)
        let id = (try? raw?.decode(String.self, forKey: AnyKey("unlock_id"))) ?? ""
        return AtemCustodyUnlockRequest(request: Data(), signature: Data(), unlockID: id)
    }

    static func code(_ code: UnlockDeniedCode) -> String {
        switch code {
        case .notACustodian: return "not_a_custodian"
        case .badRequest: return "bad_request"
        case .noCustody: return "no_custody"
        case .storageKidNotCurrent: return "storage_kid_not_current"
        case .time: return "time"
        case .copyTooOld: return "copy_too_old"
        case .ownerDenied: return "owner_denied"
        }
    }

    struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ value: String) { stringValue = value }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

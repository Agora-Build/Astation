import CryptoKit
import Foundation

public struct AtemHeldStorageKey: Codable, Equatable {
    public init(kid: String, key: Data) {
        self.kid = kid
        self.key = key
    }

    public let kid: String
    public let key: Data
    public var isValid: Bool { AtemStatementReader.validKid(kid) && key.count == 32 }
}

public struct AtemPendingStorageKey: Codable, Equatable {
    public init(held: AtemHeldStorageKey, rotateStatement: Data, ack: AtemSignedWire) {
        self.held = held
        self.rotateStatement = rotateStatement
        self.ack = ack
    }

    public let held: AtemHeldStorageKey
    public let rotateStatement: Data
    public let ack: AtemSignedWire
}

public struct AtemDeviceStorageKeys: Codable, Equatable {
    public init(account: String, deviceId: String, devicePub: Data) {
        self.account = account
        self.deviceId = deviceId
        self.devicePub = devicePub
    }

    public let account: String
    public let deviceId: String
    public let devicePub: Data
    public var current: AtemHeldStorageKey?
    public var pending: AtemPendingStorageKey?
    public var acked: Set<String> = []
    public var lastUnlock: UInt64?

    public static func binding(deviceId: String, devicePub: Data) throws -> String {
        let encoded = try AtemE2ECrypto.encode([Data(deviceId.utf8), devicePub])
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    public func validate(signingPublicKey: Data) throws {
        guard !account.isEmpty, account.utf8.count <= 256,
              !deviceId.isEmpty, deviceId.utf8.count <= 256, devicePub.count == 32,
              acked.allSatisfy(AtemStatementReader.validKid) else { throw RemoteRecoveryError.invalidCheckpoint }
        if let current {
            guard current.isValid, acked.contains(current.kid) else { throw RemoteRecoveryError.invalidCheckpoint }
        }
        if let pending {
            let rotate = try AtemStorageRotate(statement: pending.rotateStatement)
            let statement = try RemotePairingStatements.storageAck(account: account, deviceId: deviceId, kid: pending.held.kid)
            guard pending.held.isValid, acked.contains(pending.held.kid), current?.kid != pending.held.kid,
                  rotate.account == account, rotate.deviceId == deviceId, rotate.newKid == pending.held.kid,
                  rotate.oldKid == (current?.kid ?? ""), pending.ack.statement == statement,
                  AtemE2ECrypto.verifyP256Signature(pending.ack.signature, message: statement, publicKey: signingPublicKey) else {
                throw RemoteRecoveryError.invalidCheckpoint
            }
        }
    }

    public func held(kid: String) -> AtemHeldStorageKey? {
        if current?.kid == kid { return current }
        if pending?.held.kid == kid { return pending?.held }
        return nil
    }

    public mutating func promotePending() {
        guard let pending else { return }
        current = pending.held
        self.pending = nil
    }

    public mutating func unlock(_ request: AtemUnlockRequest, signedRequest: Data, at time: UInt64,
        sign: (Data) throws -> AtemSignedWire, persist: (Self) throws -> Void) throws -> AtemUnlockGrantWire {
        guard try AtemUnlockRequest(statement: signedRequest) == request,
              request.account == account, request.deviceId == deviceId,
              let held = held(kid: request.storageKid) else { throw AtemStorageKeyError.unavailableKey }
        let hash = Data(SHA256.hash(data: signedRequest))
        let sealed = try AtemE2ECrypto.sealKey(held.key, to: request.ephemeralPublicKey,
            info: RemotePairingStatements.unlockInfo(account: account, deviceId: deviceId, kid: held.kid, requestHash: hash))
        let grant = try sign(RemotePairingStatements.unlockGrant(account: account, deviceId: deviceId, kid: held.kid,
            requestHash: hash, sealedHash: AtemE2ECrypto.sealedKeyDigest(sealed)))
        var updated = self
        if updated.pending?.held.kid == held.kid { updated.promotePending() }
        updated.lastUnlock = time
        try persist(updated)
        self = updated
        return AtemUnlockGrantWire(grant: grant, encappedKey: sealed.encapsulatedKey, ciphertext: sealed.ciphertext)
    }

    /// A retry of the very same sealed rotation gets the original durable acknowledgment.
    public mutating func rotate(_ wire: AtemStorageRotateWire, signingKey: Data,
        open: (AtemHPKESealedKey, Data) throws -> Data, sign: (Data) throws -> AtemSignedWire,
        persist: (Self) throws -> Void) throws -> AtemSignedWire {
        try AtemStatementReader.verify(wire.rotate, publicKey: signingKey)
        let change = try AtemStorageRotate(statement: wire.rotate.statement)
        guard change.account == account, change.deviceId == deviceId else { throw AtemStorageKeyError.wrongDevice }
        guard try AtemE2ECrypto.sealedKeyDigest(wire.sealed) == change.sealedHash else {
            throw AtemStorageKeyError.invalidStatement
        }
        if let pending, pending.held.kid == change.newKid {
            guard pending.rotateStatement == wire.rotate.statement else { throw AtemStorageKeyError.pendingKey(pending.held.kid) }
            return pending.ack
        }
        if pending?.held.kid == change.oldKid {
            var promoted = self
            promoted.promotePending()
            try persist(promoted)
            self = promoted
        }
        if let pending { throw AtemStorageKeyError.pendingKey(pending.held.kid) }
        guard !acked.contains(change.newKid), current?.kid != change.newKid else { throw AtemStorageKeyError.replayedKey }
        guard change.oldKid == (current?.kid ?? "") else { throw AtemStorageKeyError.wrongCurrentKey }
        let info = try RemotePairingStatements.storageKeyInfo(account: account, deviceId: deviceId, kid: change.newKid)
        let key = try open(wire.sealed, info)
        guard key.count == 32 else { throw AtemStorageKeyError.invalidStatement }
        let ack = try sign(RemotePairingStatements.storageAck(account: account, deviceId: deviceId, kid: change.newKid))
        var updated = self
        updated.pending = AtemPendingStorageKey(held: AtemHeldStorageKey(kid: change.newKid, key: key),
            rotateStatement: wire.rotate.statement, ack: ack)
        updated.acked.insert(change.newKid)
        try persist(updated)
        self = updated
        return ack
    }
}

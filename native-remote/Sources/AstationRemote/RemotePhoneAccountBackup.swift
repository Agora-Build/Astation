import AtemClient
import CryptoKit
import Foundation

/// The first manager's protected setup checkpoint. Creating a backup retains the
/// owner's initial Off setting. The signed list independently identifies the blob.
struct RemotePhoneAccountBackup: Codable {
    let key: Data
    var publication: Data?
    var verifiedHash: String?

    var accountKey: AccountKey {
        AccountKey(kid: SHA256.hash(data: key).prefix(4).map { String(format: "%02x", $0) }.joined(), k: key)
    }

    func matches(_ log: MembershipLog) -> Bool {
        guard key.count == 32, let verifiedHash, let backup = log.kBackup() else { return false }
        return backup.backupHash == verifiedHash && backup.kids == [accountKey.kid] && backup.recoveryKey == log.recoveryKey()
    }

    @MainActor static func prepare(saved: Self?, log: MembershipLog, kit: RemoteRecoveryKit,
        identity: RemoteAppleDeviceIdentity, transport: RemoteRecoveryTransport, now: () -> HostClock,
        check: () throws -> Void, confirm: () async -> Bool, persist: @escaping (Self) throws -> Void) async throws {
        try check()
        guard kit.accountID == log.accountId(), kit.genesisHash == log.genesisHash(),
              kit.recoveryKey == log.recoveryKey(), log.frozen() == nil else { throw RemoteRecoveryError.kitNotCurrent }
        if saved == nil, log.kBackup() != nil { throw RemotePhonePairingError.encryptionStateRequired }
        var state = try saved ?? Self(key: RemotePhoneHostAuthority.nonce())
        guard state.key.count == 32 else { throw RemoteRecoveryError.invalidCheckpoint }
        if saved == nil { try persist(state) }
        let keys = [state.accountKey]
        var committed = log
        if log.kBackup() == nil {
            guard state.verifiedHash == nil else { throw RemoteRecoveryError.requiresReview }
            let saveWriter: (Data) throws -> Void = { bytes in
                state.publication = bytes
                try persist(state)
            }
            let writer: RemoteRecoveryBackup
            if let checkpoint = state.publication {
                writer = try RemoteRecoveryBackup(checkpoint: checkpoint, accountID: kit.accountID,
                    genesisHash: kit.genesisHash, now: now(), persist: saveWriter)
                guard log.entries().starts(with: writer.committedEntries) else { throw RemoteRecoveryError.requiresReview }
            } else {
                writer = try RemoteRecoveryBackup(log: log, kids: [keys[0].kid], signer: identity.publicIdentity.deviceID,
                    persist: saveWriter)
            }
            committed = try await writer.publish(keys: keys, managerID: identity.publicIdentity.deviceID,
                transport: transport, now: now, check: check) { signingLog, request in
                    try await identity.signInitialBackup(request, log: signingLog, keyID: keys[0].kid,
                        kit: kit, check: check, confirm: confirm)
                }
        }
        guard let backup = committed.kBackup(), backup.kids == [keys[0].kid], backup.recoveryKey == kit.recoveryKey,
              state.verifiedHash == nil || state.verifiedHash == backup.backupHash else {
            throw RemotePhonePairingError.encryptionStateRequired
        }
        // This also reconciles a Station append whose reply was lost before the app closed.
        let envelope = try await transport.backup(log: committed)
        try check()
        guard try parseKBackup(envelopeJson: envelope) == backup, try kit.openBackup(envelope) == keys else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
        state.publication = nil
        state.verifiedHash = backup.backupHash
        try persist(state)
    }
}

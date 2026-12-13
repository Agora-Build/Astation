import Foundation

/// Binary statements consumed by Atem's device-verification reader on every platform.
public enum RemotePairingStatements {
    public static func accountState(account: String, mode: String, kid: String?, epoch: UInt64) throws -> Data {
        try AtemE2ECrypto.encode([Data("atem-account-state-v1".utf8), Data(account.utf8), number(1),
            Data(mode.utf8), Data((kid ?? "").utf8), number(epoch)])
    }

    public static func deviceVerified(account: String, device: String, deviceKey: Data, signingKey: Data,
        unlockKey: Data, transcript: Data, epoch: UInt64) throws -> Data {
        try AtemE2ECrypto.encode([Data("atem-device-verified-v1".utf8), Data(account.utf8), number(1), Data(device.utf8),
            deviceKey, signingKey, unlockKey, transcript, number(epoch)])
    }

    public static func number(_ value: UInt64) -> Data {
        var n = value.bigEndian
        return withUnsafeBytes(of: &n) { Data($0) }
    }
}

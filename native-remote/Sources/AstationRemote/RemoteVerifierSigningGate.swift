import AtemClient
import Foundation

public enum RemoteVerifierGateError: LocalizedError, Equatable {
    case staleMembership
    case invalidInventory
    case unconfirmedVerifiers
    case unsupportedEntry

    public var errorDescription: String? {
        switch self {
        case .unconfirmedVerifiers, .invalidInventory:
            return "All account devices and servers must confirm support before this change can be signed. Reconnect or upgrade them and try again."
        case .staleMembership:
            return "Account access changed. Refresh the device list and review the change again."
        case .unsupportedEntry:
            return "This signing request is not supported."
        }
    }
}

/// What a verifier's answer is checked with, for the device check (`RemoteDeviceCheck`) and the channels.
public enum RemoteVerifierSigningGate {
    private static let evidenceClock = ContinuousClock()
    private static let evidenceEpoch = evidenceClock.now

    /// Receipt timestamps must use this clock, which also advances during system sleep.
    public static func evidenceTimeMilliseconds() -> UInt64 {
        let elapsed = evidenceEpoch.duration(to: evidenceClock.now).components
        return UInt64(elapsed.seconds) * 1_000 + UInt64(elapsed.attoseconds / 1_000_000_000_000_000)
    }

    /// When the authorization in `welcome` ends, or nil for one that isn't this host's at `head`.
    static func hostDeadline(_ welcome: WelcomeInfo, id: String, account: String, head: LogHead, trust: UInt64?,
        receivedAt: UInt64, current: UInt64) -> UInt64? {
        let deadline = receivedAt.addingReportingOverflow(welcome.authorizationMsLeft)
        guard welcome.atemDeviceId == id, welcome.accountId == account, welcome.head == head,
              welcome.revision == 9, (1...86_400_000).contains(welcome.authorizationMsLeft),
              receivedAt <= current, !deadline.overflow, trust == welcome.hostTrustGen else { return nil }
        return deadline.partialValue
    }

    static func validateInventory(_ inventory: VerifierInventory) throws {
        guard inventory.version > 0, (1...64).contains(inventory.actions.count),
              inventory.actions == inventory.actions.sorted(), Set(inventory.actions).count == inventory.actions.count,
              inventory.actions.allSatisfy({ action in
                  let bytes = Array(action.utf8)
                  return (1...32).contains(bytes.count) && (97...122).contains(bytes[0]) &&
                      bytes.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
              }) else { throw RemoteVerifierGateError.invalidInventory }
    }
}

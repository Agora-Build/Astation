import AstationRemote
import Foundation

typealias NativePairingState = AstationRemote.NativePairingState
typealias NativePairingContext = AstationRemote.NativePairingContext
typealias NativePairingSession = AstationRemote.NativePairingSession

extension NativePairingState {
    var message: String {
        switch self {
        case .idle: return "Enter the code atem pair shows."
        case .preparing, .connecting: return "Connecting…"
        case .waitingForHost, .waitingForVerification: return "Waiting for the host…"
        case .confirmingPairing: return "Checking the pairing request…"
        case .verifying: return "Confirm the code in atem pair too."
        case .verified: return "The host is paired."
        case .failed(let message): return message
        case .cancelled: return "Pairing cancelled."
        }
    }
}

extension NativePairingSession {
    convenience init(context: @escaping () -> NativePairingContext?, authorize: @escaping () async throws -> Void,
        makeSocket: @escaping (URL) -> IdentityRelaySocket, deadline: UInt64 = 600_000_000_000,
        introductionDeadline: UInt64 = 20_000_000_000, changed: @escaping (NativePairingState) -> Void,
        cancelPeer: @escaping (Peer) -> Void = { _ in }) {
        self.init(context: context, authorize: authorize, endpoint: { base, code in
            StationRelayURL.validatedBase(base).flatMap { StationRelayURL.webSocketURL(base: $0, code: code) }
        }, makeSocket: makeSocket, deadline: deadline, introductionDeadline: introductionDeadline,
            changed: changed, cancelPeer: cancelPeer, diagnostic: { Log.warn($0) })
    }
}

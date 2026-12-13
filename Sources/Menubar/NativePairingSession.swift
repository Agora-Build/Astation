import AstationRemote
import Foundation

typealias NativePairingState = AstationRemote.NativePairingState
typealias NativePairingContext = AstationRemote.NativePairingContext
typealias NativePairingSession = AstationRemote.NativePairingSession

extension NativePairingState {
    var message: String {
        switch self {
        case .idle: return "Enter the code shown by Atem. Service credentials are not required."
        case .preparing: return "Checking your Agora.Build account and selected Station..."
        case .connecting: return "Connecting to the selected Station..."
        case .waitingForHost: return "Waiting for Atem's pairing introduction..."
        case .waitingForVerification: return "Connected to Atem. Follow the pairing and safety-code prompts on both devices."
        case .confirmingPairing: return "Confirm the Atem pairing request on this Mac."
        case .verifying: return "Compare the safety codes, then confirm with Touch ID or your password."
        case .verified: return "Atem is verified and ready for permitted agent operations."
        case .failed(let message): return message
        case .cancelled: return "Pairing cancelled. No service credentials were shared."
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

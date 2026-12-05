import AtemClient
import CryptoKit
import Foundation

struct HostMessagingObservation: Codable, Equatable {
    enum State: String, Codable {
        case advertised, unavailable
        case disabled, paused, enabled

        var label: String {
            switch self {
            case .advertised: return "Messaging advertised"
            case .unavailable: return "Messaging unavailable"
            case .disabled: return "Off"
            case .paused: return "Paused"
            case .enabled: return "On"
            }
        }

        var description: String {
            switch self {
            case .advertised: return "This session advertises host messaging. Update Atem to see its messaging setting."
            case .unavailable: return "Host messaging is unavailable on this session. Update Atem to see its messaging setting."
            case .disabled: return "Host messaging is turned off on this host."
            case .paused: return "Host messaging is turned on. Host work is currently paused."
            case .enabled: return "Host messaging is turned on."
            }
        }
    }

    let state: State
    let observedAt: Date
}

/// Display-only observations from an authenticated session.
struct HostMessagingHistory {
    let defaults: UserDefaults

    struct Scope: Hashable {
        fileprivate let preference: String

        init(station: String, issuer: String, account: String, genesis: String, host: HostInfo) {
            let parts = [station, issuer, account, genesis, host.hostId, String(host.hostTrustGen),
                         host.hostKey.raw.base64EncodedString()]
            let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
            preference = "Astation.HostMessaging.Observation." + Data(digest).base64EncodedString()
        }
    }

    func last(in scope: Scope) -> HostMessagingObservation? {
        guard let data = defaults.data(forKey: scope.preference) else { return nil }
        return try? JSONDecoder().decode(HostMessagingObservation.self, from: data)
    }

    func record(_ observation: HostMessagingObservation, in scope: Scope) {
        if let previous = last(in: scope), previous == observation || previous.observedAt > observation.observedAt { return }
        guard let data = try? JSONEncoder().encode(observation) else { return }
        defaults.set(data, forKey: scope.preference)
    }
}

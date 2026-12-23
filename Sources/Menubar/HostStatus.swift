import AstationRemote
import Foundation

extension RemoteHostStatus {
    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Disconnected"
        case .available: return "Available"
        case .offline: return "Offline"
        }
    }

    /// List order: the declared order, connected first and offline last.
    var rank: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.count }

    /// An owner who doesn't finish Touch ID or the password leaves the host available, not disconnected.
    /// nil while presence isn't known and no open or opening session decides.
    init?(session: AtemSessionClient.ConnectionStatus?, present: Bool?) {
        let phase = session?.phase
        self.init(open: phase == .ready, opening: phase == .connecting || phase == .reconnecting,
            failed: phase == .failed && session?.confirmationIncomplete == false, present: present)
    }
}

/// How this Mac reaches a host: its own direct or relay link, or a session through Station.
enum HostRoute: Equatable {
    case thisMac, relay, station

    var label: String {
        switch self {
        case .thisMac: return "This Mac"
        case .relay: return "Relay"
        case .station: return "Station"
        }
    }

    static func of(clientID: String) -> HostRoute {
        if StationHostSessions.host(clientID: clientID) != nil { return .station }
        return clientID.hasPrefix("relay-") ? .relay : .thisMac
    }
}

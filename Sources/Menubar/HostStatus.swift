import AstationRemote
import AtemClient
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

/// Who paired a listed host: the Astation that signed its newest add_host.
enum HostPairing {
    /// "Paired on <name>": Station's name for that Astation, this Mac's own name for this Mac, else another device.
    /// This Mac is marked as such.
    static func label(signer: String?, thisMac: String, devices: [RelayAccountDevice],
        macName: @autoclosure () -> String? = MacDeviceName.current()) -> String {
        let name = devices.first { $0.astationId == signer }.flatMap { HostDisplayName.read($0.label) }
            ?? (signer == thisMac ? HostDisplayName.read(macName()) : nil)
        guard let name else { return "Paired on " + (signer == thisMac ? "this Mac" : "another device") }
        return "Paired on " + HostDisplayName.isolated(name) + (signer == thisMac ? " (this Mac)" : "")
    }

    /// Each host's newest add_host signer, read from the device list's entries.
    static func signers(entries: [String]) -> [String: String] {
        var signers: [String: String] = [:]
        for entry in entries {
            guard let info = try? signedObjectInfo(json: entry),
                  let body = try? JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any],
                  body["action"] as? String == "add_host",
                  let host = (body["host"] as? [String: Any])?["host_id"] as? String,
                  let signer = body["signer"] as? String else { continue }
            signers[host] = signer
        }
        return signers
    }
}

/// How this Mac reaches a host: its own direct or relay link, or a session through Station.
enum HostRoute: Equatable {
    case thisMac, relay, station

    static func of(clientID: String) -> HostRoute {
        if StationHostSessions.host(clientID: clientID) != nil { return .station }
        return clientID.hasPrefix("relay-") ? .relay : .thisMac
    }
}

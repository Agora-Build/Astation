import AtemClient
import Foundation

/// Revoke Host from Account…: what the Agents window can do for a host, read from the committed device list.
enum HostRevoke: Equatable {
    /// The pairing the list holds, which is the one the owner is asked about.
    case ready(generation: UInt64)
    case refused(String)

    static let listUnavailable = "The device list isn't available on this Mac right now. Try again in a moment, or check Settings > Devices and Security."
    static let notListed = "This host is no longer on your account."
    static let notManager = "Only a manager can revoke a host. Make this Mac a manager in Settings > Devices and Security, or revoke the host from a device that is one."

    static func title(_ name: String) -> String { "Revoke \(name) from your account?" }
    static let text = "Use this when a host is lost, sold, or shouldn’t be trusted any more. "
        + "It leaves every project, its own credentials, memory and vaults are deleted, and your account key is replaced. "
        + "If it’s online, it locks at once. To use it again, pair it again."

    /// The host is off the list, and the credentials change that calls for failed.
    static func credentialsNotUpdated(_ name: String) -> String {
        "\(name) is off your account, but the change to your credentials’ keys didn’t finish. " + AtemCredentialService.finish
    }

    static func decision(host: String, log: MembershipLog?, account: String, thisMac: String) -> HostRevoke {
        guard let log, log.accountId() == account else { return .refused(listUnavailable) }
        guard let listed = log.host(hostId: host) else { return .refused(notListed) }
        guard let member = log.member(deviceId: thisMac), member.kind == "native", member.status == .active,
              member.roles.contains("manage") else { return .refused(notManager) }
        return .ready(generation: listed.hostTrustGen)
    }
}

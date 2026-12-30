import AstationRemote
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
        + "It leaves every group, its own credentials, memory and vaults are deleted, and your account key is replaced. "
        + "If it’s online, it locks at once. To use it again, pair it again."
    static let certificate = "the certificate in Agora Console"
    static let serverKeys = "the keys of its MCP servers"

    /// "…, also change the certificate in Agora Console and the keys of its MCP servers."
    static func change(_ keys: [String]) -> String {
        "If someone you don’t trust may have used this host while it was unlocked, also change \(GroupPage.names(keys))."
    }

    /// What `read` gives within `limit`, else nil. One that takes longer is cancelled, since it can hold the account lock
    /// that the removal needs, and its late answer is dropped.
    @MainActor static func connections(within limit: Duration = .seconds(3),
        _ read: @escaping @MainActor () async -> [String]?) async -> [String]? {
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<[String]?, Never>? = continuation
            let give: @MainActor ([String]?) -> Void = { waiting?.resume(returning: $0); waiting = nil }
            let reading = Task { @MainActor in give(await read()) }
            Task { @MainActor in
                try? await Task.sleep(for: limit)
                reading.cancel()
                give(nil)
            }
        }
    }

    /// `connections` are the references whose keys the host holds, `Agora:Astation dev`; nil when they can't be read.
    static func text(connections: [String]?) -> String {
        guard let connections else {
            return "\(text)\n\nAstation couldn’t check which Agora projects and MCP servers it could use. \(change([certificate, serverKeys]))"
        }
        guard !connections.isEmpty else { return text }
        let servers = connections.filter { RemoteMcpServer.name(in: $0) != nil }
        let names = connections.map {
            servers.contains($0) ? RemoteMcpServer.label($0) : $0.split(separator: ":", maxSplits: 1).joined(separator: ": ")
        }
        let keys = (servers.count < connections.count ? [certificate] : []) + (servers.isEmpty ? [] : [serverKeys])
        return "\(text)\n\nIt could use \(GroupPage.names(names)). \(change(keys))"
    }

    /// The host is off the list, and the credentials change that calls for failed.
    static func credentialsNotUpdated(_ name: String) -> String {
        "\(name) is off your account. " + AtemCredentialService.keysNotChanged
    }

    static func decision(host: String, log: MembershipLog?, account: String, thisMac: String) -> HostRevoke {
        guard let log, log.accountId() == account else { return .refused(listUnavailable) }
        guard let listed = log.host(hostId: host) else { return .refused(notListed) }
        guard let member = log.member(deviceId: thisMac), member.kind == "native", member.status == .active,
              member.roles.contains("manage") else { return .refused(notManager) }
        return .ready(generation: listed.hostTrustGen)
    }
}

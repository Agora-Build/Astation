import AtemClient
import Foundation

/// One signed group change: `group_set` carries the group's whole state, `group_remove` its ID.
public enum RemoteMessagingGroupChange: Equatable {
    case set(GroupInfo)
    case remove(groupID: String)

    /// A paired host whose messaging key is on the list at its current trust generation.
    public static func eligible(_ id: String, in log: MembershipLog) -> Bool {
        guard let host = log.host(hostId: id) else { return false }
        return log.hostEncKey(hostId: id)?.current.hostTrustGen == host.hostTrustGen
    }

    /// The change read back from a signed entry's body.
    init(fields: [String: Any]) throws {
        switch fields["action"] as? String {
        case "group_set":
            guard let group = fields["group"] as? [String: Any], let id = group["id"] as? String,
                  let name = group["name"] as? String, let address = group["address"] as? String,
                  let hosts = group["hosts"] as? [String], let messaging = group["messaging"] as? NSNumber,
                  CFGetTypeID(messaging) == CFBooleanGetTypeID(),
                  group["repos_hash"] == nil || group["repos_hash"] is String else { throw RemoteRecoveryError.invalidCheckpoint }
            self = .set(GroupInfo(id: id, name: name, address: address, hosts: hosts, messaging: messaging.boolValue,
                reposHash: group["repos_hash"] as? String))
        case "group_remove":
            guard let id = fields["group_id"] as? String else { throw RemoteRecoveryError.invalidCheckpoint }
            self = .remove(groupID: id)
        default: throw RemoteRecoveryError.invalidCheckpoint
        }
    }

    public func action(in log: MembershipLog, signedAt: UInt64) throws -> String {
        switch self {
        case .set(let group):
            // The signed entry sorts its hosts, and a saved change is matched against it. Hosts message each
            // other only with their keys on the list.
            guard group.hosts == Array(Set(group.hosts)).sorted(),
                  !group.messaging || group.hosts.allSatisfy({ Self.eligible($0, in: log) }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return try groupSetAction(group: group, signedAt: signedAt)
        case .remove(let id):
            guard log.group(groupId: id) != nil else { throw RemoteRecoveryError.requiresReview }
            return try groupRemoveAction(groupId: id, signedAt: signedAt)
        }
    }
}

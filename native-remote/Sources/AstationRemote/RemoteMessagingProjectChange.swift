import AtemClient
import Foundation

/// One signed project change: `project_set` carries the project's whole state, `project_remove` its ID.
public enum RemoteMessagingProjectChange: Equatable {
    case set(ProjectInfo)
    case remove(projectID: String)

    /// A paired host whose messaging key is on the list at its current trust generation.
    public static func eligible(_ id: String, in log: MembershipLog) -> Bool {
        guard let host = log.host(hostId: id) else { return false }
        return log.hostEncKey(hostId: id)?.current.hostTrustGen == host.hostTrustGen
    }

    /// The change read back from a signed entry's body.
    init(fields: [String: Any]) throws {
        switch fields["action"] as? String {
        case "project_set":
            guard let project = fields["project"] as? [String: Any], let id = project["id"] as? String,
                  let name = project["name"] as? String, let address = project["address"] as? String,
                  let hosts = project["hosts"] as? [String], let messaging = project["messaging"] as? NSNumber,
                  CFGetTypeID(messaging) == CFBooleanGetTypeID(),
                  project["repos_hash"] == nil || project["repos_hash"] is String else { throw RemoteRecoveryError.invalidCheckpoint }
            self = .set(ProjectInfo(id: id, name: name, address: address, hosts: hosts, messaging: messaging.boolValue,
                reposHash: project["repos_hash"] as? String))
        case "project_remove":
            guard let id = fields["project_id"] as? String else { throw RemoteRecoveryError.invalidCheckpoint }
            self = .remove(projectID: id)
        default: throw RemoteRecoveryError.invalidCheckpoint
        }
    }

    public func action(in log: MembershipLog, signedAt: UInt64) throws -> String {
        switch self {
        case .set(let project):
            // The signed entry sorts its hosts, and a saved change is matched against it. Hosts message each
            // other only with their keys on the list.
            guard project.hosts == Array(Set(project.hosts)).sorted(),
                  !project.messaging || project.hosts.allSatisfy({ Self.eligible($0, in: log) }) else {
                throw RemoteRecoveryError.requiresReview
            }
            return try projectSetAction(project: project, signedAt: signedAt)
        case .remove(let id):
            guard log.project(projectId: id) != nil else { throw RemoteRecoveryError.requiresReview }
            return try projectRemoveAction(projectId: id, signedAt: signedAt)
        }
    }
}

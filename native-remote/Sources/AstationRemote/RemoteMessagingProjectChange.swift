import AtemClient
import Foundation

public struct RemoteMessagingProjectChange: Equatable {
    public enum Kind: String, Codable { case create, restrict, remove }
    public static let defaultOperations = ["message", "notify", "prompt"]
    public let kind: Kind
    public let name: String
    public let hosts: [String]
    public let operations: [String]

    public init(kind: Kind, name: String, hosts: [String], operations: [String]) throws {
        guard hosts == Array(Set(hosts)).sorted(), operations == Array(Set(operations)).sorted(),
              kind != .remove || (hosts.isEmpty && operations.isEmpty) else { throw RemoteRecoveryError.requiresReview }
        self.kind = kind
        self.name = name
        self.hosts = hosts
        self.operations = operations
    }

    public static func eligible(_ id: String, in log: MembershipLog) -> Bool {
        guard let host = log.host(hostId: id), case .authorized = log.hostSenderState(hostId: id) else { return false }
        return log.hostEncKey(hostId: id)?.current.hostTrustGen == host.hostTrustGen
    }

    public static func restrictionProblem(_ project: ProjectInfo, hosts: Set<String>, operations: Set<String>) -> String? {
        let members = Set(project.members), existing = Set(project.ops)
        guard hosts.isSubset(of: members), operations.isSubset(of: existing) else {
            return "Choose only current project members and permissions."
        }
        guard hosts.count >= 2, !operations.isEmpty else { return "Keep at least two hosts and one permission, or remove the project." }
        if operations.contains("notify") && !operations.isSuperset(of: ["message", "prompt"]) {
            return "Keeping notify also requires message and prompt."
        }
        return hosts == members && operations == existing ? "Remove a host or permission to review a change." : nil
    }

    public func action(in log: MembershipLog, signedAt: UInt64) throws -> String {
        let project = log.projects().first { $0.name == name }
        switch kind {
        case .create:
            guard project == nil, hosts.count >= 2, operations == Self.defaultOperations,
                  hosts.allSatisfy({ Self.eligible($0, in: log) }) else { throw RemoteRecoveryError.requiresReview }
        case .restrict:
            guard let project, Self.restrictionProblem(project, hosts: Set(hosts), operations: Set(operations)) == nil
            else { throw RemoteRecoveryError.requiresReview }
        case .remove:
            guard project != nil else { throw RemoteRecoveryError.requiresReview }
            return try projectRemoveAction(name: name, signedAt: signedAt)
        }
        return try projectSetAction(name: name, hosts: hosts, ops: operations, signedAt: signedAt)
    }
}

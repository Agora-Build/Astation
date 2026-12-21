import AtemClient
import AstationRemote
import Foundation

typealias AstationProcessRoster = RemoteMemberProcessRoster

extension AstationProcessRoster {
    /// Every `MemberInfo` field, in declaration order. Bindings that add one make `memberDigest` nil.
    private static let digestedMemberFields = ["deviceId", "kind", "roles", "status", "pendingEntryHash",
        "authKey", "encKey", "scopeJson", "expiresAt", "memberJson"]

    /// Everything the signed list says about an active member, or nil when it isn't active or its fields
    /// aren't all known. Absent optionals are empty, which no present value is; roles carry their count.
    static func memberDigest(_ member: MemberInfo) -> String? {
        guard member.status == .active,
              Mirror(reflecting: member).children.map(\.label) == digestedMemberFields.map(Optional.some) else { return nil }
        func key(_ value: PublicKeyData?) -> [String] {
            value.map { ["\($0.alg)", $0.raw.base64EncodedString()] } ?? ["", ""]
        }
        let fields = ["astation-process-roster-member-v1", member.deviceId, member.kind, String(member.roles.count)]
            + member.roles + ["active", member.pendingEntryHash ?? ""] + key(member.authKey) + key(member.encKey)
            + [member.scopeJson ?? "", member.expiresAt.map { String($0) } ?? "", member.memberJson]
        return hashFields(fields: fields.map { Data($0.utf8) })
    }
}

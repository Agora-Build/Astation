import Foundation

/// One row of Devices and Security › Devices: a device on the signed device list, a device Station registers for
/// the account, or both.
struct AccountDeviceRow: Equatable, Identifiable {
    enum Role: Equatable {
        case manager, control, view

        init(roles: [String]) {
            self = roles.contains("manage") ? .manager : roles.contains("control") ? .control : .view
        }

        var label: String {
            switch self {
            case .manager: return "Manager"
            case .control: return "Can control agents"
            case .view: return "View only"
            }
        }
    }

    enum Action: Equatable {
        case rename, leaveGroup, makeManager, changeAccess, merge, remove

        var title: String {
            switch self {
            case .rename: return "Rename This Mac…"
            case .leaveGroup: return "Leave Shared Group…"
            case .makeManager: return "Make Manager…"
            case .changeAccess: return "Change Access…"
            case .merge: return "Merge…"
            case .remove: return "Remove Device…"
            }
        }
    }

    /// A native member of the device list.
    struct Member: Equatable {
        let id: String
        let roles: [String]
    }

    /// What a device's row waits on.
    struct Pending: Equatable {
        /// A signed removal Station hasn't answered.
        var removal: String?
        /// A signed access change Station hasn't answered.
        var access: String?
        /// A manager offer its device hasn't accepted.
        var offer: String?
    }

    let id: String
    let name: String
    let thisMac: Bool
    /// nil for a device that isn't on the device list, or while this Mac can't read the list.
    let role: Role?
    /// "This Mac", "Online" or "Last seen …"; empty for a device Station doesn't register.
    let presence: String
    let note: String?
    let actions: [Action]

    /// Whether this Mac has account keys to send again: it manages the list, and so does another device.
    static func sendsKeys(thisMac: String, members: [Member]) -> Bool {
        let managers = members.filter { Role(roles: $0.roles) == .manager }.map(\.id)
        return managers.contains(thisMac) && managers.count > 1
    }

    /// This Mac first, then by name.
    static func rows(thisMac: String, macName: String?, registered: [RelayAccountDevice], members: [Member],
                     pending: Pending = Pending(), lastSeen: (Int64) -> String) -> [AccountDeviceRow] {
        let mine = registered.first { $0.astationId == thisMac }
        let manages = members.first { $0.id == thisMac }.map { Role(roles: $0.roles) == .manager } ?? false
        var ids = members.map(\.id)
        for id in registered.map(\.astationId) + [pending.removal].compactMap({ $0 }) where !ids.contains(id) {
            ids.append(id)
        }
        return ids.map { id -> AccountDeviceRow in
            let station = registered.first { $0.astationId == id }
            let role = members.first { $0.id == id }.map { Role(roles: $0.roles) }
            let own = id == thisMac
            var actions: [Action] = []
            if own {
                actions = [.rename] + (mine.map { $0.dataAccount != thisMac } == true ? [.leaveGroup] : [])
            } else if pending.removal != id, pending.access != id {
                if let role, role != .manager, manages { actions.append(.makeManager) }
                // Any listed device, a manager included: taking manage away is an access change too. Not while it
                // has an offer to accept, which is signed for the access it has now.
                if role != nil, manages, pending.offer != id { actions.append(.changeAccess) }
                if let station, let mine, mine.dataAccount != station.dataAccount { actions.append(.merge) }
                // A listed device needs a manager's signature. One only Station knows is removed while offline, as before.
                if role != nil ? manages : station?.online == false { actions.append(.remove) }
            }
            return AccountDeviceRow(id: id,
                name: (own ? macName : nil) ?? station.map(\.label).flatMap { $0.isEmpty ? nil : $0 } ?? id, thisMac: own,
                role: role,
                presence: own ? "This Mac" : station.map { $0.online ? "Online" : "Last seen \(lastSeen($0.lastSeenAt))" } ?? "",
                note: pending.removal == id ? "Removing this device didn't finish."
                    : pending.access == id ? "Changing this device's access didn't finish."
                    : pending.offer == id ? "Waiting to be accepted on the device." : nil,
                actions: actions)
        }.sorted {
            if $0.thisMac != $1.thisMac { return $0.thisMac }
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// Devices and Security's tabs, in order.
enum SecurityTab: Int, CaseIterable {
    case devices, encryption, recovery, thisMac

    var label: String {
        switch self {
        case .devices: return "Devices"
        case .encryption: return "Encryption"
        case .recovery: return "Recovery"
        case .thisMac: return "This Mac"
        }
    }
}

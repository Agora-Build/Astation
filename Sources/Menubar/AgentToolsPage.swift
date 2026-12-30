import AstationRemote
import AtemClient
import Foundation

/// How the Agent Tools page reads and saves its list. The core says whether the owner confirms a save, and one they
/// don't confirm throws `CancellationError`. One based on an older `revision` throws `StaleRevision`.
struct AgentToolsStore {
    var read: () async throws -> RemoteAgentTools
    var save: (_ entries: [RemoteAgentTool], _ revision: String?) async throws -> Void
}

/// What Settings › Agent Tools says.
enum AgentToolsPage {
    static let title = "Agent Tools"
    static let lead = "What your agents know from the start. Changes count for agents you start afterwards."
    static let onHosts = "On your hosts"
    static let together = "Working together"
    static let permission = "Knowing a tool isn’t permission to use it."
    static let memory = "Atem writes this text for each agent, because Claude and Codex keep memory in different ways. "
        + "Never put a key or password in either."
    static let everywhere = "On all your hosts."
    static let nowhere = "On none of your hosts yet."
    static let looking = "Atem is looking for it on your hosts."

    /// What the page says of the ones that come with Atem, whose own words are for agents.
    private static let builtIn: [String: (what: String, command: String?)] = [
        "files": ("Agents show you a page, picture or folder as a link.", "atem serv files"),
        "memory": ("Agents keep facts for later, find them again, and share longer notes with each other.", "atem memory, atem vault"),
        "dialf": ("See and use a phone: its screen, taps, calls and texts.", nil),
        "audictl": ("List and switch audio devices, volume and sample rate.", nil),
        "review": ("For work to review, agents make a web page, ask each other, and update it when all agree.", nil),
    ]

    static func what(_ entry: RemoteAgentTool) -> String { builtIn[entry.id]?.what ?? entry.text ?? "" }

    /// The command beside its name. Atem's own parts have no program of their own.
    static func command(_ entry: RemoteAgentTool) -> String? { entry.command ?? builtIn[entry.id]?.command }

    /// Which hosts have a tool, as the ones connected now report it. nil when none says. `version` is the saved
    /// list's: a host that uses an older one hasn't looked for an own tool yet.
    static func hostLine(_ entry: RemoteAgentTool, version: UInt64, hosts: [GroupHost], reports: [String: HostTools]) -> String? {
        guard entry.kind == .tool, !hosts.isEmpty else { return nil }
        guard entry.command != nil else { return everywhere }
        var has: [String] = [], lacks: [String] = [], asked = false
        for host in hosts {
            guard let report = reports[host.id] else { continue }
            asked = true
            if report.missing.contains(entry.id) { lacks.append(host.name) } else if entry.builtIn || report.version >= version {
                has.append(host.name)
            }
        }
        if has.count == hosts.count { return everywhere }
        if lacks.count == hosts.count { return nowhere }
        guard !has.isEmpty || !lacks.isEmpty else { return asked ? looking : nil }
        let without = lacks.isEmpty ? nil
            : "\(GroupPage.names(lacks)) \(lacks.count == 1 ? "doesn’t" : "don’t") have it, so agents there aren’t told."
        return [has.isEmpty ? nil : "On \(GroupPage.names(has)).", without].compactMap { $0 }.joined(separator: " ")
    }

    /// What the sheet with an entry's words says above them.
    static func told(_ entry: RemoteAgentTool, hosts: String?) -> String {
        entry.kind == .rule ? "Every agent reads this at its start."
            : [hosts, "This is what Atem tells an agent when it starts."].compactMap { $0 }.joined(separator: " ")
    }

    /// Atem's own words of a built-in one.
    static func original(_ entry: RemoteAgentTool) -> String? { credToolsBuiltIn().first { $0.id == entry.id }?.text }

    static func removeTitle(_ entry: RemoteAgentTool) -> String { "Remove \(entry.name)?" }
    static let removeText = "Agents you start afterwards aren’t told about it."

    /// Why a list can't be saved, and the field of a sheet that it is about. Any other is said at the sheet's end.
    struct Refusal: Equatable {
        enum Field: Equatable { case name, command, text }

        var field: Field?
        let text: String
    }

    static func refusal(_ refusal: RemoteToolsRefusal) -> Refusal {
        switch refusal.code {
        case .name: return Refusal(field: .name, text: MacDeviceName.refusal)
        case .command: return Refusal(field: .command, text: "Only the program’s name, without a path or arguments.")
        case .text: return Refusal(field: .text, text: refusal.kind == .rule ? "Up to 1,000 characters." : "Up to 300 characters.")
        case .count: return Refusal(text: "There can be 32 tools and 32 rules.")
        case .total: return Refusal(text: "The texts of all that is ticked are too long together. Shorten one, or untick one.")
        case .scopes: return Refusal(text: ConnectionAccess.tooMany)
        case .id, .unknownId, .idTwice, .member, .size: return Refusal(text: "This can’t be saved.")
        }
    }

    /// Why the list can't be read. The Credentials page is the one that offers Start Over….
    static func unread(_ error: Error) -> String { ScopedList.startsOver(error) ? ScopedList.gone : error.localizedDescription }
}

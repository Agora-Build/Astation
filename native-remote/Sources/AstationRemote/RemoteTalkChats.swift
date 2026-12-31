import Foundation

/// Another chat a discussion can go on with.
public struct RemoteTalkOther: Equatable, Sendable, Identifiable {
    public let id: String
    /// Atem.
    public let chat: String
    /// Claude on Genie.
    public let about: String

    public init(id: String, chat: String, about: String) { (self.id, self.chat, self.about) = (id, chat, about) }
}

/// The user's other running agents.
@MainActor public protocol RemoteTalkChats: AnyObject {
    /// Without the one it is about.
    var others: [RemoteTalkOther] { get }
    /// Shows the chat on the screen too, and has read it. Nil: the voice AI may not read its repo yet, and nothing was
    /// opened. `allowed` is the owner's yes to that, which counts from then on. The same chat is the same object again.
    func open(_ other: RemoteTalkOther, allowed: Bool) async throws -> (chat: RemoteTalkChat, canvas: RemoteTalkCanvas?)?
}

extension [RemoteTalkOther] {
    /// How the voice AI reads them and names them: one line each, no two the same.
    var lines: [String] {
        var seen: [String: Int] = [:]
        return map { other in
            let line = "\(other.chat), \(other.about)".split(whereSeparator: \.isNewline).joined(separator: " ")
            seen[line, default: 0] += 1
            return seen[line] == 1 ? line : "\(line) (\(seen[line] ?? 0))"
        }
    }

    /// Those the voice AI may mean: the one with this line, else all chats of that name.
    func named(_ name: String) -> [RemoteTalkOther] {
        let isIt = { (text: String) in
            text.compare(name.trimmingCharacters(in: .whitespacesAndNewlines), options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
        }
        if let line = lines.firstIndex(where: isIt) { return [self[line]] }
        return filter { isIt($0.chat) }
    }
}

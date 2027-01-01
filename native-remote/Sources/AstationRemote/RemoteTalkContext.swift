import Foundation

/// What the user said in an earlier discussion, and what the voice AI said until they spoke again.
public struct RemoteTalkRound: Codable, Equatable, Sendable {
    public var user: String
    public var voice: String

    public init(user: String, voice: String) { (self.user, self.voice) = (user, voice) }

    /// The newest of them that fit beside the chat.
    static func fitting(_ rounds: [RemoteTalkRound]) -> [RemoteTalkRound] {
        var room = RemoteTalkContext.limit / 4
        return rounds.reversed().prefix { room -= $0.line.utf8.count; return room >= 0 }.reversed()
    }

    fileprivate var line: String {
        let flat = { (text: String) in
            let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            return line.count > 600 ? line.prefix(600) + "…" : line
        }
        return "\n- The user: \(flat(user))\n  You: \(flat(voice))"
    }
}

/// What the voice AI knows of an agent: the newest part of its chat. No terminal output, no approvals and nothing of
/// the credentials, vaults and memory.
public struct RemoteTalkContext: Equatable, Sendable {
    public struct Message: Equatable, Sendable {
        public struct Tool: Equatable, Sendable {
            public var name: String
            /// Its first line is used.
            public var about: String

            public init(_ name: String, _ about: String) { (self.name, self.about) = (name, about) }
        }

        public var fromAgent: Bool
        public var at: Date?
        public var text: String
        public var tools: [Tool]
        /// Their names.
        public var files: [String]

        public init(fromAgent: Bool, at: Date?, text: String, tools: [Tool] = [], files: [String] = []) {
            (self.fromAgent, self.at, self.text, self.tools, self.files) = (fromAgent, at, text, tools, files)
        }
    }

    /// The Station's limit, in bytes.
    public static let limit = 48 * 1024

    public var agent: String
    public var chat: String
    public var group: String?
    public var repo: String?
    public var host: String?
    public var status: String
    /// Oldest first.
    public var messages: [Message]
    /// The lines of the chats the user can switch to.
    public var others: [String] = []
    /// Of earlier discussions, oldest first.
    public var earlier: [RemoteTalkRound] = []

    public init(agent: String, chat: String, group: String?, repo: String?, host: String?, status: String, messages: [Message]) {
        (self.agent, self.chat, self.group, self.repo) = (agent, chat, group, repo)
        (self.host, self.status, self.messages) = (host, status, messages)
    }

    public var latest: Date? { messages.last?.at }

    /// The newest messages that fit, in reading order.
    public func about(limit: Int = limit, timeZone: TimeZone = .current) -> String {
        var facts = [("Agent", agent), ("Chat", chat), ("Group", group), ("Repo", repo), ("Host", host), ("Status", status)]
            .compactMap { name, value in value.map { "\(name): \(Self.line($0, 200))" } }.joined(separator: "\n")
        if !others.isEmpty { facts += "\n\nOther chats the user can switch to:" + others.prefix(40).map { "\n- " + Self.line($0, 200) }.joined() }
        if !earlier.isEmpty { facts += "\n\nWhat was said in earlier discussions, which the user loaded:" + earlier.map(\.line).joined() }
        let time = DateFormatter()
        (time.locale, time.timeZone, time.dateFormat) = (Locale(identifier: "en_US_POSIX"), timeZone, "yyyy-MM-dd HH:mm")
        let leftOut = "\n\n(Earlier messages are left out.)"
        var room = limit - facts.utf8.count - leftOut.utf8.count, kept: [String] = [], all = true
        for message in messages.reversed() {
            let text = "\n\n" + written(message, time)
            if text.utf8.count > room {
                // The newest one always comes along, if only its start.
                if kept.isEmpty { kept.append(Self.cut(text, room - 3) + "…") }
                all = false
                break
            }
            room -= text.utf8.count
            kept.append(text)
        }
        return Self.cut(facts + (all ? "" : leftOut) + kept.reversed().joined(), limit)
    }

    private func written(_ message: Message, _ time: DateFormatter) -> String {
        let who = (message.fromAgent ? agent : "The user") + (message.at.map { ", " + time.string(from: $0) } ?? "")
        return (["[\(who)]", message.text] + message.tools.map { "Tool \(Self.line($0.name, 60)): \(Self.line($0.about, 200))" }
            + message.files.map { "File: " + Self.line($0, 200) }).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func line(_ text: String, _ most: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > most ? line.prefix(most) + "…" : line
    }

    /// At most `most` bytes, whole characters.
    private static func cut(_ text: String, _ most: Int) -> String {
        guard text.utf8.count > most else { return text }
        var used = 0
        return String(text.prefix { used += $0.utf8.count; return used <= most })
    }
}

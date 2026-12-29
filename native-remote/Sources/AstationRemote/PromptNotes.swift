import Foundation

/// What Claude Code puts in an agent's prompts in tags of its own. A finished background command, an agent or
/// a monitor says so in one line for the reader; the rest is for the agent alone. The phones' twin is
/// `ChatMessage.withoutNotes`.
public struct PromptNote: Equatable, Sendable {
    public enum Outcome: Sendable { case done, failed, news }
    public let summary: String
    public let outcome: Outcome

    private static let tagged = try! NSRegularExpression(pattern:
        #"^<(system-reminder|task-notification|agent-message|local-command-[a-z]+|command-[a-z]+)\b[^>]*>"# +
        // Atem may have cut a long one short.
        #"([\s\S]*?)(?:</\1>|\z)"# +
        #"|^\[Image: (?:original|source)[^\n]*\]$|^</?pasted_content[^>\n]*>$"#, options: .anchorsMatchLines)
    private static let summary = try! NSRegularExpression(pattern: #"<summary>([\s\S]*?)</summary>"#)
    private static let status = try! NSRegularExpression(pattern: #"<status>([a-z_]+)</status>"#)

    /// The words somebody wrote, and a line for each note that has one.
    public static func split(_ text: String) -> (words: String, notes: [PromptNote]) {
        let all = NSRange(text.startIndex..., in: text)
        let matches = tagged.matches(in: text, range: all)
        guard !matches.isEmpty else { return (text, []) }
        let notes = matches.compactMap { match -> PromptNote? in
            guard let tag = Range(match.range(at: 1), in: text), text[tag] == "task-notification" else { return nil }
            func field(_ pattern: NSRegularExpression) -> String? {
                pattern.firstMatch(in: text, range: match.range(at: 2)).flatMap { Range($0.range(at: 1), in: text) }
                    .map { text[$0].split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            }
            guard let summary = field(summary), !summary.isEmpty else { return nil }
            let status = field(status)
            return PromptNote(summary: summary, outcome: status == "completed" ? .done : status == "failed" ? .failed : .news)
        }
        let words = tagged.stringByReplacingMatches(in: text, range: all, withTemplate: "")
        return (words.trimmingCharacters(in: .whitespacesAndNewlines), notes)
    }
}

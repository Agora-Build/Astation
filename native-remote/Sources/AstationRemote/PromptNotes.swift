import Foundation

/// What Claude Code puts in an agent's prompts in tags of its own. A finished background command, an agent or
/// a monitor says so in one line for the reader; the rest is for the agent alone. The phones' twin is
/// `ChatMessage.withoutNotes`.
public struct PromptNote: Equatable, Sendable {
    public enum Outcome: Sendable { case done, failed, news }
    public let summary: String
    public let outcome: Outcome

    private static let tagged = try! NSRegularExpression(pattern:
        #"^<(system-reminder|task-notification|agent-message|local-command-(?:caveat|stdout|stderr)|command-(?:name|message|args|contents))\b[^>\n]*>"# +
        // Atem may have cut a long one short.
        #"([\s\S]*?)(?:</\1>|\z)"# +
        #"|^\[Image: (?:original|source)[^\n]*\]$|^</?pasted_content[^>\n]*>$"#, options: .anchorsMatchLines)

    /// The words somebody wrote, and a line for each note that has one.
    public static func split(_ text: String) -> (words: String, notes: [PromptNote]) {
        let all = NSRange(text.startIndex..., in: text)
        let matches = tagged.matches(in: text, range: all)
        guard !matches.isEmpty else { return (text, []) }
        let notes = matches.compactMap { match -> PromptNote? in
            guard let tag = Range(match.range(at: 1), in: text), text[tag] == "task-notification",
                  let inside = Range(match.range(at: 2), in: text) else { return nil }
            func field(_ name: String) -> String? {
                guard let start = text.range(of: "<\(name)>", range: inside)?.upperBound,
                      let end = text.range(of: "</\(name)>", range: start..<inside.upperBound)?.lowerBound else { return nil }
                return text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            guard let summary = field("summary"), !summary.isEmpty else { return nil }
            let status = field("status")
            return PromptNote(summary: summary, outcome: status == "completed" ? .done : status == "failed" ? .failed : .news)
        }
        let words = tagged.stringByReplacingMatches(in: text, range: all, withTemplate: "")
        return (words.trimmingCharacters(in: .whitespacesAndNewlines), notes)
    }
}

/// What somebody ran in Claude Code's terminal with `!`, or what it printed. The phones' twin is
/// `ChatMessage.withoutNotes`.
public struct TerminalText: Equatable, Sendable {
    public enum Kind: String, Sendable { case command = "Command", output = "Output", errors = "Errors" }
    public let kind: Kind
    public let text: String

    private static let tagged = try! NSRegularExpression(pattern: #"\s*<bash-(input|stdout|stderr)>([\s\S]*?)(?:</bash-\1>|\z)"#)

    /// What a message begins with of these, and the rest of it.
    public static func split(_ text: String) -> (found: [TerminalText], rest: String) {
        var found: [TerminalText] = [], rest = NSRange(text.startIndex..., in: text)
        while let match = tagged.firstMatch(in: text, options: .anchored, range: rest),
              let tag = Range(match.range(at: 1), in: text), let inside = Range(match.range(at: 2), in: text) {
            rest = NSRange(location: NSMaxRange(match.range), length: NSMaxRange(rest) - NSMaxRange(match.range))
            let kind: Kind = text[tag] == "input" ? .command : text[tag] == "stdout" ? .output : .errors
            var words = text[inside].trimmingCharacters(in: .whitespacesAndNewlines)
            // Claude Code escapes what a command printed, not the command.
            if kind != .command {
                for (escaped, plain) in [("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] { words = words.replacingOccurrences(of: escaped, with: plain) }
            }
            if !words.isEmpty { found.append(TerminalText(kind: kind, text: words)) }
        }
        return (found, Range(rest, in: text).map { String(text[$0]) } ?? "")
    }
}

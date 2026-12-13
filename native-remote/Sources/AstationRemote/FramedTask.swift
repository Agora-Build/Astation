import Foundation

/// A task as Atem frames it for the agent (host-work prompt framing v1): a tagged header naming
/// the task, then the sender's text between the tag's begin and end prompt lines, with a `|`
/// added before lines that look like a tag. Display only: it decides nothing about who sent it.
public struct FramedTask: Equatable, Sendable {
    public let taskID: String
    public let prompt: String

    private static let header = try! NSRegularExpression(pattern:
        #"^\[atem ([0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4})\] Atem task "# +
        #"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}) / workflow "#)

    public static func parse(_ text: String) -> FramedTask? {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first,
              let match = header.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)),
              let tagRange = Range(match.range(at: 1), in: first),
              let idRange = Range(match.range(at: 2), in: first) else { return nil }
        let tag = "[atem " + first[tagRange] + "]"
        guard let begin = try? NSRegularExpression(pattern:
                "^" + NSRegularExpression.escapedPattern(for: tag) + #" begin prompt \(\d+ bytes?\)$"#),
              let start = lines.firstIndex(where: {
                  begin.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
              }),
              let end = lines[(start + 1)...].firstIndex(of: tag + " end prompt") else { return nil }
        let prompt = lines[(start + 1)..<end].map(unescape).joined(separator: "\n")
        return FramedTask(taskID: String(first[idRange]), prompt: prompt)
    }

    // Atem's fold also catches look-alike letters; a line it escaped that this misses keeps its
    // `|`, which only shows.
    private static func unescape(_ line: String) -> String {
        guard line.hasPrefix("|") else { return line }
        let rest = String(line.dropFirst())
        let probe = rest.drop { $0 == "|" }.drop { $0.isWhitespace }.lowercased()
        return probe.hasPrefix("[atem") || probe.hasPrefix("[atern") ? rest : line
    }
}

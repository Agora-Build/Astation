import AstationRemote
import Foundation

enum AgentChatTimestamp: Codable, Equatable {
    case milliseconds(Double)
    case iso8601(String)

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Double.self) { self = .milliseconds(number) }
        else { self = .iso8601(try value.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .milliseconds(let number): try value.encode(number)
        case .iso8601(let text): try value.encode(text)
        }
    }

    var date: Date? {
        switch self {
        case .milliseconds(let number):
            guard number.isFinite, number >= 0, number <= 8_640_000_000_000_000 else { return nil }
            return Date(timeIntervalSince1970: number / 1000)
        case .iso8601(let text):
            guard text.utf8.count <= 64 else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
    }
}

struct AgentChatPart: Codable, Equatable {
    var id: String
    var kind: String
    var markdown: String?
    var name: String?
    var summary: String?
    var approval_id: String?
    var tool: String?
    var always_rules: [AtemApprovalRule]?
    var state: String?
    var rule_id: String?
    var note: String?
    var reason: String?
    var questions: [AtemQuestion]?
    var plan: String?
    /// Once the state is `answered`, one for each question. Also beside `answered_terminal`.
    var answers: [AtemAnswer]?
    /// What a `!` command printed.
    var text: String?
    /// Only where the agent says it.
    var exit_code: Int?

    var contentBytes: Int {
        if id == "atem:truncated", kind == "text", markdown == "\u{2026} (truncated)" { return 0 }
        let textBytes = [markdown, name, summary, tool, note, plan, text].reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        let ruleBytes = (always_rules ?? []).reduce(0) { total, rule in
            total + rule.rule_id.utf8.count + rule.label.utf8.count + rule.scope.utf8.count
        }
        return textBytes + ruleBytes + askBytes
    }

    private var askBytes: Int {
        (questions ?? []).reduce(0) { $0 + $1.contentBytes } + (answers ?? []).reduce(0) { $0 + ($1.text?.utf8.count ?? 0) }
    }

    var isValid: Bool {
        guard !id.isEmpty, id.utf8.count <= 128 else { return false }
        switch kind {
        case "text": return markdown != nil && name == nil && summary == nil
        case "tool": return markdown == nil && name != nil && summary != nil
        case "approval":
            return markdown == nil && name == nil && approval_id.map(AtemSessionWire.uuid) == true
                && tool.map { AtemApprovalRequest.text($0, minimum: 1, maximum: 128) } == true
                && summary.map { AtemApprovalRequest.text($0, minimum: 0, maximum: 512) } == true
                && always_rules.map { $0.count <= 8 && $0.allSatisfy(\.valid)
                    && Set($0.map(\.rule_id)).count == $0.count } == true
                && ["pending", "allowed", "always_allowed", "denied", "answered_terminal", "expired", "closed", "auto_allowed", "answered"].contains(state ?? "")
                && AtemApprovalRequest.validAsk(questions, plan, rules: always_rules)
                && (answers == nil ? state != "answered"
                    : ["answered", "answered_terminal"].contains(state) && AtemAnswer.tell(answers ?? [], questions ?? []) && questions != nil)
                && rule_id.map(AtemSessionWire.opaque) != false
                && (state != "auto_allowed" || (rule_id != nil && always_rules?.isEmpty == true))
                && note.map { AtemApprovalRequest.text($0, minimum: 0, maximum: AtemApprovalAnswer.mostMessageBytes, newlines: true, tabs: true) } != false
                && reason.map { AtemApprovalRequest.closeReasons.contains($0) } != false
                && (state != "pending" || reason == nil)
        case "output":
            return id == "output" && markdown == nil && name == nil && summary == nil
                && text.map { AtemApprovalRequest.text($0, minimum: 0, maximum: 16_384, newlines: true, tabs: true) } == true
        default: return false
        }
    }

    var historyBytes: Int {
        let strings = [markdown, name, summary, tool, note, approval_id, rule_id, plan, text]
        let words = strings.reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        let rules = (always_rules ?? []).reduce(0) { $0 + $1.rule_id.utf8.count + $1.label.utf8.count + $1.scope.utf8.count }
        return id.utf8.count + (kind == "approval" ? 1024 : 64) + words + rules + askBytes
    }
}

struct AgentChatStatus: Codable, Equatable {
    /// Messages wait on the host, and why (session-v1 §J).
    struct Waiting: Codable, Equatable {
        let n: UInt64
        let reason: String
        /// The text typed in the terminal can be set aside for them.
        var anyway: Bool?
    }
    var state: String
    var since: AgentChatTimestamp
    var detail: String?
    /// A menu of the agent takes the keys.
    var menu: Bool?
    var waiting: Waiting?

    var isValid: Bool {
        ["ready", "working", "waiting", "unknown"].contains(state)
            && since.date != nil && (detail?.utf8.count ?? 0) <= 4096 && (waiting?.reason.utf8.count ?? 0) <= 128
    }
}

/// A message the host keeps until the agent can take it.
struct AgentChatKept: Codable, Equatable {
    let requestId: String
    /// Nil until the host has told it.
    var text: String?
    var files: [AgentChatFile] = []
}

/// A file that came with a user's message. Its content is on the host; `removed` once it is gone there too.
struct AgentChatFile: Codable, Equatable {
    let file_id: String
    let name: String
    let size: UInt64
    let media_type: String
    var removed: Bool?
    /// Of its whole content. Without it the host can't give the file back.
    var digest: String?

    var isPicture: Bool { media_type.hasPrefix("image/") }
    var isValid: Bool {
        AtemSessionWire.uuid(file_id) && (1...255).contains(name.utf8.count) && size <= AtemSessionWire.maximumCounter
            && (1...127).contains(media_type.utf8.count) && digest.map(AtemSessionWire.digest) != false
    }
}

struct AgentChatWire: Codable, Equatable {
    /// `opened` lists the requests that wait; `status` says how many and why.
    enum Waiting: Codable, Equatable {
        case requests([String])
        case status(AgentChatStatus.Waiting)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let requests = try? value.decode([String].self) { self = .requests(requests) }
            else { self = .status(try value.decode(AgentChatStatus.Waiting.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .requests(let requests): try value.encode(requests)
            case .status(let status): try value.encode(status)
            }
        }
    }
    var v = 1
    var op: String
    var conversationId: String
    var agentId: String
    var generation: String?
    var sequence: UInt64?
    var requestId: String?
    var messageId: String?
    /// The user's message is a command of the agent's own, such as /compact, or a shell command that begins with `!`.
    var command: Bool?
    var text: String?
    var state: String?
    var since: AgentChatTimestamp?
    var detail: String?
    var menu: Bool?
    var waiting: Waiting?
    var status: AgentChatStatus?
    var role: String?
    var origin: String?
    var turnId: String?
    var createdAt: AgentChatTimestamp?
    var parts: [AgentChatPart]?
    var part: AgentChatPart?
    var files: [AgentChatFile]?
    var history: Bool?
    var before: String?
    var outcome: String?
    /// Where Send Anyway left the text typed in the terminal: `back` in it, or `set_aside`.
    var draft: String?
    var code: String?
    var binding: AtemSessionBinding?
    var approvalRules: [AtemApprovalRule]?
    var page_id: String?
    var next: String?
    var turn_id: String?
    var request_id: String?
    var page: AtemChatPage?
    var oldest_retained: String?
    var truncated: Bool?
    var holes: [AtemChatHole]?
    var holes_more: Bool?
    var after_message_id: String?
    var reason: String?
    var unavailable: [String]?
    var recovered = false
    var wireBytes = 0

    enum CodingKeys: String, CodingKey {
        case v, op, conversationId, agentId, generation, sequence, requestId, messageId, command, text, state, since, detail, menu, waiting
        case status, role, origin, turnId, createdAt, parts, part, files, history, before, outcome, draft, code, binding, approvalRules
        case page_id, next, turn_id, request_id, page, oldest_retained, truncated, holes, holes_more, after_message_id, reason, unavailable
    }
}

/// The complete chat-v1 frame, also used to measure the reducer's wire budget.
struct AgentChatPacket: Encodable {
    let type = "agentChat"
    let data: AgentChatWire

    static func read(_ bytes: Data) throws -> AgentChatWire {
        let root = try AtemSessionJSON.validatePacket(bytes)
        guard root["type"]?.string == "agentChat" else { throw AtemSessionJSON.Invalid.json }
        struct Packet: Decodable { let data: AgentChatWire }
        var event = try JSONDecoder().decode(Packet.self, from: bytes).data
        event.wireBytes = bytes.count
        event.recovered = root["data"]?["after_message_id"] != nil
        return event
    }
}

struct AtemChatHole: Codable, Equatable {
    let after_message_id: String?
    let before_message_id: String?
    let count: UInt64?
    var valid: Bool {
        after_message_id.map(AtemSessionWire.opaque) != false && before_message_id.map(AtemSessionWire.opaque) != false
            && count.map { $0 <= AtemSessionWire.maximumCounter } != false
    }
}

struct AtemChatPage: Codable, Equatable {
    let selector: String
    let count: Int
    let content_bytes: Int
    let wire_bytes: Int
    let end: Bool
    let next: String?
    let coverage: String
    let oldest_retained: String?
    let truncated: Bool
    let holes: [AtemChatHole]
    var holes_more: Bool?

    var valid: Bool {
        ["newest", "before", "turn_id", "request_id"].contains(selector) && (0...50).contains(count)
            && (0...262_144).contains(content_bytes) && (0...1_048_576).contains(wire_bytes)
            && end == (next == nil) && next.map(Self.validToken) != false
            && ["complete", "partial", "unavailable"].contains(coverage)
            && oldest_retained.map(AtemSessionWire.opaque) != false && holes.count <= 16 && holes.allSatisfy(\.valid)
    }
    static func validToken(_ value: String) -> Bool {
        (1...512).contains(value.utf8.count)
            && value.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }
}

extension AgentChatWire {
    /// A task Atem framed for the agent shows the sender's words, not the framing.
    var framed: FramedTask? {
        guard role == "user", let parts, !parts.isEmpty, parts.allSatisfy({ $0.kind == "text" }) else { return nil }
        return FramedTask.parse(parts.compactMap(\.markdown).joined())
    }

    /// The parts are ones a message like this may have.
    var hasValidParts: Bool {
        guard let parts, parts.count <= 2048, parts.allSatisfy(\.isValid), Set(parts.map(\.id)).count == parts.count else { return false }
        return (role == "user" && command == true) || !parts.contains { $0.kind == "output" }
    }

    /// The first byte says so, as on the host.
    static func isShell(_ text: String) -> Bool { text.utf8.first == UInt8(ascii: "!") }

    /// A shell command somebody ran in the agent, without its `!`, and what it printed once that is known. Nil for every
    /// other message.
    var ran: (command: String, output: AgentChatPart?)? {
        guard role == "user", command == true else { return nil }
        let text = (parts ?? []).filter { $0.kind == "text" }.compactMap(\.markdown).joined(separator: "\n\n")
        guard Self.isShell(text) else { return nil }
        return (String(text.unicodeScalars.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines), parts?.first { $0.kind == "output" })
    }

    /// The parts somebody sent, and a line for each note Claude Code put among them. A shell command isn't one of them.
    var shown: (parts: [AgentChatPart], notes: [PromptNote]) {
        guard role == "user" else { return (parts ?? [], []) }
        guard ran == nil else { return ([], []) }
        var notes: [PromptNote] = []
        let shown = (parts ?? []).compactMap { part -> AgentChatPart? in
            guard part.kind == "text", let markdown = part.markdown else { return part }
            let split = PromptNote.split(markdown)
            notes += split.notes
            var part = part
            part.markdown = split.words
            return split.words.isEmpty ? nil : part
        }
        return (shown, notes)
    }

    /// What its text parts say, without the framing and the notes, and without what an agent draws.
    var written: String {
        if role == "assistant", !canvasBlocks.isEmpty {
            let words = (parts ?? []).flatMap(\.canvasPieces).compactMap { if case .words(let words) = $0 { words } else { nil } }
            return words.isEmpty ? CanvasBlocks.only : words.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return framed?.prompt ?? shown.parts.compactMap { $0.kind == "text" ? $0.markdown : nil }.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What an agent draws with this message, in its order.
    var canvasBlocks: [CanvasBlocks.Block] {
        guard role == "assistant" else { return [] }
        return (parts ?? []).flatMap(\.canvasPieces).compactMap { if case .block(let block) = $0 { block } else { nil } }
    }
}

/// An MCP server's tool in words: `mcp__atem_agora_docs_mcp__search_docs` is “Agora Docs MCP”, and “Search docs” below
/// what it was asked. Any other tool stays as it is.
struct ToolWords: Equatable {
    private(set) var name: String
    private(set) var detail: String

    init(_ tool: String, _ summary: String) {
        (name, detail) = (tool, summary)
        let parts = tool.components(separatedBy: "__")
        guard parts.count > 2, parts[0] == "mcp" else { return }
        // Atem's own mark on the servers it gives an agent.
        let server = Self.split(parts[1].hasPrefix("atem_") || parts[1].hasPrefix("atem-") ? String(parts[1].dropFirst(5)) : parts[1])
        let use = Self.split(parts.dropFirst(2).joined(separator: "_"))
        guard !server.isEmpty, !use.isEmpty else { return }
        name = server.map { $0.lowercased() == "mcp" ? "MCP" : Self.capital($0) }.joined(separator: " ")
        detail = (summary.isEmpty || summary == tool ? "" : summary + "\n") + Self.capital(use.joined(separator: " "))
    }

    private static func split(_ text: String) -> [String] { text.split { $0 == "_" || $0 == "-" }.map(String.init) }
    private static func capital(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
}

extension AgentChatPart {
    var toolWords: ToolWords { ToolWords(name ?? tool ?? "Approval", summary ?? "") }

    /// An agent's text, and between it what the agent draws.
    var canvasPieces: [CanvasBlocks.Piece] { kind == "text" ? CanvasBlocks.split(markdown ?? "") : [] }
}

/// The line that begins a code block.
private struct Fence {
    let language: String
    /// The list's mark it stands behind, as in `1. ```sh`.
    let lead: String
    let indent: Int
    private let mark: Character, count: Int

    init?(_ line: String) {
        lead = line.range(of: #"^\s*([-*+]|\d{1,9}[.)])[ \t]+"#, options: .regularExpression).map { String(line[$0]) } ?? ""
        let (indent, mark, count, rest) = Self.read(line.dropFirst(lead.count), from: Self.column(after: lead))
        guard mark == "`" || mark == "~", count >= 3, !rest.contains("`") else { return nil }
        (self.indent, self.mark, self.count) = (indent, mark, count)
        language = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    func ends(at line: String) -> Bool {
        let (indent, mark, count, rest) = Self.read(line[...])
        // Four blanks further in it's a line of the code.
        return mark == self.mark && count >= self.count && rest.isEmpty && indent < self.indent + 4
    }

    /// A line of the code. In a list the whole block is further in.
    func code(_ line: String) -> String {
        var column = 0, rest = line[...]
        while column < indent, let blank = rest.first, blank == " " || blank == "\t" {
            column = Self.column(after: String(blank), from: column)
            rest = rest.dropFirst()
        }
        return String(repeating: " ", count: max(0, column - indent)) + rest
    }

    private static func read(_ line: Substring, from column: Int = 0) -> (indent: Int, mark: Character, count: Int, rest: String) {
        let blanks = line.prefix { $0 == " " || $0 == "\t" }, start = line[blanks.endIndex...]
        let mark = start.first ?? " ", count = start.prefix { $0 == mark }.count
        return (Self.column(after: blanks, from: column), mark, count, start.dropFirst(count).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A tab goes to the next multiple of four.
    private static func column(after text: some StringProtocol, from column: Int = 0) -> Int {
        text.reduce(column) { $1 == "\t" ? $0 + 4 - $0 % 4 : $0 + 1 }
    }
}

/// A message's words, and the code between them, which has a button that copies only that.
enum CodeBlocks {
    enum Piece: Equatable { case words(String), code(String) }

    static func split(_ markdown: String) -> [Piece] {
        var pieces: [Piece] = [], lines: [String] = [], open: Fence?
        func end() {
            let text = lines.joined(separator: "\n")
            if text.contains(where: { !$0.isWhitespace }) { pieces.append(open == nil ? .words(text.trimmingCharacters(in: .newlines)) : .code(text)) }
            lines = []
        }
        for line in markdown.components(separatedBy: "\n") {
            if let fence = open {
                if fence.ends(at: line) { end(); open = nil } else { lines.append(fence.code(line)) }
            } else if let fence = Fence(line) {
                if !fence.lead.isEmpty { lines.append(fence.lead) }
                end()
                open = fence
            } else { lines.append(line) }
        }
        if pieces.isEmpty, open == nil { return [.words(markdown)] }
        end()
        return pieces.isEmpty ? [.words(markdown)] : pieces
    }
}

/// An agent draws on a chat's canvas with code blocks of the language `canvas`. They are no text to read.
enum CanvasBlocks {
    struct Block: Equatable {
        let text: String
        /// Its end is there.
        let isWhole: Bool
    }
    enum Piece: Equatable { case words(String), block(Block) }

    /// Stands for a message that has nothing else.
    static let only = "Drew on the canvas"

    static func split(_ markdown: String) -> [Piece] {
        guard markdown.contains("canvas") else { return [.words(markdown)] }
        var pieces: [Piece] = [], words: [String] = [], block: [String]?, open: Fence?
        func endWords() {
            let text = words.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if text.contains(where: { !$0.isWhitespace }) { pieces.append(.words(text)) }
            words = []
        }
        for line in markdown.components(separatedBy: "\n") {
            if let fence = open {
                let isEnd = fence.ends(at: line)
                if isEnd { open = nil }
                if let lines = block {
                    if isEnd { pieces.append(.block(Block(text: lines.joined(separator: "\n"), isWhole: true))) }
                    block = isEnd ? nil : lines + [line]
                } else { words.append(line) }
            } else if let fence = Fence(line) {
                open = fence
                if fence.language == "canvas" { endWords(); block = [] } else { words.append(line) }
            } else { words.append(line) }
        }
        if let block { pieces.append(.block(Block(text: block.joined(separator: "\n"), isWhole: false))) }
        guard !pieces.isEmpty else { return [.words(markdown)] }
        endWords()
        return pieces
    }

    /// The same for a message's preview, which is one line and can end in the middle.
    static func preview(_ line: String) -> String {
        let words = line.replacing(#/(`{3,}|~{3,})canvas(?:\s.*?)?(?:\1|$)/#, with: " ").replacing(#/\s+/#, with: " ").trimmingCharacters(in: .whitespaces)
        return words.isEmpty && !line.isEmpty ? only : words
    }
}

extension Array {
    /// The files of a message as one sees them: the list of a canvas belongs to its picture.
    func withoutCanvasList(_ name: (Element) -> String) -> [Element] {
        contains { name($0) == "Canvas.png" } ? filter { name($0) != "Canvas.json" } : self
    }
}

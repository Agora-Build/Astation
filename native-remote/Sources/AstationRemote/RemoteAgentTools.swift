import AtemClient
import Foundation

// The Agent Tools page's store: what agents know from their start, one row of Atem's own beside the list of names. Its
// values are the page's own, in the JSON the phones' pages read and write. The core knows the built-in ones and
// decides every rule, and whether the owner confirms a save.

/// A tool agents may use on their host, or a rule for how they work with each other.
public struct RemoteAgentTool: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case tool, rule
    }

    /// Empty for a new one, until it is saved.
    public var id: String
    public var kind: Kind
    /// Comes with Atem, which gives its name, its command and its first words.
    public var builtIn: Bool
    /// The owner changed the words of a built-in one.
    public var textChanged: Bool
    public var on: Bool
    /// Where it applies.
    public var places: [RemoteConnectionPlace]
    public var name: String
    /// The program that has to be on a host. nil for a rule, and for what Atem does itself.
    public var command: String?
    /// What agents read. nil where Atem writes it for each agent.
    public var text: String?

    public init(id: String = "", kind: Kind, builtIn: Bool = false, textChanged: Bool = false, on: Bool = true,
        places: [RemoteConnectionPlace], name: String = "", command: String? = nil, text: String? = nil) {
        self.id = id
        self.kind = kind
        self.builtIn = builtIn
        self.textChanged = textChanged
        self.on = on
        self.places = places
        self.name = name
        self.command = command
        self.text = text
    }

    /// A page writes only what a save needs: no `builtIn` or `textChanged`, and no words that didn't change.
    public init(from decoder: Decoder) throws {
        let entry = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: entry.decodeIfPresent(String.self, forKey: .id) ?? "", kind: entry.decode(Kind.self, forKey: .kind),
            builtIn: entry.decodeIfPresent(Bool.self, forKey: .builtIn) ?? false,
            textChanged: entry.decodeIfPresent(Bool.self, forKey: .textChanged) ?? false,
            on: entry.decode(Bool.self, forKey: .on), places: entry.decode([RemoteConnectionPlace].self, forKey: .places),
            name: entry.decodeIfPresent(String.self, forKey: .name) ?? "",
            command: entry.decodeIfPresent(String.self, forKey: .command), text: entry.decodeIfPresent(String.self, forKey: .text))
    }

    init(_ shown: CredShownTool) {
        self.init(id: shown.id, kind: shown.kind == .rule ? .rule : .tool, builtIn: shown.builtIn, textChanged: shown.textChanged,
            on: shown.on, places: shown.scopes.compactMap { RemoteConnectionPlace($0) }, name: shown.name, command: shown.command,
            text: shown.text)
    }
}

/// The agent tools as they are saved.
public struct RemoteAgentTools: Codable, Equatable, Sendable {
    /// What a save is based on: the account's credentials' counter, nil while there are none.
    public var revision: String?
    /// The saved row's, 0 while nothing is saved. A host with an older one hasn't looked for its tools yet.
    public var version: UInt64
    /// A newer app saved what this one can't read: nothing may write over it.
    public var needsUpdate: Bool
    /// The rules and the tools, each in their order.
    public var entries: [RemoteAgentTool]

    public init(revision: String?, version: UInt64, needsUpdate: Bool = false, entries: [RemoteAgentTool]) {
        self.revision = revision
        self.version = version
        self.needsUpdate = needsUpdate
        self.entries = entries
    }
}

/// Why agent tools can't be saved: the core's code, and the entry it is about, by its place among those of its kind.
public struct RemoteToolsRefusal: Error, Equatable, Sendable {
    public let code: CredToolsCode
    public let kind: RemoteAgentTool.Kind?
    public let index: Int?

    public init(code: CredToolsCode, kind: RemoteAgentTool.Kind?, index: Int?) {
        self.code = code
        self.kind = kind
        self.index = index
    }

    init(_ refusal: CredToolsRefusal) {
        self.init(code: refusal.code, kind: refusal.kind.map { $0 == .rule ? .rule : .tool }, index: refusal.index.map(Int.init))
    }

    /// The code as the phones' pages know it: "id_twice".
    public var codeName: String { snakeCase(code) }
}

/// A case of one of the core's codes in the spelling its bindings share.
func snakeCase(_ code: some Any) -> String {
    String(describing: code).replacing(#/[A-Z]/#) { "_" + $0.output.lowercased() }
}

extension RemoteCredentialStore {
    /// What this app says of agent tools that a newer one saved.
    public static let needsUpdate = "Update Astation to see and change these."

    public func agentTools() async throws -> RemoteAgentTools { try await Self.page(custodian.toolsRead()) }

    static func page(_ read: RemoteCredentialCustodian.ToolsRead) throws -> RemoteAgentTools {
        let shown = try RemoteCredentialCustodian.core { try read.tools.map { try credToolsEffective(tools: $0) } }
        return RemoteAgentTools(revision: revision(read.counter), version: read.version, needsUpdate: shown == nil,
            entries: (shown ?? []).map { RemoteAgentTool($0) })
    }

    /// Saves the whole list in its order. `revision` is the read that it is based on: when the account's credentials
    /// changed since, it throws `RemoteCredentialStoreError.stale`. What the core refuses throws `RemoteToolsRefusal`
    /// before anything is signed. The core asks the owner only for new words and a new entry.
    public func save(_ entries: [RemoteAgentTool], revision: String?) async throws {
        let read = try await custodian.toolsRead()
        guard let tools = try Self.change(entries, revision: revision, from: read) else { return }
        let counter = try await finish() == nil ? read.counter : custodian.toolsRead().counter
        try await custodian.commit([.tools(tools)], readAt: counter ?? 0)
    }

    /// The row to write for a page's list. nil when agents would see the same.
    static func change(_ entries: [RemoteAgentTool], revision: String?, from read: RemoteCredentialCustodian.ToolsRead) throws
        -> CredAgentTools? {
        guard revision == Self.revision(read.counter) else { throw RemoteCredentialStoreError.stale }
        guard let before = read.tools else { throw RemoteCredentialError.refused(needsUpdate) }
        let tools = try row(entries)
        if let refusal = credToolsCheck(tools: tools) { throw RemoteToolsRefusal(refusal) }
        return try RemoteCredentialCustodian.core { try credToolsEffective(tools: tools) != credToolsEffective(tools: before) } ? tools : nil
    }

    /// The entries as Atem's row. A built-in one has only its tick and its places, and its words where the owner's
    /// aren't the core's.
    private static func row(_ entries: [RemoteAgentTool]) throws -> CredAgentTools {
        let builtIn = Dictionary(credToolsBuiltIn().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func written(_ kind: RemoteAgentTool.Kind) throws -> [CredToolsEntry] {
            try entries.filter { $0.kind == kind }.map { entry in
                let scopes = try entry.places.map { try scope($0) }, text = entry.text.map(oneLine)
                if let known = builtIn[entry.id] {
                    return CredToolsEntry(id: entry.id, on: entry.on, scopes: scopes, name: nil, command: nil,
                        text: known.text == nil || text == known.text ? nil : text)
                }
                let id = try entry.id.isEmpty
                    ? "my-" + RemoteCredentialCustodian.secureRandom(6).map { String(format: "%02x", $0) }.joined() : entry.id
                return CredToolsEntry(id: id, on: entry.on, scopes: scopes, name: oneLine(entry.name),
                    command: entry.command.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, text: text)
            }
        }
        return try CredAgentTools(tools: written(.tool), rules: written(.rule))
    }

    /// Typed words as the row holds them: NFC, trimmed, and a space for a line break.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " ").precomposedStringWithCanonicalMapping
    }
}

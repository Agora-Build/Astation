import AstationRemote
import AtemClient
import Foundation

/// How the MCP servers are saved. The core says whether the owner confirms a save, and one they don't confirm throws
/// `CancellationError`. One based on an older `revision` throws `StaleRevision`.
struct McpServerSaving {
    var save: (_ server: RemoteMcpServer, _ revision: String?) async throws -> Void
    var changeKey: (_ key: McpKeyChange, _ value: String, _ revision: String?) async throws -> Void
    var delete: (_ ref: String, _ revision: String?) async throws -> Void
    /// Reads what was saved again.
    var refresh: () async throws -> Void
}

extension RemoteMcpKey.Kind {
    /// A copied key often ends with a line break, which only a variable can have.
    func value(_ typed: String) -> String { self == .variable ? typed : typed.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Change Value…: one key of an MCP server.
struct McpKeyChange: Equatable, Identifiable {
    let ref: String
    let server: String
    let key: RemoteMcpKey

    var id: String { [ref, key.kind.rawValue, key.name].joined(separator: " ") }

    /// "Authorization", or for the address's own "Key in the address".
    var name: String { key.kind == .query ? "Key in the address" : key.name }

    /// "GitHub · header"
    var detail: String {
        switch key.kind {
        case .header: return "\(server) · header"
        case .variable: return "\(server) · variable"
        case .query: return "\(server) · in the address"
        }
    }

    var title: String { "Change \(key.name.isEmpty ? "the key in the address" : key.name)" }
    var text: String { "The new value replaces the old one everywhere \(server) is used." }
    var field: String { key.kind == .query ? "What stands after the ? in the address" : "New value" }

    /// Every key of the servers, in their order.
    static func all(_ servers: [RemoteMcpServer]) -> [McpKeyChange] {
        servers.flatMap { server in server.keys.map { McpKeyChange(ref: server.id, server: server.name, key: $0) } }
    }
}

/// A program and its arguments on one line. `"…"` and `'…'` keep spaces, neighbours join, and nothing is expanded.
enum McpCommandLine {
    /// nil when a quote isn't closed.
    static func split(_ line: String) -> [String]? {
        var words: [String] = [], word: String?, quote: Character?
        for character in line {
            if let open = quote {
                if character == open { quote = nil } else { word?.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                word = word ?? ""
            } else if character.isWhitespace {
                if let done = word { words.append(done) }
                word = nil
            } else {
                word = (word ?? "") + String(character)
            }
        }
        return quote == nil ? words + [word].compactMap { $0 } : nil
    }

    /// The line that splits into these words, with quotes only where one needs them.
    static func join(_ words: [String]) -> String {
        words.map { word in
            if !word.isEmpty, !word.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" }) { return word }
            if !word.contains("\"") { return "\"\(word)\"" }
            return word.split(separator: "'", omittingEmptySubsequences: false).map { "'\($0)'" }.joined(separator: "\"'\"")
        }.joined(separator: " ")
    }
}

/// What the MCP servers' part of Connections says.
enum McpServerPage {
    static let title = "MCP servers"
    static let none = "None yet."
    static let hint = "Agents use a server’s key, but don’t see it. If an agent asks before it uses a tool, its own settings decide."

    static func code(_ server: RemoteMcpServer) -> String {
        server.url ?? McpCommandLine.join([server.command ?? ""] + server.args)
    }

    /// "Web address · has a key"
    static func about(_ server: RemoteMcpServer) -> String {
        "\(server.url == nil ? "Runs on the host" : "Web address") · \(server.keys.isEmpty ? "no key" : "has a key")"
    }

    static func removeTitle(_ server: RemoteMcpServer) -> String { "Remove \(server.name)?" }
    static func removeText(_ server: RemoteMcpServer) -> String {
        "Agents you start afterwards don’t get it." + (server.keys.isEmpty ? "" : " Its keys are deleted.")
    }

    /// Why a server can't be saved or read, and the field of the form that it is about. Any other is said at the
    /// form's end.
    struct Refusal: Error, Equatable {
        enum Field: Equatable { case name, address, command, keys }

        var field: Field?
        let text: String
    }

    static let badJSON = "This isn’t the JSON of an MCP server."

    static func refusal(of error: Error) -> Refusal {
        (error as? RemoteMcpRefusal).map { refusal($0) } ?? (error as? Refusal) ?? Refusal(text: error.localizedDescription)
    }

    static func refusal(_ refusal: RemoteMcpRefusal) -> Refusal {
        switch refusal.code {
        case .name: return Refusal(field: .name, text: "Use 1 to 32 letters, digits, spaces, '_' or '-', starting and ending with a letter or digit.")
        case .nameTwice: return Refusal(field: .name, text: "Another server has this name.")
        case .address: return Refusal(text: "It needs either a web address or a command.")
        case .url: return Refusal(field: .address, text: "Use an address that starts with https://. One on the host itself, http://localhost, can’t have a key.")
        case .query: return Refusal(field: .address, text: "What stands after the ? can’t have spaces or a #.")
        case .command: return Refusal(field: .command, text: "Start with the program’s name or its full path.")
        case .args: return Refusal(field: .command, text: "An argument has a character that can’t be used.")
        case .headers: return Refusal(field: .keys, text: "Up to 16 headers, each name once. A name has no spaces, and a value is one line of plain letters, digits and signs.")
        case .env: return Refusal(field: .keys, text: "Up to 16 variables, each name once. A name has letters, digits and '_', and doesn’t start with a digit.")
        case .length: return length(refusal.member)
        case .placeholder:
            let place = [refusal.member, refusal.name].compactMap { $0.map(short) }.joined(separator: " › ")
            return Refusal(text: "Put the key itself in place of ${…}: \(place).")
        case .sse: return Refusal(text: "This server uses SSE, which Atem can’t give to agents. Look for its streamable HTTP address.")
        case .member: return Refusal(text: "Astation can’t use “\(short(refusal.member ?? ""))” in a server’s settings.")
        case .notObject, .json, .servers: return Refusal(text: badJSON)
        case .size: return Refusal(text: "That is too long. Paste only the server’s own settings.")
        case .off: return Refusal(text: "This can’t be saved.")
        }
    }

    /// A name in pasted settings can be as long as they are.
    private static func short(_ name: String) -> String { name.count > 40 ? name.prefix(40) + "…" : name }

    /// Atem keeps at most 4,096 bytes of one member. All headers are one, and so are all variables.
    private static func length(_ member: String?) -> Refusal {
        switch member {
        case "url", "query": return Refusal(field: .address, text: "Use an address of up to 4,096 bytes.")
        case "command", "args": return Refusal(field: .command, text: "Use a command of up to 4,096 bytes.")
        default: return Refusal(field: .keys, text: "The keys are too long. Together they can have 4,096 bytes.")
        }
    }
}

/// Add MCP Server… and Edit…: what the form holds until it is saved. Its values stay in the sheet.
struct McpForm: Equatable {
    enum Tab: CaseIterable {
        case web, command, json

        var label: String {
            switch self {
            case .web: return "Web address"
            case .command: return "Command on the host"
            case .json: return "Paste JSON"
            }
        }
    }

    struct Key: Equatable, Identifiable {
        let id = UUID()
        var name = ""
        var value = ""
        /// The store has a value for it, which stays while none is typed.
        var isSaved = false
        /// Pasted settings gave it, so it is saved even with an empty value.
        var isPasted = false

        static func == (one: Key, other: Key) -> Bool {
            (one.name, one.value, one.isSaved, one.isPasted) == (other.name, other.value, other.isSaved, other.isPasted)
        }
    }

    static let text = "The server’s own instructions say what to fill in."
    static let keyHint = "Agents use it through this server, but don’t see it. You find it in Credentials too."
    static let foundHint = "The key from the JSON. Agents use it, but don’t see it."
    static let commandHint = "Put keys here, not in the command."
    static let runsHint = "It runs on the host as your own user, like the agent itself."
    static let saved = "•••••••• Saved"
    static let openQuote = "A quote in the command isn’t closed."
    static let several = "It has several servers. Which one?"

    let title: String
    private let ref: String?
    private let on: Bool
    var tab: Tab
    var name = ""
    var address = ""
    var command = ""
    var headers: [Key]
    var variables: [Key]
    /// What stands after the `?` of the address. It is only replaced, by typing another address, or removed.
    var query: Key?
    var places: [ConnectionPlace] = [.global]
    var json = ""
    /// The keys are from pasted JSON.
    private(set) var isFound = false

    init(_ server: RemoteMcpServer? = nil) {
        title = server.map { "Edit \($0.name)" } ?? "Add MCP Server"
        ref = server?.ref
        on = server?.on ?? true
        tab = server?.command == nil ? .web : .command
        headers = [Key(name: "Authorization")]
        variables = [Key()]
        guard let server else { return }
        name = server.name
        places = server.places.compactMap { ConnectionPlace($0) }
        fill(url: server.url, command: server.command, args: server.args, keys: server.keys)
    }

    private mutating func fill(url: String?, command: String?, args: [String], keys: [RemoteMcpKey]) {
        func rows(_ kind: RemoteMcpKey.Kind) -> [Key] {
            keys.filter { $0.kind == kind }.map {
                Key(name: $0.name, value: $0.value ?? "", isSaved: $0.value == nil, isPasted: $0.value != nil)
            }
        }
        address = url ?? ""
        self.command = command.map { McpCommandLine.join([$0] + args) } ?? ""
        if !rows(.header).isEmpty { headers = rows(.header) }
        if !rows(.variable).isEmpty { variables = rows(.variable) }
        query = rows(.query).first
    }

    /// Its name and its address or command are there.
    var isFilled: Bool {
        let what = tab == .web ? address : command
        return ![name, what].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Takes a pasted server, with its name as a title: "sentry" is "Sentry".
    mutating func fill(_ server: RemoteMcpPasted.Server) {
        name = server.name.prefix(1).uppercased() + server.name.dropFirst()
        (headers, variables) = ([Key(name: "Authorization")], [Key()])
        fill(url: server.url, command: server.command, args: server.args, keys: server.keys)
        tab = server.command == nil ? .web : .command
        isFound = !server.keys.isEmpty
    }

    /// What to save: the open tab's, without the rows that have no value.
    func server() throws -> RemoteMcpServer {
        func keys(_ rows: [Key], _ kind: RemoteMcpKey.Kind) -> [RemoteMcpKey] {
            rows.filter { $0.isSaved || $0.isPasted || !$0.value.isEmpty }.map {
                RemoteMcpKey(kind: kind, name: $0.name.trimmingCharacters(in: .whitespaces),
                    value: $0.isSaved && $0.value.isEmpty ? nil : kind.value($0.value))
            }
        }
        var server = RemoteMcpServer(ref: ref, name: name, on: on, places: places.map { RemoteConnectionPlace($0) })
        if tab == .web {
            server.url = address
            server.keys = keys(headers, .header) + keys([query].compactMap { $0 }, .query)
        } else {
            guard let words = McpCommandLine.split(command) else { throw McpServerPage.Refusal(field: .command, text: Self.openQuote) }
            server.command = words.first ?? ""
            server.args = Array(words.dropFirst())
            server.keys = keys(variables, .variable)
        }
        return server
    }

    /// The form's access menu: every single place, as the access list has them.
    struct Choice: Equatable, Identifiable {
        let place: ConnectionPlace
        let label: String
        var id: ConnectionPlace { place }
    }

    static func choices(groups: [AccountGroup], hosts: [GroupHost]) -> [Choice] {
        [Choice(place: .global, label: "Every host")]
            + groups.map { Choice(place: .group($0.id), label: "Group: \($0.name)") }
            + hosts.map { Choice(place: .host($0.id), label: "Host: \($0.name)") }
            + ConnectionPage.repos(groups: groups).map { Choice(place: .repo($0), label: "Git repo: \(AccountGroup.shortName(repo: $0))") }
    }

    /// Said under the menu, which picks one place.
    var severalPlaces: String? {
        places.count > 1 ? "\(places.count) places now. Change them all under Change Access." : nil
    }
}

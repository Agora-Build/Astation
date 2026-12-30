import AtemClient
import Foundation

// The MCP servers that the owner typed in Connections: each is Atem's connection `MCP:<name>`, whose keys are its
// secret. The pages' values are in the JSON the phones' pages read and write, and a key's value goes only into the
// store. The core decides every rule, and whether the owner confirms a save.

/// A key of an MCP server.
public struct RemoteMcpKey: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A header of a web address, or a variable of a command.
        case header, variable
        /// What stands after the `?` of a web address.
        case query
    }

    public var kind: Kind
    /// The header's or the variable's name. Empty for the query, which has none.
    public var name: String
    /// A new value. nil in every read, and in a save for the stored one.
    public var value: String?

    public init(kind: Kind, name: String = "", value: String? = nil) {
        self.kind = kind
        self.name = name
        self.value = value
    }
}

/// An MCP server: a web address, or a command that its host runs.
public struct RemoteMcpServer: Codable, Equatable, Identifiable, Sendable {
    /// Atem's reference to it, `MCP:GitHub`. nil until it is saved.
    public var ref: String?
    public var name: String
    /// Not ticked, it stays saved and no agent gets it.
    public var on: Bool
    /// Where agents can use it.
    public var places: [RemoteConnectionPlace]
    /// One of `url` and `command`.
    public var url: String?
    public var command: String?
    public var args: [String]
    public var keys: [RemoteMcpKey]

    public var id: String { ref ?? "" }

    public init(ref: String? = nil, name: String, on: Bool = true, places: [RemoteConnectionPlace], url: String? = nil,
        command: String? = nil, args: [String] = [], keys: [RemoteMcpKey] = []) {
        self.ref = ref
        self.name = name
        self.on = on
        self.places = places
        self.url = url
        self.command = command
        self.args = args
        self.keys = keys
    }

    static func reference(_ name: String) -> String { "MCP:\(name)" }

    /// The name of the MCP server that a reference is to, and nil for any other reference.
    public static func name(in reference: String) -> String? {
        let parts = reference.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, RemoteAccountConnection.sameService(String(parts[0]), "MCP") else { return nil }
        return String(parts[1])
    }

    /// What a page calls a reference: "MCP server GitHub", and any other by itself.
    public static func label(_ reference: String) -> String { name(in: reference).map { "MCP server \($0)" } ?? reference }
}

public struct RemoteMcpServers: Codable, Equatable, Sendable {
    /// What a save is based on: the account's credentials' counter, nil while there are none.
    public var revision: String?
    public var servers: [RemoteMcpServer]

    public init(revision: String?, servers: [RemoteMcpServer]) {
        self.revision = revision
        self.servers = servers
    }
}

/// Why an MCP server can't be saved or read from pasted settings: the core's code, and the member, the header or the
/// variable it is about. Never a value.
public struct RemoteMcpRefusal: Error, Encodable, Equatable, Sendable {
    public let code: CredMcpCode
    public let member: String?
    public let name: String?

    public init(code: CredMcpCode, member: String? = nil, name: String? = nil) {
        self.code = code
        self.member = member
        self.name = name
    }

    init(_ refusal: CredMcpRefusal) { self.init(code: refusal.code, member: refusal.member, name: refusal.name) }

    /// The code as the phones' pages know it: "name_twice".
    public var codeName: String { snakeCase(code) }

    private enum CodingKeys: String, CodingKey { case code, member, name }

    public func encode(to encoder: Encoder) throws {
        var refusal = encoder.container(keyedBy: CodingKeys.self)
        try refusal.encode(codeName, forKey: .code)
        try refusal.encodeIfPresent(member, forKey: .member)
        try refusal.encodeIfPresent(name, forKey: .name)
    }
}

/// The settings that a server's own instructions print, read for the form. Its keys have their values, so it is for the
/// form alone: nothing logs or keeps it.
public struct RemoteMcpPasted: Encodable, Equatable, Sendable {
    public struct Server: Encodable, Equatable, Sendable {
        public let name: String
        /// Only the name can't be used, so the owner gives another: "name" or "name_twice".
        public let nameRefusal: String?
        public let url: String?
        public let command: String?
        public let args: [String]
        public let keys: [RemoteMcpKey]
        /// It has none of the above then.
        public let refusal: RemoteMcpRefusal?
    }

    public let servers: [Server]
    public let refusal: RemoteMcpRefusal?

    public init(_ text: String) {
        let pasted = credMcpReadPasted(text: text)
        servers = pasted.servers.map { server in
            let fields = McpFields(shown: server.publicFields, secret: server.secretFields)
            return Server(name: server.name, nameRefusal: server.nameRefusal.map { snakeCase($0) }, url: fields.shown["url"],
                command: fields.shown["command"], args: fields.args, keys: fields.keys, refusal: server.refusal.map { .init($0) })
        }
        refusal = pasted.refusal.map { .init($0) }
    }
}

/// A server's connection: its members, of which the arguments, the headers and the variables are JSON as text.
private struct McpFields: Equatable {
    var shown: [String: String]
    var secret: [String: String]

    init(shown: [CredField] = [], secret: [CredField] = []) {
        self.shown = Dictionary(shown.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        self.secret = Dictionary(secret.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    init(_ content: CredContent) throws {
        guard case .connection(let shown, let secret, _) = content else { throw RemoteCredentialError.notFound }
        self.init(shown: shown, secret: secret)
    }

    var content: CredContent {
        func fields(_ members: [String: String]) -> [CredField] {
            members.sorted { $0.key < $1.key }.map { CredField(name: $0.key, value: $0.value) }
        }
        return .connection(publicFields: fields(shown), secretFields: fields(secret), sessions: [])
    }

    var args: [String] { shown["args"].flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [] }

    func values(_ kind: RemoteMcpKey.Kind) -> [String: String] {
        guard let text = secret[Self.member(kind)] else { return [:] }
        return kind == .query ? ["": text] : (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]
    }

    /// The keys with their values, by name.
    var keys: [RemoteMcpKey] {
        [RemoteMcpKey.Kind.header, .variable, .query].flatMap { kind in
            values(kind).sorted { $0.key.lowercased() < $1.key.lowercased() }.map { RemoteMcpKey(kind: kind, name: $0.key, value: $0.value) }
        }
    }

    static func member(_ kind: RemoteMcpKey.Kind) -> String {
        switch kind {
        case .header: return "headers"
        case .variable: return "env"
        case .query: return "query"
        }
    }

    /// The members of a page's server. A key with no value has the one that `stored` holds.
    init(_ server: RemoteMcpServer, stored: McpFields?) throws {
        self.init()
        func text(_ value: some Encodable) throws -> String {
            let json = JSONEncoder()
            json.outputFormatting = .withoutEscapingSlashes
            return String(decoding: try json.encode(value), as: UTF8.self)
        }
        if let url = server.url {
            let address = credMcpSplitAddress(address: url.trimmingCharacters(in: .whitespacesAndNewlines))
            if let refusal = address.refusal { throw RemoteMcpRefusal(refusal) }
            shown["url"] = address.url
            secret["query"] = address.query
        }
        if let command = server.command { shown["command"] = command }
        // What didn't change keeps its text: the core compares a tick's members byte by byte.
        if !server.args.isEmpty { shown["args"] = server.args == stored?.args ? stored?.shown["args"] : try text(server.args) }
        if !server.on { shown["off"] = "1" }
        for kind in [RemoteMcpKey.Kind.header, .variable, .query] {
            let old = stored?.values(kind) ?? [:]
            let keys = try server.keys.filter { $0.kind == kind }.map { key in
                guard let value = key.value ?? old[key.name] else { throw RemoteCredentialError.invalidValue }
                return (name: key.name, value: value)
            }
            guard let first = keys.first else { continue }
            let member = Self.member(kind)
            if kind == .query {
                // One typed with the address takes its place.
                if secret[member] == nil { secret[member] = first.value }
            } else if keys.count == old.count, keys.allSatisfy({ old[$0.name] == $0.value }) {
                secret[member] = stored?.secret[member]
            } else {
                // A name that is there twice is the core's to refuse.
                secret[member] = "{" + (try keys.map { try text($0.name) + ":" + text($0.value) }.joined(separator: ",")) + "}"
            }
        }
    }
}

extension RemoteCredentialStore {
    /// The account's MCP servers with their keys' names, in the order they were added.
    public func mcpServers() async throws -> RemoteMcpServers {
        let overview = try await custodian.readable()
        let entries = overview.names.entries.filter { RemoteMcpServer.name(in: $0.reference) != nil && !$0.scopes.isEmpty }
        let contents = try await custodian.contents(entries.map { ($0.scopes[0], $0.reference) })
        return try RemoteMcpServers(revision: Self.revision(overview), servers: zip(entries, contents).map(Self.server))
    }

    private static func server(_ entry: CredListEntry, _ content: CredContent) throws -> RemoteMcpServer {
        let fields = try McpFields(content)
        return RemoteMcpServer(ref: entry.reference, name: RemoteMcpServer.name(in: entry.reference) ?? entry.reference,
            on: fields.shown["off"] == nil, places: entry.scopes.compactMap { RemoteConnectionPlace($0) }, url: fields.shown["url"],
            command: fields.shown["command"], args: fields.args,
            keys: fields.keys.map { RemoteMcpKey(kind: $0.kind, name: $0.name) })
    }

    /// Saves a server, new or in place of the one its `ref` is to, as one commit. A key with no value keeps the stored
    /// one, and one that is left out goes. `revision` is the read that it is based on: when the account's credentials
    /// changed since, it throws `RemoteCredentialStoreError.stale`. What the core refuses throws `RemoteMcpRefusal`
    /// before anything is signed. A change of `on` alone is the core's routine: the owner isn't asked.
    public func save(_ server: RemoteMcpServer, revision: String?) async throws {
        var overview = try await custodian.readable()
        guard revision == Self.revision(overview) else { throw RemoteCredentialStoreError.stale }
        let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var old: CredListEntry?, stored: McpFields?
        if let ref = server.ref {
            let entry = try Self.entry(ref, in: overview)
            old = entry
            if let first = entry.scopes.first {
                stored = try McpFields(try await custodian.content(scope: first, reference: entry.reference))
            }
        }
        let fields = try McpFields(server, stored: stored)
        guard case .connection(let shown, let secret, _) = fields.content else { return }
        if let refusal = credMcpCheck(name: name, publicFields: shown, secretFields: secret) { throw RemoteMcpRefusal(refusal) }
        let seen = credMcpAgentName(name: name)
        if overview.names.entries.contains(where: { entry in
            entry.reference != old?.reference && RemoteMcpServer.name(in: entry.reference).map { credMcpAgentName(name: $0) } == seen
        }) { throw RemoteMcpRefusal(code: .nameTwice) }
        var scopes: [CredScope] = []
        for place in try server.places.map({ try scope($0) }) where !scopes.contains(place) { scopes.append(place) }
        if let gone = try await finish() {
            overview = try await custodian.readable()
            scopes.removeAll(where: gone.contains)
            old = try old.map { try Self.entry($0.reference, in: overview) }
        }
        guard !scopes.isEmpty else { throw RemoteCredentialError.noScope }

        // The name as it was typed, unless it is the entry's.
        let reference = old.flatMap { RemoteMcpServer.name(in: $0.reference) == name ? $0.reference : nil } ?? RemoteMcpServer.reference(name)
        let had = old?.scopes ?? [], sessions = old.map { Self.sessionScopes(of: $0, in: overview) } ?? []
        let renamed = old.map { key($0.reference) != key(reference) } ?? false
        let written = fields != stored || reference != old?.reference
        var rows: [RemoteCredentialChange] = []
        // A connection's rows are written together with one content.
        if written || scopes.contains(where: { !had.contains($0) }) {
            rows += scopes.map { .put(scope: $0, reference: reference, content: fields.content) }
        }
        if let old {
            // The rows for some sessions there, which they keep.
            for scope in written ? sessions.filter({ !scopes.contains($0) }) : [] {
                let held = try await custodian.content(scope: scope, reference: old.reference).sessions
                rows.append(.put(scope: scope, reference: reference, content: fields.content.with(sessions: held)))
            }
            let gone = renamed ? had + sessions : had.filter { !scopes.contains($0) }
            rows += gone.map { .delete(scope: $0, reference: old.reference) }
        }
        // The list says who can use it, not what it is, so a tick leaves the list alone.
        if reference != old?.reference || Set(scopes) != Set(had) {
            var list = overview.names
            let entry = CredListEntry(reference: reference, service: nil, description: old?.description ?? "", scopes: scopes)
            if let index = list.entries.firstIndex(where: { $0.reference == old?.reference }) { list.entries[index] = entry } else {
                list.entries.append(entry)
            }
            if renamed, let old { list.defaults.removeAll { key($0.reference) == key(old.reference) } }
            rows.append(.names(list))
        }
        guard !rows.isEmpty else { return }
        try await custodian.commit(rows, readAt: overview.directoryCounter ?? 0)
    }

    /// A new value for one of a server's keys, everywhere the server is. `revision` as for a save.
    public func changeKey(of ref: String, kind: RemoteMcpKey.Kind, name: String, value: String, revision: String?) async throws {
        let read = try await mcpServers()
        guard revision == read.revision else { throw RemoteCredentialStoreError.stale }
        guard var server = read.servers.first(where: { key($0.id) == key(ref) }),
              let index = server.keys.firstIndex(where: { $0.kind == kind && $0.name == name }) else { throw RemoteCredentialError.notFound }
        server.keys[index].value = value
        try await save(server, revision: revision)
    }

    /// Deletes a server with its keys, everywhere. `revision` as for a save.
    public func deleteMcpServer(_ ref: String, revision: String?) async throws {
        var overview = try await custodian.readable()
        guard revision == Self.revision(overview) else { throw RemoteCredentialStoreError.stale }
        // Deleting makes the room that replacing the keys waits for.
        do { if try await finish() != nil { overview = try await custodian.readable() } } catch RemoteCredentialError.tooMuchToReplace {}
        let entry = try Self.entry(ref, in: overview)
        var list = overview.names
        list.entries.removeAll { $0.reference == entry.reference }
        list.defaults.removeAll { key($0.reference) == key(entry.reference) }
        let rows = (entry.scopes + Self.sessionScopes(of: entry, in: overview)).map {
            RemoteCredentialChange.delete(scope: $0, reference: entry.reference)
        }
        try await custodian.commit(rows + [.names(list)], readAt: overview.directoryCounter ?? 0)
    }

    private static func entry(_ ref: String, in overview: RemoteCredentialOverview) throws -> CredListEntry {
        guard RemoteMcpServer.name(in: ref) != nil, let entry = overview.names.entries.first(where: { key($0.reference) == key(ref) })
        else { throw RemoteCredentialError.notFound }
        return entry
    }
}

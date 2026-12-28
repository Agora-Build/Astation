import AtemClient
import Foundation

// Memory and vaults for the Mac and the phones: Atem's sealed rows on the Station (Atem's
// memory-and-vault-scopes.md; relay-server/README.md, "Scopes on memory, skills and vaults").

public enum RemoteRowsError: LocalizedError, Equatable {
    public enum Part: Sendable { case memory, vault }

    case insecureURL, unauthorized
    case invalidResponse(Part), unavailable(Part)
    /// This device doesn't hold the key a text names, or the one the device list names now.
    case missingKey
    /// The held key doesn't open the text.
    case unreadable(Part)
    /// The scope's host or project isn't on the device list now.
    case outOfScope
    /// The Station's 4xx status, or its reason for refusing one change of a batch.
    case refused(Part, String)
    /// Delete Project stopped before it signed, and why.
    case notMoved(String)
    /// Rows that nobody can seal are still there after the owner chose to delete them.
    case rowsLeft

    public var errorDescription: String? {
        switch self {
        case .insecureURL: return "The Station address must use HTTPS."
        case .unauthorized: return AccountLoginError.signInAgain(mac: "Sign in to your account again to reach the Station.")
        case .invalidResponse(.memory): return "The Station sent an unexpected answer for the account’s memory."
        case .invalidResponse(.vault): return "The Station sent an unexpected answer for the account’s vaults."
        case .unavailable(.memory): return "The Station can’t be reached for the account’s memory. Try again shortly."
        case .unavailable(.vault): return "The Station can’t be reached for the account’s vaults. Try again shortly."
        case .missingKey: return "This device doesn’t hold the account key that memory and vaults are sealed under."
        case .unreadable(.memory): return "Some of the memory couldn’t be opened."
        case .unreadable(.vault): return "A vault couldn’t be opened."
        case .outOfScope: return "That host or project isn’t there any more."
        case .refused(.memory, let why): return "The Station refused the memory request (\(why))."
        case .refused(.vault, let why): return "The Station refused the vault request (\(why))."
        case .notMoved(let why): return "The project wasn’t deleted because its memory couldn’t be moved. \(why)"
        case .rowsLeft: return "Some items weren’t deleted. Check how many are left, then try again."
        }
    }
}

private final class RowsRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The Station's memory, skill and vault calls, each signed by this device (`RemoteRowsRequest`).
public final class RemoteRowsHTTP: @unchecked Sendable {
    private let base: String
    let device: String
    private let genesis: String
    /// Milliseconds since the Unix epoch.
    let time: () -> UInt64
    private let sign: (Data) throws -> Data
    private let session: URLSession
    private let accessToken: @Sendable () async throws -> String

    /// `sign` is the routine `auth_key` signature of a rows request, with no owner confirmation.
    public convenience init(relayURL: String, device: String, genesis: String,
        time: @escaping () -> UInt64 = { RemoteSystemClock.now().wallMs }, sign: @escaping (Data) throws -> Data,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(relayURL: relayURL, configuration: .ephemeral, device: device, genesis: genesis, time: time, sign: sign,
            accessToken: accessToken)
    }

    init(relayURL: String, configuration: URLSessionConfiguration, device: String, genesis: String,
        time: @escaping () -> UInt64, sign: @escaping (Data) throws -> Data,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        guard RemoteRecoveryKit.validHash(genesis), RemoteRecoveryKit.validID(device) else { throw RemoteChannelError.invalidInput }
        guard var components = URLComponents(string: relayURL) else { throw RemoteRowsError.insecureURL }
        if components.scheme == "wss" { components.scheme = "https" }
        if components.scheme == "ws" { components.scheme = "http" }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? "")
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard components.scheme == "https" || (components.scheme == "http" && local), components.user == nil,
              components.password == nil, let url = components.url else { throw RemoteRowsError.insecureURL }
        base = url.absoluteString
        self.device = device
        self.genesis = genesis
        self.time = time
        self.sign = sign
        self.accessToken = accessToken
        let config = configuration
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        // A page of skills can be 32 MB.
        config.timeoutIntervalForResource = 300
        session = URLSession(configuration: config, delegate: RowsRedirectGuard(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// One call. `query` follows the device's `?id=` and `&genesis=`, and `limit` bounds the answer.
    @discardableResult
    func call(_ method: String, _ path: String, query: String = "", body: Data = Data(), limit: Int = 2 << 20,
        _ part: RemoteRowsError.Part) async throws -> Data {
        // The device signs the path with its query string exactly as sent.
        let path = "\(path)?id=\(device)&genesis=\(genesis)\(query)"
        guard let url = URL(string: base + path) else { throw RemoteChannelError.invalidInput }
        let token = try await accessToken()
        try Task.checkCancellation()
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else { throw RemoteRowsError.unauthorized }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !body.isEmpty {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        for (name, value) in try RemoteRowsRequest.headers(device: device, genesis: genesis, method: method, path: path,
            body: body, time: time(), sign: sign) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        var data: [UInt8] = []
        let status: Int
        do {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let response = response as? HTTPURLResponse, response.expectedContentLength <= Int64(limit) else {
                throw RemoteRowsError.invalidResponse(part)
            }
            for try await byte in stream {
                guard data.count < limit else { throw RemoteRowsError.invalidResponse(part) }
                data.append(byte)
            }
            status = response.statusCode
        } catch let error as URLError where error.code != .cancelled {
            throw RemoteRowsError.unavailable(part)
        }
        switch status {
        case 200: return Data(data)
        case 401: throw RemoteRowsError.unauthorized
        case 403 where (try? JSONDecoder().decode([String: String].self, from: Data(data)))?["error"] == RemoteRowsStore.outOfScope:
            throw RemoteRowsError.outOfScope
        case 400..<500: throw RemoteRowsError.refused(part, String(status))
        case 500..<600: throw RemoteRowsError.unavailable(part)
        default: throw RemoteRowsError.invalidResponse(part)
        }
    }
}

/// A row with its scope as the Station keeps it.
private protocol ScopedRow {
    var scope: String { get }
    var host: String { get }
    var project: String { get }
    var repo: String { get }
}

private extension ScopedRow {
    var fields: RowScopeData { RowScopeData(scope: scope, host: host, project: project, repo: repo) }
}

/// A row the Station gives by `seq`.
private protocol PagedRow: Decodable {
    var key: String { get }
    var seq: Int64? { get }
}

private struct Page<Row: PagedRow>: Decodable {
    let memories: [Row]?
    let skills: [Row]?
}

private struct FactRow: Codable, ScopedRow, PagedRow {
    let id: String
    let scope, host, project, repo: String
    let content, content_hash, confidence, source_agent, source_machine: String
    let created_at: Int64
    var valid_at: Int64?
    var deleted: Bool?
    var invalid_at: Int64?
    var seq: Int64?

    var key: String { id }
}

/// One change of a memory batch. An `invalidate` names the fact that took the old one's place.
private struct FactOp: Encodable {
    let op: String
    var memory: FactRow?
    var id: String?
    var invalid_at: Int64?
    var superseded_by: String?
}

private struct SkillRow: Codable, ScopedRow, PagedRow {
    let scope, host, project, repo: String
    let name: String
    let version: UInt64
    let files: [String: String]
    /// A push of sealed files has to say so.
    var files_encoding: String?
    let content_hash, source_agent, source_machine: String
    let created_at: Int64
    var deleted: Bool?
    var seq: Int64?

    var key: String { [scope, host, project, repo, name, String(version)].joined(separator: " ") }
}

private struct SkillPush: Encodable {
    let op = "push"
    let skill: SkillRow
    let base_version: UInt64
}

private struct BatchResults: Decodable {
    struct Result: Decodable {
        let ok: Bool
        let error: String?
        let canonical_id: String?
    }

    let results: [Result]
}

private struct VaultRow: Decodable, ScopedRow {
    let vault_id, summary: String
    let scope, host, project, repo: String
    let entries: Int
    let last_writer, last_written_at: String?
}

private struct SkillPurge: Encodable {
    let op = "purge"
    let scope, host, project, repo: String
    let name: String
    let versions: [UInt64]
}

/// Gives a deleted fact another repo hash.
private struct FactMove: Encodable {
    let op = "rewrite"
    let id, repo: String
    let content = "", content_hash = ""
}

/// Gives a deleted skill version another repo hash.
private struct SkillMove: Encodable {
    let op = "rewrite", files_encoding = "base64"
    let scope, host, project, old_repo, repo: String
    let name: String
    let version: UInt64
    let files: [String: String] = [:], content_hash = ""
}

private struct VaultEntryRow: Decodable {
    let entry_no, version: UInt32
    let content: String
}

private struct NewVault: Decodable {
    let vault_id: String
}

/// What is done with a row that nobody can seal again under a new account key: its repo isn't in the directory of repo
/// names, or a text of it doesn't open.
private enum UnreadableRow {
    /// Deletes it, once the owner chose that.
    case fact(FactOp), skill(SkillPurge), vault(String)
    /// Only the repo's hash is left of a deleted one.
    case deletedFact(FactMove), deletedSkill(SkillMove)

    var deleted: Bool {
        switch self {
        case .deletedFact, .deletedSkill: return true
        case .fact, .skill, .vault: return false
        }
    }
}

/// Where the items of a page are kept.
public protocol RemoteScopedStore {
    /// Every item of a kind on the account, in every scope. `when` says a time: "at 21:40".
    func items(_ kind: RemoteScopedItem.Kind, when: (Date) -> String) async throws -> [RemoteScopedItem]
    func save(_ change: RemoteScopedChange) async throws
}

/// The memory and vaults pages' store, for one read or save on the account as its device list is now.
public struct RemoteRowsStore: RemoteScopedStore {
    static let outOfScope = "out of scope"
    static let untitled = "Untitled vault"
    #if os(iOS)
    static let here = "this phone"
    #else
    static let here = "this Mac"
    #endif

    private let http: RemoteRowsHTTP
    private let keys: [AccountKey]
    private let kid: String?
    private let name: @MainActor (String) -> String?
    private let log: (String) -> Void

    /// `kid` is the account key the device list names now, which rows are sealed under, and `keys` are the ones this
    /// device holds. `name` is a host's or a device's, by its id; nil when it has none. `log` gets the ids of the rows
    /// that can't be shown.
    public init(_ http: RemoteRowsHTTP, keys: [AccountKey], kid: String?, name: @escaping @MainActor (String) -> String?,
        log: @escaping (String) -> Void) {
        self.http = http
        self.keys = keys
        self.kid = kid
        self.name = name
        self.log = log
    }

    // MARK: - The pages

    public func items(_ kind: RemoteScopedItem.Kind, when: (Date) -> String) async throws -> [RemoteScopedItem] {
        switch kind {
        case .fact: return try await facts(when)
        case .vault: return try await vaults(when)
        case .credential: throw RemoteChannelError.invalidInput
        }
    }

    public func save(_ change: RemoteScopedChange) async throws {
        switch change.item.kind {
        case .fact: try await saveFact(change)
        case .vault: try await saveVault(change)
        case .credential: throw RemoteChannelError.invalidInput
        }
    }

    /// The repos the account's directory names, the ones hosts have written memory or vaults for: each one's name as Git
    /// spells it, by its key.
    public func repoLabels() async throws -> [String: String] { try await directory(in: vaultRows()).labels }

    private func facts(_ when: (Date) -> String) async throws -> [RemoteScopedItem] {
        let rows = try await validFacts()
        let repos = rows.contains { $0.scope == "repo" } ? try await directory(in: vaultRows()).names : [:]
        var items: [RemoteScopedItem] = []
        for row in rows {
            guard let place = place(row, repos), let text = try? opened(row) else {
                log("A fact couldn't be shown: \(row.id)")
                continue
            }
            // One that was moved or copied keeps the date it was first saved.
            let saved = await by(row.source_machine, when(Date(timeIntervalSince1970: TimeInterval(row.valid_at ?? row.created_at))))
            items.append(RemoteScopedItem(id: row.id, kind: .fact, name: text, detail: "Saved " + saved, scope: place))
        }
        return items
    }

    private func vaults(_ when: (Date) -> String) async throws -> [RemoteScopedItem] {
        let rows = try await vaultRows()
        let repos = rows.contains { $0.scope == "repo" } ? try await directory(in: rows).names : [:]
        var items: [RemoteScopedItem] = []
        for row in rows where !isDirectory(row) {
            guard let place = place(row, repos), let summary = try? opened(row) else {
                log("A vault couldn't be shown: \(row.vault_id)")
                continue
            }
            var detail = "No entries yet"
            if row.entries > 0 {
                detail = row.entries == 1 ? "1 entry" : "\(row.entries) entries"
                if let time = row.last_written_at.flatMap(Self.date) {
                    detail += " · last written " + (await by(row.last_writer, when(time)))
                }
            }
            let blank = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            items.append(RemoteScopedItem(id: row.vault_id, kind: .vault, name: blank ? Self.untitled : summary, detail: detail,
                scope: place))
        }
        return items
    }

    /// "by Truck on Dec 18", "on this Mac at 21:40", or "on Dec 18" for a device without a name.
    private func by(_ device: String?, _ time: String) async -> String {
        if device == http.device { return "on \(Self.here) \(time)" }
        guard let device, let name = await name(device) else { return time }
        return "by \(name) \(time)"
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// A row's scope for the page. nil for a repo that `repos` has no name for.
    private func place(_ row: some ScopedRow, _ repos: [String: String]) -> RemoteConnectionPlace? {
        switch row.scope {
        case "global": return RemoteConnectionPlace(scope: row.scope, id: nil)
        case "host": return RemoteConnectionPlace(scope: row.scope, id: row.host)
        case "project": return RemoteConnectionPlace(scope: row.scope, id: row.project)
        case "repo": return repos[row.repo].map { RemoteConnectionPlace(scope: row.scope, id: $0) }
        default: return nil
        }
    }

    /// The scope fields of a place. A repo's key joins the account's directory first when it isn't there, because the
    /// Station and the other devices see only its hash.
    private func fields(_ place: RemoteConnectionPlace?) async throws -> RowScopeData {
        switch (place?.scope, place?.id) {
        case ("global", _): return rowScopeGlobal()
        case ("host", let id?): return try rowScopeHost(atemId: id)
        case ("project", let id?): return try rowScopeProject(projectId: id)
        case ("repo", let repo?):
            let key = try sealing()
            let scope = try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo)
            let directory = try await directory(in: vaultRows())
            guard directory.names[scope.repo] == nil else { return scope }
            if let id = directory.ids.first {
                try await append(try repoDirectoryEntrySeal(kid: key.kid, accountKey: key.k, id: id, label: repo), to: id)
            } else {
                try await create(repoDirectorySummary(), in: rowScopeGlobal()) { id in
                    [try repoDirectoryEntrySeal(kid: key.kid, accountKey: key.k, id: id, label: repo)]
                }
            }
            return scope
        default: throw RemoteChannelError.invalidInput
        }
    }

    // MARK: - Keys

    private func sealing() throws -> AccountKey {
        guard let key = keys.first(where: { $0.kid == kid }) else { throw RemoteRowsError.missingKey }
        return key
    }

    /// Opens a text with the held key its own kid names. An empty one is sealed under none.
    private func open<Opened>(_ text: String, _ part: RemoteRowsError.Part, with read: (AccountKey) throws -> Opened) throws -> Opened {
        guard let named = text.isEmpty ? kid : try? fieldKid(text: text) else { throw RemoteRowsError.unreadable(part) }
        guard let key = keys.first(where: { $0.kid == named }) else { throw RemoteRowsError.missingKey }
        do { return try read(key) } catch { throw RemoteRowsError.unreadable(part) }
    }

    private func opened(_ row: FactRow) throws -> String {
        try open(row.content, .memory) { try factOpen(kid: $0.kid, accountKey: $0.k, id: row.id, content: row.content) }
    }

    private func opened(_ row: VaultRow) throws -> String {
        try open(row.summary, .vault) { try vaultSummaryOpen(kid: $0.kid, accountKey: $0.k, id: row.vault_id, text: row.summary) }
    }

    // MARK: - Facts

    /// Every row of a list that `keep` takes, a page at a time, in the Station's order.
    private func pages<Row: PagedRow>(_ path: String, limit: Int, rows: KeyPath<Page<Row>, [Row]?>,
        keep: (Row) -> Bool) async throws -> [Row] {
        var kept: [String: Row] = [:]
        var since: Int64 = 0
        while true {
            let page: Page<Row> = try decode(await http.call("GET", path, query: "&since=\(since)&limit=500", limit: limit, .memory),
                .memory)
            guard let rows = page[keyPath: rows] else { throw RemoteRowsError.invalidResponse(.memory) }
            // A row changed after an earlier page comes again.
            for row in rows { kept[row.key] = keep(row) ? row : nil }
            if rows.count < 500 { return kept.values.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) } }
            guard let last = rows.compactMap(\.seq).max(), last > since else { throw RemoteRowsError.invalidResponse(.memory) }
            since = last
        }
    }

    private func validFacts() async throws -> [FactRow] {
        try await pages("/api/memory", limit: 8 << 20, rows: \.memories) { $0.deleted != true && $0.invalid_at == nil }
    }

    private func fact(_ text: String, in scope: RowScopeData, confidence: String, agent: String, machine: String,
        validAt: Int64? = nil) throws -> FactRow {
        let key = try sealing(), id = UUID().uuidString.lowercased()
        let sealed = try factSeal(kid: key.kid, accountKey: key.k, id: id, scope: scope, content: text)
        return FactRow(id: id, scope: scope.scope, host: scope.host, project: scope.project, repo: scope.repo,
            content: sealed.content, content_hash: sealed.contentHash, confidence: confidence, source_agent: agent,
            source_machine: machine, created_at: seconds, valid_at: validAt)
    }

    private var seconds: Int64 { Int64(http.time() / 1_000) }

    /// The same fact as a new row of another scope.
    private func copy(_ row: FactRow, to scope: RowScopeData) throws -> FactRow {
        try fact(opened(row), in: scope, confidence: row.confidence, agent: row.source_agent, machine: row.source_machine,
            validAt: row.valid_at ?? row.created_at)
    }

    private func saveFact(_ change: RemoteScopedChange) async throws {
        let item = change.item
        func row() async throws -> FactRow {
            guard let row = try await validFacts().first(where: { $0.id == item.id }) else { throw RemoteCredentialStoreError.stale }
            return row
        }
        switch change.op {
        case .add:
            // "medium" is what `atem memory add` gives.
            let fact = try fact(item.name, in: await fields(item.scope), confidence: "medium", agent: "astation",
                machine: http.device)
            try await apply([FactOp(op: "add", memory: fact)])
        case .copy:
            let copy = try copy(await row(), to: await fields(change.to))
            try await apply([FactOp(op: "add", memory: copy)])
        case .move:
            let row = try await row()
            try await move([(row, copy(row, to: await fields(change.to)))])
        case .delete:
            try await apply([FactOp(op: "delete", id: item.id)])
        case .changeValue, .makeDefault: throw RemoteChannelError.invalidInput
        }
    }

    /// Stores each new row, then retires the old one of every one that is stored. The Station takes 64 changes and
    /// 2 MB at once.
    private func move(_ facts: [(old: FactRow, new: FactRow)]) async throws {
        var rest = facts[...]
        while !rest.isEmpty {
            var size = 0
            let some = rest.prefix(50).prefix { size += $0.new.content.utf8.count; return size <= 1 << 20 }
            let group = some.isEmpty ? rest.prefix(1) : some
            rest = rest.dropFirst(group.count)
            var retired: [FactOp] = [], failure: Error?
            for (fact, result) in zip(group, try await batch(group.map { FactOp(op: "add", memory: $0.new) })) {
                do { try check(result) } catch {
                    failure = failure ?? error
                    continue
                }
                // A `canonical_id` is the row that holds the same fact there already.
                let kept = result.canonical_id ?? fact.new.id
                if kept != fact.old.id {
                    retired.append(FactOp(op: "invalidate", id: fact.old.id, invalid_at: seconds, superseded_by: kept))
                }
            }
            if !retired.isEmpty { try await apply(retired) }
            if let failure { throw failure }
        }
    }

    private func batch(_ ops: [some Encodable], to path: String = "/api/memory/batch") async throws -> [BatchResults.Result] {
        try await batch(encode(["ops": ops]), of: ops.count, to: path)
    }

    private func batch(_ body: Data, of count: Int, to path: String) async throws -> [BatchResults.Result] {
        let answer: BatchResults = try decode(await http.call("POST", path, body: body, .memory), .memory)
        guard answer.results.count == count else { throw RemoteRowsError.invalidResponse(.memory) }
        return answer.results
    }

    private func apply(_ ops: [some Encodable], to path: String = "/api/memory/batch") async throws {
        for result in try await batch(ops, to: path) { try check(result) }
    }

    private func check(_ result: BatchResults.Result) throws {
        guard !result.ok else { return }
        guard let error = result.error else { throw RemoteRowsError.invalidResponse(.memory) }
        throw error == Self.outOfScope ? RemoteRowsError.outOfScope : .refused(.memory, error)
    }

    // MARK: - Vaults

    private func vaultRows() async throws -> [VaultRow] { try decode(await http.call("GET", "/api/vault", .vault), .vault) }

    private func path(_ vault: String) throws -> String {
        guard RemoteRecoveryKit.validID(vault) else { throw RemoteChannelError.invalidInput }
        return "/api/vault/" + vault
    }

    private func entries(of vault: String) async throws -> [String] {
        let rows: [VaultEntryRow] = try decode(await http.call("GET", path(vault), .vault), .vault)
        return rows.map(\.content)
    }

    /// The reserved Global vault that names the account's repos. There can be more than one.
    private func isDirectory(_ row: VaultRow) -> Bool { row.scope == "global" && (try? opened(row)) == repoDirectorySummary() }

    /// The directory vaults among `rows`, the repo keys they hold by hash, and the repos' labels by key.
    private func directory(in rows: [VaultRow]) async throws -> (ids: [String], names: [String: String], labels: [String: String]) {
        let ids = rows.filter(isDirectory).map(\.vault_id)
        var names: [String: String] = [:], labels: [String: String] = [:]
        for id in ids {
            let entries = try await entries(of: id)
            for key in keys {
                for label in try repoDirectoryRead(kid: key.kid, accountKey: key.k, id: id, entries: entries).names.values {
                    guard let repo = RemoteProjectRepo.key(label) else { continue }
                    // The core's rule within one read: the lesser of two spellings, which is the one with capitals.
                    labels[repo] = min(label, labels[repo] ?? label)
                }
            }
        }
        // While the account key changes, a row's hash can be under another key than the entry that names it.
        for repo in labels.keys {
            for key in keys { names[try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo).repo] = repo }
        }
        return (ids, names, labels)
    }

    private func append(_ sealed: String, to vault: String) async throws {
        try await http.call("POST", path(vault), body: encode(["text": sealed]), .vault)
    }

    private func delete(_ vault: String) async throws { try await http.call("DELETE", path(vault), .vault) }

    private func move(_ vault: String, to scope: RowScopeData) async throws {
        try await http.call("POST", path(vault) + "/scope", body: encode(Self.body(scope)), .vault)
    }

    /// A new vault with its `entries` sealed for it. What seals its texts is the id the Station gives, so they follow in
    /// calls of their own; when one fails, the vault goes again.
    private func create(_ summary: String, in scope: RowScopeData, entries: (_ id: String) throws -> [String] = { _ in [] }) async throws {
        let key = try sealing()
        let made: NewVault = try decode(await http.call("POST", "/api/vault",
            body: encode(Self.body(scope).merging(["summary": ""]) { first, _ in first }), .vault), .vault)
        let id = made.vault_id
        do {
            if !summary.isEmpty {
                let sealed = try vaultSummarySeal(kid: key.kid, accountKey: key.k, id: id, summary: summary)
                try await http.call("POST", path(id) + "/summary", body: encode(["text": sealed]), .vault)
            }
            for entry in try entries(id) { try await append(entry, to: id) }
        } catch {
            // In a task of its own, which a cancelled save doesn't stop.
            _ = try? await Task { try await delete(id) }.value
            throw error
        }
    }

    private func saveVault(_ change: RemoteScopedChange) async throws {
        let item = change.item
        do {
            switch change.op {
            case .add: try await create(item.name, in: await fields(item.scope))
            case .copy:
                // The page shows words of its own for a blank summary.
                guard let row = try await vaultRows().first(where: { $0.vault_id == item.id }) else {
                    throw RemoteCredentialStoreError.stale
                }
                let summary = try opened(row), key = try sealing()
                let texts = try await entries(of: item.id).map { text in
                    try open(text, .vault) { try vaultEntryOpen(kid: $0.kid, accountKey: $0.k, id: item.id, text: text) }
                }
                try await create(summary, in: await fields(change.to)) { id in
                    try texts.map { try vaultEntrySeal(kid: key.kid, accountKey: key.k, id: id, content: $0) }
                }
            case .move: try await move(item.id, to: await fields(change.to))
            case .delete: try await delete(item.id)
            case .changeValue, .makeDefault: throw RemoteChannelError.invalidInput
            }
        } catch RemoteRowsError.refused(.vault, "404") { throw RemoteCredentialStoreError.stale }
    }

    // MARK: - Delete Project

    /// Moves everything in a project to Global: its valid facts, its vaults and its skills. What is sealed for its scope
    /// is opened before anything moves; a vault isn't, so it moves unopened. When it throws, what has moved stays in Global, and doing it again moves the rest.
    public func moveToGlobal(project: String) async throws {
        do {
            let old = try rowScopeProject(projectId: project), global = rowScopeGlobal()
            let facts = try await validFacts().filter { $0.fields == old }.map { (old: $0, new: try copy($0, to: global)) }
            let vaults = try await vaultRows().filter { $0.fields == old }
            let skills = try await skills(from: old, to: global)
            try await move(facts)
            for vault in vaults { try await move(vault.vault_id, to: global) }
            for skill in skills {
                // A skill can be 16 MB, which is all the Station takes at once.
                try await apply([SkillPush(skill: skill, base_version: skill.version - 1)], to: "/api/skills/batch")
                try await apply([Self.body(old).merging(["op": "delete", "name": skill.name]) { $1 }], to: "/api/skills/batch")
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw RemoteRowsError.notMoved(error.localizedDescription)
        }
    }

    /// Each skill of one scope at its highest version, sealed as the next version of that name in another.
    private func skills(from old: RowScopeData, to new: RowScopeData) async throws -> [SkillRow] {
        let rows: [SkillRow] = try await pages("/api/skills", limit: 32 << 20, rows: \.skills) { [old, new].contains($0.fields) }
        let newest = Dictionary(grouping: rows.filter { $0.fields == old }, by: \.name).values
            .compactMap { $0.max { $0.version < $1.version } }
        let key = try sealing()
        return try newest.filter { $0.deleted != true }.sorted { $0.name < $1.name }.map { row in
            let files = try open(row.files.keys.first ?? "", .memory) {
                try skillOpen(kid: $0.kid, accountKey: $0.k, scope: old, name: row.name, version: row.version, files: row.files)
            }
            let version = (rows.filter { $0.fields == new && $0.name == row.name }.map(\.version).max() ?? 0) + 1
            let sealed = try skillSeal(kid: key.kid, accountKey: key.k, scope: new, name: row.name, version: version, files: files)
            return SkillRow(scope: new.scope, host: new.host, project: new.project, repo: new.repo, name: row.name, version: version,
                files: sealed.files, files_encoding: "e1-text", content_hash: sealed.contentHash, source_agent: row.source_agent,
                source_machine: row.source_machine, created_at: seconds)
        }
    }

    // MARK: - A new account key

    private typealias Sealed = (left: [UnreadableRow], changed: Bool)

    /// Seals again, under the account key the list names now, every row that is still under an older one of `listed`, and
    /// answers how many nobody can seal. When there are at most `deleting`, they are deleted instead. No key in `retired`
    /// opens anything: a removed device may hold it, and hosts would trust what it forged once it is under the new key.
    public func sealAgain(listed: [String], retired: Set<String>, deleting most: Int = 0) async throws -> Int {
        let older = Set(listed.filter { $0 != kid })
        guard !older.isEmpty else { return 0 }
        let usable = try listed.filter { !retired.contains($0) }.map { kid in
            guard let key = keys.first(where: { $0.kid == kid }) else { throw RemoteRowsError.missingKey }
            return key
        }
        let store = RemoteRowsStore(http, keys: usable, kid: kid, name: name, log: log)
        let key = try store.sealing()
        var left = try await store.sealAll(under: older, key), live = left.filter { !$0.deleted }
        if !live.isEmpty, live.count <= most {
            try await delete(live)
            // What is deleted now still has its repo's hash.
            left = try await store.sealAll(under: older, key)
            live = left.filter { !$0.deleted }
        }
        // Not before: a host that can name the repo of a skill's live versions would bring them back without the deleted one.
        if live.isEmpty { try await move(left) }
        return live.count
    }

    private func sealAll(under older: Set<String>, _ key: AccountKey) async throws -> [UnreadableRow] {
        let names = try await Array(directory(in: vaultRows()).labels.values)
        return try await settled(.memory) { try await sealFacts(under: older, key, names) }
            + settled(.memory) { try await sealSkills(under: older, key, names) }
            + settled(.vault) { try await sealVaults(under: older, key.kid, names) }
    }

    /// Reads and seals the rows of a kind once more while one of them changed meanwhile.
    private func settled(_ part: RemoteRowsError.Part, _ seal: () async throws -> Sealed) async throws -> [UnreadableRow] {
        for _ in 0..<3 {
            let (left, changed) = try await seal()
            if !changed { return left }
        }
        throw RemoteRowsError.unavailable(part)
    }

    /// Whether a sealed text or a keyed hash is under one of `kids`.
    private static func kid(_ text: String, in kids: Set<String>) -> Bool {
        let parts = text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 && ["e1", "h1"].contains(parts[0]) && kids.contains(String(parts[1]))
    }

    /// nil for a row that doesn't open.
    private func resealed(_ reseal: () throws -> ResealedRowData) throws -> ResealedRowData? {
        do { return try reseal() } catch AtemError.Field(let code, _) where !["bad_key", "key_conflict"].contains(code) { return nil }
    }

    /// Sends what replaces each row. `seal` gives it with what the row is when nobody can seal it.
    private func rewrite<Row>(_ rows: [Row], at path: String, most: Int, bytes: Int,
        seal: (Row) throws -> (unreadable: UnreadableRow, sealed: ResealedRowData?)) async throws -> Sealed {
        var left: [UnreadableRow] = [], changed = false
        var ops: [String] = []
        for row in rows {
            let (unreadable, sealed) = try seal(row)
            switch sealed {
            case .rewrite(let body)?: ops.append(body)
            case .unchanged?: break
            case .unnamedRepo?, nil: left.append(unreadable)
            }
        }
        for group in Self.groups(ops, most: most, bytes: bytes, size: \.utf8.count) {
            let body = Data(#"{"ops":[\#(group.joined(separator: ","))]}"#.utf8)
            for result in try await batch(body, of: group.count, to: path) where !result.ok {
                if result.error == nil { changed = true } else { try check(result) }
            }
        }
        return (left, changed)
    }

    private static func groups<One>(_ all: [One], most: Int, bytes: Int = .max, size: (One) -> Int = { _ in 0 }) -> [[One]] {
        var groups: [[One]] = [], total = 0
        for one in all {
            let size = size(one)
            if groups.isEmpty || groups[groups.count - 1].count == most || total + size > bytes {
                groups.append([])
                total = 0
            }
            groups[groups.count - 1].append(one)
            total += size
        }
        return groups
    }

    private func sealFacts(under older: Set<String>, _ key: AccountKey, _ names: [String]) async throws -> Sealed {
        let rows: [FactRow] = try await pages("/api/memory", limit: 8 << 20, rows: \.memories) { row in
            [row.repo, row.content, row.content_hash].contains { Self.kid($0, in: older) }
        }
        return try await rewrite(rows, at: "/api/memory/batch", most: 50, bytes: 1 << 20) { row in
            (row.deleted == true ? try .deletedFact(FactMove(id: row.id, repo: standIn(row.repo, key)))
                : .fact(FactOp(op: "delete", id: row.id)),
                try resealed {
                    try factReseal(keys: keys, kid: key.kid, repoKeys: names, row: StoredFactData(id: row.id,
                        scope: row.fields, content: row.content, contentHash: row.content_hash))
                })
        }
    }

    private func sealSkills(under older: Set<String>, _ key: AccountKey, _ names: [String]) async throws -> Sealed {
        let rows: [SkillRow] = try await pages("/api/skills", limit: 32 << 20, rows: \.skills) { row in
            ([row.repo, row.content_hash] + row.files.keys + row.files.values).contains { Self.kid($0, in: older) }
        }
        return try await rewrite(rows, at: "/api/skills/batch", most: 16, bytes: 8 << 20) { row in
            (row.deleted == true
                ? try .deletedSkill(SkillMove(scope: row.scope, host: row.host, project: row.project, old_repo: row.repo,
                    repo: standIn(row.repo, key), name: row.name, version: row.version))
                : .skill(SkillPurge(scope: row.scope, host: row.host, project: row.project, repo: row.repo, name: row.name,
                    versions: [row.version])),
                try resealed {
                    try skillReseal(keys: keys, kid: key.kid, repoKeys: names, row: StoredSkillData(scope: row.fields,
                        name: row.name, version: row.version, files: row.files, contentHash: row.content_hash))
                })
        }
    }

    /// A vault goes in parts when its history is too large for one call: in the history's order, one part after the other,
    /// each with the summary the Station has just before it.
    private func sealVaults(under older: Set<String>, _ kid: String, _ names: [String]) async throws -> Sealed {
        var left: [UnreadableRow] = [], changed = false
        for row in try await vaultRows() {
            do {
                let history: [VaultEntryRow] = try decode(await http.call("GET", path(row.vault_id), query: "&history=true",
                    limit: 64 << 20, .vault), .vault)
                let entries = history.filter { Self.kid($0.content, in: older) }
                    .map { StoredVaultEntryData(entryNo: $0.entry_no, version: $0.version, content: $0.content) }
                guard !entries.isEmpty || [row.repo, row.summary].contains(where: { Self.kid($0, in: older) }) else { continue }
                let parts = Self.groups(entries, most: .max, bytes: 8 << 20) { $0.content.utf8.count }
                for part in parts.isEmpty ? [[]] : parts {
                    guard let now = try await vaultRows().first(where: { $0.vault_id == row.vault_id }) else { break }
                    let sealed = try resealed {
                        try vaultReseal(keys: keys, kid: kid, repoKeys: names, row: StoredVaultData(id: row.vault_id,
                            scope: now.fields, summary: now.summary, entries: part))
                    }
                    if case .rewrite(let body)? = sealed {
                        try await http.call("POST", path(row.vault_id) + "/encryption", body: Data(body.utf8), .vault)
                    } else if sealed != .unchanged {
                        left.append(.vault(row.vault_id))
                        break
                    }
                }
            } catch RemoteRowsError.refused(.vault, let status) where ["404", "409"].contains(status) { changed = true }
        }
        return (left, changed)
    }

    private func delete(_ rows: [UnreadableRow]) async throws {
        var facts: [FactOp] = [], skills: [SkillPurge] = []
        for row in rows {
            switch row {
            case .fact(let op): facts.append(op)
            case .skill(let op): skills.append(op)
            case .vault(let id): do { try await delete(id) } catch RemoteRowsError.refused(.vault, "404") {}
            case .deletedFact, .deletedSkill: break
            }
        }
        for group in Self.groups(facts, most: 50) { try await apply(group) }
        for group in Self.groups(skills, most: 16) { try await apply(group, to: "/api/skills/batch") }
    }

    /// The hash, under the new key, of a name that no repo has: one for each repo without a name.
    private func standIn(_ repo: String, _ key: AccountKey) throws -> String {
        try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: "deleted.invalid/" + (repo.split(separator: ".").last ?? "")).repo
    }

    /// Puts the hash of its stand-in on each deleted row, or its older one would hold back `on` for ever.
    private func move(_ rows: [UnreadableRow]) async throws {
        var facts: [FactMove] = [], skills: [SkillMove] = []
        for row in rows {
            switch row {
            case .deletedFact(let op): facts.append(op)
            case .deletedSkill(let op): skills.append(op)
            case .fact, .skill, .vault: break
            }
        }
        for group in Self.groups(facts, most: 50) { try await apply(group) }
        for group in Self.groups(skills, most: 16) { try await apply(group, to: "/api/skills/batch") }
    }

    // MARK: - JSON

    private static func body(_ scope: RowScopeData) -> [String: String] {
        ["scope": scope.scope, "host": scope.host, "project": scope.project, "repo": scope.repo]
    }

    private func encode(_ body: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        // Base64 with escaped slashes would make a large skill larger than the Station takes.
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(body)
    }

    private func decode<Answer: Decodable>(_ data: Data, _ part: RemoteRowsError.Part) throws -> Answer {
        do { return try JSONDecoder().decode(Answer.self, from: data) } catch { throw RemoteRowsError.invalidResponse(part) }
    }
}

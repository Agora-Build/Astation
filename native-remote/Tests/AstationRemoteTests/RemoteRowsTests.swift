import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// A Station that keeps memory, skills and vaults as relay-server/README.md says, and takes only calls that
/// `device` signed as they were sent.
final class RowsStation: @unchecked Sendable {
    typealias Row = [String: Any]

    let device: String
    let genesis: String
    /// The device's public signing key.
    let key: PublicKeyData
    var facts: [Row] = []
    var skills: [Row] = []
    var vaults: [Row] = []
    var entries: [String: [String]] = [:]
    /// Projects that aren't on the device list any more.
    var gone: Set<String> = []
    /// Answers a call in the Station's place.
    var answer: ((_ call: String, _ body: Row) -> (Int, Row)?)?
    /// Every call as "METHOD /path", without the query string both sides sign.
    private(set) var calls: [String] = []
    /// The paging part of each memory and skills read.
    private(set) var pages: [String] = []
    /// Every change the Station got, by its `op`.
    private(set) var ops: [Row] = []
    /// The body of every vault that was sealed again.
    private(set) var rewrites: [Row] = []
    private(set) var refused = 0
    private var seq = 0

    init(device: String = "dev-mac", genesis: String, key: PublicKeyData) {
        self.device = device
        self.genesis = genesis
        self.key = key
    }

    func next() -> Int {
        seq += 1
        return seq
    }

    func forget() {
        calls = []
        ops = []
        rewrites = []
    }

    static func same(_ one: Row, _ other: Row) -> Bool {
        ["scope", "host", "project", "repo"].allSatisfy { one[$0] as? String == other[$0] as? String }
    }

    static func row(_ scope: RowScopeData) -> Row {
        ["scope": scope.scope, "host": scope.host, "project": scope.project, "repo": scope.repo]
    }

    func take(_ request: URLRequest) throws -> (Int, Data) {
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        let method = try XCTUnwrap(request.httpMethod), query = parts.percentEncodedQuery ?? "", data = bodyData(request)
        let input = try RemoteRowsRequest.input(device: device, genesis: genesis, method: method,
            path: parts.percentEncodedPath + "?" + query, body: data,
            time: XCTUnwrap(UInt64(request.value(forHTTPHeaderField: "Astation-Device-Time") ?? "")))
        guard query.hasPrefix("id=\(device)&genesis=\(genesis)"),
              (try? RemoteManagerAccessRequest.verify(key: key,
                  sig: request.value(forHTTPHeaderField: "Astation-Device-Signature") ?? "", input: input)) != nil else {
            refused += 1
            return (403, Data())
        }
        let call = method + " " + parts.percentEncodedPath
        calls.append(call)
        let body = data.isEmpty ? [:] : try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        if let (status, answer) = answer?(call, body) { return (status, try JSONSerialization.data(withJSONObject: answer)) }
        let value = try take(call, body, page: String(query.dropFirst("id=\(device)&genesis=\(genesis)".count)))
        guard let value else { return (404, Data(#"{"error":"vault not found"}"#.utf8)) }
        if let refusal = value as? Refusal { return (403, Data(#"{"error":"\#(refusal.why)"}"#.utf8)) }
        return (200, try JSONSerialization.data(withJSONObject: value))
    }

    private struct Refusal { let why: String }

    private func take(_ call: String, _ body: Row, page: String) throws -> Any? {
        switch call {
        case "GET /api/memory", "GET /api/skills":
            pages.append(page)
            let since = Int(page.components(separatedBy: "&since=").last!.prefix { $0.isNumber }) ?? 0
            let list = call == "GET /api/memory" ? facts : skills
            let rows = list.sorted { ($0["seq"] as! Int) < ($1["seq"] as! Int) }.filter { ($0["seq"] as! Int) > since }.prefix(500)
            return [call == "GET /api/memory" ? "memories" : "skills": Array(rows)]
        case "POST /api/memory/batch", "POST /api/skills/batch":
            let batch = body["ops"] as! [Row]
            XCTAssertLessThanOrEqual(batch.count, call == "POST /api/memory/batch" ? 64 : 16)
            ops += batch
            return ["results": batch.map(call == "POST /api/memory/batch" ? change : changeSkill)]
        case "GET /api/vault": return vaults
        case "POST /api/vault":
            guard !gone.contains(body["project"] as! String) else { return Refusal(why: "out of scope") }
            let id = "v-made\(next())"
            vaults.append(body.merging(["vault_id": id, "entries": 0, "last_writer": NSNull(), "last_written_at": NSNull()]) { $1 })
            return ["vault_id": id]
        default:
            let parts = call.components(separatedBy: "/")
            let id = parts[3]
            guard let index = vaults.firstIndex(where: { $0["vault_id"] as? String == id }) else { return nil }
            switch (call.prefix { $0 != " " }, parts.dropFirst(4).first) {
            case ("GET", nil):
                return (entries[id] ?? []).enumerated().map { ["seq": $0 + 1, "entry_no": $0 + 1, "version": 1, "kind": "append",
                    "writer_id": "dev-1", "content": $1, "created_at": "2026-12-18T10:00:00Z"] as Row }
            case ("POST", nil): entries[id, default: []].append(body["text"] as! String)
            case ("POST", "summary"): vaults[index]["summary"] = body["text"]
            case ("POST", "encryption"):
                rewrites.append(body)
                for key in ["summary", "repo"] { vaults[index][key] = body[key] ?? vaults[index][key] }
                for entry in body["entries"] as! [Row] { entries[id]![entry["entry_no"] as! Int - 1] = entry["content"] as! String }
            case ("POST", "scope"):
                guard !gone.contains(body["project"] as! String) else { return Refusal(why: "out of scope") }
                vaults[index].merge(body) { $1 }
            case ("DELETE", nil):
                vaults.remove(at: index)
                entries[id] = nil
            default: return nil
            }
            return Row()
        }
    }

    private func change(_ op: Row) -> Row {
        func failed(_ why: String) -> Row { ["ok": false, "error": why] }
        switch op["op"] as? String {
        case "add":
            var row = op["memory"] as! Row
            if gone.contains(row["project"] as! String) { return failed("out of scope") }
            let same = facts.first {
                $0["deleted"] as? Bool != true && !($0["invalid_at"] is Int) && $0["content_hash"] as? String == row["content_hash"] as? String
                    && Self.same($0, row)
            }
            if let same { return ["ok": true, "id": row["id"]!, "seq": same["seq"]!, "canonical_id": same["id"]!] }
            row["seq"] = next()
            row["deleted"] = false
            facts.append(row)
            return ["ok": true, "id": row["id"]!, "seq": row["seq"]!]
        case let kind? where kind == "invalidate" || kind == "delete":
            guard let index = facts.firstIndex(where: { $0["id"] as? String == op["id"] as? String }) else {
                return ["ok": true, "id": op["id"]!, "seq": 0]
            }
            if kind == "delete" { facts[index]["deleted"] = true } else {
                facts[index]["invalid_at"] = op["invalid_at"]
                facts[index]["superseded_by"] = op["superseded_by"]
            }
            if kind == "delete" { facts[index].merge(["content": "", "content_hash": ""]) { $1 } }
            facts[index]["seq"] = next()
            return ["ok": true, "id": op["id"]!, "seq": facts[index]["seq"]!]
        case "rewrite":
            guard let index = facts.firstIndex(where: { $0["id"] as? String == op["id"] as? String }) else {
                return ["ok": false, "id": op["id"]!, "seq": 0]
            }
            facts[index].merge(op.filter { ["repo", "content", "content_hash"].contains($0.key) }.merging(["seq": next()]) { $1 }) { $1 }
            return ["ok": true, "id": op["id"]!, "seq": seq]
        default: return failed("unknown op")
        }
    }

    private func changeSkill(_ op: Row) -> Row {
        let skill = op["skill"] as? Row ?? op
        if ["purge", "rewrite"].contains(op["op"] as? String) {
            let numbers = op["versions"] as? [Int] ?? [op["version"] as! Int]
            let stored = op.merging(["repo": op["old_repo"] ?? op["repo"]!]) { $1 }
            func index(of row: Row, _ version: Int) -> Int? {
                skills.firstIndex { $0["name"] as? String == op["name"] as? String && Self.same($0, row) && $0["version"] as? Int == version }
            }
            for number in numbers {
                guard let old = index(of: stored, number) else { return ["ok": false, "version": number, "seq": 0] }
                if op["op"] as? String == "purge" {
                    skills[old].merge(["files": Row(), "content_hash": "", "deleted": true, "seq": next()]) { $1 }
                } else {
                    skills[old].merge(["repo": op["repo"]!, "files": op["files"]!, "content_hash": op["content_hash"]!, "seq": next()]) { $1 }
                }
            }
            return ["ok": true, "seq": seq]
        }
        let versions = skills.filter { $0["name"] as? String == skill["name"] as? String && Self.same($0, skill) }
        let latest = versions.map { $0["version"] as! Int }.max() ?? 0
        if op["op"] as? String == "push" {
            guard skill["files_encoding"] as? String == "e1-text" else { return ["ok": false, "error": "invalid skill"] }
            guard op["base_version"] as? Int == latest, skill["version"] as? Int == latest + 1 else {
                return ["ok": false, "error": "version_conflict"]
            }
            skills.append(skill.merging(["seq": next(), "deleted": false]) { $1 })
        } else {
            skills.append(skill.merging(["seq": next(), "deleted": true, "version": latest + 1, "files": Row(), "content_hash": "",
                "source_agent": "", "source_machine": "", "created_at": 1]) { $1 })
        }
        return ["ok": true, "version": latest + 1, "seq": seq]
    }

    // MARK: - Rows sealed as another device left them

    @discardableResult
    func fact(_ text: String, in scope: RowScopeData, key: AccountKey, machine: String = "dev-1", at created: Int = 1_798_000_000) throws
        -> String {
        let id = "mem_\(next())", sealed = try factSeal(kid: key.kid, accountKey: key.k, id: id, scope: scope, content: text)
        facts.append(Self.row(scope).merging(["id": id, "content": sealed.content, "content_hash": sealed.contentHash,
            "confidence": "high", "source_agent": "codex", "source_machine": machine, "created_at": created, "deleted": false,
            "deleted_at": NSNull(), "valid_at": NSNull(), "invalid_at": NSNull(), "superseded_by": NSNull(), "seq": seq]) { $1 })
        return id
    }

    @discardableResult
    func vault(_ summary: String, in scope: RowScopeData, entries texts: [String] = [], key: AccountKey, writer: String? = nil,
        written: String? = nil) throws -> String {
        let id = "v-kept\(next())"
        vaults.append(Self.row(scope).merging(["vault_id": id,
            "summary": try vaultSummarySeal(kid: key.kid, accountKey: key.k, id: id, summary: summary), "entries": texts.count,
            "last_writer": writer as Any? ?? NSNull(), "last_written_at": written as Any? ?? NSNull()]) { $1 })
        entries[id] = try texts.map { try vaultEntrySeal(kid: key.kid, accountKey: key.k, id: id, content: $0) }
        return id
    }

    /// A reserved vault that names `repos`.
    @discardableResult
    func directory(_ repos: [String], key: AccountKey) throws -> String {
        let id = try vault(repoDirectorySummary(), in: rowScopeGlobal(), key: key)
        entries[id] = try repos.map { try repoDirectoryEntrySeal(kid: key.kid, accountKey: key.k, id: id, label: $0) }
        return id
    }

    @discardableResult
    func skill(_ name: String, version: Int, in scope: RowScopeData, files: [String: String], key: AccountKey, deleted: Bool = false)
        throws -> Row {
        let sealed = try skillSeal(kid: key.kid, accountKey: key.k, scope: scope, name: name, version: UInt64(version),
            files: files.map { SkillFileData(path: $0.key, bytes: Data($0.value.utf8)) })
        let row = Self.row(scope).merging(["name": name, "version": version, "files": deleted ? [:] : sealed.files,
            "files_encoding": "e1-text", "content_hash": sealed.contentHash, "source_agent": "codex", "source_machine": "dev-1",
            "created_at": 1_798_000_000, "deleted": deleted, "seq": next()]) { $1 }
        skills.append(row)
        return row
    }

    // MARK: - What it holds now, opened

    /// The kids that the hashes and texts of its rows name.
    var kids: Set<String> {
        let files = skills.flatMap { ($0["files"] as! [String: String]).flatMap { [$0.key, $0.value] } }
        let texts = (facts + skills).flatMap { [$0["repo"], $0["content"], $0["content_hash"]] }
            + vaults.flatMap { [$0["repo"], $0["summary"]] }
        return Set((texts.compactMap { $0 as? String } + files + entries.values.flatMap { $0 })
            .filter { !$0.isEmpty }.map { String($0.split(separator: ".")[1]) })
    }

    func opened(_ keys: [AccountKey]) throws -> [(text: String, scope: String)] {
        try facts.filter { $0["deleted"] as? Bool != true && !($0["invalid_at"] is Int) }.map { row in
            let content = row["content"] as! String, kid = try fieldKid(text: content)
            let key = try XCTUnwrap(keys.first { $0.kid == kid })
            return (try factOpen(kid: kid, accountKey: key.k, id: row["id"] as! String, content: content), row["scope"] as! String)
        }
    }

    func summary(_ row: Row, key: AccountKey) throws -> String {
        try vaultSummaryOpen(kid: key.kid, accountKey: key.k, id: row["vault_id"] as! String, text: row["summary"] as! String)
    }

    func texts(_ id: String, key: AccountKey) throws -> [String] {
        try (entries[id] ?? []).map { try vaultEntryOpen(kid: key.kid, accountKey: key.k, id: id, text: $0) }
    }
}

/// Memory and vaults on the Station, as both apps' pages read and save them.
final class RemoteRowsTests: XCTestCase {
    private let host = "rows.station.invalid"
    private let genesis = String(repeating: "12", count: 32)
    private let project = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private let repo = "github.com/agora-build/atem"
    /// As Git spells it.
    private let label = "github.com/Agora-Build/Atem"
    private let key = AccountKey(kid: "0123abcd", k: Data(repeating: 0x55, count: 32))
    private let old = AccountKey(kid: "4567cdef", k: Data(repeating: 0x66, count: 32))
    private let signer = P256.Signing.PrivateKey()
    private let now: UInt64 = 1_798_761_600_000
    private lazy var station = RowsStation(genesis: genesis, key: PublicKeyData(alg: .p256, raw: signer.publicKey.x963Representation))
    private var logged: [String] = []

    private func http(limit: Int? = nil, answer: RecoveryHTTPStub.Handler? = nil, token: String = "synthetic-test-token") throws
        -> RemoteRowsHTTP {
        RecoveryHTTPStub.install(host: host, handler: answer ?? station.take)
        addTeardownBlock { [host] in RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteRowsHTTP(relayURL: "wss://\(host)/ws", configuration: config, device: station.device, genesis: genesis,
            time: { [now] in now }, sign: { [signer] in try signer.signature(for: $0).rawRepresentation }, accessToken: { token })
    }

    private func store(keys: [AccountKey]? = nil, kid: String? = nil, answer: RecoveryHTTPStub.Handler? = nil) throws -> RemoteRowsStore {
        RemoteRowsStore(try http(answer: answer), keys: keys ?? [key, old], kid: kid ?? key.kid,
            name: { ["dev-1": "Genie", "dev-2": "Truck"][$0] }, log: { self.logged.append($0) })
    }

    private func items(_ kind: RemoteScopedItem.Kind, _ store: RemoteRowsStore? = nil) async throws -> [RemoteScopedItem] {
        try await (store ?? self.store()).items(kind) { "at \(Int($0.timeIntervalSince1970))" }
    }

    private func save(_ op: RemoteScopedChange.Op, _ item: RemoteScopedItem, to place: RemoteConnectionPlace? = nil) async throws {
        try await store().save(RemoteScopedChange(op: op, item: item, to: place))
    }

    private func item(_ kind: RemoteScopedItem.Kind, _ name: String, in scope: RemoteConnectionPlace, id: String = "") -> RemoteScopedItem {
        RemoteScopedItem(id: id, kind: kind, name: name, scope: scope)
    }

    private func thrown<T>(_ body: () async throws -> T) async -> Error? {
        do { _ = try await body(); return nil } catch { return error }
    }

    private let global = RemoteConnectionPlace(scope: "global", id: nil)
    private var inProject: RemoteConnectionPlace { RemoteConnectionPlace(scope: "project", id: project) }
    private var inRepo: RemoteConnectionPlace { RemoteConnectionPlace(scope: "repo", id: repo) }

    // MARK: - The calls

    func testEveryCallIsSignedAsItIsSent() async throws {
        let target = "/api/vault/v-1/scope", seen = Seen()
        let http = try http { request in
            seen.requests.append(request)
            return (200, Data("{}".utf8))
        }
        try await http.call("POST", target, body: Data(#"{"scope":"global"}"#.utf8), .vault)
        try await http.call("GET", "/api/memory", query: "&since=0&limit=500", .memory)
        try await http.call("DELETE", "/api/vault/v-1", .vault)

        let sent = [("POST", target, "", #"{"scope":"global"}"#), ("GET", "/api/memory", "&since=0&limit=500", ""),
            ("DELETE", "/api/vault/v-1", "", "")]
        XCTAssertEqual(seen.requests.count, sent.count)
        for (request, (method, path, query, body)) in zip(seen.requests, sent) {
            let signed = "\(path)?id=dev-mac&genesis=\(genesis)\(query)"
            XCTAssertEqual(request.httpMethod, method)
            XCTAssertEqual(request.url?.absoluteString, "https://\(host)\(signed)")
            XCTAssertEqual(bodyData(request), Data(body.utf8))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Astation-Device-Time"), "1798761600000")
            let input = try RemoteRowsRequest.input(device: "dev-mac", genesis: genesis, method: method, path: signed,
                body: Data(body.utf8), time: now)
            XCTAssertNoThrow(try RemoteManagerAccessRequest.verify(
                key: PublicKeyData(alg: .p256, raw: signer.publicKey.x963Representation),
                sig: XCTUnwrap(request.value(forHTTPHeaderField: "Astation-Device-Signature")), input: input), method)
        }
    }

    private final class Seen: @unchecked Sendable { var requests: [URLRequest] = [] }

    func testEachRefusalIsItsOwnError() async throws {
        let answers: [(Int, String, RemoteRowsError)] = [
            (401, #"{"error":"account login required"}"#, .unauthorized),
            (403, #"{"error":"out of scope"}"#, .outOfScope),
            (403, #"{"error":"this login's device list doesn't name this device"}"#, .refused(.vault, "403")),
            (409, #"{"error":"words"}"#, .refused(.vault, "409")), (503, "", .unavailable(.vault)),
            (204, "", .invalidResponse(.vault)), (302, "", .invalidResponse(.vault))
        ]
        for (status, body, expected) in answers {
            let http = try http { _ in (status, Data(body.utf8)) }
            let error = await thrown { try await http.call("GET", "/api/vault", .vault) }
            XCTAssertEqual(error as? RemoteRowsError, expected, "\(status)")
        }
        var error = await thrown { try await self.http { _ in throw URLError(.notConnectedToInternet) }.call("GET", "/api/memory", .memory) }
        XCTAssertEqual(error as? RemoteRowsError, .unavailable(.memory))
        error = await thrown { try await self.http { _ in (200, Data(count: 9)) }.call("GET", "/api/memory", limit: 8, .memory) }
        XCTAssertEqual(error as? RemoteRowsError, .invalidResponse(.memory), "larger than the call takes")
        error = await thrown { try await self.http(token: "two words").call("GET", "/api/vault", .vault) }
        XCTAssertEqual(error as? RemoteRowsError, .unauthorized)
        error = await thrown { try await self.items(.fact, self.store { _ in (200, Data(#"{"skills":[]}"#.utf8)) }) }
        XCTAssertEqual(error as? RemoteRowsError, .invalidResponse(.memory))

        for url in ["http://station.invalid", "https://user:pass@station.invalid"] {
            XCTAssertThrowsError(try RemoteRowsHTTP(relayURL: url, device: "dev-mac", genesis: genesis, sign: { $0 }, accessToken: { "t" })) {
                XCTAssertEqual($0 as? RemoteRowsError, .insecureURL)
            }
        }
        XCTAssertThrowsError(try RemoteRowsHTTP(relayURL: "https://\(host)", device: "dev-mac&id=dev-1", genesis: genesis, sign: { $0 },
            accessToken: { "t" }), "an id that would change the signed path")
    }

    // MARK: - Facts

    func testFactsAreReadAPageAtATime() async throws {
        for index in 1...501 { try station.fact("Fact \(index)", in: rowScopeGlobal(), key: key) }
        // Deleted while the first page was on its way: it comes again on the second.
        var first = true
        station.answer = { [station] _, _ in
            guard first else { return nil }
            first = false
            let page = Array(station.facts.prefix(500))
            station.facts[0]["deleted"] = true
            station.facts[0]["seq"] = station.next()
            return (200, ["memories": page])
        }
        let facts = try await items(.fact)
        XCTAssertEqual(facts.map(\.name), (2...501).map { "Fact \($0)" })
        XCTAssertEqual(station.calls, ["GET /api/memory", "GET /api/memory"])
        XCTAssertEqual(station.pages, ["&since=500&limit=500"], "after the highest seq of the page before")
        XCTAssertEqual(station.refused, 0)

        // A Station that gives the same page again would never end the read.
        let page = Array(station.facts.dropFirst().prefix(500))
        station.answer = { _, _ in (200, ["memories": page]) }
        let error = await thrown { try await self.items(.fact) }
        XCTAssertEqual(error as? RemoteRowsError, .invalidResponse(.memory))
    }

    func testAFactShowsItsTextScopeAndWhoSavedIt() async throws {
        let inRepo = try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo)
        try station.directory([label], key: key)
        let ids = [
            try station.fact("Station listens on 3000", in: rowScopeGlobal(), key: key, machine: "dev-2", at: 100),
            try station.fact("Builds need Java 17", in: rowScopeHost(atemId: "dev-1"), key: old, machine: station.device, at: 200),
            try station.fact("Deploy on Friday", in: rowScopeProject(projectId: project), key: key, machine: "dev-9", at: 300),
            try station.fact("Vectors live in testdata", in: inRepo, key: key, at: 400)
        ]
        let retired = try station.fact("Was so", in: rowScopeGlobal(), key: key)
        station.facts[station.facts.firstIndex { $0["id"] as? String == retired }!]["invalid_at"] = 500

        let facts = try await items(.fact)
        XCTAssertEqual(facts, [
            RemoteScopedItem(id: ids[0], kind: .fact, name: "Station listens on 3000", detail: "Saved by Truck at 100", scope: global),
            RemoteScopedItem(id: ids[1], kind: .fact, name: "Builds need Java 17", detail: "Saved on this Mac at 200",
                scope: RemoteConnectionPlace(scope: "host", id: "dev-1")),
            RemoteScopedItem(id: ids[2], kind: .fact, name: "Deploy on Friday", detail: "Saved at 300", scope: inProject),
            RemoteScopedItem(id: ids[3], kind: .fact, name: "Vectors live in testdata", detail: "Saved by Genie at 400", scope: self.inRepo)
        ])
        XCTAssertEqual(logged, [])
    }

    func testTheDirectoryNamesTheReposAsGitSpellsThem() async throws {
        var labels = try await store().repoLabels()
        XCTAssertEqual(labels, [:])
        // The name with capitals counts, in whichever vault it is and under whichever key.
        try station.directory([repo, "github.com/Agora-Build/dialf"], key: key)
        try station.directory([label, "github.com/agora-build/dialf"], key: old)
        try station.directory([repo, "github.com/agora-build/vox"], key: key)
        labels = try await store().repoLabels()
        XCTAssertEqual(labels, [repo: label, "github.com/agora-build/dialf": "github.com/Agora-Build/dialf",
            "github.com/agora-build/vox": "github.com/agora-build/vox"])
    }

    func testAFactSavedInANamedRepoKeepsItsKeyAndItsName() async throws {
        let directory = try station.directory([label], key: key)
        try await save(.add, item(.fact, "One", in: inRepo))
        XCTAssertEqual(station.facts.last?["repo"] as? String, try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo).repo)
        XCTAssertEqual(station.entries[directory]?.count, 1, "its key isn't written beside its name")
        let facts = try await items(.fact), labels = try await store().repoLabels()
        XCTAssertEqual(facts.map(\.scope), [inRepo])
        XCTAssertEqual(labels, [repo: label])
    }

    func testRowsThatCantBeShownAreLeftOutAndLoggedById() async throws {
        let stranger = AccountKey(kid: "89ab0123", k: Data(repeating: 0x77, count: 32))
        let unnamed = try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: "github.com/agora-build/other")
        try station.directory([repo], key: key)
        let facts = [try station.fact("no key", in: rowScopeGlobal(), key: stranger), try station.fact("no name", in: unnamed, key: key),
            try station.fact("not its text", in: rowScopeGlobal(), key: key)]
        station.facts[2]["content"] = station.facts[1]["content"]
        try station.fact("shown", in: rowScopeGlobal(), key: key)
        let vaults = [try station.vault("no key", in: rowScopeGlobal(), key: stranger), try station.vault("no name", in: unnamed, key: key)]
        try station.vault("shown", in: rowScopeGlobal(), key: key)

        var shown = try await items(.fact)
        XCTAssertEqual(shown.map(\.name), ["shown"])
        shown = try await items(.vault)
        XCTAssertEqual(shown.map(\.name), ["shown"], "and never the directory")
        XCTAssertEqual(logged, facts.map { "A fact couldn't be shown: \($0)" } + vaults.map { "A vault couldn't be shown: \($0)" })
    }

    func testAnAddedFactIsSealedUnderTheListsKey() async throws {
        try await save(.add, item(.fact, "Station listens on 3000", in: inProject))
        XCTAssertEqual(station.calls, ["POST /api/memory/batch"])
        let memory = try XCTUnwrap(station.ops.first?["memory"] as? RowsStation.Row)
        let id = try XCTUnwrap(memory["id"] as? String), content = try XCTUnwrap(memory["content"] as? String)
        XCTAssertEqual(station.ops.first?["op"] as? String, "add")
        XCTAssertEqual(UUID(uuidString: id)?.uuidString.lowercased(), id)
        XCTAssertEqual(try factOpen(kid: key.kid, accountKey: key.k, id: id, content: content), "Station listens on 3000")
        let sealed = try factSeal(kid: key.kid, accountKey: key.k, id: id, scope: rowScopeProject(projectId: project),
            content: "Station listens on 3000")
        XCTAssertEqual(memory["content_hash"] as? String, sealed.contentHash)
        XCTAssertEqual(NSDictionary(dictionary: memory.filter { !["id", "content", "content_hash"].contains($0.key) }),
            ["scope": "project", "host": "", "project": project, "repo": "", "confidence": "medium", "source_agent": "astation",
                "source_machine": "dev-mac", "created_at": 1_798_761_600])

        // The same fact there already is a success, and nothing is stored twice.
        try await save(.add, item(.fact, "Station listens on 3000", in: inProject))
        XCTAssertEqual(station.facts.count, 1)

        station.gone = [project]
        var error = await thrown { try await self.save(.add, self.item(.fact, "New", in: self.inProject)) }
        XCTAssertEqual(error as? RemoteRowsError, .outOfScope)
        station.answer = { _, _ in (200, ["results": [["ok": false, "error": "invalid memory"]]]) }
        error = await thrown { try await self.save(.add, self.item(.fact, "New", in: self.global)) }
        XCTAssertEqual(error as? RemoteRowsError, .refused(.memory, "invalid memory"))
        let store = try store(kid: "89ab0123")
        error = await thrown { try await store.save(RemoteScopedChange(op: .add, item: self.item(.fact, "New", in: self.global))) }
        XCTAssertEqual(error as? RemoteRowsError, .missingKey)
    }

    func testAFactsMoveStoresTheNewRowBeforeItRetiresTheOldOne() async throws {
        let id = try station.fact("Deploy on Friday", in: rowScopeProject(projectId: project), key: old, machine: "dev-2", at: 100)
        try await save(.move, item(.fact, "Deploy on Friday", in: inProject, id: id), to: global)

        XCTAssertEqual(station.calls, ["GET /api/memory", "POST /api/memory/batch", "POST /api/memory/batch"])
        let new = try XCTUnwrap(station.facts.last)
        XCTAssertEqual(try factOpen(kid: key.kid, accountKey: key.k, id: new["id"] as! String, content: new["content"] as! String),
            "Deploy on Friday", "under the list's key now")
        XCTAssertEqual(new["scope"] as? String, "global")
        XCTAssertEqual(new["confidence"] as? String, "high")
        XCTAssertEqual(new["source_agent"] as? String, "codex")
        XCTAssertEqual(new["source_machine"] as? String, "dev-2")
        XCTAssertEqual(new["valid_at"] as? Int, 100)
        XCTAssertEqual(new["created_at"] as? Int, 1_798_761_600)
        XCTAssertEqual(NSDictionary(dictionary: station.ops[1]),
            ["op": "invalidate", "id": id, "invalid_at": 1_798_761_600, "superseded_by": new["id"]!])
        let shown = try await items(.fact)
        XCTAssertEqual(shown.map(\.detail), ["Saved by Truck at 100"], "the date it was first saved")

        // The same fact in that scope already takes the old one's place.
        let again = try station.fact("Deploy on Friday", in: rowScopeProject(projectId: project), key: key)
        try await save(.move, item(.fact, "Deploy on Friday", in: inProject, id: again), to: global)
        XCTAssertEqual(station.ops.last?["superseded_by"] as? String, new["id"] as? String)

        // What isn't stored isn't retired.
        let last = try station.fact("Never lost", in: rowScopeGlobal(), key: key)
        station.gone = [project]
        let error = await thrown { try await self.save(.move, self.item(.fact, "Never lost", in: self.global, id: last), to: self.inProject) }
        XCTAssertEqual(error as? RemoteRowsError, .outOfScope)
        XCTAssertEqual(station.ops.last?["op"] as? String, "add")
    }

    func testAFactsCopyKeepsTheOldOneAndADeleteNamesIt() async throws {
        let id = try station.fact("Deploy on Friday", in: rowScopeGlobal(), key: key, at: 100)
        try await save(.copy, item(.fact, "Deploy on Friday", in: global, id: id), to: inProject)
        XCTAssertEqual(try station.opened([key]).map(\.scope), ["global", "project"])
        XCTAssertEqual(station.facts.last?["valid_at"] as? Int, 100)
        let shown = try await items(.fact)
        XCTAssertEqual(shown.map(\.detail), ["Saved by Genie at 100", "Saved by Genie at 100"])
        // A copy of a copy too.
        try await save(.copy, shown[1], to: RemoteConnectionPlace(scope: "host", id: "dev-1"))
        XCTAssertEqual(station.facts.last?["valid_at"] as? Int, 100)
        try await save(.delete, item(.fact, "Deploy on Friday", in: global, id: id))
        XCTAssertEqual(NSDictionary(dictionary: station.ops.last!), ["op": "delete", "id": id])

        let error = await thrown { try await self.save(.copy, self.item(.fact, "x", in: self.global, id: id), to: self.inProject) }
        XCTAssertEqual(error as? RemoteCredentialStoreError, .stale, "deleted since the page read it")
    }

    // MARK: - Repo names

    func testAReposFirstRowNamesItInTheDirectory() async throws {
        // No directory yet: one is made in Global.
        try await save(.add, item(.fact, "One", in: inRepo))
        let directory = try XCTUnwrap(station.vaults.first)
        XCTAssertEqual(directory["scope"] as? String, "global")
        XCTAssertEqual(try station.summary(directory, key: key), repoDirectorySummary())
        let id = directory["vault_id"] as! String
        let hash = try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo).repo
        XCTAssertEqual(try repoDirectoryRead(kid: key.kid, accountKey: key.k, id: id, entries: station.entries[id]!).names, [hash: repo])
        XCTAssertEqual(station.facts.last?["repo"] as? String, hash)
        XCTAssertEqual(station.calls.last, "POST /api/memory/batch", "named before the row is saved")

        // Named already: nothing is added.
        try await save(.add, item(.fact, "Two", in: inRepo))
        XCTAssertEqual(station.entries[id]?.count, 1)
        // Another repo goes to the first directory, though there are two.
        try station.directory(["github.com/agora-build/dialf"], key: old)
        try await save(.add, item(.vault, "Notes", in: RemoteConnectionPlace(scope: "repo", id: "gitlab.example/tools/build")))
        XCTAssertEqual(station.entries[id]?.count, 2)
        XCTAssertEqual(station.vaults.filter { (try? station.summary($0, key: key)) == repoDirectorySummary() }.count, 1)

        let facts = try await items(.fact), vaults = try await items(.vault)
        XCTAssertEqual(facts.map(\.scope), [inRepo, inRepo])
        XCTAssertEqual(vaults.map(\.scope), [RemoteConnectionPlace(scope: "repo", id: "gitlab.example/tools/build")])
        XCTAssertEqual(logged, [])
    }

    // MARK: - Vaults

    func testAVaultShowsWhatItIsForAndItsLastEntry() async throws {
        let inProject = try rowScopeProject(projectId: project)
        try station.vault("Release notes", in: rowScopeGlobal(), entries: ["a", "b"], key: old, writer: "dev-1", written: "1970-01-01T00:01:40.123456Z")
        try station.vault("Plans", in: inProject, entries: ["a"], key: key, writer: "dev-9", written: "1970-01-01T00:03:20Z")
        try station.vault("Mine", in: inProject, entries: ["a"], key: key, writer: station.device, written: "1970-01-01T00:03:20Z")
        try station.vault(" ", in: rowScopeGlobal(), key: key)
        let vaults = try await items(.vault)
        XCTAssertEqual(vaults.map(\.name), ["Release notes", "Plans", "Mine", "Untitled vault"])
        XCTAssertEqual(vaults.map(\.detail), ["2 entries · last written by Genie at 100", "1 entry · last written at 200",
            "1 entry · last written on this Mac at 200", "No entries yet"])
        XCTAssertEqual(vaults.map(\.scope), [global, self.inProject, self.inProject, global])
        XCTAssertEqual(station.calls, ["GET /api/vault"], "no repo to name, so no directory is read")
    }

    func testANewVaultGetsItsSummaryUnderTheIdItWasGiven() async throws {
        try await save(.add, item(.vault, "Release notes", in: inProject))
        let vault = try XCTUnwrap(station.vaults.first), id = vault["vault_id"] as! String
        XCTAssertEqual(station.calls, ["POST /api/vault", "POST /api/vault/\(id)/summary"])
        XCTAssertEqual(try station.summary(vault, key: key), "Release notes")
        XCTAssertEqual(vault["project"] as? String, project)

        // A summary the Station didn't take leaves no vault behind.
        station.answer = { call, _ in call.hasSuffix("/summary") ? (503, [:]) : nil }
        var error = await thrown { try await self.save(.add, self.item(.vault, "Plans", in: self.global)) }
        XCTAssertEqual(error as? RemoteRowsError, .unavailable(.vault))
        XCTAssertEqual(station.vaults.count, 1)
        XCTAssertTrue(station.calls.last?.hasPrefix("DELETE /api/vault/v-made") == true)

        station.answer = nil
        station.gone = [project]
        error = await thrown { try await self.save(.add, self.item(.vault, "Plans", in: self.inProject)) }
        XCTAssertEqual(error as? RemoteRowsError, .outOfScope)
    }

    func testAVaultMovesAndIsDeletedByItsId() async throws {
        let id = try station.vault("Plans", in: rowScopeGlobal(), entries: ["a"], key: key), page = item(.vault, "Plans", in: global, id: id)
        try await save(.move, page, to: inProject)
        XCTAssertEqual(station.vaults.first?["project"] as? String, project)
        XCTAssertEqual(try station.texts(id, key: key), ["a"])
        try await save(.delete, page)
        XCTAssertEqual(station.calls, ["POST /api/vault/\(id)/scope", "DELETE /api/vault/\(id)"])
        XCTAssertTrue(station.vaults.isEmpty)
        let error = await thrown { try await self.save(.move, page, to: self.inProject) }
        XCTAssertEqual(error as? RemoteCredentialStoreError, .stale, "deleted since the page read it")
    }

    func testAVaultsCopyIsSealedAgainEntryByEntry() async throws {
        let id = try station.vault("Plans", in: rowScopeGlobal(), entries: ["first", "", "third"], key: old)
        try await save(.copy, item(.vault, "Plans", in: global, id: id), to: inProject)
        let copy = try XCTUnwrap(station.vaults.last), made = copy["vault_id"] as! String
        XCTAssertNotEqual(made, id)
        XCTAssertEqual(try station.summary(copy, key: key), "Plans")
        XCTAssertEqual(try station.texts(made, key: key), ["first", "", "third"])
        XCTAssertEqual(try station.texts(id, key: old), ["first", "", "third"], "the first vault stays")

        // A blank summary is copied as it is, not as the page's words for it.
        let blank = try station.vault("", in: rowScopeGlobal(), key: key)
        try await save(.copy, item(.vault, "Untitled vault", in: global, id: blank), to: inProject)
        XCTAssertEqual(station.vaults.last?["summary"] as? String, "")

        // Half a copy goes again.
        var left = 1
        station.answer = { call, body in
            guard call.hasPrefix("POST /api/vault/v-made"), !call.hasSuffix("/summary") else { return nil }
            left -= 1
            return left < 0 ? (503, [:]) : nil
        }
        let count = station.vaults.count
        let error = await thrown { try await self.save(.copy, self.item(.vault, "Plans", in: self.global, id: id), to: self.inProject) }
        XCTAssertEqual(error as? RemoteRowsError, .unavailable(.vault))
        XCTAssertEqual(station.vaults.count, count)
        XCTAssertTrue(station.calls.last?.hasPrefix("DELETE /api/vault/v-made") == true)
    }

    // MARK: - Delete Project

    func testEverythingInAProjectMovesToGlobal() async throws {
        let scope = try rowScopeProject(projectId: project), other = try rowScopeHost(atemId: "dev-1")
        for index in 1...51 { try station.fact("Fact \(index)", in: scope, key: index == 1 ? old : key) }
        try station.fact("Stays", in: other, key: key)
        let vault = try station.vault("Plans", in: scope, entries: ["a"], key: old)
        try station.vault("Elsewhere", in: other, key: key)
        try station.skill("deploy", version: 1, in: scope, files: ["SKILL.md": "old"], key: key)
        try station.skill("deploy", version: 2, in: scope, files: ["SKILL.md": "now", "empty": ""], key: old)
        try station.skill("lint", version: 1, in: scope, files: ["SKILL.md": "lint"], key: key)
        try station.skill("gone", version: 1, in: scope, files: ["SKILL.md": "gone"], key: key)
        try station.skill("gone", version: 2, in: scope, files: [:], key: key, deleted: true)
        try station.skill("lint", version: 3, in: rowScopeGlobal(), files: ["SKILL.md": "other"], key: key)
        try station.skill("lint", version: 4, in: rowScopeGlobal(), files: [:], key: key, deleted: true)

        try await store().moveToGlobal(project: project)

        let facts = try station.opened([key, old])
        XCTAssertEqual(facts.filter { $0.scope == "global" }.map(\.text), (1...51).map { "Fact \($0)" })
        XCTAssertEqual(facts.filter { $0.scope != "global" }.map(\.text), ["Stays"])
        XCTAssertEqual(station.vaults.first { $0["vault_id"] as? String == vault }?["scope"] as? String, "global")
        XCTAssertEqual(station.vaults.map { $0["scope"] as? String }, ["global", "host"])

        let pushed = station.ops.compactMap { $0["skill"] as? RowsStation.Row }
        XCTAssertEqual(pushed.map { $0["name"] as? String }, ["deploy", "lint"])
        XCTAssertEqual(pushed.map { $0["version"] as? Int }, [1, 5], "after Global's own versions, deleted ones too")
        XCTAssertEqual(pushed.map { $0["source_machine"] as? String }, ["dev-1", "dev-1"])
        let files = try skillOpen(kid: key.kid, accountKey: key.k, scope: rowScopeGlobal(), name: "deploy", version: 1,
            files: XCTUnwrap(pushed[0]["files"] as? [String: String]))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: files.map { ($0.path, String(decoding: $0.bytes, as: UTF8.self)) }),
            ["SKILL.md": "now", "empty": ""])
        XCTAssertEqual(station.calls.filter { $0 == "POST /api/skills/batch" }.count, 4, "one change in each request")
        XCTAssertEqual(NSDictionary(dictionary: station.ops.last!),
            ["op": "delete", "scope": "project", "host": "", "project": project, "repo": "", "name": "lint"])

        // Nothing is left to move.
        let ops = station.ops.count
        try await store().moveToGlobal(project: project)
        XCTAssertEqual(station.ops.count, ops)
    }

    func testARowThatCantMoveStopsTheMove() async throws {
        let scope = try rowScopeProject(projectId: project)
        let stranger = AccountKey(kid: "89ab0123", k: Data(repeating: 0x77, count: 32))
        try station.fact("One", in: scope, key: key)
        try station.fact("Plans", in: scope, key: stranger)
        var error = await thrown { try await self.store().moveToGlobal(project: self.project) }
        XCTAssertEqual(error as? RemoteRowsError, .notMoved("This device doesn’t hold the account key that memory and vaults are sealed under."))
        XCTAssertEqual(error?.localizedDescription, "The project wasn’t deleted because its memory couldn’t be moved. "
            + "This device doesn’t hold the account key that memory and vaults are sealed under.")
        XCTAssertTrue(station.ops.isEmpty, "everything is opened before anything moves")

        // What moved before a failure stays in Global, and doing it again moves the rest.
        station.facts.removeLast()
        try station.fact("Two", in: scope, key: key)
        // A vault's texts aren't sealed for its scope: one that this device can't open moves too.
        try station.vault("Plans", in: scope, key: stranger)
        station.answer = { call, _ in call.hasSuffix("/scope") ? (503, [:]) : nil }
        error = await thrown { try await self.store().moveToGlobal(project: self.project) }
        XCTAssertEqual(error as? RemoteRowsError, .notMoved("The Station can’t be reached for the account’s vaults. Try again shortly."))
        XCTAssertEqual(try station.opened([key]).map(\.scope), ["global", "global"])
        station.answer = nil
        try await store().moveToGlobal(project: project)
        XCTAssertEqual(try station.opened([key]).map(\.text), ["One", "Two"])
        XCTAssertEqual(station.vaults.first?["scope"] as? String, "global")
    }

    // MARK: - Atem's vectors

    func testTheVectorsOfEachKindOpen() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "rows-v1", withExtension: "json", subdirectory: "Fixtures"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func object(_ path: String...) throws -> [String: Any] {
            try path.reduce(vectors) { try XCTUnwrap($0[$1] as? [String: Any], $1) }
        }
        func text(_ sealed: Any?) throws -> String { try XCTUnwrap((sealed as? [String: Any])?["text"] as? String) }
        let kid = try XCTUnwrap(object("inputs")["kid"] as? String)
        let secret = try XCTUnwrap(object("inputs", "k", kid)["secret"] as? String)
        let bytes = Data(stride(from: 0, to: secret.count, by: 2).map { index in
            UInt8(secret.dropFirst(index).prefix(2), radix: 16)!
        })
        let key = AccountKey(kid: kid, k: bytes)
        let fact = try object("fact"), skill = try object("skill"), vault = try object("vault"), directory = try object("directory")

        station.facts = [try object("fact", "scope").merging(["id": fact["id"]!, "content": text(fact["sealed"]),
            "content_hash": fact["content_hash"]!, "confidence": "high", "source_agent": "codex", "source_machine": "dev-1",
            "created_at": 100, "seq": 1]) { $1 }]
        for (row, scope) in [(vault, skill["scope"] as! [String: Any]), (directory, RowsStation.row(rowScopeGlobal()))] {
            let entries = row["entries"] as! [[String: Any]], id = row["id"] as! String
            station.vaults.append(try scope.merging(["vault_id": id, "summary": text((row["summary"] as! [String: Any])["sealed"]),
                "entries": entries.count, "last_writer": NSNull(), "last_written_at": NSNull()]) { $1 })
            station.entries[id] = try entries.map { try text($0["sealed"]) }
        }
        let files = skill["files"] as! [[String: Any]]
        station.skills = [try object("skill", "scope").merging(["name": skill["skill"]!, "version": skill["version"]!,
            "files": Dictionary(uniqueKeysWithValues: try files.map { (try text($0["sealed_path"]), try text($0["sealed_file"])) }),
            "content_hash": skill["content_hash"]!, "source_agent": "codex", "source_machine": "dev-1", "created_at": 100, "seq": 2]) { $1 }]

        let store = try store(keys: [key], kid: kid)
        let facts = try await items(.fact, store), vaults = try await items(.vault, store)
        XCTAssertEqual(facts.map(\.name), [fact["content"] as! String])
        XCTAssertEqual(facts.map(\.scope), [inRepo], "named by the directory's vector")
        XCTAssertEqual(vaults.map(\.name), ["Release notes, v0.20.0"])

        try await store.save(RemoteScopedChange(op: .copy, item: vaults[0], to: global))
        XCTAssertEqual(try station.texts(station.vaults.last!["vault_id"] as! String, key: key),
            (vault["entries"] as! [[String: Any]]).map { $0["plain"] as! String })
        try await store.moveToGlobal(project: (skill["scope"] as! [String: Any])["project"] as! String)
        let pushed = try XCTUnwrap(station.ops.compactMap { $0["skill"] as? RowsStation.Row }.first)
        XCTAssertEqual(pushed["content_hash"] as? String, skill["content_hash"] as? String, "the same files")
        XCTAssertEqual(logged, [])
    }

    // MARK: - A new account key

    private let retired = AccountKey(kid: "89ab0123", k: Data(repeating: 0x77, count: 32))

    func testEveryRowUnderAnOlderKeyIsSealedAgain() async throws {
        let older = AccountKey(kid: "cdef4567", k: Data(repeating: 0x11, count: 32))
        let oldRepo = try rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: repo)
        let olderRepo = try rowScopeRepo(kid: older.kid, accountKey: older.k, repoKey: repo)
        try station.fact("Global", in: rowScopeGlobal(), key: old)
        try station.fact("Host", in: rowScopeHost(atemId: "dev-1"), key: older)
        try station.fact("Repo", in: oldRepo, key: old)
        try station.fact("Done", in: rowScopeGlobal(), key: key)
        let retiredFact = try station.fact("Was so", in: oldRepo, key: old), deleted = try station.fact("Gone", in: olderRepo, key: older)
        station.facts[station.facts.firstIndex { $0["id"] as? String == retiredFact }!]["invalid_at"] = 500
        station.facts[station.facts.firstIndex { $0["id"] as? String == deleted }!].merge(
            ["deleted": true, "content": "", "content_hash": ""]) { $1 }
        for version in 1...3 { try station.skill("build", version: version, in: oldRepo, files: ["SKILL.md": "v\(version)"], key: old) }
        try station.skill("build", version: 4, in: oldRepo, files: [:], key: old, deleted: true)
        try station.skill("lint", version: 1, in: rowScopeProject(projectId: project), files: ["SKILL.md": "lint", "a/b": ""], key: older)
        let notes = try station.vault("Notes", in: olderRepo, entries: ["one", "two"], key: older)
        try station.vault("Empty", in: rowScopeGlobal(), key: old)
        // The directory names the repo under the older key only.
        let directory = try station.directory([label], key: older)
        XCTAssertEqual(station.kids, [key.kid, old.kid, older.kid])

        let listed = [key.kid, old.kid, older.kid], store = try store(keys: [key, old, older])
        var left = try await store.sealAgain(listed: listed, retired: [])
        XCTAssertEqual(left, 0)
        XCTAssertEqual(station.kids, [key.kid])
        let hash = try rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo).repo
        XCTAssertEqual(Set((station.facts + station.skills + station.vaults).map { $0["repo"] as! String }), ["", hash])
        XCTAssertEqual(try station.opened([key]).map(\.text), ["Global", "Host", "Repo", "Done"])
        XCTAssertEqual(try station.texts(notes, key: key), ["one", "two"])
        XCTAssertEqual(try repoDirectoryRead(kid: key.kid, accountKey: key.k, id: directory, entries: station.entries[directory]!).names,
            [hash: label], "still as Git spells it")
        let files = station.skills[2]["files"] as! [String: String]
        XCTAssertEqual(try skillOpen(kid: key.kid, accountKey: key.k, scope: rowScopeRepo(kid: key.kid, accountKey: key.k, repoKey: repo),
            name: "build", version: 3, files: files).map { String(decoding: $0.bytes, as: UTF8.self) }, ["v3"])

        // Nothing is sent for what is done, and nothing is read for a list with one key.
        station.forget()
        left = try await store.sealAgain(listed: listed, retired: [])
        XCTAssertEqual(station.calls.filter { !$0.hasPrefix("GET") }, [])
        station.forget()
        left = try await store.sealAgain(listed: [key.kid], retired: [])
        XCTAssertEqual(station.calls, [])
    }

    func testARetiredKeyOpensNothingThoughTheListStillNamesIt() async throws {
        let ok = try station.fact("Ok", in: rowScopeGlobal(), key: old)
        try station.fact("Forged", in: rowScopeGlobal(), key: retired)
        try station.vault("Forged", in: rowScopeGlobal(), entries: ["x"], key: retired)
        // Its repo names don't count either.
        try station.directory([repo], key: retired)
        let inRepo = try rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: repo)
        try station.skill("build", version: 1, in: inRepo, files: ["SKILL.md": "v1"], key: old)
        let store = try store(keys: [key, old, retired]), listed = [key.kid, old.kid, retired.kid]
        let left = try await store.sealAgain(listed: listed, retired: [retired.kid])
        XCTAssertEqual(left, 4, "the fact, the skill whose repo only that key names, and both vaults")
        XCTAssertEqual(station.ops.map { $0["id"] as? String }, [ok])
        XCTAssertEqual(station.rewrites.count, 0)
        XCTAssertTrue((station.facts[1]["content"] as! String).hasPrefix("e1.\(retired.kid)."))

        // A key this device should hold and doesn't is no reason to delete anything.
        let error = await thrown { try await self.store(keys: [self.key, self.retired]).sealAgain(listed: listed, retired: [self.retired.kid]) }
        XCTAssertEqual(error as? RemoteRowsError, .missingKey)
    }

    func testAVaultTooLargeForOneCallGoesInParts() async throws {
        let texts = (0..<9).map { String(repeating: "\($0)", count: 1_000_000) }
        let id = try station.vault("Before", in: rowScopeGlobal(), entries: texts, key: old)
        let renamed = try vaultSummarySeal(kid: key.kid, accountKey: key.k, id: id, summary: "After")
        // Another device writes the summary between the parts.
        station.answer = { [station] call, _ in
            if call == "GET /api/vault", station.rewrites.count == 1 { station.vaults[0]["summary"] = renamed }
            return nil
        }
        let left = try await store().sealAgain(listed: [key.kid, old.kid], retired: [])
        XCTAssertEqual(left, 0)
        let parts = station.rewrites.map { ($0["entries"] as! [RowsStation.Row]).map { $0["entry_no"] as! Int } }
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertEqual(parts.flatMap { $0 }, Array(1...9), "in the history's order")
        XCTAssertEqual(try station.summary(station.vaults[0], key: key), "After")
        XCTAssertEqual(try station.texts(id, key: key), texts)
    }

    func testARowThatChangedMeanwhileIsReadAgain() async throws {
        let id = try station.fact("One", in: rowScopeGlobal(), key: old)
        try station.skill("build", version: 1, in: rowScopeGlobal(), files: ["SKILL.md": "v1"], key: old)
        try station.vault("Notes", in: rowScopeGlobal(), entries: ["x"], key: old)
        var first: Set<String> = []
        station.answer = { call, _ in
            guard call.hasPrefix("POST"), first.insert(call).inserted else { return nil }
            return call.hasSuffix("/batch") ? (200, ["results": [["ok": false, "seq": 0]]]) : (409, ["error": "invalid encryption migration"])
        }
        let left = try await store().sealAgain(listed: [key.kid, old.kid], retired: [])
        XCTAssertEqual(left, 0)
        XCTAssertEqual(station.kids, [key.kid])
        XCTAssertEqual(first.count, 3)

        // A Station that says so each time ends the pass.
        try station.fact("Two", in: rowScopeGlobal(), key: old)
        station.answer = { call, _ in call == "POST /api/memory/batch" ? (200, ["results": [["ok": false, "seq": 0]]]) : nil }
        var error = await thrown { try await self.store().sealAgain(listed: [self.key.kid, self.old.kid], retired: []) }
        XCTAssertEqual(error as? RemoteRowsError, .unavailable(.memory))
        station.answer = { call, _ in
            call == "POST /api/memory/batch" ? (200, ["results": [["ok": false, "error": "invalid encryption migration"]]]) : nil
        }
        error = await thrown { try await self.store().sealAgain(listed: [self.key.kid, self.old.kid], retired: []) }
        XCTAssertEqual(error as? RemoteRowsError, .refused(.memory, "invalid encryption migration"))
        XCTAssertEqual(try station.opened([key, old]).map(\.text), ["One", "Two"], id)
    }

    func testRowsNobodyCanSealAreCountedAndDeletedWhenAsked() async throws {
        let unnamed = try rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: "github.com/agora-build/lost")
        let lost = try station.fact("Lost", in: unnamed, key: old), swapped = try station.fact("Swapped", in: rowScopeHost(atemId: "dev-1"), key: old)
        station.facts[1]["content"] = station.facts[0]["content"]
        try station.fact("Kept", in: rowScopeGlobal(), key: old)
        let gone = try station.fact("Gone", in: unnamed, key: old)
        station.facts[3].merge(["deleted": true, "content": "", "content_hash": ""]) { $1 }
        try station.skill("lint", version: 1, in: unnamed, files: ["SKILL.md": "old"], key: old)
        let vault = try station.vault("Notes", in: rowScopeGlobal(), entries: ["one", "two"], key: old)
        station.entries[vault]![1] = station.entries[vault]![0].dropLast(4) + "AAAA"

        let listed = [key.kid, old.kid], store = try store()
        for asked in [0, 3] {
            let left = try await store.sealAgain(listed: listed, retired: [], deleting: asked)
            XCTAssertEqual(left, 4, "the deleted fact has nothing to lose")
            XCTAssertFalse(station.ops.contains { ["delete", "purge"].contains($0["op"] as? String) }, "more than the owner confirmed")
            XCTAssertFalse(station.ops.contains { $0["id"] as? String == gone }, "the deleted fact waits for the others")
        }

        station.forget()
        let left = try await store.sealAgain(listed: listed, retired: [], deleting: 4)
        XCTAssertEqual(left, 0)
        XCTAssertEqual(try station.opened([key]).map(\.text), ["Kept"])
        XCTAssertEqual(station.ops.filter { $0["op"] as? String == "delete" }.map { $0["id"] as? String }, [lost, swapped])
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(station.ops.first { $0["op"] as? String == "purge" })),
            ["op": "purge", "scope": "repo", "host": "", "project": "", "repo": unnamed.repo, "name": "lint", "versions": [1]])
        XCTAssertTrue(station.calls.contains("DELETE /api/vault/\(vault)"))
        XCTAssertNil(station.entries[vault])
        // No hash is left under the older key, and those of one repo stay one.
        XCTAssertEqual(station.kids, [key.kid])
        XCTAssertEqual(station.facts[0]["repo"] as? String, station.facts[3]["repo"] as? String)

        station.forget()
        let again = try await store.sealAgain(listed: listed, retired: [])
        XCTAssertEqual(again, 0)
        XCTAssertEqual(station.calls.filter { !$0.hasPrefix("GET") }, [], "nothing is left to send")
    }

    func testADeletedSkillWaitsForItsVersionsNobodyCanName() async throws {
        let unnamed = try rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: "github.com/agora-build/lost")
        try station.skill("deploy", version: 1, in: unnamed, files: ["SKILL.md": "x"], key: old)
        try station.skill("deploy", version: 2, in: unnamed, files: [:], key: old, deleted: true)
        let listed = [key.kid, old.kid], store = try store()
        var left = try await store.sealAgain(listed: listed, retired: [])
        XCTAssertEqual(left, 1)
        XCTAssertEqual(station.ops.count, 0, "else a host that knows the name would bring version 1 back")
        left = try await store.sealAgain(listed: listed, retired: [], deleting: 1)
        XCTAssertEqual(left, 0)
        XCTAssertEqual(station.skills.map { $0["deleted"] as? Bool }, [true, true])
        XCTAssertEqual(station.kids, [key.kid])
        XCTAssertEqual(Set(station.skills.map { $0["repo"] as! String }).count, 1, "one skill still")
        let move = try XCTUnwrap(station.ops.first { $0["version"] as? Int == 2 })
        XCTAssertEqual(NSDictionary(dictionary: move), ["op": "rewrite", "files_encoding": "base64", "scope": "repo", "host": "", "project": "",
            "old_repo": unnamed.repo, "repo": station.skills[1]["repo"]!, "name": "deploy", "version": 2, "files": [String: String](),
            "content_hash": ""])

        // A host named the repo while the owner read the question: what is left is sealed, not deleted.
        try station.skill("deploy", version: 3, in: unnamed, files: ["SKILL.md": "y"], key: old)
        try station.directory(["github.com/agora-build/lost"], key: key)
        left = try await store.sealAgain(listed: listed, retired: [], deleting: 1)
        XCTAssertEqual(left, 0)
        XCTAssertEqual(station.skills[2]["deleted"] as? Bool, false)
        XCTAssertEqual(station.kids, [key.kid])
    }
}

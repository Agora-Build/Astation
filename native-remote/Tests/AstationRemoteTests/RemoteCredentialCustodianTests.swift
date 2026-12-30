import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The keys a custodian draws, in order (a kid's 4 bytes, then its key's 32).
private final class KeyFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Data] = []

    func push(_ key: [String: Any]) {
        lock.withLock { queue += [CredVectors.hex(key["kid"] as! String), CredVectors.hex(key["key"] as! String)] }
    }

    func next(_ count: Int) throws -> Data {
        try lock.withLock {
            guard queue.first?.count == count else { throw RemoteCredentialError.refused("an unexpected key draw") }
            return queue.removeFirst()
        }
    }
}

private final class ViewBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: CredListView
    init(_ view: CredListView) { held = view }
    var view: CredListView {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}

/// The repos of the one document a list names; none for a list that names none.
private final class RepoBox: @unchecked Sendable {
    static let hash = String(repeating: "ab", count: 32)
    private let lock = NSLock()
    private let repos: [String]
    private var _unreadable = false
    var unreadable: Bool {
        get { lock.withLock { _unreadable } }
        set { lock.withLock { _unreadable = newValue } }
    }

    init(_ repos: [String]) { self.repos = repos }

    func value(_ hash: String?) -> [String]? {
        guard hash != nil else { return [] }
        return unreadable ? nil : repos
    }
}

final class RemoteCredentialCustodianTests: XCTestCase {
    private var log: MembershipLog!
    private var genesis: String!
    private var now: HostClock!

    private let openRouter = "OpenRouter:work"
    private let dialf = CredVectors.repo.id!

    override func setUpWithError() throws {
        (log, genesis, now) = try CredVectors.list()
    }

    private func custodian(_ station: CredMemoryStation, storage: CredMemoryStorage = CredMemoryStorage(),
        signer: CredTestSigner = CredTestSigner(), as device: String = "mgr-1",
        view: (@Sendable (MembershipLog) throws -> CredListView)? = nil,
        random: @escaping @Sendable (Int) throws -> Data = { try RemoteCredentialCustodian.secureRandom($0) },
        nameOf: @escaping @Sendable (String) async -> String = { $0 }) -> RemoteCredentialCustodian {
        let log = self.log!, now = self.now!
        return RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: device, keyID: signer.keyID,
            station: station, storage: storage, membership: { log },
            listView: view ?? { CredListView(hosts: RemoteCredentialHostCheck.hosts($0), groups: []) },
            signing: signer, random: random, clock: { now }, nameOf: nameOf)
    }

    private func certified() async throws -> CredMemoryStation {
        let station = CredMemoryStation(log: log)
        try await custodian(station).uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        return station
    }

    /// dev-1 in the vectors' group, which holds the vectors' repo.
    private var groupView: CredListView {
        CredListView(hosts: ["dev-1"], groups: [CredLiveGroup(groupId: CredVectors.groupID, hosts: ["dev-1"], repos: [dialf])])
    }

    private func connection(_ url: String = "https://openrouter.ai/api/v1", key: String, sessions: [String] = []) -> CredContent {
        .connection(publicFields: [CredField(name: "base_url", value: url)], secretFields: [CredField(name: "api_key", value: key)],
            sessions: sessions)
    }

    private func rows(_ body: Data) throws -> [[String]] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try (object["rows"] as! [[String: Any]]).map { wire -> [String] in
            let signed = try RemoteCredentialSigned.parse(wire["row"])
            guard case .row(let row) = try credStatementParse(kind: .row, statement: signed.statement) else { throw CredHostReadError(code: nil) }
            return [row.scopeHmac, row.nameHmac, String(row.version)]
        }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    // MARK: - Agreement with the core's vectors

    func testScopesAndReferencesHashAsTheVectorsSay() throws {
        let vectors = try CredVectors.json("credentials-v1")
        let inputs = vectors["inputs"] as! [String: Any], derived = vectors["derived"] as! [String: String]
        let index = CredVectors.hex(inputs["index_key"] as! String)
        let scopes: [(CredScope, String)] = [(.global, "global"), (.host(inputs["host_id"] as! String), "host"),
            (.group(inputs["group_id"] as! String), "group"), (.repo(inputs["repo_key"] as! String), "repo")]
        for (scope, name) in scopes {
            XCTAssertEqual(try credScopeHmac(indexKey: index, scope: scope), derived["scope_hmac_" + name])
        }
        let remotes = vectors["remotes"] as! [String: Any]
        for same in remotes["same_scope"] as! [[String: String]] {
            XCTAssertEqual(try CredScope.repo(remote: same["remote"]!), .repo(same["repo_key"]!))
            XCTAssertEqual(try CredScope.repo(remote: same["label"]!), .repo(same["repo_key"]!))
            XCTAssertEqual(try credScopeHmac(indexKey: index, scope: .repo(remote: same["remote"]!)), same["scope_hmac"])
        }
        XCTAssertThrowsError(try CredScope.repo(remote: "local:scratch")) { XCTAssertEqual($0 as? RemoteCredentialError, .localRepo) }
        XCTAssertThrowsError(try CredScope.repo(remote: "not a remote")) { XCTAssertEqual($0 as? RemoteCredentialError, .invalidRepo) }
        // A remote that keeps a user name or token gives no key to write in the list of names.
        for remote in ["user:TOKEN@github.com/org/repo.git", "https://github.com/org/repo.git?token=TOKEN"] {
            XCTAssertThrowsError(try CredScope.repo(remote: remote), remote) { XCTAssertEqual($0 as? RemoteCredentialError, .invalidRepo) }
        }
        XCTAssertEqual(try CredScope.repo(remote: "https://user:TOKEN@github.com/Org/Repo.git"), .repo("github.com/org/repo"))
        // Two spellings of one reference share a row.
        let references = vectors["references"] as! [String: Any], same = references["same_hmac"] as! [String: Any]
        for spelling in same["spellings"] as! [String] {
            XCTAssertEqual(try credNameHmac(indexKey: index, scopeHmac: derived["scope_hmac_repo"]!, reference: spelling),
                same["name_hmac"] as? String)
        }
        for stored in ["global", "host", "group", "repo"] {
            XCTAssertEqual(CredScope(kindName: stored, id: "x")?.kindName, stored)
        }
        XCTAssertNil(CredScope(kindName: "account", id: nil))
    }

    /// The vectors' one history of commits, written through the client with the vectors' keys:
    /// each commit asks the confirmation the vector says and holds its rows, pins and grants.
    func testTheClientWritesTheVectorsHistoryOfCommits() async throws {
        let commits = try CredVectors.json("credentials-v1")["commits"] as! [String: Any]
        let station = try await certified()
        let signer = CredTestSigner(), feed = KeyFeed()
        let view = groupView
        let custodian = custodian(station, signer: signer, view: { _ in view }, random: { try feed.next($0) })
        var written = 0
        var lastList = CredNamesList(entries: [], defaults: [])
        for vector in commits["cases"] as! [[String: Any]] {
            let name = vector["name"] as! String
            // These three are on other states.
            if ["a_sessions_row_put_for_every_session", "a_new_index_key", "a_host_was_removed"].contains(name) { continue }
            // The client always gives the committed row, and then nobody is asked.
            let isRoutine = ["without_the_committed_row", "an_mcp_server_on_without_a_committed_row"].contains(name)
            let listed = vector["changes"] as! [[String: Any]]
            if (vector["directory"] as? [String: Any]) == nil { feed.push(commits["index"] as! [String: Any]) }
            var added = Dictionary(uniqueKeysWithValues: try listed.filter { $0["change"] as? String == "add_scope" }
                .map { (try CredVectors.scope($0["scope"]), $0) })
            var changes: [RemoteCredentialChange] = []
            for change in listed {
                let kind = change["change"] as! String
                if kind == "add_scope" { continue }
                let scope = ["names", "tools"].contains(kind) ? CredScope.global : try CredVectors.scope(change["scope"])
                if let key = added.removeValue(forKey: scope) { feed.push(key) }
                let reference = change["ref"] as? String ?? ""
                switch kind {
                case "put": changes.append(.put(scope: scope, reference: reference, content: try CredVectors.content(change["content"])))
                case "delete": changes.append(.delete(scope: scope, reference: reference))
                case "delete_scope": changes.append(.deleteScope(scope))
                case "new_key":
                    feed.push(change)
                    changes.append(.newKey(scope))
                case "names":
                    guard case .names(let list) = try CredVectors.content(change["content"]) else { return XCTFail(name) }
                    changes.append(.names(list))
                    lastList = list
                case "tools":
                    guard case .tools(let tools) = try CredVectors.content(change["content"]) else { return XCTFail(name) }
                    changes.append(.tools(tools))
                case "remove_sessions":
                    changes.append(.removeSessions(scope: scope, reference: reference, sessions: change["sessions"] as! [String]))
                default: XCTFail("\(name): \(kind)")
                }
            }
            let asked = signer.summaries.count, routine = signer.routine
            try await custodian.apply(changes)
            written += 1

            let expect = vector["expect"] as! [String: Any]
            if isRoutine || expect["confirmation"] as? String == "routine" {
                XCTAssertEqual(signer.summaries.count, asked, "\(name) asked the owner")
                XCTAssertGreaterThan(signer.routine, routine, name)
            } else {
                XCTAssertEqual(signer.summaries.count, asked + 1, name)
                XCTAssertEqual(signer.routine, routine, name)
            }
            try check(station, wrote: expect, name)

            // dev-1 opens what the commit put, by the core's read checks.
            for change in listed where change["change"] as? String == "put" {
                let read = try station.hostRead(try CredVectors.scope(change["scope"]), change["ref"] as! String)
                XCTAssertEqual(read, try CredVectors.content(change["content"]), name)
            }
        }
        XCTAssertEqual(written, 34)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.names, lastList)
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, .host("dev-1")])
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.reference) }, [["MCP:files-db", "MCP:GitHub Copilot", "OpenRouter:work"], ["MCP:GitHub Copilot"]])
    }

    /// The last commit's rows, pins and grants are the ones a vector expects.
    private func check(_ station: CredMemoryStation, wrote expect: [String: Any], _ name: String) throws {
        let body = try XCTUnwrap(station.locked { station.commitBodies.last })
        XCTAssertEqual(try rows(body), (expect["rows"] as! [[String: Any]]).map {
            [$0["scope_hmac"] as! String, $0["name_hmac"] as! String, String(($0["version"] as! NSNumber).uint64Value)]
        }.sorted { $0.lexicographicallyPrecedes($1) }, name)
        let statement = CredVectors.hex((expect["directory"] as! [String: String])["statement"]!)
        guard case .directory(let wanted) = try credStatementParse(kind: .directory, statement: statement) else { return XCTFail(name) }
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual(directory.counter, wanted.counter, name)
        XCTAssertEqual(directory.indexKid, wanted.indexKid, name)
        XCTAssertEqual(directory.entries.map { [$0.scopeHmac, $0.kid, String($0.manifestCounter)] },
            wanted.entries.map { [$0.scopeHmac, $0.kid, String($0.manifestCounter)] }, name)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let grants = try (object["grants"] as! [[String: Any]]).map { wire -> [String] in
            let signed = try RemoteCredentialSigned.parse(wire["signed"])
            let grant = try verifyCredGrantAnyDevice(log: log, statement: signed.statement, signature: signed.signature)
            XCTAssertEqual(grant.deviceId, "dev-1")
            return [grant.scopeHmac ?? "index", grant.kid, String(grant.dirCounter)]
        }.sorted { $0.lexicographicallyPrecedes($1) }
        XCTAssertEqual(grants, (expect["grants"] as! [[String: Any]]).map {
            [$0["scope_hmac"] as? String ?? "index", $0["kid"] as! String, String(($0["dir_counter"] as! NSNumber).uint64Value)]
        }.sorted { $0.lexicographicallyPrecedes($1) }, name)
    }

    /// The vectors' rotations: the index key alone, and after a host was removed. Each is on its own state.
    func testTheClientWritesTheVectorsNewIndexKeys() async throws {
        let commits = try CredVectors.json("credentials-v1")["commits"] as! [String: Any], index = commits["index"] as! [String: String]
        func key(_ kid: Any?, _ bytes: Any?) -> RemoteCredentialKey {
            RemoteCredentialKey(kid: kid as! String, key: CredVectors.hex(bytes as! String))
        }
        func signed(_ value: Any?) -> RemoteCredentialSigned {
            let wire = value as! [String: Any]
            return RemoteCredentialSigned(statement: CredVectors.hex(wire["statement"] as! String),
                signature: CredVectors.hex(wire["signature"] as! String))
        }
        for name in ["a_new_index_key", "a_host_was_removed"] {
            let vector = try XCTUnwrap((commits["cases"] as! [[String: Any]]).first { $0["name"] as? String == name })
            let station = try await certified(), storage = CredMemoryStorage(), feed = KeyFeed()
            var keystore = RemoteCredentialKeystore(account: CredVectors.account, genesis: genesis, signer: "mgr-1")
            keystore.index = key(index["kid"], index["key"])
            for state in vector["scopes"] as! [[String: Any]] {
                let scope = try CredVectors.scope(state["scope"])
                let scopeHmac = try credScopeHmac(indexKey: XCTUnwrap(keystore.index).key, scope: scope)
                keystore.scopes[scopeHmac] = RemoteCredentialScopeRecord(scope, key: key(state["kid"], state["key"]))
                station.manifests[scopeHmac] = signed(state["manifest"])
                for wire in state["rows"] as! [[String: Any]] {
                    guard case .row(let row) = try credStatementParse(kind: .row, statement: signed(wire).statement) else { return XCTFail(name) }
                    station.rows[scopeHmac, default: [:]][row.nameHmac] = RemoteCredentialRowWire(row: signed(wire),
                        value: wire["value_c1"] as? String, name: wire["name_c1"] as! String)
                }
            }
            station.directory = signed(vector["directory"])
            try storage.write(JSONEncoder().encode(keystore))
            let view = groupView
            let custodian = custodian(station, storage: storage, view: { _ in view }, random: { try feed.next($0) })
            try await custodian.apply((vector["changes"] as! [[String: Any]]).map { change in
                if change["key"] != nil { feed.push(change) }
                switch change["change"] as! String {
                case "new_index_key": return .newIndexKey
                case "delete_scope": return .deleteScope(try CredVectors.scope(change["scope"]))
                default: return .newKey(try CredVectors.scope(change["scope"]))
                }
            })
            try check(station, wrote: vector["expect"] as! [String: Any], name)
            let landed = try storage.keystore(), directory = try XCTUnwrap(station.directoryStatement)
            XCTAssertEqual(landed.index?.kid, directory.indexKid, name)
            XCTAssertEqual(Set(landed.scopes.keys), Set(directory.entries.map(\.scopeHmac)), name)
        }
    }

    // MARK: - The two confirmations

    func testARoutineCommitIsSignedWithNoPrompt() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.connect(openRouter, connection(key: "sk-or-1"), in: [.global])
        XCTAssertEqual(signer.summaries.count, 1)
        XCTAssertEqual(signer.routine, 0)

        // A new key from the service: nothing but the secret differs from the committed row.
        try await custodian.connect(openRouter, connection(key: "sk-or-2"), in: [.global])
        XCTAssertEqual(signer.summaries.count, 1, "no prompt")
        // The row, its manifest and the directory.
        XCTAssertEqual(signer.routine, 3)
        XCTAssertEqual(try station.hostRead(.global, openRouter), connection(key: "sk-or-2"))
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.first?.rows.map(\.version), [2])
    }

    func testANewVersionThatChangesAPublicFieldAsks() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.connect(openRouter, connection(key: "sk-or-1"), in: [.global])
        try await custodian.connect(openRouter, connection("https://openrouter.example/api/v1", key: "sk-or-1"), in: [.global])
        XCTAssertEqual(signer.summaries.count, 2, "where the key is sent changed")
        XCTAssertEqual(signer.routine, 0)
        XCTAssertEqual(signer.summaries[1].title, "Save OpenRouter:work in Global.")
    }

    func testRemovingEndedSessionsNeedsNoPrompt() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.save("TOKEN", "one")
        let host = CredScope.host("dev-1")
        // Approved for two sessions on one host: a row the list doesn't name.
        try await custodian.apply([.put(scope: host, reference: openRouter,
            content: connection(key: "sk-or-1", sessions: ["ses-abcdefghij23", "ses-zyxwvutsrq76"]))])
        XCTAssertEqual(signer.summaries.count, 2)
        let listed = try await custodian.names()
        XCTAssertEqual(listed.entries.map(\.reference), ["TOKEN"])

        try await custodian.apply([.removeSessions(scope: host, reference: openRouter, sessions: ["ses-abcdefghij23"])])
        XCTAssertEqual(signer.summaries.count, 2, "no prompt")
        XCTAssertEqual(signer.routine, 3)
        let left = try await custodian.content(scope: host, reference: openRouter)
        XCTAssertEqual(left, connection(key: "sk-or-1", sessions: ["ses-zyxwvutsrq76"]))

        // The last session ended: the row goes, still with no prompt (its manifest and the directory).
        try await custodian.apply([.removeSessions(scope: host, reference: openRouter, sessions: ["ses-zyxwvutsrq76"])])
        XCTAssertEqual(signer.summaries.count, 2)
        XCTAssertEqual(signer.routine, 5)
        do { _ = try await custodian.content(scope: host, reference: openRouter); XCTFail("still there") } catch RemoteCredentialError.notFound {}
        do {
            try await custodian.apply([.removeSessions(scope: host, reference: openRouter, sessions: ["ses-zyxwvutsrq76"])])
            XCTFail("removed sessions of a row that is gone")
        } catch RemoteCredentialError.notFound {}
    }

    // MARK: - Rows and the list of names

    func testAConnectionInSeveralScopesWritesOneRowPerScopeWithOneContent() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let view = groupView
        let custodian = custodian(station, signer: signer, view: { _ in view })
        let content = connection(key: "sk-or-1")
        try await custodian.connect(openRouter, content, in: [.global, CredVectors.repo])
        XCTAssertEqual(station.locked { station.commitBodies.count }, 1, "one commit")
        XCTAssertEqual(signer.summaries.count, 1)
        // The list's row and one row in each scope.
        XCTAssertEqual(try rows(XCTUnwrap(station.locked { station.commitBodies.last })).count, 3)
        XCTAssertEqual(try station.hostRead(.global, openRouter), content)
        XCTAssertEqual(try station.hostRead(CredVectors.repo, openRouter), content)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, CredVectors.repo])
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.reference) }, [[openRouter], [openRouter]])
        XCTAssertEqual(overview.names.entries, [CredListEntry(reference: openRouter, service: nil, description: "",
            scopes: [.global, CredVectors.repo])])

        // Its rows are written together: a new version in one of its scopes is refused.
        let sent = station.locked { station.commitBodies.count }
        do {
            try await custodian.apply([.put(scope: .global, reference: openRouter, content: connection(key: "sk-or-2"))])
            XCTFail("one scope of two")
        } catch RemoteCredentialError.refused {}
        // And with one content: two rows that differ are refused.
        do {
            try await custodian.apply([.put(scope: .global, reference: openRouter, content: connection(key: "sk-or-2")),
                .put(scope: CredVectors.repo, reference: openRouter, content: connection(key: "sk-or-3"))])
            XCTFail("two contents")
        } catch RemoteCredentialError.refused {}
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)

        // A new secret in both is one routine commit.
        try await custodian.connect(openRouter, connection(key: "sk-or-2"), in: [.global, CredVectors.repo])
        XCTAssertEqual(signer.summaries.count, 1)
        XCTAssertEqual(try station.hostRead(CredVectors.repo, openRouter), connection(key: "sk-or-2"))
    }

    func testANamesEntryWithNoScopeWritesNoRow() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.save("TOKEN", "one")
        let global = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        let before = try XCTUnwrap(station.manifest(global)?.entries)

        // The owner ticks a connection as a whole.
        var list = try await custodian.names()
        list.entries.append(CredListEntry(reference: openRouter, service: nil, description: "Model calls for the team", scopes: []))
        try await custodian.apply([.names(list)])
        XCTAssertEqual(signer.summaries.count, 1, "no prompt")
        // Only the list's row, global's manifest and the directory.
        XCTAssertEqual(signer.routine, 3)
        let after = try XCTUnwrap(station.manifest(global)?.entries)
        XCTAssertEqual(after.map(\.nameHmac), before.map(\.nameHmac), "no row for the connection")
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.names, list)
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.reference) }, [["TOKEN"]])
        do { _ = try await custodian.content(scope: .global, reference: openRouter); XCTFail("a row") } catch RemoteCredentialError.notFound {}
        // A row for it without a scope in its entry is refused.
        do {
            try await custodian.apply([.put(scope: .global, reference: openRouter, content: connection(key: "sk-or-1"))])
            XCTFail("a row the list doesn't name")
        } catch RemoteCredentialError.refused {}
    }

    func testANamedValueIsInOneScopeAndCopyToIsASeparateCredential() async throws {
        let station = try await certified()
        let view = groupView
        let custodian = custodian(station, view: { _ in view })
        try await custodian.save("FISH_AUDIO_API_KEY", "fa-key-1")
        // The same name in a second scope without its own entry is refused.
        do {
            try await custodian.apply([.put(scope: CredVectors.repo, reference: "FISH_AUDIO_API_KEY",
                content: .value(value: "fa-key-repo", sessions: []))])
            XCTFail("a named value in two scopes")
        } catch RemoteCredentialError.refused {}
        XCTAssertEqual(station.directoryStatement?.entries.count, 1)

        // Copy To: its own entry and its own row.
        try await custodian.save("FISH_AUDIO_API_KEY", "fa-key-repo", in: CredVectors.repo)
        XCTAssertEqual(try station.hostValue("FISH_AUDIO_API_KEY"), "fa-key-1")
        XCTAssertEqual(try station.hostValue("FISH_AUDIO_API_KEY", in: CredVectors.repo), "fa-key-repo")
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.names.entries.map(\.scopes), [[.global], [CredVectors.repo]])
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.version) }, [[1], [1]])
        // Each changes alone.
        try await custodian.save("FISH_AUDIO_API_KEY", "fa-key-2")
        XCTAssertEqual(try station.hostValue("FISH_AUDIO_API_KEY"), "fa-key-2")
        XCTAssertEqual(try station.hostValue("FISH_AUDIO_API_KEY", in: CredVectors.repo), "fa-key-repo")
    }

    // MARK: - Writing and reading back

    func testFirstWriteStartsAtOneAndTheHostTheListGivesItToReadsIt() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        let empty = try await custodian.overview()
        XCTAssertEqual(empty.status, .empty)
        XCTAssertEqual(empty.names, CredNamesList(entries: [], defaults: []))
        XCTAssertEqual(empty.hosts.map(\.id), ["dev-1"])
        XCTAssertNotNil(empty.hosts.first?.state.devicePub)

        try await custodian.save("ANTHROPIC_API_KEY", "sk-ant-global")
        XCTAssertEqual(station.directoryStatement?.counter, 1)
        XCTAssertEqual(signer.summaries.count, 1, "one confirmation per write")
        XCTAssertEqual(signer.summaries[0].title, "Save ANTHROPIC_API_KEY in Global.")
        XCTAssertEqual(signer.summaries[0].details, ["Update the list of names.", "Grants dev-1: the credential index, Global."])
        // The value's row and the list's, global's manifest, the directory, the index and scope grants.
        XCTAssertEqual(signer.signed, 6)
        XCTAssertEqual(try station.hostValue("ANTHROPIC_API_KEY"), "sk-ant-global")

        // A repo no live group holds: its key goes to no host.
        try await custodian.save("GITHUB_TOKEN", "ghp-repo", in: CredVectors.repo)
        XCTAssertEqual(station.directoryStatement?.counter, 2)
        XCTAssertThrowsError(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo))
        XCTAssertThrowsError(try station.hostValue("GITHUB_TOKEN"))

        let overview = try await custodian.overview()
        XCTAssertEqual(overview.status, .ready)
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, CredVectors.repo])
        XCTAssertEqual(overview.scopes[0].rows.map(\.reference), ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(overview.scopes[0].rows[0].lastFetch?.host, "dev-1")
        XCTAssertEqual(overview.hosts.first?.calledFor, [overview.scopes[0].scopeHmac])
        XCTAssertEqual(overview.hosts.first?.grantedScopes, [overview.scopes[0].scopeHmac])
        XCTAssertEqual(overview.hosts.first?.indexGranted, true)
        XCTAssertEqual(overview.grantsDue, 0)
        let copied = try await custodian.content(scope: CredVectors.repo, reference: "github_token")
        XCTAssertEqual(copied, .value(value: "ghp-repo", sessions: []))
        do { _ = try await custodian.content(scope: CredVectors.group, reference: "GITHUB_TOKEN"); XCTFail("no such scope") }
        catch RemoteCredentialError.noScope {}
    }

    func testVersionsRiseAndADeletedNameStartsAgainAtOne() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.save("TOKEN", "one")
        try await custodian.save("TOKEN", "two")
        let scope = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes[0].rows.map(\.version), [2])
        try await custodian.remove("TOKEN")
        XCTAssertThrowsError(try station.hostValue("TOKEN"))
        let emptied = try await custodian.overview()
        XCTAssertEqual(emptied.scopes[0].rows, [])
        XCTAssertEqual(emptied.names.entries, [])
        try await custodian.save("TOKEN", "three")
        let again = try await custodian.overview()
        XCTAssertEqual(again.scopes[0].rows.map(\.version), [1])
        XCTAssertEqual(station.manifest(scope)?.counter, 4)
        XCTAssertEqual(station.directoryStatement?.counter, 4)
        XCTAssertEqual(try station.hostValue("TOKEN"), "three")
        do {
            try await custodian.apply([.delete(scope: .global, reference: "MISSING")])
            XCTFail("deleted a missing name")
        } catch RemoteCredentialError.notFound {}
        do {
            try await custodian.apply([.delete(scope: CredVectors.repo, reference: "TOKEN")])
            XCTFail("deleted from a missing scope")
        } catch RemoteCredentialError.noScope {}
    }

    func testADeletedScopeComesBackAtTheDirectorysCounter() async throws {
        let station = try await certified()
        let view = groupView
        let custodian = custodian(station, view: { _ in view })
        try await custodian.save("TOKEN", "one", in: CredVectors.repo)
        try await custodian.save("TOKEN", "two", in: CredVectors.repo)
        try await custodian.apply([.deleteScope(CredVectors.repo), .names(CredNamesList(entries: [], defaults: []))])
        XCTAssertEqual(station.directoryStatement?.entries.count, 1, "global stays, with the list")
        XCTAssertThrowsError(try station.hostValue("TOKEN", in: CredVectors.repo))
        try await custodian.save("TOKEN", "back", in: CredVectors.repo)
        let overview = try await custodian.overview()
        let repo = try XCTUnwrap(overview.scopes.last)
        XCTAssertEqual(station.manifest(repo.scopeHmac)?.counter, 4, "above the deleted scope's manifest 2, at the directory's counter")
        XCTAssertEqual(try station.hostValue("TOKEN", in: CredVectors.repo), "back")
    }

    func testOneWriteOfSeveralRowsIsOneConfirmationAndOneCommit() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let view = groupView, names = [dialf: "github.com/Agora-Build/Dialf"]
        let custodian = custodian(station, signer: signer, view: { _ in view }, nameOf: { names[$0] ?? $0 })
        try await custodian.save("TOKEN", "old")
        var list = try await custodian.names()
        list.entries.append(CredListEntry(reference: "OTHER", service: nil, description: "", scopes: [.global]))
        list.entries.append(CredListEntry(reference: "GITHUB_TOKEN", service: "GitHub", description: "Pushes", scopes: [CredVectors.repo]))
        try await custodian.apply([.put(scope: .global, reference: "TOKEN", content: .value(value: "new", sessions: [])),
            .put(scope: .global, reference: "OTHER", content: .value(value: "first", sessions: [])),
            .put(scope: CredVectors.repo, reference: "GITHUB_TOKEN", content: .value(value: "ghp", sessions: [])), .names(list)])
        XCTAssertEqual(signer.summaries.count, 2)
        XCTAssertEqual(signer.summaries[1].title, "Save TOKEN in Global.")
        XCTAssertEqual(signer.summaries[1].details, ["Save OTHER in Global.", "Save GITHUB_TOKEN in github.com/Agora-Build/Dialf.",
            "Update the list of names.", "Grants dev-1: github.com/Agora-Build/Dialf."])
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual(directory.counter, 2)
        // Global's next manifest and the new repo scope's first, at the directory's counter.
        XCTAssertEqual(directory.entries.map(\.manifestCounter), [2, 2])
        XCTAssertEqual(try station.hostValue("TOKEN"), "new")
        XCTAssertEqual(try station.hostValue("OTHER"), "first")
        XCTAssertEqual(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "ghp")
        // A row changed twice in one commit is refused.
        do {
            try await custodian.apply([.put(scope: .global, reference: "OTHER", content: .value(value: "a", sessions: [])),
                .put(scope: .global, reference: "OTHER", content: .value(value: "b", sessions: []))])
            XCTFail("a row twice")
        } catch RemoteCredentialError.refused {}
    }

    // MARK: - Conflicts, lost answers and the floor

    func testAConflictWithNothingMovedIsLeftToTheCaller() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage, signer: signer)
        // The Station no longer admits the commit's grant: a 409, and its directory stays as it was.
        let certificates = station.locked { station.certificates }
        station.locked { station.beforeCommit = { station.certificates = [:] } }
        do { try await custodian.save("TOKEN", "one"); XCTFail("built again") } catch RemoteCredentialError.refused(let detail) {
            XCTAssertEqual(detail, "The Station refused this change (grant: no certificate). Its credentials are as they were; nothing was saved.")
        }
        XCTAssertEqual(signer.summaries.count, 1, "one confirmation, no second variant")
        XCTAssertEqual(station.locked { station.commitBodies.count }, 1)
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertNil(station.directory)
        station.locked { (station.beforeCommit, station.certificates) = (nil, certificates) }

        // The owner's own retry signs directory 1 again: taking the next counter waits for Atem's builder.
        try await custodian.save("TOKEN", "one")
        XCTAssertEqual(station.directoryStatement?.counter, 1)

        // A routine commit signs its three statements once, not once per attempt.
        try await custodian.connect(openRouter, connection(key: "sk-or-1"), in: [.global])
        let routine = signer.routine, asked = signer.summaries.count
        station.locked { station.faults = [.conflict] }
        do { try await custodian.connect(openRouter, connection(key: "sk-or-2"), in: [.global]); XCTFail("built again") }
        catch RemoteCredentialError.refused(let detail) { XCTAssertTrue(detail.hasPrefix("The Station refused this change"), detail) }
        XCTAssertEqual(signer.routine, routine + 3)
        XCTAssertEqual(signer.summaries.count, asked)
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try station.hostRead(.global, openRouter), connection(key: "sk-or-1"))
    }

    /// Another manager's commit lands while the owner confirms theirs: nothing is built again on what they haven't seen.
    /// A device-list change is, since what it calls for doesn't depend on that.
    func testAConflictAfterTheDirectoryMovedIsTheOwnersAndAListChangeStartsOver() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage, signer: signer)
        try await custodian.save("TOKEN", "one")
        // Directories 2 to 5, kept to land as another write's each time this Mac, back at directory 1, commits.
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        let keystore = try XCTUnwrap(storage.read())
        var later: [(RemoteCredentialSigned?, [String: RemoteCredentialSigned], [String: [String: RemoteCredentialRowWire]])] = []
        for value in ["two", "three", "four", "five"] {
            try await custodian.save("OTHER", value)
            later.append(station.locked { (station.directory, station.manifests, station.rows) })
        }
        station.locked {
            (station.directory, station.manifests, station.rows) = first
            station.beforeCommit = { if !later.isEmpty { (station.directory, station.manifests, station.rows) = later.removeFirst() } }
        }
        try storage.write(keystore)

        var asked = signer.summaries.count
        do {
            try await custodian.save("TOKEN", "new")
            XCTFail("built it again")
        } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(signer.summaries.count, asked + 1)
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(station.directoryStatement?.counter, 2)

        // One made from an older read asks nothing.
        do {
            try await custodian.apply([.names(CredNamesList(entries: [], defaults: []))], readAt: 1)
            XCTFail("wrote over a newer list")
        } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(signer.summaries.count, asked + 1)

        // The host left: the new key is built on directory 3, then on 4, and gives up after 5.
        asked = signer.summaries.count
        let before = CredListView(hosts: ["dev-1"], groups: []), after = CredListView(hosts: [], groups: [])
        do {
            _ = try await custodian.listChanged(before: before, after: after)
            XCTFail("kept retrying")
        } catch RemoteCredentialError.stationKeptChanging {}
        XCTAssertEqual(signer.summaries.count, asked + 3)
        XCTAssertEqual(signer.summaries.last?.details.first, "The Station changed while saving; approve again.")
        XCTAssertEqual(station.directoryStatement?.counter, 5)
        _ = try await custodian.listChanged(before: before, after: after)
        XCTAssertEqual(signer.summaries.count, asked + 4)
        XCTAssertEqual(station.directoryStatement?.counter, 6)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.names.entries.map(\.reference), ["TOKEN", "OTHER"])
    }

    func testAConflictAfterTheCommitLandedAppliesItAndKeepsItsNewKey() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let storage = CredMemoryStorage()
        let view = groupView
        let custodian = custodian(station, storage: storage, signer: signer, view: { _ in view })
        try await custodian.save("TOKEN", "one")

        // The Station holds the commit and answers 409, as it does to the same bytes sent twice.
        station.locked { station.faults = [.applyThenConflict] }
        try await custodian.save("GITHUB_TOKEN", "ghp", in: CredVectors.repo)
        XCTAssertEqual(signer.summaries.count, 2, "nothing was built again")
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try storage.keystore().directory?.counter, 2)
        let copied = try await custodian.content(scope: CredVectors.repo, reference: "GITHUB_TOKEN")
        XCTAssertEqual(copied, .value(value: "ghp", sessions: []))

        // The same on a resend: the first send's answer was lost, and the commit lands before the second is weighed.
        station.locked { station.faults = [.loseBeforeApply, .applyThenConflict] }
        do { try await custodian.save("DEPLOY_TOKEN", "deploy", in: .host("dev-1")); XCTFail("no error") }
        catch RemoteCredentialStationError.unavailable {}
        XCTAssertNotNil(try storage.keystore().pending)
        let overview = try await custodian.overview()
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(signer.summaries.count, 3)
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, .host("dev-1"), CredVectors.repo])
        XCTAssertEqual(overview.grantsDue, 0)
        XCTAssertEqual(try station.hostValue("DEPLOY_TOKEN", in: .host("dev-1")), "deploy")
    }

    func testAnOlderOrWithheldStateKeepsThePendingCommit() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let view = groupView
        let custodian = custodian(station, storage: storage, view: { _ in view })
        try await custodian.save("TOKEN", "one")
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        try await custodian.save("TOKEN", "two")
        // Directory 3 lands with a new scope's key, and its answer is lost.
        station.locked { station.faults = [.applyThenLose] }
        do { try await custodian.save("GITHUB_TOKEN", "ghp", in: CredVectors.repo); XCTFail("no error") }
        catch RemoteCredentialStationError.unavailable {}
        let landed = station.locked { (station.directory, station.manifests, station.rows) }
        let pending = try XCTUnwrap(storage.keystore().pending)

        // A read the floor refuses shows neither the commit nor its base, and proves nothing about it.
        station.locked { (station.directory, station.manifests, station.rows) = first }
        do { _ = try await custodian.overview(); XCTFail("rolled back") } catch RemoteCredentialError.stale {}
        XCTAssertEqual(try storage.keystore().pending, pending)
        station.locked { station.directory = nil }
        do { _ = try await custodian.overview(); XCTFail("withheld") } catch RemoteCredentialError.withheld(let floor) {
            XCTAssertEqual(floor, 2)
        }
        XCTAssertEqual(try storage.keystore().pending, pending)

        station.locked { (station.directory, station.manifests, station.rows) = landed }
        let overview = try await custodian.overview()
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, CredVectors.repo])
        XCTAssertEqual(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "ghp")
    }

    func testACommitTooLargeForTheStationIsNeverKeptToResend() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.save("TOKEN", "one")
        // 210 values of 64,000 bytes seal to more than the 15 MiB of one commit.
        var list = try await custodian.names()
        var changes: [RemoteCredentialChange] = []
        let value = String(repeating: "v", count: 64_000)
        for number in 0..<210 {
            list.entries.append(CredListEntry(reference: "BIG_\(number)", service: nil, description: "", scopes: [.global]))
            changes.append(.put(scope: .global, reference: "BIG_\(number)", content: .value(value: value, sessions: [])))
        }
        let sent = station.locked { station.commitBodies.count }
        do { try await custodian.apply(changes + [.names(list)]); XCTFail("sent") } catch RemoteCredentialStationError.tooLarge {}
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertNil(try storage.keystore().pending)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.reference) }, [["TOKEN"]])

        // A pending commit the Station answers 413 on its resend is dropped, so the read goes on.
        station.locked { station.faults = [.loseBeforeApply, .tooLarge] }
        do { try await custodian.save("TOKEN", "two"); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        XCTAssertNotNil(try storage.keystore().pending)
        _ = try await custodian.overview()
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try station.hostValue("TOKEN"), "one")
    }

    func testOverlappingWritesRunOneAtATimeAndBothLand() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let view = groupView
        let custodian = custodian(station, storage: storage, view: { _ in view })
        try await custodian.save("TOKEN", "one")
        let held = try await custodian.names()
        let list = CredNamesList(entries: held.entries + [CredListEntry(reference: "GITHUB_TOKEN", service: nil, description: "",
            scopes: [CredVectors.repo])], defaults: [])
        let sessions = connection(key: "sk-or-1", sessions: ["ses-abcdefghij23"])
        // Each adds a scope with a new key. The first commit to reach the Station waits there while the other write is called.
        station.locked { station.faults = [.slow] }
        async let repo: Void = custodian.apply([.put(scope: CredVectors.repo, reference: "GITHUB_TOKEN",
            content: .value(value: "ghp", sessions: [])), .names(list)])
        async let host: Void = custodian.apply([.put(scope: .host("dev-1"), reference: openRouter, content: sessions)])
        _ = try await (repo, host)

        XCTAssertEqual(station.directoryStatement?.counter, 3)
        let keystore = try storage.keystore()
        XCTAssertNil(keystore.pending)
        XCTAssertEqual(keystore.directory?.counter, 3)
        XCTAssertEqual(keystore.scopes.count, 3)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.map(\.scope), [.global, .host("dev-1"), CredVectors.repo])
        XCTAssertEqual(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "ghp")
        XCTAssertEqual(try station.hostRead(.host("dev-1"), openRouter), sessions)
    }

    func testALostAnswerIsRecognizedAndAnUnappliedCommitResendsTheSameBytes() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage, signer: signer)
        try await custodian.save("TOKEN", "one")

        // Applied, answer lost: the next read sees its own directory and keeps it.
        station.locked { station.faults = [.applyThenLose] }
        do { try await custodian.save("TOKEN", "two"); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        XCTAssertNotNil(try storage.keystore().pending)
        _ = try await custodian.overview()
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try storage.keystore().directory?.counter, 2)

        // Not applied: exactly the signed bytes again, with no new signature.
        station.locked { station.faults = [.loseBeforeApply] }
        do { try await custodian.save("TOKEN", "three"); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        let signed = signer.signed
        let first = try XCTUnwrap(station.locked { station.commitBodies.last })
        _ = try await custodian.overview()
        XCTAssertEqual(station.locked { station.commitBodies.last }, first)
        XCTAssertEqual(signer.signed, signed)
        XCTAssertEqual(station.directoryStatement?.counter, 3)
        XCTAssertEqual(try station.hostValue("TOKEN"), "three")
        XCTAssertNil(try storage.keystore().pending)
    }

    func testAPendingCommitOvertakenByAnotherWriteIsDropped() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.save("TOKEN", "one")
        let before = station.locked { (station.directory, station.manifests, station.rows) }
        let keystore = try XCTUnwrap(storage.read())
        try await custodian.save("TOKEN", "two")
        let after = station.locked { (station.directory, station.manifests, station.rows) }
        // As if directory 2 were another write's: rewind to directory 1, then lose an unapplied commit on top of it.
        station.locked { (station.directory, station.manifests, station.rows) = before }
        station.locked { station.faults = [.loseBeforeApply] }
        try storage.write(keystore)
        do { try await custodian.save("TOKEN", "three"); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        // Directory 2 lands instead (another write's): the pending one is dropped, not sent.
        station.locked { (station.directory, station.manifests, station.rows) = after }
        let sent = station.locked { station.commitBodies.count }
        _ = try await custodian.overview()
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try storage.keystore().directory?.hash, after.0?.hash)
        try await custodian.save("TOKEN", "four")
        XCTAssertEqual(station.directoryStatement?.counter, 3)
    }

    func testAWithheldOrRolledBackDirectoryChangesNothing() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.save("TOKEN", "one")
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        try await custodian.save("TOKEN", "two")
        let held = station.locked { (station.directory, station.manifests, station.rows) }

        station.locked { station.directory = nil }
        do { _ = try await custodian.overview(); XCTFail("withheld") } catch RemoteCredentialError.withheld(let floor) {
            XCTAssertEqual(floor, 2)
        }
        station.locked { (station.directory, station.manifests, station.rows) = first }
        let sent = station.locked { station.commitBodies.count }
        do { try await custodian.save("TOKEN", "three"); XCTFail("rolled back") } catch let error as RemoteCredentialError {
            switch error {
            case .stale, .invalidStation: break
            default: XCTFail("\(error)")
            }
        }
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        station.locked { (station.directory, station.manifests, station.rows) = held }
        try await custodian.save("TOKEN", "three")
        XCTAssertEqual(try station.hostValue("TOKEN"), "three")
    }

    func testARollbackToAnOlderDirectoryIsRefusedAndTheFloorStays() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.save("TOKEN", "one")
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        try await custodian.save("GITHUB_TOKEN", "ghp", in: CredVectors.repo)
        let floor = try storage.keystore().directory
        station.locked { (station.directory, station.manifests, station.rows) = first }
        let sent = station.locked { station.commitBodies.count }
        do { try await custodian.save("TOKEN", "two"); XCTFail("built on a rolled-back directory") } catch let error as RemoteCredentialError {
            switch error {
            case .stale, .invalidStation: break
            default: XCTFail("\(error)")
            }
        }
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertEqual(try storage.keystore().directory, floor, "the floor never moves back")
    }

    func testATamperedRowIsNeverOpened() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.save("TOKEN", "one")
        try await custodian.save("OTHER", "two")
        let scope = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        station.locked {
            // Every row gets another row's value.
            let rows = station.rows[scope]!
            let names = rows.keys.sorted()
            for (at, name) in names.enumerated() {
                station.rows[scope]![name] = RemoteCredentialRowWire(row: rows[name]!.row,
                    value: rows[names[(at + 1) % names.count]]!.value, name: rows[name]!.name)
            }
        }
        do { _ = try await custodian.content(scope: .global, reference: "TOKEN"); XCTFail("opened") } catch RemoteCredentialError.invalidStation {}
    }

    func testTheKeystoreOfAnotherShapeIsRefusedAndKept() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.save("TOKEN", "one")
        try storage.edit { $0.format = 1 }
        let held = try storage.read()
        do { _ = try await custodian.overview(); XCTFail("read another format") } catch RemoteCredentialError.keystoreUnreadable {}
        XCTAssertEqual(try storage.read(), held)
    }

    // MARK: - Another manager's directory

    func testADirectoryThisManagerHoldsNoKeysOfIsNotWrittenOver() async throws {
        let station = try await certified()
        let original = CredMemoryStorage()
        try await custodian(station, storage: original).save("TOKEN", "one")
        let held = station.locked { station.directory }

        // This manager's keystore lost (a reinstall): the Station's directory isn't one it holds keys for.
        let fresh = custodian(station)
        let overview = try await fresh.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-1"))
        XCTAssertFalse(overview.waitingForKeys, "no other P-256 manager could hand them over")
        XCTAssertEqual(overview.scopes, [])
        XCTAssertEqual(overview.grantsDue, 0)
        do { try await fresh.save("TOKEN", "two"); XCTFail("wrote over it") } catch RemoteCredentialError.takeoverRequired(let signer) {
            XCTAssertEqual(signer, "mgr-1")
        }
        let granted = try await fresh.grant()
        XCTAssertEqual(granted, 0)
        XCTAssertEqual(station.locked { station.directory }, held)
        XCTAssertEqual(try station.hostValue("TOKEN"), "one")
    }

    func testARemovedManagersDirectoryIsNotWrittenOver() async throws {
        let station = try await certified()
        // mgr-old wrote directory 40 while current; it's removed now, so nothing it signed verifies.
        let directory = CredDirectory(account: CredVectors.account, signer: "mgr-old", counter: 40, indexKid: "0badc0de", entries: [])
        let statement = try credStatementEncode(statement: .directory(directory: directory))
        station.locked {
            station.directory = RemoteCredentialSigned(statement: statement,
                signature: try! CredVectors.sign(statement, secret: CredVectors.removedManagerSecret))
        }
        let custodian = custodian(station)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-old"))
        XCTAssertFalse(overview.waitingForKeys)
        XCTAssertEqual(overview.directoryCounter, 40)
        do { try await custodian.save("TOKEN", "mine"); XCTFail("wrote over it") } catch RemoteCredentialError.takeoverRequired {}
    }

    func testOnlyACurrentP256ManagerWrites() async throws {
        let station = try await certified()
        for device in ["viewer-1", "mgr-ed", "mgr-old", "svc-1", "nobody"] {
            do {
                try await custodian(station, as: device).save("TOKEN", "v")
                XCTFail("\(device) wrote")
            } catch RemoteCredentialError.notManager {}
        }
        XCTAssertNil(station.directory)
    }

    // MARK: - Grants

    func testAHostScopesKeyIsGrantedOnlyToThatHost() async throws {
        try CredVectors.addHost("dev-2", to: log, now: now)
        let station = CredMemoryStation(log: log)
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        let second = Data(repeating: 0x42, count: 32)
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.uploadCertificate(device: "dev-2", certificate: CredVectors.certificate(log: log, device: "dev-2",
            devicePub: second, host: "dev-2"))

        try await custodian.save("TOKEN", "everywhere")
        try await custodian.save("DEPLOY_TOKEN", "only dev-2", in: .host("dev-2"))
        XCTAssertEqual(signer.summaries.last?.details.last, "Grants dev-2: host dev-2.")
        let overview = try await custodian.overview()
        let global = try XCTUnwrap(overview.scopes.first { $0.scope == .global }).scopeHmac
        let host = try XCTUnwrap(overview.scopes.first { $0.scope == .host("dev-2") }).scopeHmac
        let holders = station.locked { Dictionary(grouping: station.grants, by: { $0.grant.scopeHmac ?? "index" })
            .mapValues { Set($0.map(\.grant.deviceId)) } }
        XCTAssertEqual(holders, ["index": ["dev-1", "dev-2"], global: ["dev-1", "dev-2"], host: ["dev-2"]])
        XCTAssertEqual(overview.hosts.map(\.calledFor), [[global], [global, host]])
        XCTAssertEqual(overview.grantsDue, 0)
        // dev-1 holds the index key, so it finds the row, and no key to open it.
        XCTAssertThrowsError(try station.hostValue("DEPLOY_TOKEN", in: .host("dev-2")))
        XCTAssertEqual(try station.hostValue("TOKEN"), "everywhere")
        // The core refuses that key for any other host, whoever asks.
        let directory = try XCTUnwrap(station.directoryStatement)
        let key = CredKeyToGrant(grantType: .scope, scope: .host("dev-2"), scopeHmac: host,
            kid: try XCTUnwrap(directory.entries.first { $0.scopeHmac == host }).kid, dirCounter: directory.counter)
        XCTAssertThrowsError(try credGrantRequest(log: log, signer: "mgr-1", grant: key,
            key: CredKey(kid: key.kid, key: Data(repeating: 1, count: 32)),
            device: CredDevice(deviceId: "dev-1", devicePub: try CredVectors.devicePub()))) { error in
            guard case AtemError.Credential("mismatch", let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "a host scope's key is granted only to that host")
        }
    }

    func testAHostVerifiedAfterTheWriteIsGrantedOnRequest() async throws {
        let station = CredMemoryStation(log: log)
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.save("TOKEN", "one")
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let waiting = try await custodian.overview()
        XCTAssertEqual(waiting.hosts.first?.state, .missing)
        XCTAssertEqual(waiting.hosts.first?.calledFor, [waiting.scopes[0].scopeHmac])
        XCTAssertEqual(waiting.grantsDue, 0, "nothing to send before the host verifies")
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        let due = try await custodian.overview()
        XCTAssertEqual(due.grantsDue, 2)
        let granted = try await custodian.grant()
        XCTAssertEqual(granted, 2)
        XCTAssertEqual(signer.summaries.last, RemoteCredentialSummary(title: "Grant access to Atem credentials.",
            details: ["Grants dev-1: the credential index, Global."]))
        XCTAssertEqual(try station.hostValue("TOKEN"), "one")
        let again = try await custodian.grant()
        XCTAssertEqual(again, 0)
    }

    func testANewCertificateForTheHostGetsFreshGrants() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.save("TOKEN", "one")
        // Re-verified with another device key: the Station drops the old grants.
        let other = Data(repeating: 0x42, count: 32)
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log, devicePub: other))
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let granted = try await custodian.grant()
        XCTAssertEqual(granted, 2)
        XCTAssertTrue(station.locked { station.grants.allSatisfy { $0.grant.devicePub == other } })
    }

    // MARK: - What a device-list change calls for

    func testAHostThatLeavesAGroupLosesItsKeyAndTheOnesThatStayGetTheNewOne() async throws {
        try CredVectors.addHost("dev-2", to: log, now: now)
        let station = CredMemoryStation(log: log)
        let both = CredListView(hosts: ["dev-1", "dev-2"], groups: [CredLiveGroup(groupId: CredVectors.groupID,
            hosts: ["dev-1", "dev-2"], repos: [dialf])])
        let box = ViewBox(both)
        let custodian = custodian(station, view: { _ in box.view })
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.uploadCertificate(device: "dev-2", certificate: CredVectors.certificate(log: log, device: "dev-2",
            devicePub: Data(repeating: 0x42, count: 32), host: "dev-2"))
        try await custodian.save("TOKEN", "global")
        try await custodian.save("AGORA_KEY", "group", in: CredVectors.group)
        try await custodian.save("GITHUB_TOKEN", "repo", in: CredVectors.repo)
        let before = try XCTUnwrap(station.directoryStatement)

        var after = both
        after.groups[0].hosts = ["dev-1"]
        box.view = after
        let calls = try await custodian.listChanged(before: both, after: after)
        XCTAssertEqual(calls.indexKey, false)
        XCTAssertEqual(Set(calls.newKeys), [CredVectors.group, CredVectors.repo])
        XCTAssertEqual(calls.deleted, [])
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual(directory.counter, before.counter + 1, "one commit")
        let overview = try await custodian.overview()
        let global = try XCTUnwrap(overview.scopes.first { $0.scope == .global })
        for scope in overview.scopes where scope.scope != .global {
            XCTAssertNotEqual(scope.kid, before.entries.first { $0.scopeHmac == scope.scopeHmac }?.kid)
            XCTAssertEqual(scope.rows.map(\.version), [1], "sealed again at its version")
            let holders = station.locked { Set(station.grants.filter { $0.grant.scopeHmac == scope.scopeHmac }.map(\.grant.deviceId)) }
            XCTAssertEqual(holders, ["dev-1"], "\(scope.scope)")
        }
        XCTAssertEqual(global.kid, before.entries.first { $0.scopeHmac == global.scopeHmac }?.kid)
        XCTAssertEqual(try station.hostValue("AGORA_KEY", in: CredVectors.group), "group")
        XCTAssertEqual(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "repo")
        XCTAssertEqual(overview.grantsDue, 0)
    }

    func testARemovedGroupsScopeGoesWithItsNamedValuesAndAJoiningHostIsGranted() async throws {
        let station = try await certified()
        let none = CredListView(hosts: ["dev-1"], groups: [])
        let box = ViewBox(none)
        let custodian = custodian(station, view: { _ in box.view })
        try await custodian.save("TOKEN", "global")
        var list = try await custodian.names()
        list.entries.append(CredListEntry(reference: "Agora:Astation dev", service: nil, description: "The dev group",
            scopes: [CredVectors.group]))
        list.entries.append(CredListEntry(reference: "NPM_TOKEN", service: nil, description: "", scopes: [CredVectors.group]))
        list.entries.append(CredListEntry(reference: openRouter, service: nil, description: "", scopes: [.global, CredVectors.group]))
        list.defaults = [CredListDefault(service: "Agora", reference: "Agora:Astation dev", groupId: nil),
            CredListDefault(service: "OpenRouter", reference: openRouter, groupId: CredVectors.groupID)]
        let agora = CredContent.connection(publicFields: [CredField(name: "app_id", value: String(repeating: "0a", count: 16))],
            secretFields: [], sessions: [])
        try await custodian.apply([.put(scope: CredVectors.group, reference: "Agora:Astation dev", content: agora),
            .put(scope: CredVectors.group, reference: "NPM_TOKEN", content: .value(value: "npm-1", sessions: [])),
            .put(scope: .global, reference: openRouter, content: connection(key: "sk-or-1")),
            .put(scope: CredVectors.group, reference: openRouter, content: connection(key: "sk-or-1")), .names(list)])
        XCTAssertThrowsError(try station.hostRead(CredVectors.group, openRouter), "no host is in the group yet")

        // dev-1 joins the group: the group's key, with no new commit.
        let joined = groupView
        box.view = joined
        let commits = station.locked { station.commitBodies.count }
        let join = try await custodian.listChanged(before: none, after: joined)
        XCTAssertEqual(join, CredKeyChanges(indexKey: false, newKeys: [], deleted: []))
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits)
        XCTAssertEqual(try station.hostRead(CredVectors.group, openRouter), connection(key: "sk-or-1"))

        // group_remove: its scope and rows go, and the list names it no more. The connection that was only there stays
        // in the list, with what the owner said of it.
        box.view = none
        let removed = try await custodian.listChanged(before: joined, after: none)
        XCTAssertEqual(removed.deleted, [CredVectors.group])
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.map(\.scope), [.global])
        XCTAssertEqual(overview.names.entries.map(\.reference), ["TOKEN", "Agora:Astation dev", openRouter])
        XCTAssertEqual(overview.names.entries.map(\.scopes), [[.global], [], [.global]])
        XCTAssertEqual(overview.names.entries[1].description, "The dev group")
        XCTAssertEqual(overview.names.defaults, [CredListDefault(service: "Agora", reference: "Agora:Astation dev", groupId: nil)])
        XCTAssertEqual(try station.hostRead(.global, openRouter), connection(key: "sk-or-1"))
        XCTAssertThrowsError(try station.hostRead(CredVectors.group, openRouter))

        // remove_host asks for a new index key and a new key of global's.
        let global = try XCTUnwrap(station.directoryStatement?.entries.first)
        box.view = CredListView(hosts: [], groups: [])
        let gone = try await custodian.listChanged(before: none, after: box.view)
        XCTAssertEqual(gone.indexKey, true)
        XCTAssertEqual(gone.newKeys, [.global])
        XCTAssertNotEqual(station.directoryStatement?.entries.first?.kid, global.kid)
        XCTAssertNotEqual(station.directoryStatement?.entries.first?.scopeHmac, global.scopeHmac)
        XCTAssertThrowsError(try station.hostValue("TOKEN"), "dev-1 holds no grant at the new kid")
    }

    func testAnAppliedEntryIsReadThroughTheClientsOwnListView() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.save("TOKEN", "global")
        let global = try XCTUnwrap(station.directoryStatement?.entries.first)
        let before = log.snapshot()
        try CredVectors.addHost("dev-2", to: log, now: now)
        let joined = log.snapshot()
        let join = try await custodian.listChanged(before: before, after: joined)
        XCTAssertEqual(join, CredKeyChanges(indexKey: false, newKeys: [], deleted: []))
        XCTAssertEqual(station.directoryStatement?.entries.first?.kid, global.kid)

        try CredVectors.removeHost("dev-1", from: log, now: now)
        let gone = try await custodian.listChanged(before: joined, after: log)
        XCTAssertEqual(gone, CredKeyChanges(indexKey: true, newKeys: [.global], deleted: []))
        XCTAssertNotEqual(station.directoryStatement?.entries.first?.kid, global.kid)
        XCTAssertThrowsError(try station.hostValue("TOKEN"), "dev-1 holds no grant at the new kid")
    }

    func testAnEntryWhoseReposCannotBeReadMakesNoKeyAndTheCredentialsStayReadable() async throws {
        struct Unreadable: Error {}
        let station = try await certified(), signer = CredTestSigner(), repo = dialf
        let repos = RepoBox([repo])
        let custodian = custodian(station, signer: signer) { log in
            CredListView(hosts: RemoteCredentialHostCheck.hosts(log), groups: try log.groups().map {
                guard let held = repos.value($0.reposHash) else { throw Unreadable() }
                return CredLiveGroup(groupId: $0.id, hosts: $0.hosts, repos: held)
            })
        }
        func group(_ hash: String?) -> GroupInfo {
            GroupInfo(id: CredVectors.groupID, name: "Web", address: "Web", hosts: ["dev-1"], messaging: false, reposHash: hash)
        }
        try CredVectors.setGroup(group(RepoBox.hash), to: log, now: now)
        try await custodian.save("GITHUB_TOKEN", "repo", in: CredVectors.repo)
        XCTAssertEqual(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "repo", "its group's host holds the repo's key")
        let kid = try await custodian.overview().scopes.first { $0.scope == CredVectors.repo }?.kid
        let asked = signer.summaries.count, commits = station.locked { station.commitBodies.count }

        // The repo leaves the group, and the older document can't be read: nothing is signed or written.
        let before = log.snapshot()
        try CredVectors.setGroup(group(nil), to: log, now: now)
        repos.unreadable = true
        do {
            _ = try await custodian.listChanged(before: before, after: log)
            XCTFail("changed the keys with repos it couldn't read")
        } catch { XCTAssertTrue(error is Unreadable, "\(error)") }
        XCTAssertEqual(signer.summaries.count, asked)
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits)

        // Reading the credentials needs no repos.
        try CredVectors.setGroup(group(RepoBox.hash), to: log, now: now)
        var overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.first { $0.scope == CredVectors.repo }?.rows.map(\.reference), ["GITHUB_TOKEN"])
        XCTAssertEqual(overview.hosts.map(\.calledFor), [[]])

        // Once it can be read, the repo's key is replaced and dev-1 gets no further one.
        repos.unreadable = false
        let held = log.snapshot()
        try CredVectors.setGroup(group(nil), to: log, now: now)
        let calls = try await custodian.listChanged(before: held, after: log)
        XCTAssertEqual(calls.newKeys, [CredVectors.repo])
        overview = try await custodian.overview()
        XCTAssertNotEqual(overview.scopes.first { $0.scope == CredVectors.repo }?.kid, kid)
        XCTAssertThrowsError(try station.hostValue("GITHUB_TOKEN", in: CredVectors.repo), "dev-1 holds no grant at the new kid")
    }
}

final class RemoteCredentialHostCheckTests: XCTestCase {
    func testOnlyACertificateBoundToTheNewestAddHostAuthenticatesTheDeviceKey() throws {
        let (log, _, now) = try CredVectors.list()
        XCTAssertEqual(RemoteCredentialHostCheck.hosts(log), ["dev-1"])
        let devicePub = try CredVectors.devicePub()
        let good = try CredVectors.certificate(log: log)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: good, now: now), .bound(devicePub: devicePub))
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: nil, now: now), .missing)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "host-old", certificate: good, now: now), .removed)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "nobody", certificate: good, now: now), .removed)

        let refused: [(String, RemoteCredentialCertificate)] = [
            ("another channel key", try CredVectors.certificate(log: log, channel: Data(repeating: 0x5d, count: 32))),
            ("a stale trust generation", try CredVectors.certificate(log: log, trustGen: (log.host(hostId: "dev-1")?.hostTrustGen ?? 0) + 1)),
            ("another host's certificate", try CredVectors.certificate(log: log, device: "host-old")),
            ("another account's", try CredVectors.certificate(log: log, account: "acct-2")),
            ("a certificate by a manager that didn't add the host", try CredVectors.certificate(log: log, signer: CredVectors.viewerSecret)),
            ("a removed manager's", try CredVectors.certificate(log: log, signer: CredVectors.removedManagerSecret)),
            ("another ceremony's transcript", try CredVectors.certificate(log: log, nonceS: Data(repeating: 0x5f, count: 32))),
        ]
        for (what, certificate) in refused {
            guard case .refused = RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: certificate, now: now) else {
                XCTFail("accepted \(what)")
                continue
            }
        }
        var bytes = good.certificate.statement
        bytes.append(0)
        let trailing = RemoteCredentialCertificate(hostTrustGen: good.hostTrustGen,
            certificate: RemoteCredentialSigned(statement: bytes, signature: try CredVectors.sign(bytes)),
            hostChannelPub: good.hostChannelPub, nonceA: good.nonceA, nonceS: good.nonceS)
        guard case .refused = RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: trailing, now: now) else {
            return XCTFail("accepted trailing bytes")
        }
    }

    func testAStationWithARefusedCertificateGetsNoGrant() async throws {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log)
        let bad = try CredVectors.certificate(log: log, signer: CredVectors.viewerSecret)
        station.locked { station.certificates["dev-1"] = bad }
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1", keyID: "mgr-1-key",
            station: station, storage: CredMemoryStorage(), membership: { log }, signing: CredTestSigner(), clock: { now })
        try await custodian.save("TOKEN", "v")
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let overview = try await custodian.overview()
        guard case .refused = overview.hosts.first?.state else { return XCTFail("\(String(describing: overview.hosts.first))") }
    }
}

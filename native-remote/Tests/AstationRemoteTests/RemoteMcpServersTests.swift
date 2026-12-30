import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

private let everywhere = RemoteConnectionPlace(scope: "global", id: nil)
private let onHost = RemoteConnectionPlace(scope: "host", id: "dev-1")
private let inGroup = RemoteConnectionPlace(scope: "group", id: CredVectors.groupID)
private let global = CredScope.global, group = CredVectors.group, host = CredScope.host("dev-1")

final class RemoteMcpServersTests: XCTestCase {
    private var account: Account!
    private var store: RemoteCredentialStore!

    override func setUp() async throws {
        account = try await Account()
        store = account.store
    }

    private var github: RemoteMcpServer {
        RemoteMcpServer(name: "GitHub", places: [everywhere], url: "https://api.example.com/mcp/",
            keys: [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer example-1")])
    }

    private var database: RemoteMcpServer {
        RemoteMcpServer(name: "Database", places: [inGroup], command: "npx", args: ["-y", "@example/db", "two words"],
            keys: [RemoteMcpKey(kind: .variable, name: "DB_URL", value: "example-db"), RemoteMcpKey(kind: .variable, name: "API_KEY", value: "")])
    }

    private func save(_ server: RemoteMcpServer) async throws {
        try await store.save(server, revision: try await store.mcpServers().revision)
    }

    /// The saved server with a change, as a page saves it.
    private func change(_ name: String, _ change: (inout RemoteMcpServer) -> Void) async throws {
        let read = try await store.mcpServers()
        var server = try XCTUnwrap(read.servers.first { $0.name == name })
        change(&server)
        try await store.save(server, revision: read.revision)
    }

    private func servers() async throws -> [RemoteMcpServer] { try await store.mcpServers().servers }

    private func atHost(_ scope: CredScope, _ reference: String) throws -> (shown: [CredField], secret: [CredField], sessions: [String])? {
        guard case .connection(let shown, let secret, let sessions)? = try account.hostRead(scope, reference) else { return nil }
        return (shown, secret, sessions)
    }

    func testAWebAddressIsSavedWithItsKeyWhichNoReadGives() async throws {
        try await save(github)
        XCTAssertEqual(account.commits, 1)
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.signer.summaries.last?.title, "Save MCP server GitHub for every host.")
        let read = try await store.mcpServers()
        XCTAssertEqual(read, RemoteMcpServers(revision: "1", servers: [RemoteMcpServer(ref: "MCP:GitHub", name: "GitHub", places: [everywhere],
            url: "https://api.example.com/mcp/", keys: [RemoteMcpKey(kind: .header, name: "Authorization")])]))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(read), as: UTF8.self).contains("example-1"))

        let row = try XCTUnwrap(try atHost(global, "MCP:GitHub"))
        XCTAssertEqual(row.shown, [CredField(name: "url", value: "https://api.example.com/mcp/")])
        XCTAssertEqual(row.secret, [CredField(name: "headers", value: #"{"Authorization":"Bearer example-1"}"#)])
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [CredListEntry(reference: "MCP:GitHub", service: nil, description: "", scopes: [global])],
            defaults: []))
    }

    func testACommandIsSavedWithItsArgumentsAndVariables() async throws {
        try await save(database)
        let read = try await servers()
        XCTAssertEqual(read, [RemoteMcpServer(ref: "MCP:Database", name: "Database", places: [inGroup], command: "npx",
            args: ["-y", "@example/db", "two words"], keys: [RemoteMcpKey(kind: .variable, name: "API_KEY"),
                RemoteMcpKey(kind: .variable, name: "DB_URL")])])
        let row = try XCTUnwrap(try atHost(group, "MCP:Database"))
        XCTAssertEqual(row.shown, [CredField(name: "args", value: #"["-y","@example/db","two words"]"#), CredField(name: "command", value: "npx")])
        XCTAssertEqual(row.secret, [CredField(name: "env", value: #"{"DB_URL":"example-db","API_KEY":""}"#)])
    }

    func testAKeyThatIsNotTypedKeepsItsValueAndOneLeftOutGoes() async throws {
        try await save(github)
        try await change("GitHub") {
            $0.url = "https://mcp.example.com/"
            $0.keys.append(RemoteMcpKey(kind: .header, name: "X-Team", value: "red"))
        }
        var row = try XCTUnwrap(try atHost(global, "MCP:GitHub"))
        XCTAssertEqual(row.shown.map(\.value), ["https://mcp.example.com/"])
        XCTAssertEqual(row.secret.map(\.value), [#"{"Authorization":"Bearer example-1","X-Team":"red"}"#])

        try await change("GitHub") { $0.keys.removeAll { $0.name == "Authorization" } }
        row = try XCTUnwrap(try atHost(global, "MCP:GitHub"))
        XCTAssertEqual(row.secret.map(\.value), [#"{"X-Team":"red"}"#])
        try await change("GitHub") { $0.keys = [] }
        row = try XCTUnwrap(try atHost(global, "MCP:GitHub"))
        XCTAssertEqual(row.secret, [])

        // One that was never stored needs a value.
        let commits = account.commits
        do {
            try await change("GitHub") { $0.keys = [RemoteMcpKey(kind: .header, name: "X-New")] }
            XCTFail("saved no value")
        } catch RemoteCredentialError.invalidValue {}
        XCTAssertEqual(account.commits, commits)
    }

    func testWhatStandsAfterTheQuestionMarkIsAKey() async throws {
        try await save(RemoteMcpServer(name: "Search", places: [everywhere], url: "https://example.com/mcp?key=example-1&team=a"))
        var search = try await servers()[0]
        XCTAssertEqual(search.url, "https://example.com/mcp")
        XCTAssertEqual(search.keys, [RemoteMcpKey(kind: .query)])
        func query() throws -> String? { try atHost(global, "MCP:Search")?.secret.first { $0.name == "query" }?.value }
        XCTAssertEqual(try query(), "key=example-1&team=a")

        try await change("Search") { $0.url = "https://example.com/v2" }
        XCTAssertEqual(try query(), "key=example-1&team=a", "it stays while its row does")
        try await change("Search") { $0.url = "https://example.com/v2?key=example-2" }
        XCTAssertEqual(try query(), "key=example-2", "a typed one takes its place")
        try await store.changeKey(of: "MCP:Search", kind: .query, name: "", value: "key=example-3", revision: try await store.mcpServers().revision)
        XCTAssertEqual(try query(), "key=example-3")
        try await change("Search") { $0.keys = [] }
        XCTAssertNil(try query())
        search = try await servers()[0]
        XCTAssertEqual(search.url, "https://example.com/v2")
    }

    func testATickAsksNothingAndTheRowsStay() async throws {
        try await save(github)
        try await change("GitHub") { $0.places = [everywhere, inGroup] }
        let asked = account.asked, names = try await account.names()
        try await change("GitHub") { $0.on = false }
        XCTAssertEqual(account.asked, asked)
        XCTAssertGreaterThan(account.signer.routine, 0)
        for scope in [global, group] {
            let row = try XCTUnwrap(try atHost(scope, "MCP:GitHub"))
            XCTAssertEqual(row.shown.first { $0.name == "off" }?.value, "1")
            XCTAssertEqual(row.secret.map(\.value), [#"{"Authorization":"Bearer example-1"}"#])
        }
        var github = try await servers()[0]
        XCTAssertFalse(github.on)
        try await change("GitHub") { $0.on = true }
        github = try await servers()[0]
        XCTAssertTrue(github.on)
        XCTAssertEqual(account.asked, asked)
        let after = try await account.names()
        XCTAssertEqual(after, names)

        // The same again writes nothing.
        let commits = account.commits
        try await change("GitHub") { _ in }
        XCTAssertEqual(account.commits, commits)
    }

    func testATickOfOneWithArgumentsAndVariablesAsksNothing() async throws {
        try await save(database)
        // Settings that another app wrote with spaces in them stay as they are.
        try await account.custodian.apply([.put(scope: group, reference: "MCP:Database", content: .connection(
            publicFields: [CredField(name: "command", value: "npx"), CredField(name: "args", value: #"[ "-y", "@example\/db" ]"#)],
            secretFields: [CredField(name: "env", value: #"{ "B": "2", "A": "1" }"#)], sessions: []))])
        let asked = account.asked
        try await change("Database") { $0.on = false }
        XCTAssertEqual(account.asked, asked)
        let row = try XCTUnwrap(try atHost(group, "MCP:Database"))
        XCTAssertEqual(row.secret.map(\.value), [#"{ "B": "2", "A": "1" }"#])
    }

    func testAPlaceIsAddedAndRemovedWithTheSameContent() async throws {
        try await save(github)
        try await change("GitHub") { $0.places = [inGroup, onHost] }
        XCTAssertEqual(account.asked, 2)
        XCTAssertNil(try atHost(global, "MCP:GitHub"))
        for scope in [group, host] {
            XCTAssertEqual(try atHost(scope, "MCP:GitHub")?.secret.map(\.value), [#"{"Authorization":"Bearer example-1"}"#])
        }
        var server = try await servers()[0]
        XCTAssertEqual(server.places, [inGroup, onHost])
        try await change("GitHub") { $0.places = [onHost] }
        XCTAssertNil(try atHost(group, "MCP:GitHub"))
        XCTAssertNotNil(try atHost(host, "MCP:GitHub"))
        server = try await servers()[0]
        XCTAssertEqual(server.places, [onHost])

        let commits = account.commits
        do { try await change("GitHub") { $0.places = [] }; XCTFail("saved nowhere") } catch RemoteCredentialError.noScope {}
        XCTAssertEqual(account.commits, commits)
    }

    func testANewNameTakesTheRowsWithIt() async throws {
        try await save(github)
        try await save(database)
        try await change("GitHub") { $0.name = "GitHub work" }
        XCTAssertNil(try atHost(global, "MCP:GitHub"))
        XCTAssertEqual(try atHost(global, "MCP:GitHub work")?.secret.map(\.value), [#"{"Authorization":"Bearer example-1"}"#])
        var names = try await servers().map(\.name)
        XCTAssertEqual(names, ["GitHub work", "Database"], "it keeps its place in the list")

        // Only its capitals: one name to Atem, so the row stays and is written with them.
        try await change("GitHub work") { $0.name = "Github Work" }
        names = try await servers().map(\.name)
        XCTAssertEqual(names, ["Github Work", "Database"])
        let rows = try await account.rows(global)
        XCTAssertEqual(rows, ["MCP:Github Work v2"])
    }

    func testTwoServersThatAgentsWouldSeeAsOneAreRefused() async throws {
        try await save(github)
        do {
            try await save(RemoteMcpServer(name: "git hub", places: [inGroup], url: "https://example.com/mcp"))
            try await save(RemoteMcpServer(name: "Git_Hub", places: [inGroup], url: "https://example.com/mcp"))
            XCTFail("saved")
        } catch let refusal as RemoteMcpRefusal {
            XCTAssertEqual(refusal, RemoteMcpRefusal(code: .nameTwice))
            XCTAssertEqual(refusal.codeName, "name_twice")
        }
        let commits = account.commits
        do { try await change("git hub") { $0.name = "GITHUB" }; XCTFail("renamed over another") } catch is RemoteMcpRefusal {}
        XCTAssertEqual(account.commits, commits)
    }

    func testWhatTheCoreRefusesIsNotSigned() async throws {
        func refusal(_ change: (inout RemoteMcpServer) -> Void) async throws -> RemoteMcpRefusal? {
            var server = github
            change(&server)
            do { try await save(server) } catch let refusal as RemoteMcpRefusal { return refusal }
            return nil
        }
        var why = try await refusal { $0.name = "a.b" }
        XCTAssertEqual(why?.code, .name)
        why = try await refusal { $0.url = "ftp://example.com" }
        XCTAssertEqual(why?.code, .url)
        why = try await refusal { $0.keys[0].name = "not a header" }
        XCTAssertEqual(why?.code, .headers)
        why = try await refusal { $0.keys.append(RemoteMcpKey(kind: .header, name: "authorization", value: "again")) }
        XCTAssertEqual(why?.code, .headers, "a header is there once")
        why = try await refusal { ($0.url, $0.command) = (nil, "npx") }
        XCTAssertEqual(why, RemoteMcpRefusal(code: .member, member: "headers"))
        XCTAssertEqual(account.commits, 0)
        XCTAssertEqual(account.asked, 0)
    }

    func testAKeyChangesEverywhereAndKeepsTheOthers() async throws {
        try await save(database)
        try await change("Database") { $0.places = [inGroup, onHost] }
        let read = try await store.mcpServers()
        try await store.changeKey(of: "MCP:Database", kind: .variable, name: "DB_URL", value: "line 1\nline 2", revision: read.revision)
        XCTAssertEqual(account.asked, 3)
        for scope in [group, host] {
            XCTAssertEqual(try atHost(scope, "MCP:Database")?.secret.map(\.value), [#"{"API_KEY":"","DB_URL":"line 1\nline 2"}"#])
        }
        do {
            try await store.changeKey(of: "MCP:Database", kind: .variable, name: "OTHER", value: "1", revision: try await store.mcpServers().revision)
            XCTFail("changed a key that isn't there")
        } catch RemoteCredentialError.notFound {}
        do {
            try await store.changeKey(of: "MCP:Database", kind: .variable, name: "DB_URL", value: "1", revision: read.revision)
            XCTFail("changed on an old read")
        } catch RemoteCredentialStoreError.stale {}
    }

    func testOneSessionsRowsKeepTheirSessionsAndGoWithTheServer() async throws {
        try await save(github)
        try await change("GitHub") { $0.places = [inGroup] }
        let session = "ses-abcdefghij23"
        try await store.approve("MCP:GitHub", in: onHost, session: session, connections: { [] }, key: { _ in throw RemoteCredentialError.notFound })
        XCTAssertEqual(try atHost(host, "MCP:GitHub")?.sessions, [session])
        let sessions = try await store.sessions()
        XCTAssertEqual(sessions, [RemoteSessionAccess(reference: "MCP:GitHub", host: "dev-1", session: session)])

        let asked = account.asked
        try await change("GitHub") { $0.on = false }
        XCTAssertEqual(account.asked, asked)
        XCTAssertEqual(try atHost(host, "MCP:GitHub")?.shown.first { $0.name == "off" }?.value, "1")
        XCTAssertEqual(try atHost(host, "MCP:GitHub")?.sessions, [session])

        try await change("GitHub") {
            $0.on = true
            $0.name = "GitHub work"
        }
        XCTAssertNil(try atHost(host, "MCP:GitHub"))
        XCTAssertEqual(try atHost(host, "MCP:GitHub work")?.sessions, [session])

        // Once the host is ticked, the row is every session's.
        try await change("GitHub work") { $0.places = [inGroup, onHost] }
        XCTAssertEqual(try atHost(host, "MCP:GitHub work")?.sessions, [])
        try await change("GitHub work") { $0.places = [inGroup] }
        try await store.approve("MCP:GitHub work", in: onHost, session: session, connections: { [] }, key: { _ in throw RemoteCredentialError.notFound })

        try await store.deleteMcpServer("MCP:GitHub work", revision: try await store.mcpServers().revision)
        XCTAssertNil(try atHost(host, "MCP:GitHub work"))
        XCTAssertNil(try atHost(group, "MCP:GitHub work"))
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [], defaults: []))
    }

    func testAnApprovalCopiesTheRowsToOneMorePlace() async throws {
        try await save(github)
        try await change("GitHub") { $0.places = [inGroup] }
        try await store.approve("mcp:github", in: onHost, session: nil, connections: { [] }, key: { _ in throw RemoteCredentialError.notFound })
        let github = try await servers()[0]
        XCTAssertEqual(github.places, [inGroup, onHost])
        XCTAssertEqual(try atHost(host, "MCP:GitHub")?.secret.map(\.value), [#"{"Authorization":"Bearer example-1"}"#])
    }

    func testDeletingTakesTheRowsAndTheEntry() async throws {
        try await save(github)
        try await save(database)
        let read = try await store.mcpServers()
        try await store.deleteMcpServer("MCP:GitHub", revision: read.revision)
        XCTAssertNil(try atHost(global, "MCP:GitHub"))
        let left = try await servers().map(\.name)
        XCTAssertEqual(left, ["Database"])
        do { try await store.deleteMcpServer("MCP:Database", revision: read.revision); XCTFail("deleted on an old read") } catch
            RemoteCredentialStoreError.stale {}
        do {
            try await store.deleteMcpServer("Agora:Dev", revision: try await store.mcpServers().revision)
            XCTFail("deleted another service's")
        } catch RemoteCredentialError.notFound {}
    }

    func testASaveOnAStaleReadThrowsAndWritesNothing() async throws {
        let read = try await store.mcpServers()
        try await account.custodian.save("NPM_TOKEN", "npm-1")
        do { try await store.save(github, revision: read.revision); XCTFail("saved") } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(account.commits, 1)
    }

    /// Agora's projects, saved as its part of the page does, know nothing of the MCP servers.
    func testAnAgoraSaveLeavesTheServersAlone() async throws {
        try await save(github)
        try await account.custodian.apply([.names(CredNamesList(entries: try await account.names().entries, defaults: [
            CredListDefault(service: "MCP", reference: "MCP:GitHub", groupId: nil)]))])
        let project = RemoteAccountConnection.Item(id: "0123456789abcdef0123456789abcdef", name: "Dev")
        var agora = RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: [project])
        for places in [[everywhere], [everywhere, inGroup], []] {
            let read = try await store.read(agora)
            agora.only = [project.id]
            let ref = "Agora:Dev"
            try await store.save([agora], names: RemoteConnectionNames(entries: places.isEmpty ? [] : [.init(ref: ref, description: "", scopes: places)],
                defaults: places.isEmpty ? [] : [.init(service: "Agora", ref: ref, groupID: nil)]), revision: read.revision) {
                RemoteAgoraKey(appID: $0, certificate: "00112233445566778899aabbccddeeff")
            }
            let names = try await account.names()
            XCTAssertEqual(names.entries.last?.reference, "MCP:GitHub")
            XCTAssertTrue(names.defaults.contains { $0.reference == "MCP:GitHub" })
            XCTAssertEqual(try atHost(global, "MCP:GitHub")?.secret.map(\.value), [#"{"Authorization":"Bearer example-1"}"#])
            let servers = try await servers()
            XCTAssertEqual(servers.map(\.name), ["GitHub"])
        }
        let updated = try await store.update([agora]) { RemoteAgoraKey(appID: $0, certificate: "") }
        XCTAssertEqual(updated, 0)
        let held = try await store.connections(in: [everywhere])
        XCTAssertEqual(held, ["MCP:GitHub"], "a removed host held it")
    }

    func testAServerWhosePlacesAllWentIsLeftOutOfTheList() {
        let list = CredNamesList(entries: [
            CredListEntry(reference: "MCP:GitHub", service: nil, description: "", scopes: [group]),
            CredListEntry(reference: "MCP:Database", service: nil, description: "", scopes: [group, global]),
            CredListEntry(reference: "Agora:Dev", service: nil, description: "", scopes: [group]),
        ], defaults: [])
        let left = RemoteCredentialCustodian.removing([group], from: list)
        XCTAssertEqual(left.entries.map(\.reference), ["MCP:Database", "Agora:Dev"])
        XCTAssertEqual(left.entries.map(\.scopes), [[global], []])
    }

    func testPastedSettingsAreReadForTheForm() throws {
        let web = RemoteMcpPasted(#"{"mcpServers":{"github":{"type":"http","url":"https://example.com/mcp?team=a","headers":{"Authorization":"Bearer example-1"}},"files":{"command":"npx","args":["-y","@example/files"],"env":{"ROOT":"/srv"}},"a.b":{"command":"npx"},"later":{"command":"npx","env":{"API_KEY":"${API_KEY}"}}}}"#)
        XCTAssertNil(web.refusal)
        XCTAssertEqual(web.servers, [
            .init(name: "github", nameRefusal: nil, url: "https://example.com/mcp", command: nil, args: [], keys: [
                RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer example-1"), RemoteMcpKey(kind: .query, value: "team=a")],
                refusal: nil),
            .init(name: "files", nameRefusal: nil, url: nil, command: "npx", args: ["-y", "@example/files"],
                keys: [RemoteMcpKey(kind: .variable, name: "ROOT", value: "/srv")], refusal: nil),
            .init(name: "a.b", nameRefusal: "name", url: nil, command: "npx", args: [], keys: [], refusal: nil),
            .init(name: "later", nameRefusal: nil, url: nil, command: nil, args: [], keys: [],
                refusal: RemoteMcpRefusal(code: .placeholder, member: "env", name: "API_KEY")),
        ])
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RemoteMcpPasted("not JSON"))) as? NSDictionary
        XCTAssertEqual(json, ["servers": [], "refusal": ["code": "json"]])
        let refused = try JSONSerialization.jsonObject(with: JSONEncoder().encode(web.servers[3])) as? NSDictionary
        XCTAssertEqual(refused, ["name": "later", "args": [], "keys": [], "refusal": ["code": "placeholder", "member": "env", "name": "API_KEY"]])
    }

    func testThePagesJSON() throws {
        let written = #"{"name":"GitHub","on":true,"places":[{"scope":"global"}],"url":"https://example.com/mcp","args":[],"keys":[{"kind":"header","name":"Authorization","value":"Bearer example-1"},{"kind":"query","name":""}]}"#
        let server = RemoteMcpServer(name: "GitHub", places: [everywhere], url: "https://example.com/mcp",
            keys: [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer example-1"), RemoteMcpKey(kind: .query)])
        XCTAssertEqual(try JSONDecoder().decode(RemoteMcpServer.self, from: Data(written.utf8)), server)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? NSDictionary,
            try JSONSerialization.jsonObject(with: Data(written.utf8)) as? NSDictionary)
    }

    func testAPageNamesAServerByItsName() {
        XCTAssertEqual(RemoteMcpServer.name(in: "mcp:GitHub"), "GitHub")
        XCTAssertNil(RemoteMcpServer.name(in: "Agora:MCP:x"))
        XCTAssertNil(RemoteMcpServer.name(in: "MCP"))
        XCTAssertEqual(RemoteMcpServer.label("MCP:GitHub"), "MCP server GitHub")
        XCTAssertEqual(RemoteMcpServer.label("Agora:Dev"), "Agora:Dev")
        XCTAssertEqual(RemoteMcpServer.label("NPM_TOKEN"), "NPM_TOKEN")
    }
}

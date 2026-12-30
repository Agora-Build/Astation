import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

private let everywhere = RemoteConnectionPlace(scope: "global", id: nil)
private let onHost = RemoteConnectionPlace(scope: "host", id: "dev-1")
private let inGroup = RemoteConnectionPlace(scope: "group", id: CredVectors.groupID)

final class RemoteAgentToolsTests: XCTestCase {
    private var account: Account!
    private var store: RemoteCredentialStore!

    override func setUp() async throws {
        account = try await Account()
        store = account.store
    }

    /// A change as the page saves it: the whole list, based on a read of it.
    private func save(_ change: (inout [RemoteAgentTool]) -> Void) async throws {
        var read = try await store.agentTools()
        change(&read.entries)
        try await store.save(read.entries, revision: read.revision)
    }

    private func entry(_ id: String) async throws -> RemoteAgentTool? {
        try await store.agentTools().entries.first { $0.id == id }
    }

    private func stored() async throws -> CredAgentTools? { try await account.custodian.toolsRead().tools }

    func testWithNothingSavedTheBuiltInOnesShowWithTheirDefaults() async throws {
        let read = try await store.agentTools()
        XCTAssertNil(read.revision)
        XCTAssertEqual(read.version, 0)
        XCTAssertFalse(read.needsUpdate)
        XCTAssertEqual(read.entries.map(\.id), ["review", "files", "memory", "dialf", "audictl"])
        XCTAssertEqual(read.entries.map(\.on), [true, true, true, false, false])
        XCTAssertEqual(read.entries.map(\.kind), [.rule, .tool, .tool, .tool, .tool])
        XCTAssertTrue(read.entries.allSatisfy { $0.builtIn && !$0.textChanged && $0.places == [everywhere] })
        XCTAssertNil(read.entries[2].text, "Atem writes it for each agent")
        XCTAssertEqual(read.entries[3].command, "dialf")
    }

    func testATickIsSavedWithNothingButItsTickAndTheOwnerIsNotAsked() async throws {
        try await account.custodian.save("NPM_TOKEN", "npm-1")
        let asked = account.asked
        try await save { $0[3].on = true }
        XCTAssertEqual(account.asked, asked, "a tick asks nothing")
        let row = try await stored()
        XCTAssertEqual(row?.tools.map(\.id), ["files", "memory", "dialf", "audictl"])
        XCTAssertEqual(row?.rules.map(\.id), ["review"])
        XCTAssertTrue(try XCTUnwrap(row).tools.allSatisfy { $0.name == nil && $0.command == nil && $0.text == nil })
        var read = try await store.agentTools()
        XCTAssertEqual(read.version, 1)
        XCTAssertEqual(read.entries.first { $0.id == "dialf" }?.on, true)

        // Its row is the host's to read, and no credential's name.
        guard case .tools(let atHost)? = try account.hostRead(.global, "atem.tools") else { return XCTFail("no row") }
        XCTAssertEqual(atHost, row)
        let rows = try await account.rows(.global)
        XCTAssertEqual(rows, ["NPM_TOKEN v1"])

        // The same again writes nothing.
        let commits = account.commits
        try await store.save(read.entries, revision: read.revision)
        XCTAssertEqual(account.commits, commits)

        // The next one counts on from the stored row.
        try await save { $0[3].on = false }
        read = try await store.agentTools()
        XCTAssertEqual(read.version, 2)
        XCTAssertEqual(account.asked, asked)
    }

    func testAnOwnToolIsAddedWithTheOwnerAndRemovedWithout() async throws {
        try await save {
            $0.append(RemoteAgentTool(kind: .tool, places: [everywhere, inGroup], name: " GitHub command line ", command: "gh",
                text: "For issues and pull requests,\nuse gh.\n\n  Start with gh --help. "))
        }
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.signer.summaries.last?.title, "Save the agent tools.")
        var read = try await store.agentTools()
        let tool = try XCTUnwrap(read.entries.last)
        XCTAssertNotNil(tool.id.wholeMatch(of: #/my-[0-9a-f]{12}/#), tool.id)
        XCTAssertEqual(tool.name, "GitHub command line")
        XCTAssertEqual(tool.command, "gh")
        XCTAssertEqual(tool.text, "For issues and pull requests, use gh. Start with gh --help.")
        XCTAssertEqual(tool.places, [everywhere, inGroup])
        XCTAssertFalse(tool.builtIn)

        try await save { $0.append(RemoteAgentTool(kind: .rule, places: [everywhere], name: "One agent merges", text: "Only one merges.")) }
        XCTAssertEqual(account.asked, 2)
        read = try await store.agentTools()
        XCTAssertEqual(read.entries.map(\.name).prefix(2), ["Review on a web page", "One agent merges"], "the rules first")

        try await save { $0.removeAll { !$0.builtIn } }
        XCTAssertEqual(account.asked, 2, "removing one asks nothing")
        read = try await store.agentTools()
        XCTAssertTrue(read.entries.allSatisfy(\.builtIn))
    }

    func testChangedWordsOfABuiltInOneAndBackToItsOwn() async throws {
        let first = try await entry("files")
        let original = try XCTUnwrap(first?.text)
        try await save { $0[1].text = "Show files with atem serv files." }
        XCTAssertEqual(account.asked, 1)
        var files = try await entry("files")
        XCTAssertEqual(files?.text, "Show files with atem serv files.")
        XCTAssertEqual(files?.textChanged, true)

        try await save { $0[1].text = original }
        files = try await entry("files")
        XCTAssertEqual(files?.textChanged, false)
        XCTAssertEqual(account.asked, 1, "the core's own words ask nothing")
        let row = try await stored()
        XCTAssertEqual(row?.tools.map(\.text), [nil, nil, nil, nil], "so a newer core can improve them")

        // Memory's words are Atem's for each agent, whatever a page sends.
        try await save { $0[2].text = "Remember everything." }
        let memory = try await entry("memory")
        XCTAssertNil(memory?.text)
    }

    func testItsPlacesAreSavedAndTheOwnerIsNotAsked() async throws {
        try await account.custodian.save("NPM_TOKEN", "npm-1")
        let asked = account.asked
        for places in [[onHost], [onHost, inGroup], [inGroup]] {
            try await save { $0[3].places = places }
            let dialf = try await entry("dialf")
            XCTAssertEqual(dialf?.places, places)
        }
        XCTAssertEqual(account.asked, asked)
    }

    func testWhatTheCoreRefusesIsNotSigned() async throws {
        func refusal(_ change: (inout [RemoteAgentTool]) -> Void) async throws -> RemoteToolsRefusal? {
            do { try await save(change) } catch let refusal as RemoteToolsRefusal { return refusal }
            return nil
        }
        let tool = RemoteAgentTool(kind: .tool, places: [everywhere], name: "GitHub", command: "gh", text: "Use gh.")
        var why = try await refusal { $0.append(tool.with { $0.command = "/usr/bin/gh" }) }
        XCTAssertEqual(why, RemoteToolsRefusal(code: .command, kind: .tool, index: 4))
        why = try await refusal { $0.append(tool.with { $0.text = String(repeating: "a", count: 301) }) }
        XCTAssertEqual(why, RemoteToolsRefusal(code: .text, kind: .tool, index: 4))
        why = try await refusal { $0.append(tool.with { $0.places = [] }) }
        XCTAssertEqual(why?.code, .scopes)
        why = try await refusal { list in
            for _ in 0 ..< 9 { list.append(RemoteAgentTool(kind: .rule, places: [everywhere], name: "Long", text: String(repeating: "a", count: 1000))) }
        }
        XCTAssertEqual(why?.code, .total)
        XCTAssertEqual(account.commits, 0)
        XCTAssertEqual(account.asked, 0)
        XCTAssertEqual(RemoteToolsRefusal(code: .idTwice, kind: .rule, index: 1).codeName, "id_twice")
    }

    func testASaveOnAStaleReadThrowsAndWritesNothing() async throws {
        let read = try await store.agentTools()
        try await account.custodian.save("NPM_TOKEN", "npm-1")
        do {
            try await store.save(read.entries, revision: read.revision)
            XCTFail("saved over a newer one")
        } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(account.commits, 1)
    }

    func testARowThatANewerAppWroteIsNotWrittenOver() throws {
        // What the core answers for one with a tool that it doesn't know.
        let tools = try RemoteCredentialCustodian.tools {
            _ = try credToolsEffective(tools: CredAgentTools(tools: [CredToolsEntry(id: "later", on: true, scopes: [.global], name: nil,
                command: nil, text: nil)], rules: []))
            throw RemoteCredentialError.notFound
        }
        XCTAssertNil(tools)
        let read = RemoteCredentialCustodian.ToolsRead(tools: tools, version: 7, counter: 3)
        XCTAssertEqual(try RemoteCredentialStore.page(read), RemoteAgentTools(revision: "3", version: 7, needsUpdate: true, entries: []))
        XCTAssertThrowsError(try RemoteCredentialStore.change([RemoteAgentTool(id: "files", kind: .tool, places: [everywhere])],
            revision: "3", from: read)) {
            XCTAssertEqual($0.localizedDescription, "Update Astation to see and change these.")
        }
        // Any other failure is no answer about the row.
        XCTAssertThrowsError(try RemoteCredentialCustodian.tools { throw AtemError.Credential(code: "bad_signature", detail: "not signed") })
    }

    func testThePagesJSON() throws {
        let tool = RemoteAgentTool(id: "my-gh", kind: .tool, places: [onHost], name: "GitHub", command: "gh", text: "Use gh.")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(tool)) as? NSDictionary)
        XCTAssertEqual(json, ["id": "my-gh", "kind": "tool", "builtIn": false, "textChanged": false, "on": true,
            "places": [["scope": "host", "id": "dev-1"]], "name": "GitHub", "command": "gh", "text": "Use gh."])
        // What a page writes for a built-in one.
        let written = #"{"id":"files","kind":"tool","on":false,"places":[{"scope":"global"}]}"#
        let read = try JSONDecoder().decode(RemoteAgentTool.self, from: Data(written.utf8))
        XCTAssertEqual(read, RemoteAgentTool(id: "files", kind: .tool, on: false, places: [everywhere]))
    }

    func testNoCredentialCanHaveTheNameOfAtemsOwnLists() {
        for name in ["atem.names", "atem.tools", "Atem.Tools"] { XCTAssertTrue(RemoteCredentialStore.isReserved(name), name) }
        for name in ["atem_tools", "NPM_TOKEN", "MCP:GitHub", ""] { XCTAssertFalse(RemoteCredentialStore.isReserved(name), name) }
    }
}

private extension RemoteAgentTool {
    func with(_ change: (inout Self) -> Void) -> Self {
        var copy = self
        change(&copy)
        return copy
    }
}

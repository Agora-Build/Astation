import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

private let everywhere: [String: Any] = ["scope": "global"]
private let onHost: [String: Any] = ["scope": "host", "id": "dev-1"]

/// The Flutter bridge's calls, with the arguments that the pages send.
final class RemotePhoneAgentToolsTests: XCTestCase {
    private var account: Account!

    override func setUp() async throws { account = try await Account() }

    @discardableResult
    private func call(_ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any]? {
        let answer = try await RemotePhoneAgentToolsPage.answer(name, args, in: account.store)
        if let answer { XCTAssertTrue(JSONSerialization.isValidJSONObject(answer), "the channel's codec takes it as it is") }
        return answer
    }

    private func revision(_ read: String) async throws -> String {
        let answer = try await call(read)
        return try XCTUnwrap(answer?["revision"] as? String)
    }

    private func entries() async throws -> [[String: Any]] {
        let answer = try await call("agentTools")
        return try XCTUnwrap(answer?["entries"] as? [[String: Any]])
    }

    /// The list as `AgentTool.toJson` writes it: no `builtIn` or `textChanged`, and no words that didn't change.
    private func save(_ change: (inout [[String: Any]]) -> Void) async throws {
        var list = try await entries().map { $0.filter { !["builtIn", "textChanged", "text", "name", "command"].contains($0.key) } }
        change(&list)
        try await call("saveAgentTools", ["revision": revision("agentTools"), "entries": list])
    }

    private let github: [String: Any] = ["name": "GitHub", "on": true, "places": [everywhere], "url": "https://api.example.com/mcp/",
        "args": [String](), "keys": [["kind": "header", "name": "Authorization", "value": "Bearer example-1"]]]

    private func refused(_ work: () async throws -> Void) async -> (code: String, message: String, details: [String: Any]?)? {
        do { try await work() } catch { return RemotePhoneAgentToolsPage.failure(error) }
        XCTFail("it went through")
        return nil
    }

    func testTheAgentToolsAreReadAndSavedAsThePageHasThem() async throws {
        var read = try await call("agentTools")
        XCTAssertEqual(read?["revision"] as? String, "", "a string to the page, empty for none yet")
        XCTAssertEqual(read?["version"] as? Int, 0)
        XCTAssertEqual(read?["needsUpdate"] as? Bool, false)
        var list = try await entries()
        let dialf = try XCTUnwrap(list.first { $0["id"] as? String == "dialf" })
        XCTAssertEqual(dialf["on"] as? Bool, false)
        XCTAssertEqual(dialf["places"] as? NSArray, [everywhere])

        try await save { list in
            for index in list.indices where list[index]["id"] as? String == "dialf" { list[index]["on"] = true }
        }
        XCTAssertEqual(account.commits, 1)
        read = try await call("agentTools")
        XCTAssertEqual(read?["revision"] as? String, "1")
        XCTAssertEqual(read?["version"] as? Int, 1)
        list = try await entries()
        XCTAssertEqual(list.first { $0["id"] as? String == "dialf" }?["on"] as? Bool, true)
        XCTAssertTrue(list.allSatisfy { $0["textChanged"] as? Bool == false }, "words that weren't sent are Atem's own")
    }

    func testARefusalSaysWhichEntryItIsAbout() async throws {
        let failure = await refused {
            try await save { $0.append(["id": "my-0123456789ab", "kind": "tool", "on": true, "places": [everywhere], "name": "GitHub",
                "command": "/usr/bin/gh", "text": "Use gh."]) }
        }
        XCTAssertEqual(failure?.code, "tools_refused")
        XCTAssertEqual(failure?.details as NSDictionary?, ["code": "command", "kind": "tool", "index": 4])
        XCTAssertEqual(account.commits, 0)
    }

    func testAServerIsAddedChangedAndDeleted() async throws {
        let nothing = try await call("mcpServers")
        XCTAssertEqual(nothing as NSDictionary?, ["revision": "", "servers": [Any]()])
        try await call("saveMcpServer", ["revision": "", "server": github])
        let read = try await call("mcpServers")
        XCTAssertEqual(read as NSDictionary?, ["revision": "1", "servers": [["ref": "MCP:GitHub", "name": "GitHub", "on": true,
            "places": [everywhere], "url": "https://api.example.com/mcp/", "args": [String](),
            "keys": [["kind": "header", "name": "Authorization"]]] as [String: Any]]], "no value comes back")

        let old = "1"
        try await call("saveMcpServer", ["revision": old, "server": github.merging(["ref": "MCP:GitHub", "places": [onHost],
            "keys": [["kind": "header", "name": "Authorization"]]]) { $1 }])
        try await call("changeMcpKey", ["revision": revision("mcpServers"), "ref": "MCP:GitHub", "kind": "header", "name": "Authorization",
            "value": "Bearer example-2"])
        guard case .connection(_, let secret, _)? = try account.hostRead(.host("dev-1"), "MCP:GitHub") else { return XCTFail("no row") }
        XCTAssertEqual(secret.map(\.value), [#"{"Authorization":"Bearer example-2"}"#])

        var failure = await refused { try await call("deleteMcpServer", ["revision": old, "ref": "MCP:GitHub"]) }
        XCTAssertEqual(failure?.code, "stale")
        XCTAssertNil(failure?.details)
        failure = await refused {
            try await call("saveMcpServer", ["revision": revision("mcpServers"), "server": github.merging(["name": "git hub", "url": "ftp://x"]) { $1 }])
        }
        XCTAssertEqual(failure?.code, "mcp_refused")
        XCTAssertEqual(failure?.details?["code"] as? String, "url")
        XCTAssertFalse("\(String(describing: failure))".contains("example-1"), "never a value")

        try await call("deleteMcpServer", ["revision": revision("mcpServers"), "ref": "MCP:GitHub"])
        let left = try await call("mcpServers")
        XCTAssertEqual(left?["servers"] as? NSArray, [])
    }

    func testAnotherShapeIsRefusedAndWritesNothing() async throws {
        let calls: [(String, [String: Any])] = [("saveAgentTools", ["revision": ""]), ("saveAgentTools", ["revision": "", "entries": [["id": "files"]]]),
            ("saveMcpServer", ["server": github]), ("saveMcpServer", ["revision": "", "server": ["name": "GitHub"]]),
            ("changeMcpKey", ["revision": "", "ref": "MCP:GitHub", "kind": "other", "name": "a", "value": "b"]), ("other", ["revision": ""])]
        for (name, args) in calls {
            do { try await call(name, args); XCTFail(name) } catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput, name) }
        }
        XCTAssertEqual(account.commits, 0)
    }

    func testPastedSettingsAreReadForTheForm() throws {
        let read = try RemotePhoneAgentToolsPage.pasted(#"{"mcpServers":{"files":{"command":"npx","args":["-y"],"env":{"ROOT":"/srv"}}}}"#)
        XCTAssertEqual(read as NSDictionary, ["servers": [["name": "files", "command": "npx", "args": ["-y"],
            "keys": [["kind": "variable", "name": "ROOT", "value": "/srv"]]] as [String: Any]]])
        XCTAssertEqual(try RemotePhoneAgentToolsPage.pasted(nil)["refusal"] as? NSDictionary, ["code": "json"])
    }
}

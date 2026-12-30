import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

@MainActor
final class McpServersTests: XCTestCase {
    private let truck = GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck", status: .connected, hasKey: true)
    private let genie = GroupHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck", status: .available, hasKey: true)
    private let portal = AccountGroup(id: "p1", name: "Portal", address: "Portal", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
        repos: ["github.com/agora-build/portal"])

    private let github = RemoteMcpServer(ref: "MCP:GitHub", name: "GitHub", places: [RemoteConnectionPlace(.group("p1"))],
        url: "https://api.example.com/mcp/", keys: [RemoteMcpKey(kind: .header, name: "Authorization"), RemoteMcpKey(kind: .query)])
    private let playwright = RemoteMcpServer(ref: "MCP:Playwright", name: "Playwright", on: false, places: [RemoteConnectionPlace(.host("Genie-3c4d"))],
        command: "npx", args: ["@playwright/mcp"])
    private let database = RemoteMcpServer(ref: "MCP:Database", name: "Database", places: [RemoteConnectionPlace(.global), RemoteConnectionPlace(.group("p1"))],
        command: "npx", args: ["-y", "@example/db", "--name", "my db"], keys: [RemoteMcpKey(kind: .variable, name: "DB_URL")])

    // MARK: - The command

    func testACommandIsSplitAtSpacesOutsideItsQuotes() {
        let lines: [(String, [String])] = [
            ("npx @playwright/mcp", ["npx", "@playwright/mcp"]),
            ("  npx \t -y   @example/db  ", ["npx", "-y", "@example/db"]),
            (#"/usr/local/bin/tool --title "two words" 'and more'"#, ["/usr/local/bin/tool", "--title", "two words", "and more"]),
            (#"tool --a="b c"'d e'f"#, ["tool", "--a=b cd ef"]),
            (#"tool "" ''"#, ["tool", "", ""]),
            (#"tool "it's" 'say "hi"'"#, ["tool", "it's", #"say "hi""#]),
            (#"tool $HOME ~/x *.txt \n ${A} `id`"#, ["tool", "$HOME", "~/x", "*.txt", #"\n"#, "${A}", "`id`"]),
            ("", []), ("   ", []),
        ]
        for (line, words) in lines { XCTAssertEqual(McpCommandLine.split(line), words, line) }
        for open in [#"tool "a b"#, "tool 'a", #"tool "a' b"#] { XCTAssertNil(McpCommandLine.split(open), open) }
    }

    func testACommandIsShownAgainWithQuotesOnlyWhereNeeded() {
        XCTAssertEqual(McpCommandLine.join(["npx", "-y", "@example/db"]), "npx -y @example/db")
        XCTAssertEqual(McpCommandLine.join(["tool", "two words", ""]), #"tool "two words" """#)
        for words in [["tool", "it's", #"say "hi""#, #"both ' and ""#, "'", "\"", "\"'\"", "", "a\tb", #"back\slash"#, "é 日本"], ["tool"]] {
            XCTAssertEqual(McpCommandLine.split(McpCommandLine.join(words)), words)
        }
    }

    // MARK: - Words

    func testARowSaysWhatAServerIs() {
        XCTAssertEqual(McpServerPage.code(github), "https://api.example.com/mcp/")
        XCTAssertEqual(McpServerPage.about(github), "Web address · has a key")
        XCTAssertEqual(McpServerPage.code(playwright), "npx @playwright/mcp")
        XCTAssertEqual(McpServerPage.about(playwright), "Runs on the host · no key")
        XCTAssertEqual(McpServerPage.code(database), #"npx -y @example/db --name "my db""#)
        XCTAssertEqual(McpServerPage.removeText(github), "Agents you start afterwards don’t get it. Its keys are deleted.")
        XCTAssertEqual(McpServerPage.removeText(playwright), "Agents you start afterwards don’t get it.")
    }

    func testARefusalIsSaidInPlainWordsBesideItsField() {
        func said(_ code: CredMcpCode, _ member: String? = nil, _ name: String? = nil) -> McpServerPage.Refusal {
            McpServerPage.refusal(RemoteMcpRefusal(code: code, member: member, name: name))
        }
        XCTAssertEqual(said(.nameTwice), .init(field: .name, text: "Another server has this name."))
        XCTAssertEqual(said(.placeholder, "headers", "Authorization"), .init(text: "Put the key itself in place of ${…}: headers › Authorization."))
        XCTAssertEqual(said(.placeholder, "url"), .init(text: "Put the key itself in place of ${…}: url."))
        XCTAssertEqual(said(.member, "timeout"), .init(text: "Astation can’t use “timeout” in a server’s settings."))
        let name = String(repeating: "a", count: 40)
        XCTAssertEqual(said(.member, name + "b"), .init(text: "Astation can’t use “\(name)…” in a server’s settings."))
        XCTAssertEqual(said(.placeholder, "headers", name + "b"), .init(text: "Put the key itself in place of ${…}: headers › \(name)…."))
        XCTAssertEqual(said(.json), .init(text: "This isn’t the JSON of an MCP server."))
        XCTAssertEqual(said(.name).field, .name)
        XCTAssertEqual(said(.url).field, .address)
        XCTAssertEqual(said(.length, "url").field, .address)
        XCTAssertEqual(said(.command).field, .command)
        XCTAssertEqual(said(.length, "args").field, .command)
        XCTAssertEqual(said(.headers).field, .keys)
        XCTAssertEqual(said(.env).field, .keys)
        XCTAssertEqual(said(.length, "env").field, .keys)
    }

    func testEveryKeyIsListedUnderItsServer() {
        let keys = McpKeyChange.all([github, playwright, database])
        XCTAssertEqual(keys.map(\.name), ["Authorization", "Key in the address", "DB_URL"])
        XCTAssertEqual(keys.map(\.detail), ["GitHub · header", "GitHub · in the address", "Database · variable"])
        XCTAssertEqual(keys.map(\.title), ["Change Authorization", "Change the key in the address", "Change DB_URL"])
        XCTAssertEqual(Set(keys.map(\.id)).count, 3)
        XCTAssertEqual(keys[0].key.kind.value(" Bearer sample-1\n"), "Bearer sample-1", "a copied key often ends with a line break")
        XCTAssertEqual(keys[2].key.kind.value("line 1\nline 2\n"), "line 1\nline 2\n", "which a variable keeps")
    }

    // MARK: - The form

    func testANewServerNeedsItsNameAndAddressAndIsForEveryHost() throws {
        var form = McpForm()
        XCTAssertEqual(form.title, "Add MCP Server")
        XCTAssertEqual(form.headers.map(\.name), ["Authorization"])
        XCTAssertFalse(form.isFilled)
        form.name = "Sentry"
        XCTAssertFalse(form.isFilled)
        form.address = "https://mcp.example.com/sentry"
        XCTAssertTrue(form.isFilled)
        XCTAssertEqual(try form.server(), RemoteMcpServer(name: "Sentry", places: [RemoteConnectionPlace(.global)], url: "https://mcp.example.com/sentry"),
            "a row with no value isn’t saved")

        form.headers[0].value = "Bearer sample-1\n"
        form.headers.append(.init(name: " X-Team ", value: "sample-2"))
        form.headers.append(.init(name: "X-Empty"))
        form.command = "npx left-over"
        XCTAssertEqual(try form.server().keys, [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-1"),
            RemoteMcpKey(kind: .header, name: "X-Team", value: "sample-2")])
        XCTAssertNil(try form.server().command, "only the open tab counts")
    }

    func testANewCommandIsSplitForItsHost() throws {
        var form = McpForm()
        form.tab = .command
        (form.name, form.command) = ("Database", #"npx -y @example/db "my db""#)
        form.variables[0] = .init(name: "DB_URL", value: "postgres://sample")
        form.address = "https://left.example.com"
        XCTAssertEqual(try form.server(), RemoteMcpServer(name: "Database", places: [RemoteConnectionPlace(.global)], command: "npx",
            args: ["-y", "@example/db", "my db"], keys: [RemoteMcpKey(kind: .variable, name: "DB_URL", value: "postgres://sample")]))
        form.command = #"npx "my db"#
        XCTAssertThrowsError(try form.server()) {
            XCTAssertEqual(McpServerPage.refusal(of: $0), .init(field: .command, text: "A quote in the command isn’t closed."))
        }
    }

    func testAnEditKeepsEveryKeyThatIsntTyped() throws {
        for server in [github, playwright, database] {
            XCTAssertEqual(try McpForm(server).server(), server, "nothing changed")
        }
        var form = McpForm(github)
        XCTAssertEqual(form.title, "Edit GitHub")
        XCTAssertEqual(form.query?.isSaved, true)
        XCTAssertEqual(form.headers.map(\.value), [""], "the form never has a saved value")
        form.headers[0].value = "Bearer sample-2"
        form.query = nil
        XCTAssertEqual(try form.server().keys, [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-2")])
        form.headers = []
        XCTAssertEqual(try form.server().keys, [], "one that is removed goes")

        XCTAssertEqual(McpForm(playwright).tab, .command)
        XCTAssertFalse(try McpForm(playwright).server().on, "an edit doesn’t tick it")
        XCTAssertNil(McpForm(github).severalPlaces)
        XCTAssertEqual(McpForm(database).severalPlaces, "2 places now. Change them all under Change Access.")
    }

    func testPastedSettingsFillTheRightTabIn() throws {
        var form = McpForm()
        form.tab = .json
        form.places = [.host("Genie-3c4d")]
        form.fill(try XCTUnwrap(RemoteMcpPasted(#"{"mcpServers":{"sentry":{"url":"https://mcp.example.com/sentry?team=1","#
            + #""headers":{"Authorization":"Bearer sample-1234"}}}}"#).servers.first))
        XCTAssertEqual(form.tab, .web)
        XCTAssertTrue(form.isFound)
        XCTAssertEqual(try form.server(), RemoteMcpServer(name: "Sentry", places: [RemoteConnectionPlace(.host("Genie-3c4d"))],
            url: "https://mcp.example.com/sentry", keys: [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-1234"),
                RemoteMcpKey(kind: .query, value: "team=1")]))

        // Another one leaves nothing of the first behind.
        form.fill(try XCTUnwrap(RemoteMcpPasted(#"{"command":"npx","args":["-y","my db"],"env":{"DB_KEY":"sample","EMPTY":""}}"#).servers.first))
        XCTAssertEqual(form.tab, .command)
        XCTAssertEqual(form.command, #"npx -y "my db""#)
        XCTAssertEqual(form.address, "")
        XCTAssertEqual(form.headers.map(\.value), [""])
        XCTAssertNil(form.query)
        XCTAssertEqual(form.name, "", "the name is asked for")
        form.name = "Database"
        XCTAssertEqual(Set(try form.server().keys), [RemoteMcpKey(kind: .variable, name: "DB_KEY", value: "sample"),
            RemoteMcpKey(kind: .variable, name: "EMPTY", value: "")], "an empty value in the settings is one")
    }

    func testTheMenuOffersEverySinglePlace() {
        XCTAssertEqual(McpForm.choices(groups: [portal], hosts: [truck, genie]).map(\.label),
            ["Every host", "Group: Portal", "Host: Truck", "Host: Genie", "Git repo: agora-build/portal"])
        XCTAssertEqual(McpForm.choices(groups: [], hosts: []).map(\.place), [.global])
    }

    // MARK: - The page

    func testCredentialsListsTheKeysOnlyWhileThereAreSome() async {
        let saving = McpServerSaving(save: { _, _ in }, changeKey: { _, _, _ in }, delete: { _, _ in }, refresh: {})
        func texts(_ servers: [RemoteMcpServer]) async -> [String] {
            let page = HostedPage(AccountCredentialsView(groups: [], hosts: [truck], store: ScopedItemStore(read: { _ in [] }, save: { _, _ in }),
                servers: RemoteMcpServers(revision: "4", servers: servers), serverSaving: saving))
            defer { page.close() }
            await page.wait { page.texts.contains("Everywhere") }
            return page.texts
        }
        let shown = await texts([github, playwright, database])
        for text in ["MCP servers", "Authorization", "GitHub · header", "Key in the address", "GitHub · in the address", "DB_URL", "Database · variable"] {
            XCTAssertTrue(shown.contains(text), text)
        }
        XCTAssertEqual(shown.filter { $0 == "Change Value…" }.count, 3)
        let none = await texts([playwright])
        XCTAssertTrue(none.contains("Everywhere"))
        XCTAssertFalse(none.contains("MCP servers"))
    }

    private func sheet(_ json: String, save: @escaping (RemoteMcpServer) -> Void = { _ in }) async -> HostedPage {
        var form = McpForm()
        (form.tab, form.json) = (.json, json)
        let sheet = HostedPage(McpServerSheet(form: form, choices: McpForm.choices(groups: [portal], hosts: [truck])) { server in
            save(server)
            return McpServerPage.refusal(RemoteMcpRefusal(code: .nameTwice))
        }, width: 520, height: 600)
        await sheet.wait { sheet.texts.contains("Fill In") }
        return sheet
    }

    func testFillInTakesTheServerFromTheJSON() async throws {
        var saves: [RemoteMcpServer] = []
        let sheet = await sheet(#"{"mcpServers":{"sentry":{"url":"https://mcp.example.com/sentry","headers":{"Authorization":"Bearer sample-1234"}}}}"#) {
            saves.append($0)
        }
        defer { sheet.close() }
        try sheet.press("Fill In")
        await sheet.wait { sheet.texts.contains("Save with Touch ID") }
        XCTAssertTrue(sheet.texts.contains("Sentry"))
        XCTAssertTrue(sheet.texts.contains("https://mcp.example.com/sentry"))
        XCTAssertFalse(sheet.texts.contains { $0.contains("sample-1234") }, "the key is never shown")
        try sheet.press("Save with Touch ID")
        await sheet.wait { sheet.texts.contains("Another server has this name.") }
        XCTAssertTrue(sheet.texts.contains("Another server has this name."), "it stays open and says why")
        XCTAssertEqual(saves.map(\.name), ["Sentry"])
        XCTAssertEqual(saves.first?.keys, [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-1234")])
    }

    func testSeveralServersInTheJSONAreAChoice() async throws {
        let sheet = await sheet(#"{"mcpServers":{"docs":{"url":"https://docs.example.com/mcp"},"db":{"command":"npx","args":["@example/db"]}}}"#)
        defer { sheet.close() }
        try sheet.press("Fill In")
        await sheet.wait { sheet.texts.contains(McpForm.several) }
        XCTAssertTrue(sheet.texts.contains(McpForm.several))
        try sheet.press("db")
        await sheet.wait { sheet.texts.contains("npx @example/db") }
        XCTAssertTrue(sheet.texts.contains("npx @example/db"))
        XCTAssertTrue(sheet.texts.contains("Db"))
    }

    func testWhatIsNoServerIsSaidUnderTheBox() async throws {
        for (json, why) in [("not json", "This isn’t the JSON of an MCP server."),
            (#"{"mcpServers":{"a":{"url":"https://a.example.com","headers":{"Authorization":"Bearer ${KEY}"}}}}"#,
                "Put the key itself in place of ${…}: headers › Authorization.")] {
            let sheet = await sheet(json)
            defer { sheet.close() }
            try sheet.press("Fill In")
            await sheet.wait { sheet.texts.contains(why) }
            XCTAssertTrue(sheet.texts.contains(why), "\(sheet.texts)")
            XCTAssertTrue(sheet.texts.contains("Fill In"), "the box stays")
        }
    }

    func testATickIsSavedAtOnceAndGoesBackWhenItCantBe() async throws {
        var saves: [(server: RemoteMcpServer, revision: String?)] = []
        let held = HeldSave()
        let saving = McpServerSaving(save: { server, revision in
            saves.append((server, revision))
            await held.hold()
            throw CancellationError()
        }, changeKey: { _, _, _ in }, delete: { _, _ in }, refresh: {})
        let page = HostedPage(McpServersSection(servers: RemoteMcpServers(revision: "4", servers: [github, playwright]), groups: [portal],
            hosts: [truck, genie], saving: saving))
        defer { page.close() }
        await page.wait { page.isTicked("Playwright") != nil }
        XCTAssertEqual(page.isTicked("GitHub"), true)
        XCTAssertEqual(page.isTicked("Playwright"), false)

        try page.tick("Playwright")
        await page.wait { held.isWaiting && page.isTicked("Playwright") == true }
        XCTAssertEqual(page.isTicked("Playwright"), true, "while it is saved")
        var on = playwright
        on.on = true
        XCTAssertEqual(saves.map(\.server), [on], "only its tick")
        XCTAssertEqual(saves.first?.revision, "4")
        held.release()
        await page.wait { page.isTicked("Playwright") == false }
        XCTAssertEqual(page.isTicked("Playwright"), false, "the owner didn’t confirm it")
        XCTAssertEqual(page.isTicked("GitHub"), true)
    }
}

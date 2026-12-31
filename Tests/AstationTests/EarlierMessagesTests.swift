import SwiftUI
import XCTest
@testable import Menubar

final class EarlierMessagesTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa"), other = EarlierMessages.ChatID(host: "host-b", session: "ses-aaaaaaaaaaaa")
    private var folder: URL!

    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func store(_ account: String? = "owner") -> EarlierMessages {
        let store = EarlierMessages(folder: folder)
        if let account { store.use(account: account) }
        return store
    }
    /// What the next start of the app finds.
    private func saved(_ store: EarlierMessages, of chat: EarlierMessages.ChatID? = nil) -> EarlierMessages.Chat {
        store.finishWriting()
        return self.store().chat(chat ?? id)
    }
    private func time(_ seconds: Int) -> Date { Date(timeIntervalSince1970: 1_760_500_000 + Double(seconds)) }
    private func wire(_ id: String, _ role: String, _ text: String, at: Int, sequence: Int = 1, tool: String? = nil, command: Bool = false) throws -> AgentChatWire {
        var parts: [[String: Any]] = [["id": "p1", "kind": "text", "markdown": text]]
        if let tool { parts.append(["id": "p2", "kind": "tool", "name": "Bash", "input": tool, "output": tool]) }
        return try JSONDecoder().decode(AgentChatWire.self, from: JSONSerialization.data(withJSONObject: ["v": 1, "op": "message",
            "conversationId": "c", "agentId": "a", "messageId": id, "role": role, "sequence": sequence, "command": command,
            "createdAt": (1_760_500_000 + at) * 1000, "parts": parts]))
    }
    private func framed(_ kind: String, from sender: String, _ text: String) -> String {
        "[atem ABAB-RYEP-CREZ] Atem \(kind) b7e20b49-bdc7-4436-b996-6fee5ed487a6 / workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from \(sender), route r\n"
            + "[atem ABAB-RYEP-CREZ] begin prompt (\(text.utf8.count) bytes)\n\(text)\n[atem ABAB-RYEP-CREZ] end prompt"
    }

    // MARK: - Links and commands

    func testTheSameLinksAreFoundAsOnThePhones() {
        for (text, links) in [
            ("see https://a.com/b.", ["https://a.com/b"]),
            ("[docs](https://a.com/b) and more", ["https://a.com/b"]),
            ("[https://a.com](https://a.com)", ["https://a.com"]),
            ("https://en.wikipedia.org/wiki/Foo_(bar)", ["https://en.wikipedia.org/wiki/Foo_(bar)"]),
            ("(https://a.com/x).", ["https://a.com/x"]),
            ("**https://a.com/x**", ["https://a.com/x"]),
            ("打开https://a.com/x，然后", ["https://a.com/x"]),
            ("<https://a.com/x?y=1&z=2#t>", ["https://a.com/x?y=1&z=2#t"]),
            ("http://localhost:57397/sign-in.html", ["http://localhost:57397/sign-in.html"]),
            ("https://user:pass@a.com/x", []), ("https://user@a.com/x", []),
            ("https://", []), ("https://...", []), ("https://<host>/x", []),
            ("https://a.com/1 then https://b.com/2, https://a.com/1", ["https://a.com/1", "https://b.com/2"]),
        ] { XCTAssertEqual(ChatLinks.find(in: text), links, text) }
        XCTAssertEqual(ChatLinks.find(in: "https://a.com/1 and https://b.com/ha", unfinished: true), ["https://a.com/1"])
        XCTAssertEqual(ChatLinks.find(in: "https://a.com/1.", unfinished: true), [], "more of the address may follow the dot")
        XCTAssertEqual(ChatLinks.find(in: "https://a.com/1 ", unfinished: true), ["https://a.com/1"])
    }

    func testALinkIsDescribedByTheWordsAroundItAsOnThePhones() {
        for (text, about) in [
            ("The run: https://a.com/1", "The run"),
            ("[Whiteboard design](https://a.com/1)", "Whiteboard design"),
            ("See [PR 457](https://a.com/1), [PR 458](https://a.com/2).", "PR 457 | PR 458"),
            ("[`#457`](https://a.com/1)", "#457"),
            ("- **Whiteboard design** – https://a.com/1", "Whiteboard design"),
            ("1. Restore test: <https://a.com/1>", "Restore test"),
            ("Everything passed. The design page is at https://a.com/1.", "The design page"),
            ("The page is ready. https://a.com/1", "The page is ready"),
            ("https://a.com/1 – the design page. It is new.", "the design page"),
            ("https://a.com/1 (the design page)", "the design page"),
            ("https://a.com/1 please", "-"),
            ("| Whiteboard | https://a.com/1 |", "Whiteboard"),
            ("| https://a.com/1 | Whiteboard | new |", "Whiteboard"),
            ("Design page:\n\nhttps://a.com/1", "Design page"),
            ("## Design page\nhttps://a.com/1", "Design page"),
            ("All tests pass.\nhttps://a.com/1", "-"),
            ("\n \nhttps://a.com/1", "-"),
            ("VPN: https://a.com/1, LAN: https://b.com/2", "VPN | LAN"),
            ("https://a.com/1 https://b.com/2", "- | -"),
            ("Pages:\n- https://a.com/1\n- https://b.com/2", "Pages | -"),
            ("see https://a.com/1", "-"),
            ("Look at this: https://a.com/1", "-"),
            ("https://a.com/1", "-"),
            ("```\nhttps://a.com/1\n```", "-"),
            ("設計頁面在這裡。白板設計：https://a.com/1", "白板設計"),
            ("[https://a.com/1](https://a.com/1)", "-"),
            ("https://a.com/1\nThe new page: https://a.com/1", "The new page"),
            ("The page (new): https://a.com/1", "The page (new)"),
            ("v0.20.0 notes: https://a.com/1", "v0.20.0 notes"),
        ] { XCTAssertEqual(ChatLinks.described(in: text).map { $0.about ?? "-" }.joined(separator: " | "), about, text) }
        XCTAssertEqual(ChatLinks.described(in: String(repeating: "long ", count: 100) + "https://a.com/1").first?.about?.count, 200)
    }

    func testALinkKeepsItsDescription() throws {
        let store = self.store(), id = EarlierMessages.ChatID(host: "h", session: "s")
        func about(_ store: EarlierMessages) -> String? { store.chat(id).links.first?.about }
        store.send("https://a.com/1", to: id, name: "Portal", at: time(2))
        XCTAssertNil(about(store))
        store.send("The design page: https://a.com/1", to: id, name: "Portal", at: time(1))
        XCTAssertEqual(about(store), "The design page", "an earlier message can say it too")
        store.send("see https://a.com/1", to: id, name: "Portal", at: time(3))
        XCTAssertEqual(about(store), "The design page")
        store.send("New design: https://a.com/1", to: id, name: "Portal", at: time(4))
        XCTAssertEqual(about(store), "New design")
        store.finishWriting()
        XCTAssertEqual(about(self.store()), "New design")
    }

    func testCommandsAndTwoSlashes() {
        XCTAssertEqual(ChatCommand.offered(for: "/"), [.history, .links])
        XCTAssertEqual(ChatCommand.offered(for: "/li"), [.links])
        XCTAssertEqual(ChatCommand.offered(for: "/history"), [.history])
        for text in ["", "/x", "//", "/links now", "see /", "https://my.cc/history", " /"] { XCTAssertEqual(ChatCommand.offered(for: text), [], text) }

        XCTAssertEqual(["/links", "/history \n"].map(ChatCommand.of), [.links, .history])
        XCTAssertEqual([" /links", "\n/history", "//links", "/links now", ""].map(ChatCommand.of), [nil, nil, nil, nil, nil])
        for (text, sent) in [("//links", "/links"), ("//model", "/model"), ("//model opus", "/model opus"), ("//mcp:run a\nb", "/mcp:run a\nb"), ("//model\n", "/model\n"),
                             ("/model", "/model"), ("//cdn.a.com/x.js", "//cdn.a.com/x.js"), ("// note", "// note"), ("///links", "///links"), ("see //links", "see //links")] {
            XCTAssertEqual(ChatCommand.sent(text), sent, text)
        }
        XCTAssertEqual(["/links", "/history", "/model", "see /links"].map(ChatCommand.typed), ["//links", "//history", "/model", "see /links"])
    }

    // MARK: - What is saved

    func testEachMessageAndLinkIsThereOnceAtItsNewestTime() throws {
        let store = store()
        store.read([try wire("m1", "user", "Look at https://a.com/1", at: 1),
                    try wire("m2", "assistant", "It is like https://a.com/2.", at: 2, tool: "curl https://a.com/tool"),
                    try wire("m3", "user", " go on ", at: 3),
                    try wire("m4", "assistant", "See https://a.com/1", at: 4),
                    try wire("m5", "user", "Look at https://a.com/1", at: 5),
                    try wire("m6", "user", " ", at: 6),
                    try wire("m7", "user", "!open https://a.com/4", at: 7, command: true)], of: id, name: "Project setup", working: false)
        let chat = saved(store)
        XCTAssertEqual(chat, store.chat(id))
        XCTAssertEqual(chat.messages.map(\.text), ["Look at https://a.com/1", "go on"])
        XCTAssertEqual(chat.messages.map(\.at), [time(5), time(3)])
        XCTAssertEqual(chat.links.map(\.url), ["https://a.com/1", "https://a.com/2"], "tools have links of their own")
        XCTAssertEqual(chat.links.map(\.from), [.you, .agent])
        XCTAssertEqual(chat.links.map(\.title), ["a.com/1", "a.com/2"])

        store.read([try wire("m0", "user", "go on", at: 0), try wire("m00", "assistant", "https://a.com/1", at: 0)], of: id, name: "Project setup", working: false)
        XCTAssertEqual(store.chat(id), chat, "older ones change nothing")
        store.send("go on", to: id, name: "Project setup", at: time(7))
        store.send("Check https://a.com/3", to: other, name: "Release notes", at: time(6))
        XCTAssertEqual(store.chat(id).messages.map(\.text), ["go on", "Look at https://a.com/1"])
        XCTAssertEqual(saved(store, of: other).links.map(\.url), ["https://a.com/3"])
        XCTAssertEqual(self.store().sentMessages().map { $0.chat + ": " + $0.message.text },
            ["Project setup: go on", "Release notes: Check https://a.com/3", "Project setup: Look at https://a.com/1"])
        store.send(String(repeating: "x", count: 32_769), to: id, name: "Project setup")
        XCTAssertEqual(store.chat(id).messages.count, 2, "no phone could put it in its box")
    }

    func testOtherAgentsTasksAndMessagesArentTheOwners() throws {
        let store = store()
        store.read([try wire("m1", "user", framed("task", from: "member:phone-1", "Read https://a.com/mine"), at: 1),
                    try wire("m2", "user", framed("task", from: "host:genie", "Read https://a.com/agent"), at: 2),
                    try wire("m3", "user", framed("task", from: "service:portal", "Read https://a.com/service"), at: 3),
                    try wire("m4", "user", framed("message", from: "host:genie", "Done: https://a.com/message"), at: 4),
                    try wire("m5", "user", "[atem ABAB-RYEP-CREZ] Result of task b7e2: https://a.com/result", at: 5)], of: id, name: "Setup", working: false)
        let chat = saved(store)
        XCTAssertEqual(chat.messages.map(\.text), ["Read https://a.com/mine"])
        XCTAssertEqual(chat.links.map { $0.url + " " + $0.from.rawValue }, ["https://a.com/result other", "https://a.com/message other", "https://a.com/service other",
            "https://a.com/agent other", "https://a.com/mine you"])
    }

    func testAHalfWrittenLinkWaitsForTheRest() throws {
        let store = store()
        var links: [String] { store.chat(id).links.map(\.url) }
        store.read([try wire("m1", "assistant", "See https://a.com/ha", at: 1)], of: id, name: "Setup", working: true)
        XCTAssertEqual(links, [])
        store.read([try wire("m1", "assistant", "See https://a.com/half and https://a.com/ot", at: 1, sequence: 2)], of: id, name: "Setup", working: true)
        XCTAssertEqual(links, ["https://a.com/half"])
        let whole = try wire("m1", "assistant", "See https://a.com/half and https://a.com/other", at: 1, sequence: 3)
        store.read([whole], of: id, name: "Setup", working: true)
        XCTAssertEqual(links, ["https://a.com/half"])
        store.read([whole], of: id, name: "Setup", working: false)
        XCTAssertEqual(Set(links), ["https://a.com/half", "https://a.com/other"], "the agent is done, and the text is the same")
        store.read([try wire("m1", "assistant", "https://a.com/one", at: 1, sequence: 4), try wire("m2", "assistant", "https://a.com/tw", at: 2)], of: id, name: "Setup", working: true)
        XCTAssertTrue(links.contains("https://a.com/one"), "only the newest message is still being written")
        XCTAssertFalse(links.contains("https://a.com/tw"))
    }

    func testTheLeastRecentlyUsedGoFirst() throws {
        let store = store()
        for index in 0..<20 { store.send("https://a.com/\(index)", to: id, name: "Setup", at: time(index)) }
        let links = store.chat(id).links, messages = store.chat(id).messages
        store.use(try XCTUnwrap(links.first { $0.url == "https://a.com/3" }), of: id, at: time(5000))
        store.use(try XCTUnwrap(messages.first { $0.text == "https://a.com/4" }), of: id, at: time(5000))
        store.read(try (20..<520).map { try wire("m\($0)", "user", "https://a.com/\($0)", at: $0) }, of: id, name: "Setup", working: false)
        let chat = saved(store)
        XCTAssertEqual([chat.links.count, chat.messages.count], [500, 500])
        XCTAssertEqual(chat.links.map(\.url), (21..<520).reversed().map { "https://a.com/\($0)" } + ["https://a.com/3"], "in the order of their own times")
        XCTAssertEqual(chat.links.last?.at, time(3))
        XCTAssertEqual(chat.messages.last?.text, "https://a.com/4")
        XCTAssertEqual(chat.messages.filter { $0.at < time(21) }.count, 1)
    }

    func testOnlyTheOwnerCanReadTheFilesAndNoBackupHasThem() throws {
        let store = store()
        store.send("a", to: id, name: "Setup")
        store.finishWriting()
        let account = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: account, includingPropertiesForKeys: nil).first)
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual([try mode(folder), try mode(account), try mode(file)], [0o700, 0o700, 0o600])
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertFalse(file.path.contains("host-a") || account.path.contains("owner"))

        try Data("not a chat".utf8).write(to: file)
        XCTAssertEqual(self.store().chat(id), .init(), "it counts as empty")
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        store.send("b", to: id, name: "Setup")
        store.finishWriting()
        XCTAssertEqual(store.chat(id).messages.map(\.text), ["b", "a"], "a full disk doesn't disturb the chat")
    }

    func testSigningOutOrAnotherAccountDeletesThem() {
        var store = store()
        store.send("a", to: id, name: "Setup")
        XCTAssertEqual(saved(store).messages.count, 1)
        store.use(account: "owner")
        XCTAssertEqual(store.chat(id).messages.count, 1)
        store.use(account: "second")
        XCTAssertEqual(store.sentMessages(), [])
        XCTAssertEqual(saved(store), .init())

        store = self.store()
        store.send("a", to: id, name: "Setup")
        store.finishWriting()
        store = self.store(nil)
        XCTAssertEqual(store.chat(id), .init())
        store.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "also when nobody has signed in since the start")
        store.send("b", to: id, name: "Setup")
        store.finishWriting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "nothing is saved while nobody is signed in")
    }
}

final class UnsentTextTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa"), other = EarlierMessages.ChatID(host: "host-b", session: "ses-aaaaaaaaaaaa")
    private var folder: URL!

    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func store(_ account: String = "owner") -> EarlierMessages {
        let store = EarlierMessages(folder: folder)
        store.use(account: account)
        return store
    }

    func testItIsThereAgainAfterACrash() throws {
        let store = store()
        for text in ["h", "ha", "half a thought"] { store.keep(text, in: id) }
        store.keep("Tidy up", in: id, .task)
        store.keep("elsewhere", in: other)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "not with every key")
        // Nothing tells the store that the app ends.
        func isSaved() -> Bool { (try? FileManager.default.subpathsOfDirectory(atPath: folder.path))?.contains { $0.hasSuffix("/unsent") } == true }
        let end = Date().addingTimeInterval(5)
        while !isSaved(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let found = self.store()
        XCTAssertEqual([found.unsentText(in: id), found.unsentText(in: id, .task), found.unsentText(in: other)], ["half a thought", "Tidy up", "elsewhere"])
        XCTAssertEqual(found.sentMessages(), [], "it is no message")
    }

    func testAMessageNoHostHasYetIsInTheBoxAgain() {
        let store = store()
        store.keep("typed since", in: id)
        XCTAssertFalse(store.use(account: "owner"), "as after an expired sign-in")
        store.keep(underway: [id: "Run it", other: "Stop"])
        store.finishWriting()
        XCTAssertEqual(store.unsentText(in: id), "typed since", "not in this run")
        let found = self.store()
        XCTAssertEqual([found.unsentText(in: id), found.unsentText(in: other)], ["Run it\ntyped since", "Stop"])
        store.keep(underway: [:])
        store.finishWriting()
        let later = self.store()
        XCTAssertEqual([later.unsentText(in: id), later.unsentText(in: other)], ["typed since", ""])
    }

    @MainActor func testTheHubKeepsWhatWaitsInItsChats() throws {
        let store = store(), hub = AstationHubManager(skipProjectLoad: true, earlierMessages: store)
        let target = AtemSessionTarget(account_id: "account", atem_device_id: id.host, host_trust_gen: 1, session_id: id.session,
            process_gen: UUID().uuidString.lowercased())
        for text in ["Run it", "/links"] { hub.chatFiles.send(text, files: [], to: target, through: nil) }
        store.finishWriting()
        XCTAssertEqual(self.store().unsentText(in: id), "Run it\n//links")
        hub.chatFiles.arrived(request: hub.chatFiles.messages[0].requestID)
        store.finishWriting()
        XCTAssertEqual(self.store().unsentText(in: id), "//links")
    }

    func testItGoesWithTheTextAndWithTheAccount() {
        var store = store()
        store.keep("one", in: id); store.keep("two", in: other)
        store.finishWriting()
        store.keep("", in: id)
        store.finishWriting()
        store = self.store()
        XCTAssertEqual([store.unsentText(in: id), store.unsentText(in: other)], ["", "two"])
        store.use(account: "another")
        XCTAssertEqual(store.unsentText(in: other), "")
        store.keep("late", in: id)
        store.deleteAll()
        store.keep("signed out", in: id)
        store.finishWriting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(self.store().unsentText(in: other), "")
    }

    func testTheOldestOfManyGo() {
        let store = store()
        for index in 0...50 { store.keep("t\(index)", in: .init(host: "host-a", session: "ses-\(index)")) }
        store.finishWriting()
        let found = self.store()
        XCTAssertEqual([0, 1, 50].map { found.unsentText(in: .init(host: "host-a", session: "ses-\($0)")) }, ["", "t1", "t50"])
    }
}

final class ChatRecallTests: XCTestCase {
    private final class Box { var text = "" { didSet { changed(text) } }; var changed: (String) -> Void = { _ in } }
    private let box = Box(), store = EarlierMessages()
    private let target = AtemSessionTarget(account_id: "account-a", atem_device_id: "host-a", host_trust_gen: 1,
        session_id: "ses-aaaaaaaaaaaa", process_gen: "22222222-2222-4222-8222-222222222222")
    private var id: EarlierMessages.ChatID { .init(target) }
    private lazy var recall: ChatRecall = {
        let recall = ChatRecall(prompt: Binding { [box] in box.text } set: { [box] in box.text = $0 }, store: store)
        box.changed = { [weak recall] in recall?.boxChanged($0) }
        store.use(account: "owner")
        recall.show(target)
        recall.name = "Project setup"
        return recall
    }()
    private func send(_ texts: String..., to chat: EarlierMessages.ChatID? = nil) {
        for text in texts { store.send(text, to: chat ?? recall.chat!, name: chat == nil ? "Project setup" : "Release notes") }
    }
    private func up() -> Bool { recall.press(.up(onFirstLine: true)) }
    private func down() -> Bool { recall.press(.down(onLastLine: true)) }

    func testTheArrowsGoThroughTheLastTenMessages() {
        XCTAssertFalse(up(), "no messages yet")
        for index in 1...12 { send("m\(index)") }
        send("elsewhere", to: .init(host: "host-b", session: "ses-bbbbbbbbbbbb"))
        box.text = "half a thought"
        XCTAssertFalse(down(), "nothing is newer than the box")
        XCTAssertFalse(recall.press(.up(onFirstLine: false)), "the cursor goes up a line")
        XCTAssertTrue(up())
        XCTAssertEqual(box.text, "m12")
        XCTAssertTrue(recall.walk?.title.hasPrefix("Your message 1 of 10 · Today, ") == true, recall.walk?.title ?? "")
        XCTAssertTrue(recall.walk?.title.hasSuffix(ActivityListView.zone(Date())) == true)
        var opened = 0
        recall.willOpen = { opened += 1 }
        for _ in 0..<9 { XCTAssertTrue(up()) }
        XCTAssertEqual(box.text, "m3")
        XCTAssertNil(recall.list)
        for _ in 0..<3 { XCTAssertTrue(up()) }
        XCTAssertEqual(recall.list, .history, "the list has the others")
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(box.text, "m3")
        XCTAssertEqual(recall.walk?.index, 9)
        recall.close()
        XCTAssertFalse(recall.press(.down(onLastLine: false)))
        for _ in 0..<9 { XCTAssertTrue(down()) }
        XCTAssertEqual(box.text, "m12")
        XCTAssertTrue(down())
        XCTAssertEqual(box.text, "half a thought", "what stood there before is back")
        XCTAssertNil(recall.walk)
        XCTAssertFalse(down())

        _ = up(); _ = up()
        recall.stopWalking()
        XCTAssertEqual(box.text, "half a thought")
        XCTAssertNil(recall.walk)
        XCTAssertEqual(store.chat(id).messages.map(\.used), store.chat(id).messages.map(\.at), "that is no use of them")
    }

    func testChangedTextIsTheOwnersOwn() {
        send("m1", "m2")
        _ = up(); _ = up()
        box.text = "m1 again"
        XCTAssertNil(recall.walk)
        XCTAssertFalse(down())
        _ = up()
        XCTAssertEqual(box.text, "m2", "from the newest again")
        _ = down()
        XCTAssertEqual(box.text, "m1 again")
        _ = up()
        recall.sent("m2")
        XCTAssertNil(recall.walk)
    }

    func testEachChatKeepsWhatItsBoxHeld() {
        let elsewhere = AtemSessionTarget(account_id: "account-a", atem_device_id: "host-b", host_trust_gen: 1,
            session_id: "ses-bbbbbbbbbbbb", process_gen: "22222222-2222-4222-8222-222222222222")
        func go(to target: AtemSessionTarget) { recall.reset(); box.text = ""; recall.show(target) }
        send("m1")
        box.text = "half a thought"
        _ = up()
        XCTAssertEqual(box.text, "m1")
        XCTAssertEqual(store.unsentText(in: id), "half a thought", "the owner's words, not the message that shows")
        go(to: elsewhere)
        XCTAssertEqual(box.text, "")
        go(to: target)
        XCTAssertEqual(box.text, "half a thought")
        recall.sent("half a thought")
        go(to: elsewhere); go(to: target)
        XCTAssertEqual(box.text, "", "it was sent")
        // One can write before the chat is there.
        store.keep("older", in: id)
        recall.reset(); box.text = "newer"; recall.show(target)
        XCTAssertEqual(box.text, "newer")
        XCTAssertEqual(store.unsentText(in: id), "newer")
    }

    func testTheMenuTakesTheKeysWhileItShows() {
        send("m1", "/links")
        box.text = "/"
        XCTAssertEqual(recall.offered, [.history, .links])
        XCTAssertTrue(up()); XCTAssertEqual(recall.highlighted, 0)
        XCTAssertTrue(down()); XCTAssertTrue(down())
        XCTAssertEqual(recall.highlighted, 1)
        XCTAssertEqual(box.text, "/", "no earlier message")
        XCTAssertTrue(recall.press(.enter))
        XCTAssertEqual(recall.list, .links)
        XCTAssertEqual(box.text, "")
        XCTAssertEqual(recall.offered, [])
        XCTAssertFalse(recall.press(.enter), "Return sends again")

        box.text = "/"
        _ = down()
        box.text = "/h"
        XCTAssertEqual(recall.offered, [.history])
        XCTAssertEqual(recall.highlighted, 0)
        XCTAssertTrue(recall.press(.escape))
        XCTAssertEqual(recall.offered, [])
        XCTAssertEqual(box.text, "/h")
        XCTAssertFalse(recall.press(.escape))
        box.text = "/hi"
        XCTAssertEqual(recall.offered, [.history], "it is back with the next letter")

        box.text = ""
        _ = up()
        XCTAssertEqual(box.text, "//links", "with one slash, sending it would open the list")
        XCTAssertEqual(recall.offered, [])
        XCTAssertNotNil(recall.walk)
    }

    func testPickingFromTheLists() throws {
        send("m1", "/history", "See https://a.com/1 now")
        send("m1", to: .init(host: "host-b", session: "ses-bbbbbbbbbbbb"))
        box.text = "something"
        recall.open(.history)
        XCTAssertEqual(box.text, "", "the command goes")
        let start = store.chat(id)
        box.text = "typed meanwhile"
        recall.pick(start.messages[1])
        XCTAssertEqual(box.text, "//history")
        XCTAssertNil(recall.list)
        XCTAssertEqual(recall.focus, 1)
        recall.open(.history)
        recall.pick(try XCTUnwrap(store.sentMessages().first { $0.chat == "Release notes" }))
        XCTAssertEqual(box.text, "m1")
        let after = store.chat(id)
        XCTAssertGreaterThan(after.messages[1].used, start.messages[1].used)
        XCTAssertEqual(after.messages[1].at, start.messages[1].at)
        XCTAssertEqual(after.messages[2], start.messages[2], "the one of the other chat was used")
        XCTAssertGreaterThan(store.chat(.init(host: "host-b", session: "ses-bbbbbbbbbbbb")).messages[0].used, start.messages[2].used)

        let link = try XCTUnwrap(after.links.first)
        var opened: [String] = []
        recall.openURL = { opened.append($0.absoluteString) }
        recall.open(.links)
        recall.open(link)
        XCTAssertEqual(opened, ["https://a.com/1"])
        let used = try XCTUnwrap(store.chat(id).links.first)
        XCTAssertGreaterThan(used.used, link.used)
        XCTAssertEqual(used.at, link.at)
        box.text = "Read this:"
        recall.put(link)
        XCTAssertEqual(box.text, "Read this: https://a.com/1")
        XCTAssertNil(recall.list)
        box.text = ""; recall.put(link)
        XCTAssertEqual(box.text, "https://a.com/1")
        box.text = "Two lines\n"; recall.put(link)
        XCTAssertEqual(box.text, "Two lines\nhttps://a.com/1")
    }

    func testSearchShowsWhereTheWordsStand() {
        XCTAssertEqual(EarlierPanel.found(" ", in: "Merge it"), "Merge it")
        XCTAssertEqual(EarlierPanel.found("MERGE ", in: "Then merge it"), "Then merge it")
        XCTAssertNil(EarlierPanel.found("merge", in: "Install it"))
        XCTAssertEqual(EarlierPanel.found("画布", in: "打开画布"), "打开画布")
        let long = String(repeating: "a", count: 200) + "👩‍👩‍👧" + String(repeating: "b", count: 39) + "Canvas, please"
        XCTAssertEqual(EarlierPanel.found("canvas", in: long), "…👩‍👩‍👧" + String(repeating: "b", count: 39) + "Canvas, please")
    }

    func testDaysHaveNames() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 0, minute: 30)))
        func day(_ hours: Double) -> String { ChatRecall.when(now.addingTimeInterval(-hours * 3600), now: now, calendar: calendar).components(separatedBy: ", ")[0] }
        XCTAssertEqual([day(0.2), day(1), day(24.6)], ["Today", "Yesterday", now.addingTimeInterval(-24.6 * 3600).formatted(.dateTime.weekday(.wide))])
        XCTAssertNotEqual(day(24 * 7), now.formatted(.dateTime.weekday(.wide)), "the same weekday a week ago has its date")
    }
}

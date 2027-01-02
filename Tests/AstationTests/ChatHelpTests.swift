import AstationRemote
import AVFoundation
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class ChatHelpTests: XCTestCase {
    private final class Box { var text = "" }

    /// Answers each question when the test says so, and never asks a Station.
    private final class AI {
        var asks: [RemoteAIAsk] = []
        var answers: [CheckedContinuation<String, Error>] = []
        @MainActor func ask(_ ask: RemoteAIAsk) async throws -> String {
            asks.append(ask)
            return try await withCheckedThrowingContinuation { answers.append($0) }
        }
        func answer(_ text: String) async throws {
            try await wait { !self.answers.isEmpty }
            answers.removeFirst().resume(returning: text)
        }
        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(done())
        }
    }

    private func make() -> (help: ChatHelp, ai: AI, box: Box) {
        let ai = AI(), box = Box()
        return (ChatHelp(prompt: Binding { box.text } set: { box.text = $0 }) { try await ai.ask($0) }, ai, box)
    }

    private let reply = ChatWords(id: "m9", text: "Use pgbackrest?")

    func testTheMenuHasTheChosenItemsAndNothingElse() {
        func menu(_ words: String? = nil, link: Bool = false, own: Bool = false) -> [[String]] {
            ChatAction.menu(words: words != nil, link: link, reply: !own, explain: true).map { $0.map { $0.title(words: words) } }
        }
        XCTAssertEqual(menu("pgbackrest"), [["Copy", "Copy Message", "Share…"], ["Listen to “pgbackrest”"],
            ["Reply with AI", "Explain “pgbackrest” with AI"], ["Look Up “pgbackrest”"]])
        XCTAssertEqual(menu(), [["Copy Message", "Share…"], ["Listen"], ["Reply with AI", "Explain with AI"]])
        XCTAssertEqual(menu(link: true), [["Open Link", "Copy Link"], ["Copy Message", "Share…"], ["Reply with AI", "Explain with AI"]])
        XCTAssertEqual(menu(own: true), [["Copy Message", "Share…"], ["Listen"], ["Explain with AI"]])
        XCTAssertEqual(ChatAction.lookUp.title(words: "the new\ndatabase image comes"), "Look Up “the new database image…”")
    }

    func testAnMCPServersToolReadsInWords() {
        let raw = "mcp__atem_agora_docs_mcp__algolia_search_index_docs_portal_en"
        for (tool, summary, name, detail) in [
            (raw, raw, "Agora Docs MCP", "Algolia search index docs portal en"),
            (raw, "", "Agora Docs MCP", "Algolia search index docs portal en"),
            (raw, "token server", "Agora Docs MCP", "token server\nAlgolia search index docs portal en"),
            ("mcp__github__create__issue", "", "Github", "Create issue"),
            ("mcp__atem-portal__list-projects", "", "Portal", "List projects"),
            ("mcp__atem__status", "", "Atem", "Status"),
            ("Bash", "npm test", "Bash", "npm test"), ("mcp__github", "", "mcp__github", ""),
            ("mcp____x", "a", "mcp____x", "a"), ("my__mcp__tool", "", "my__mcp__tool", ""),
        ] {
            let words = ToolWords(tool, summary)
            XCTAssertEqual([words.name, words.detail], [name, detail], tool)
        }
    }

    func testButtonsStandUnderAnswersOnly() throws {
        func message(_ role: String, _ kinds: String...) throws -> AgentChatWire {
            let parts: [[String: Any]] = kinds.enumerated().map { ["id": "p\($0.offset)", "kind": $0.element, "markdown": $0.element == "text" ? "Words" : ""] }
            return try JSONDecoder().decode(AgentChatWire.self, from: JSONSerialization.data(withJSONObject: ["v": 1, "op": "message",
                "conversationId": "c", "agentId": "a", "messageId": "m", "role": role, "parts": parts]))
        }
        let answer = try message("assistant", "text"), both = try message("assistant", "text", "tool"), tool = try message("assistant", "tool")
        let own = try message("user", "text")
        XCTAssertTrue(answer.hasButtons(before: nil, writing: false))
        XCTAssertTrue(answer.hasButtons(before: own, writing: false))
        XCTAssertTrue(answer.hasButtons(before: answer, writing: false))
        XCTAssertFalse(answer.hasButtons(before: tool, writing: false), "a step on the way to the answer")
        XCTAssertTrue(both.hasButtons(before: own, writing: false))
        XCTAssertFalse(both.hasButtons(before: nil, writing: true))
        XCTAssertFalse(tool.hasButtons(before: nil, writing: false))
        XCTAssertFalse(own.hasButtons(before: nil, writing: false))
    }

    func testOnlyTheFewMessagesWithWordsComeAlong() {
        var messages = (1...8).map { ChatWords(id: "m\($0)", text: $0 == 6 ? "" : "Text \($0)", fromAgent: $0 % 2 == 0) }
        messages += [reply, ChatWords(id: "m10", text: "Later")]
        XCTAssertEqual(ChatHelp.before("m9", in: messages), [.init(.person, "Text 3"), .init(.agent, "Text 4"), .init(.person, "Text 5"),
            .init(.person, "Text 7"), .init(.agent, "Text 8")])
        messages[6] = ChatWords(id: "m7", text: String(repeating: "x", count: 100_000), fromAgent: false)
        XCTAssertEqual(ChatHelp.before("m9", in: messages), [.init(.agent, "Text 8")], "a long one doesn't make the message too long to send")
    }

    func testExplainThenAskThenWriteTheReply() async throws {
        let (help, ai, box) = make(), before = [RemoteAIAsk.Said(.person, "Is it done?")]
        help.explain(reply, words: "pgbackrest", before: before)
        XCTAssertEqual(help.explanation?.waiting, true)
        help.ask("Too early")
        try await ai.answer("A backup tool.")
        try await ai.wait { help.explanation?.answer == "A backup tool." }
        XCTAssertEqual(help.explanation?.offersReply, false, "only once something was asked")

        help.ask("Do I need it?")
        try await ai.answer("Yes.")
        try await ai.wait { help.explanation?.waiting == false }
        XCTAssertEqual(help.explanation?.offersReply, true)
        help.ask("When?")
        try await ai.answer("Now.")
        try await ai.wait { help.explanation?.asked.count == 2 }

        let explanation = try XCTUnwrap(help.explanation)
        XCTAssertTrue(help.reply(to: explanation.message, before: explanation.before, asked: explanation.asked))
        XCTAssertEqual(help.drafting, "m9")
        try await ai.answer("Yes, use it.")
        try await ai.wait { help.drafting == nil }
        XCTAssertEqual(box.text, "Yes, use it.")

        let language = try XCTUnwrap(Locale.preferredLanguages.first)
        let first = RemoteAIAsk.Asked(question: "Explain these words.", answer: "A backup tool.")
        let need = RemoteAIAsk.Asked(question: "Do I need it?", answer: "Yes."), when = RemoteAIAsk.Asked(question: "When?", answer: "Now.")
        XCTAssertEqual(ai.asks, [
            RemoteAIAsk(.explain, reply.text, language: language, before: before, words: "pgbackrest"),
            RemoteAIAsk(.explain, reply.text, language: language, before: before, words: "pgbackrest", asked: [first], question: "Do I need it?"),
            RemoteAIAsk(.explain, reply.text, language: language, before: before, words: "pgbackrest", asked: [first, need], question: "When?"),
            RemoteAIAsk(.reply, reply.text, language: language, before: before, asked: [need, when]),
        ])
        XCTAssertEqual(explanation.asked, [need, when], "the first round isn't the owner's question, so it never shows")
    }

    func testAQuestionIsNeverLost() async throws {
        let (help, ai, _) = make()
        var kept = ""
        help.question.keep = { kept = $0 }
        help.explain(reply, words: nil, before: [])
        help.question.text = "A long ques"
        // The host is gone, and the page with it.
        help.reset()
        XCTAssertEqual([help.question.text, kept], ["A long ques", "A long ques"])
        help.explain(reply, words: nil, before: [])
        try await ai.answer("Late"); try await ai.answer("A backup tool.")
        try await ai.wait { help.explanation?.waiting == false }

        help.ask("Do I need it?")
        XCTAssertEqual(kept, "", "asked")
        help.reset()
        XCTAssertEqual(kept, "Do I need it?", "nobody answered it")
        try await ai.answer("Late")

        help.explain(reply, words: nil, before: [])
        try await ai.answer("A backup tool.")
        try await ai.wait { help.explanation?.waiting == false }
        help.ask("Do I need it?")
        try await ai.answer("Yes.")
        try await ai.wait { help.explanation?.waiting == false }
        help.reset()
        XCTAssertEqual(kept, "")
        help.explain(reply, words: nil, before: [])
        try await ai.wait { !ai.answers.isEmpty }
        ai.answers.removeFirst().resume(throwing: CancellationError())
        try await ai.wait { help.explanation?.problem != nil }
        XCTAssertEqual(kept, "", "it was no question")
    }

    func testADraftNeverReplacesWhatTheOwnerTyped() async throws {
        let (help, ai, box) = make()
        box.text = "Mine"
        XCTAssertFalse(help.reply(to: reply, before: []))
        XCTAssertEqual(help.note, "Empty the message box to use Reply with AI.")
        XCTAssertEqual(ai.asks, [])

        box.text = " \n"
        XCTAssertTrue(help.reply(to: reply, before: []))
        XCTAssertNil(help.note)
        XCTAssertFalse(help.reply(to: ChatWords(id: "m8", text: "Other"), before: []), "one at a time")
        box.text = "Typed meanwhile"
        try await ai.answer("Draft")
        try await ai.wait { help.drafting == nil }
        XCTAssertEqual(box.text, "Typed meanwhile")
        XCTAssertEqual(help.note, "You started writing, so the AI’s reply wasn’t used.")

        box.text = ""
        help.reply(to: reply, before: [])
        help.explain(reply, words: nil, before: [])
        try await ai.wait { ai.answers.count == 2 }
        help.reset()
        try await ai.answer("Late"); try await ai.answer("Late")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(box.text, "", "nothing written for one agent reaches the next one's box")
        XCTAssertNil(help.explanation)
    }

    func testAFailureSaysWhy() async throws {
        let help = ChatHelp(prompt: .constant("")) { _ in throw AccountLoginError.signInRequired }
        help.explain(reply, words: nil, before: [])
        for _ in 0..<100 where help.explanation?.waiting == true { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(help.explanation?.problem, "Sign in to Agora.Build again.")
        XCTAssertEqual(ChatHelp.problem("ai_not_set_up"), "AI isn’t set up on your Station yet.")
        XCTAssertEqual(ChatHelp.problem("ai_unavailable"), "The AI didn’t answer. Try again.")
    }

    func testListenSkipsCodeAndPicksTheVoice() {
        let parts = MessageReader.parts("""
        # Done
        The run **passed**, see https://github.com/Agora-Build/Portal/actions.
        It took 4 minutes.

        ```sh
        rm -rf build
        ```

        ```
        more
        ```

        1. First
        2. Second

        | Host | State |
        |---|---|
        | Truck | Ready |

        检查都通过了。请 check 一下 `ai.rs`，看看 https://example.com/x。

        ---

        ```
        code
        ```
        """)
        XCTAssertEqual(parts, [
            .init(text: "Done", language: "en-US"), .init(text: "The run passed, see link. It took 4 minutes.", language: "en-US"),
            .init(text: "Code skipped.", language: "en-US"), .init(text: "1: First", language: "en-US"), .init(text: "2: Second", language: "en-US"),
            .init(text: "Host, State", language: "en-US"), .init(text: "Truck, Ready", language: "en-US"),
            .init(text: "检查都通过了。请 check 一下 ai.rs，看看 链接。", language: "zh-CN"), .init(text: "跳过代码。", language: "zh-CN"),
        ])
    }

    /// Makes no sound.
    private final class SilentSynthesizer: AVSpeechSynthesizer {
        var spoken: [AVSpeechUtterance] = []
        override func speak(_ utterance: AVSpeechUtterance) { spoken.append(utterance) }
        override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { true }
    }

    func testTheReaderPausesChangesSpeedAndReadsOneMessageAtATime() async throws {
        let voice = SilentSynthesizer(), reader = MessageReader { voice }
        var spoken: [String] { voice.spoken.map(\.speechString) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(20)) }
        reader.read("The run passed.\n\nNothing is left.", of: "m1")
        XCTAssertEqual(reader.message, "m1")
        XCTAssertEqual(spoken, ["The run passed."])

        reader.speechSynthesizer(voice, willSpeakRangeOfSpeechString: NSRange(location: 4, length: 3), utterance: voice.spoken[0])
        try await settle()
        reader.pauseOrContinue()
        XCTAssertTrue(reader.paused)
        reader.pauseOrContinue()
        XCTAssertEqual(spoken.last, "run passed.", "it goes on from the word it was at")
        reader.nextSpeed()
        XCTAssertEqual(reader.speedName, "1.25×")
        XCTAssertEqual(spoken.last, "run passed.")
        XCTAssertGreaterThan(try XCTUnwrap(voice.spoken.last).rate, voice.spoken[0].rate)

        reader.speechSynthesizer(voice, didFinish: voice.spoken[0])
        try await settle()
        XCTAssertEqual(spoken.count, 3, "a late end of what was broken off counts for nothing")
        reader.speechSynthesizer(voice, didFinish: voice.spoken[2])
        try await settle()
        XCTAssertEqual(spoken.last, "Nothing is left.")

        reader.read("Another one", of: "m2")
        XCTAssertEqual(reader.message, "m2")
        reader.speechSynthesizer(voice, didFinish: try XCTUnwrap(voice.spoken.last))
        try await settle()
        XCTAssertNil(reader.message, "done")
    }
}

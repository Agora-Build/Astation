import XCTest
@testable import AstationRemote

final class PromptNoteTests: XCTestCase {
    private func note(_ status: String?, _ summary: String) -> String {
        "<task-notification>\n<task-id>b4e36numz</task-id>\n<output-file>/tmp/b4e36numz.output</output-file>\n"
            + (status.map { "<status>\($0)</status>\n" } ?? "") + "<summary>\(summary)</summary>\n</task-notification>"
    }

    func testAFinishedCommandLeavesItsSummary() {
        for (status, outcome) in [("completed", PromptNote.Outcome.done), ("failed", .failed), ("stopped", .news), (nil, .news)] {
            let (words, notes) = PromptNote.split(note(status, "Background command \"Wait\"\n ended"))
            XCTAssertEqual(words, "")
            XCTAssertEqual(notes, [PromptNote(summary: "Background command \"Wait\" ended", outcome: outcome)])
        }
    }

    func testOnlyWhatSomebodyWroteStaysAMessage() {
        let done = note("completed", "Done")
        for (text, words, notes) in [
            ("Is it done?", "Is it done?", 0),
            ("  Kept as sent\n", "  Kept as sent\n", 0),
            ("Why does <system-reminder> show up?", "Why does <system-reminder> show up?", 0),
            ("<system-reminder>\n[NOT USER INPUT]\n\(done)\n</system-reminder>", "", 0),
            ("<system-reminder>\ncut short by Atem", "", 0),
            ("<task-notification>\n<task-id>b1</task-id>\n</task-notification>", "", 0),
            ("[Image: original 1080x2460, displayed at 878x2000. Multiply by 1.23.]", "", 0),
            ("\n<pasted_content id=\"4d50\">\nPasted\n</pasted_content id=\"4d50\">\n", "Pasted", 0),
            ("\(done)\n\(done)\nIs it done?", "Is it done?", 2),
            ("Is it done?\n<system-reminder>\nnote\n</system-reminder>", "Is it done?", 0),
            ("Why does this crash?\n<command-palette open />\nTell me", "Why does this crash?\n<command-palette open />\nTell me", 0),
        ] {
            let split = PromptNote.split(text)
            XCTAssertEqual(split.words, words)
            XCTAssertEqual(split.notes.count, notes, text)
        }
    }

    func testACommandFromTheTerminalIsNobodysMessage() {
        for (text, found, rest) in [
            ("<bash-input> echo '&lt;' && ls</bash-input>", [TerminalText(kind: .command, text: "echo '&lt;' && ls")], ""),
            ("\n<bash-stdout>Started.\n&lt;system-reminder&gt; &amp;lt;\n</bash-stdout><bash-stderr>\nno disk\n</bash-stderr>",
             [TerminalText(kind: .output, text: "Started.\n<system-reminder> &lt;"), TerminalText(kind: .errors, text: "no disk")], ""),
            ("<bash-stdout>\n</bash-stdout><bash-stderr></bash-stderr>", [], ""),
            ("<bash-stdout>cut short by Atem", [TerminalText(kind: .output, text: "cut short by Atem")], ""),
            ("<bash-input>ls</bash-input>\nIs it done?", [TerminalText(kind: .command, text: "ls")], "\nIs it done?"),
            ("What is <bash-input>ls</bash-input>?", [], "What is <bash-input>ls</bash-input>?"),
            ("Why?\n<bash-stdout>x</bash-stdout>", [], "Why?\n<bash-stdout>x</bash-stdout>"),
        ] {
            let split = TerminalText.split(text)
            XCTAssertEqual(split.found, found)
            XCTAssertEqual(split.rest, rest)
        }
    }

    func testTagsThatNeverCloseDontHoldUpTheChat() {
        let started = Date()
        XCTAssertEqual(TerminalText.split(String(repeating: "<bash-stdout>\n", count: 25_000)).found.count, 1)
        XCTAssertEqual(PromptNote.split("<task-notification>\n" + String(repeating: "<summary>\n", count: 25_000)).notes, [])
        _ = PromptNote.split(String(repeating: "<system-reminder\n", count: 15_000))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}

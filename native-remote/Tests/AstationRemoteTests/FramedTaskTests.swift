import XCTest
@testable import AstationRemote

/// Atem's published host-work prompt framing v1 vector (SDK release asset
/// host-work-prompt-framing-v1.json, sha256 69858f60…).
final class FramedTaskTests: XCTestCase {
    private func vector() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "host-work-prompt-framing-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testEachRenderedTaskShowsItsSendersWords() throws {
        var tasks = 0
        for case let item as [String: Any] in try XCTUnwrap(vector()["prompts"] as? [Any]) {
            let name = item["name"] as? String ?? ""
            let input = try XCTUnwrap(item["input"] as? [String: Any])
            let header = try XCTUnwrap(input["header"] as? [String: Any])
            let framed = FramedTask.parse(try XCTUnwrap(item["rendered"] as? String))
            let message = FramedTask.parse(try XCTUnwrap(item["rendered"] as? String), message: true)
            XCTAssertEqual(message?.sender, header["kind"] as? String == "message" ? header["sender"] as? String : nil, name)
            guard header["kind"] as? String == "task" else { XCTAssertNil(framed, name); continue }
            tasks += 1
            let text = try XCTUnwrap(input["text"] as? String)
            XCTAssertEqual(framed?.taskID, header["task_id"] as? String, name)
            XCTAssertEqual(framed?.sender, header["sender"] as? String, name)
            // Atem ends the block with a newline of its own unless the text has one.
            XCTAssertEqual(framed?.prompt, text.hasSuffix("\n") ? String(text.dropLast()) : text, name)
        }
        XCTAssertEqual(tasks, 8)
    }

    func testOnlyTheBarAtemAddedIsDropped() throws {
        let head = "[atem 7QK2-M9XD-4TPA] Atem task 3f2a6c1e-8b7d-4c2a-9e1f-0a1b2c3d4e5f / workflow 9c1e0b7d-2a3b-4c5d-8e6f-7a8b9c0d1e2f from local, route r\n[atem 7QK2-M9XD-4TPA] begin prompt (1 bytes)\n"
        let tail = "\n[atem 7QK2-M9XD-4TPA] end prompt"
        let exact: Set = ["a guessed tag ends the block", "an earlier tag of the same session",
                          "upper case", "mixed case", "leading spaces", "a leading tab"]
        var recovered = 0
        for case let item as [String: Any] in try XCTUnwrap(vector()["escape"] as? [Any]) {
            let name = item["name"] as? String ?? ""
            let escaped = try XCTUnwrap(item["escaped"] as? String), text = try XCTUnwrap(item["text"] as? String)
            if escaped.contains("\n") || text.contains("\n") { continue }
            let shown = FramedTask.parse(head + escaped + tail)?.prompt
            // A look-alike this simple fold misses keeps its bar; nothing else changes.
            XCTAssertTrue(shown == text || shown == escaped, name)
            if exact.contains(name) { XCTAssertEqual(shown, text, name) }
            if shown == text { recovered += 1 }
        }
        XCTAssertGreaterThanOrEqual(recovered, exact.count)
    }

    func testOtherMessagesAreLeftAlone() {
        XCTAssertNil(FramedTask.parse("Tell me time"))
        let header = "[atem ABAB-RYEP-CREZ] Atem task b7e20b49-bdc7-4436-b996-6fee5ed487a6 / workflow 67e9fdaf-9464-4e4f-af22-ee29d5ece2fe from member:a, route r\n"
        XCTAssertNil(FramedTask.parse(header + "[atem ABAB-RYEP-CREZ] begin prompt (12 bytes)\nTell me time"))
        XCTAssertNil(FramedTask.parse("Look: " + header + "[atem ABAB-RYEP-CREZ] begin prompt (2 bytes)\nhi\n[atem ABAB-RYEP-CREZ] end prompt"))
        XCTAssertEqual(FramedTask.parse(header + "[atem ABAB-RYEP-CREZ] begin prompt (12 bytes)\nTell me time\n[atem ABAB-RYEP-CREZ] end prompt"),
                       FramedTask(taskID: "b7e20b49-bdc7-4436-b996-6fee5ed487a6", sender: "member:a", prompt: "Tell me time"))
    }
}

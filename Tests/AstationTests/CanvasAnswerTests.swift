import XCTest
@testable import Menubar

/// What the agent draws with its answers.
@MainActor
final class CanvasAnswerTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa")
    private var folder: URL!
    private var store: EarlierMessages!
    private var canvas: OpenCanvas!
    private var chat: [AgentChatWire] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        restart()
        canvas.press(.box)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func restart() {
        store?.finishWriting()
        store = EarlierMessages(folder: folder)
        store.use(account: "owner")
        canvas = OpenCanvas(store: store)
        canvas.isStill = { true }
        canvas.show(id)
    }

    private func box(_ id: String, x: Int = 700) -> String { #"{"do":"add","kind":"box","id":"\#(id)","x":\#(x),"y":100,"w":100,"h":80}"# }
    private func block(_ lines: String...) -> String { "```canvas\n" + lines.joined(separator: "\n") + "\n```" }

    private func message(_ role: String, _ id: String, _ text: String, request: String? = nil) -> AgentChatWire {
        var message = AgentChatWire(op: "message", conversationId: "c", agentId: "a")
        (message.role, message.messageId, message.requestId, message.sequence) = (role, id, request, UInt64(chat.count + 1))
        message.parts = [AgentChatPart(id: "p", kind: "text", markdown: text)]
        return message
    }
    private func ask(_ request: String) { chat.append(message("user", "ask-" + request, "Look", request: request)) }
    private func answer(_ id: String, _ text: String) { chat.append(message("assistant", id, text)) }
    private func read(writing: Bool = false) { canvas.read(chat, writing: writing) }
    private var drawn: [String] { canvas.canvas.things.filter { $0.by == .agent }.map(\.id) }

    func testABlockIsDrawnOnceWhenItIsWhole() {
        ask("r0"); answer("m0", block(box("c0")))
        canvas.sent("message", as: "r1")
        ask("r1"); read()
        XCTAssertEqual(canvas.canvas.sent, .init(requests: ["message": "r1"], isSeen: true, height: 650))
        XCTAssertEqual(drawn, [], "that one was before")

        answer("m1", "Here:\n```canvas\n" + box("c1") + "\n"); read(writing: true)
        XCTAssertEqual(drawn, [])
        XCTAssertTrue(canvas.isAgentDrawing)
        read()
        XCTAssertFalse(canvas.isAgentDrawing, "it was stopped")
        chat[3] = message("assistant", "m1", "Here:\n" + block(box("c1"), box("c2", x: 300)) + "\nAnd\n```canvas\n"); read(writing: true)
        XCTAssertEqual(drawn, ["c1", "c2"])
        XCTAssertTrue(canvas.isAgentDrawing, "the next one")
        chat[3] = message("assistant", "m1", "Here:\n" + block(box("c1"), box("c2", x: 300)) + "\nAnd\n" + block(#"{"do":"remove","id":"c1"}"#, box("1")) + "\nDone."); read()
        XCTAssertEqual(drawn, ["c2"])
        XCTAssertFalse(canvas.isAgentDrawing)
        XCTAssertEqual(canvas.canvas.drawings, [.init(block: .init(message: "m1", number: 0), things: 2, out: 0), .init(block: .init(message: "m1", number: 1), things: 0, out: 1)])

        // The chat comes again, as after a lost connection, and so does the app.
        for index in chat.indices { chat[index].conversationId = "another" }
        read(); read()
        restart(); read()
        XCTAssertEqual(drawn, ["c2"])
        canvas.takeBack(); read()
        XCTAssertEqual(drawn, [], "taken back is taken back")

        // A later answer goes on without the canvas being sent again.
        ask("r2"); answer("m2", block(box("c3"))); read()
        XCTAssertEqual(drawn, ["c3"])
        chat.removeFirst(4); restart(); answer("m3", block(box("c4", x: 300))); read()
        XCTAssertEqual(drawn, ["c3", "c4"], "its message is on an earlier page")
        canvas.sent("another", as: "r9")
        XCTAssertEqual(canvas.canvas.sent?.requests, ["message": "r1"], "the first since Clear counts")
    }

    func testOnlyTheDeviceThatSentTheCanvasDraws() {
        ask("r1"); answer("m1", block(box("c1"))); read()
        XCTAssertEqual(drawn, [], "another device sent it")
        canvas.sent("message", as: "r2"); read()
        XCTAssertEqual(drawn, [], "its message isn't here yet")
        canvas.follow("message", as: "r3"); canvas.follow("another", as: "r1")
        ask("r3"); answer("m2", block(box("c2"))); read()
        XCTAssertEqual(drawn, ["c2"], "it was refused once and went out as another request")
        canvas.clear()
        answer("m3", block(box("c3"))); read(); restart(); read()
        XCTAssertEqual(canvas.canvas, ChatCanvas())
        canvas.press(.circle); canvas.sent("next", as: "r4"); ask("r4"); answer("m4", block(box("c4"))); read()
        XCTAssertEqual(drawn, ["c4"], "a new canvas has its own")
    }

    func testABrokenBlockAndOtherBlocksDrawNothing() {
        canvas.sent("message", as: "r1"); ask("r1")
        answer("m1", "```json\n" + box("c1") + "\n```\n" + block("{broken") + "\n~~~canvas\n" + box("c2") + "\n~~~\n```` canvas \n```\n````"); read()
        XCTAssertEqual(drawn, ["c2"])
        XCTAssertEqual(canvas.canvas.drawings, [.init(block: .init(message: "m1", number: 0), things: nil, out: 0), .init(block: .init(message: "m1", number: 1), things: 1, out: 0),
            .init(block: .init(message: "m1", number: 2), things: nil, out: 0)])
        chat.append(message("user", "u2", block(box("c3")))); read()
        XCTAssertEqual(drawn, ["c2"], "a person's is text")
    }

    func testWhatFitsIsMeasuredWithTheHeightTheAgentKnows() {
        canvas.room = NSSize(width: 500, height: 500)
        canvas.sent("message", as: "r1"); ask("r1")
        canvas.room = NSSize(width: 500, height: 200)
        answer("m1", block(#"{"do":"add","kind":"box","id":"c1","x":10,"y":900,"w":100,"h":80}"#, #"{"do":"add","kind":"box","id":"c2","x":10,"y":1200,"w":100,"h":80}"#)); read()
        XCTAssertEqual(drawn, ["c1"])
        XCTAssertEqual(canvas.canvas.drawings.map(\.out), [1])
        XCTAssertEqual(canvas.sheet.height, 980 + 2.2 - 1, accuracy: 1, "the paper got narrower, so that one sees it")
    }

    // MARK: - The card

    private func marks(_ id: String) -> [OpenCanvas.Mark] {
        canvas.marks(id, chat.first { $0.messageId == id }?.canvasBlocks ?? [], agent: "Claude")
    }

    func testOnlyTheNewestDrawingIsACard() {
        ask("r0"); answer("m0", block(box("c0")))
        XCTAssertEqual(marks("m0"), [.note("Claude drew on a canvas.")], "another device has it")
        canvas.sent("message", as: "r1"); ask("r1")
        answer("m1", "Here:\n```canvas\n" + box("c1")); read(writing: true)
        XCTAssertEqual(marks("m1"), [.card("Claude is drawing")])
        read()
        XCTAssertEqual(marks("m1"), [.note("Claude’s drawing couldn’t be read.")], "it was stopped")
        chat[3] = message("assistant", "m1", block(box("c1"), box("c2", x: 300)) + "\nAnd\n" + block(box("c3", x: 500))); read()
        XCTAssertEqual(marks("m1"), [.card("Claude drew 3 things")], "one for the whole message")
        read(); restart(); read()
        XCTAssertEqual(marks("m1"), [.card("Claude drew 3 things")])

        ask("r2"); answer("m2", block(#"{"do":"change","id":"c1","words":"Mac"}"#, #"{"do":"remove","id":"c2"}"#, box("1"), box("c1"))); read()
        XCTAssertEqual(marks("m1"), [.line("Drew on the canvas")])
        XCTAssertEqual(marks("m2"), [.card("Claude drew 1 thing. 2 changes didn’t fit.")])
        XCTAssertEqual(marks("m0"), [.note("Claude drew on a canvas.")])
        answer("m3", block(#"{"do":"add"}"#)); read()
        XCTAssertEqual(marks("m3"), [.card("1 change didn’t fit.")])
        answer("m4", block(#"{"do":"remove","id":"c1"}"#)); read()
        XCTAssertEqual(marks("m4"), [.card("Claude changed the canvas")])

        answer("m5", block("{broken")); read()
        XCTAssertEqual(marks("m5"), [.note("Claude’s drawing couldn’t be read.")])
        XCTAssertEqual(marks("m4"), [.card("Claude changed the canvas")], "that one drew nothing")
        restart(); read()
        XCTAssertEqual(marks("m5"), [.note("Claude’s drawing couldn’t be read.")])
        answer("m6", block("{broken") + "\n" + block(box("c6"))); read()
        XCTAssertEqual(marks("m6"), [.card("Claude drew 1 thing"), .note("Claude’s drawing couldn’t be read.")])
        XCTAssertEqual(marks("ask-r1"), [])

        canvas.clear()
        XCTAssertEqual(marks("m1") + marks("m6"), [.note("Claude drew on a canvas."), .note("Claude drew on a canvas.")])
        canvas.stepBack()
        XCTAssertEqual(marks("m1") + marks("m6").prefix(1), [.line("Drew on the canvas"), .card("Claude drew 1 thing")])
    }

    func testTheCardKnowsWhatTheAgentHasNotSeen() {
        canvas.sent("message", as: "r1"); ask("r1"); answer("m1", block(box("c1"))); read()
        XCTAssertEqual(marks("m1"), [.card("Claude drew 1 thing")])
        canvas.press(.box)
        XCTAssertEqual(marks("m1"), [.card("Claude hasn’t seen your changes")])
        restart(); read()
        XCTAssertEqual(marks("m1"), [.card("Claude hasn’t seen your changes")])
        canvas.sent("next", as: "r2")
        XCTAssertEqual(marks("m1"), [.card("Claude drew 1 thing")])
        canvas.takeBack()
        XCTAssertEqual(marks("m1"), [.card("Claude hasn’t seen your changes")])
        canvas.sent("next", as: "r3"); canvas.stepBack()
        XCTAssertEqual(marks("m1"), [.card("Claude hasn’t seen your changes")])
    }

    func testANewDrawingAppearsOneAfterTheOther() {
        canvas.isStill = { false }
        canvas.sent("message", as: "r1"); ask("r1")
        answer("m1", block(box("c1", x: 100), box("c2", x: 300), box("c3", x: 500), #"{"do":"add","kind":"words","id":"c4","x":10,"y":10,"words":"All"}"#)); read()
        XCTAssertEqual(drawn, ["c1", "c2", "c3", "c4"], "the canvas has them at once")
        XCTAssertEqual(canvas.visible.map(\.id), ["1"])
        XCTAssertEqual(marks("m1"), [.card("Claude is drawing")])
        var seen: [String] = []
        let start = Date()
        while canvas.isAgentDrawing, Date() < start + 5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let last = canvas.visible.last?.id, last != seen.last { seen.append(last) }
        }
        // A busy Mac leaves some out.
        XCTAssertEqual(seen, ["1", "c1", "c2", "c3", "c4"].filter(seen.contains))
        XCTAssertEqual(seen.last, "c4")
        XCTAssertGreaterThan(seen.count, 2)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.4)
        XCTAssertEqual(marks("m1"), [.card("Claude drew 4 things")])

        // Many of them take two seconds, and Clear ends it.
        ask("r2"); answer("m2", block((10...59).map { box("c\($0)") }.joined(separator: "\n"))); read()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(canvas.visible.count, 17, accuracy: 3)
        canvas.clear()
        XCTAssertFalse(canvas.isAgentDrawing)
        XCTAssertEqual(canvas.visible, [])

        // An answer from before the chat was opened is just there.
        canvas.sent("next", as: "r3"); ask("r3"); read()
        restart(); canvas.isStill = { false }
        answer("m3", block(box("c3"))); read()
        XCTAssertFalse(canvas.isAgentDrawing)
        XCTAssertEqual(marks("m3"), [.card("Claude drew 1 thing")])
        answer("m4", block(box("c4"))); read()
        XCTAssertTrue(canvas.isAgentDrawing)
        canvas.isStill = { true }
        canvas.show(nil); canvas.show(id); read()
        answer("m5", block(box("c5"))); read()
        XCTAssertFalse(canvas.isAgentDrawing, "with less motion they come together")
    }

    func testTheCardShowsWhatIsOnThePaper() {
        func part(_ things: CanvasThing...) -> CGRect { CanvasSheet(things: things, height: 650).part }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CanvasThing {
            var thing = CanvasThing(.box, id: "1")
            (thing.x, thing.y, thing.w, thing.h) = (x, y, w, h)
            return thing
        }
        XCTAssertEqual(part(), CGRect(x: 0, y: 0, width: 1000, height: 600))
        XCTAssertEqual(part(box(100, 100, 100, 80)), CGRect(x: 150 - 277.5, y: 140 - 166.5, width: 555, height: 333), "not too near")
        XCTAssertEqual(part(box(10, 100, 100, 80), box(890, 100, 100, 80)), CGRect(x: -20, y: 140 - 312, width: 1040, height: 624))
        XCTAssertEqual(part(box(100, 0, 100, 540)), CGRect(x: 150 - 500, y: -30, width: 1000, height: 600), "a high one fits too")
    }

    // MARK: - The voice AI

    func testTheVoiceAIDrawsBesideTheOthers() async throws {
        canvas.sent("message", as: "r1"); ask("r1"); answer("m1", block(box("c1"))); read()
        XCTAssertEqual(canvas.drawer, .agent)
        canvas.draw("[" + box("v1") + #",{"do":"add","kind":"arrow","id":"v2","from":"v1","to":"v3"},{"do":"remove","id":"c1"},{"do":"remove","id":"1"},7]"#)
        XCTAssertEqual(canvas.drawer, .voice)
        XCTAssertTrue(canvas.isDrawing)
        XCTAssertFalse(canvas.isAgentDrawing)
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "c1", "v1"], "each AI has its own things, and the arrow waits")
        canvas.draw("[" + box("v3", x: 300) + "]")
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "c1", "v1", "v3"])
        canvas.draw("broken")
        XCTAssertTrue(canvas.endDrawing() == (3, 3))
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "c1", "v1", "v3", "v2"])
        XCTAssertFalse(canvas.isDrawing)
        XCTAssertTrue(canvas.endDrawing() == (0, 0), "once")
        canvas.draw(#"[{"do":"add","kind":"arrow","id":"v4","from":"v1","to":"v5"}]"#)
        XCTAssertTrue(canvas.endDrawing() == (0, 1))
        XCTAssertEqual(marks("m1"), [.card("Claude drew 1 thing")], "those aren't the owner's changes")

        canvas.stepBack()
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["c1", "v1", "v3", "v2"], "only the owner's step")
        canvas.stepForward()
        try await Task.sleep(for: .milliseconds(2))
        XCTAssertEqual(canvas.drawer, .voice)
        canvas.takeBack()
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "c1"])
        XCTAssertEqual(canvas.drawer, .agent)
        canvas.stepBack()
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "c1", "v1", "v3", "v2"], "in one step")
        restart(); read()
        XCTAssertEqual(canvas.drawer, .voice, "it stays on the canvas")
        answer("m2", block(box("c2"))); read()
        XCTAssertEqual(canvas.drawer, .agent)
        canvas.draw(#"[{"do":"change","id":"v1","words":"Mac"}]"#); _ = canvas.endDrawing()
        XCTAssertEqual(canvas.drawer, .voice, "a change counts too")
        canvas.draw(#"[{"do":"change","id":"c2","words":"Mac"}]"#); _ = canvas.endDrawing()
        XCTAssertEqual(canvas.drawer, .voice)
        answer("m3", block(#"{"do":"change","id":"c1","words":"Mac"}"#)); read()
        XCTAssertEqual(canvas.drawer, .agent)
        canvas.draw("[" + box("v9") + "]")
        canvas.show(nil)
        XCTAssertFalse(canvas.isDrawing)
        canvas.draw("[" + box("v9") + "]")
        XCTAssertEqual(canvas.canvas, ChatCanvas(), "no chat is open")
    }

    private func seen() async throws -> [String: Any] {
        let text = await withCheckedContinuation { then in canvas.see { then.resume(returning: $0) } }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
    }

    func testWhatTheVoiceAISees() async throws {
        canvas.room = NSSize(width: 500, height: 400)
        var first = try await seen()
        XCTAssertEqual(first.keys.sorted(), ["canvas", "things"], "no picture without a line by hand")
        XCTAssertEqual((first["canvas"] as? String)?.hasPrefix("It is 1000 wide and 800 high;"), true)
        XCTAssertEqual((first["things"] as? [[String: Any]])?.map { $0["by"] as? String }, ["the owner"])
        // The window gets lower while it draws.
        canvas.room = NSSize(width: 500, height: 200)
        canvas.draw(#"[{"do":"add","kind":"box","id":"v1","x":10,"y":700,"w":100,"h":80},{"do":"add","kind":"box","id":"v2","x":10,"y":900,"w":100,"h":80}]"#)
        XCTAssertTrue(canvas.endDrawing() == (1, 1))

        canvas.room = NSSize(width: 1000, height: 800)
        var line = canvas.new(.line)
        line.points = [CGPoint(x: 100, y: 100), CGPoint(x: 700, y: 500)]
        canvas.add(line)
        first = try await seen()
        let data = try XCTUnwrap((first["picture"] as? String).flatMap { Data(base64Encoded: $0) })
        let picture = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual([picture.pixelsWide, picture.pixelsHigh], [800, 640])

        // Thin lines in every colour make a big file.
        for (count, wide) in [(10, 400), (90, nil)] {
            for index in 0..<count {
                var line = canvas.new(.line)
                (line.wide, line.dash, line.ink) = (.thin, .dotted, CanvasThing.Ink.pens[index % 4])
                line.points = (0..<60).map { step in
                    let x = (step * 173 + index * 31) % 1000, y = (step * 97 + index * 53) % 780
                    return CGPoint(x: x, y: y)
                }
                canvas.add(line)
            }
            first = try await seen()
            let small = (first["picture"] as? String).flatMap { Data(base64Encoded: $0) }
            XCTAssertEqual(small.flatMap { NSBitmapImageRep(data: $0) }?.pixelsWide, wide)
        }
    }

    // MARK: - In the chat's text

    func testABlockIsNoText() {
        let text = "Here is the way.\n\n" + block(box("c1")) + "\n\nThe cache is new:\n```swift\nlet canvas = 1\n```\n"
        var answer = message("assistant", "m1", text)
        XCTAssertEqual(answer.written, "Here is the way.\n\nThe cache is new:\n```swift\nlet canvas = 1\n```")
        XCTAssertEqual(answer.canvasBlocks, [.init(text: box("c1"), isWhole: true)])
        answer.parts = [AgentChatPart(id: "p", kind: "text", markdown: block(box("c1")))]
        XCTAssertEqual(answer.written, "Drew on the canvas")
        answer.parts?[0].markdown = "One.\n```canvas\n{\"do\":"
        XCTAssertEqual(answer.written, "One.")
        XCTAssertEqual(answer.canvasBlocks, [.init(text: "{\"do\":", isWhole: false)])
        answer.parts?[0].markdown = "```Canvas\nA canvas\n```"
        XCTAssertEqual(answer.canvasBlocks, [], "the phones read it so too")
        XCTAssertEqual(message("user", "u1", text).written, text.trimmingCharacters(in: .whitespacesAndNewlines))
        let plain = "Look:\n```swift\nlet a = 1\n```\nIt is `canvas`."
        XCTAssertEqual(message("assistant", "m2", plain).written, plain)
        XCTAssertEqual(message("assistant", "m2", plain).canvasBlocks, [])
        XCTAssertEqual(message("assistant", "m2", "```\n```canvas\n" + box("c1") + "\n```").canvasBlocks, [], "inside another block")
    }

    func testCodeStandsBesideTheWords() {
        let text = "Step 1:\n\n```bash\ngh auth status\n```\n\n1. Then\n\n   ~~~\n   one\n     two\n\n   ```\n   ~~~\nDone."
        XCTAssertEqual(CodeBlocks.split(text), [.words("Step 1:"), .code("gh auth status"), .words("1. Then"), .code("one\n  two\n\n```"), .words("Done.")])
        XCTAssertEqual(CodeBlocks.split("Look:\n```\nstill being wri"), [.words("Look:"), .code("still being wri")])
        XCTAssertEqual(CodeBlocks.split("1. ```sh\n   echo ok\n   ```\n- ```\n  two\n  ```\nDone."), [.words("1. "), .code("echo ok"), .words("- "), .code("two"), .words("Done.")])
        // A tab after a list's mark, and blanks or a tab before the rest.
        XCTAssertEqual(CodeBlocks.split("1.\t```sh\n\techo ok\n       ```\nDone."), [.words("1.\t"), .code("echo ok"), .words("Done.")])
        XCTAssertEqual(CodeBlocks.split("1. ```sh\n\techo ok\n\t\techo more\n\t```\nDone."), [.words("1. "), .code(" echo ok\n \techo more"), .words("Done.")])
        XCTAssertEqual(CodeBlocks.split("```\nbefore\n    ```\nafter\n```\nDone."), [.code("before\n    ```\nafter"), .words("Done.")])
        XCTAssertEqual(CodeBlocks.split("```sh\r\necho ok\r\n```\r\nDone").last, .words("Done"))
        for plain in ["No `code` here\n\n", "", "```inline``` is no block", "```\n\n```"] { XCTAssertEqual(CodeBlocks.split(plain), [.words(plain)]) }
    }

    func testAPreviewLeavesTheBlockOut() {
        for (line, shown) in [
            ("Here is the way. ```canvas {\"do\":\"add\"} ``` The cache is new.", "Here is the way. The cache is new."),
            ("Here is the way. ```canvas {\"do\":\"add\",\"ki", "Here is the way."),
            ("```canvas {\"do\":\"add\"} ```", "Drew on the canvas"),
            ("Use ```swift let canvas = 1 ``` here", "Use ```swift let canvas = 1 ``` here"),
            ("The canvas is `canvas`", "The canvas is `canvas`"), ("", "")
        ] { XCTAssertEqual(CanvasBlocks.preview(line), shown) }
    }

    func testTheListIsHiddenBesideItsPicture() {
        XCTAssertEqual(["a.txt", "Canvas.png", "Canvas.json"].withoutCanvasList { $0 }, ["a.txt", "Canvas.png"])
        XCTAssertEqual(["Canvas.json", "canvas.png"].withoutCanvasList { $0 }, ["Canvas.json", "canvas.png"])
    }
}

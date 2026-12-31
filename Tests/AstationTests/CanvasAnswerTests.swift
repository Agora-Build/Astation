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
        XCTAssertEqual(canvas.canvas.taken, [.init(message: "m1", number: 0): 0, .init(message: "m1", number: 1): 1])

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
        XCTAssertEqual(canvas.canvas.taken, [.init(message: "m1", number: 1): 0])
        chat.append(message("user", "u2", block(box("c3")))); read()
        XCTAssertEqual(drawn, ["c2"], "a person's is text")
    }

    func testWhatFitsIsMeasuredWithTheHeightTheAgentKnows() {
        canvas.room = NSSize(width: 500, height: 500)
        canvas.sent("message", as: "r1"); ask("r1")
        canvas.room = NSSize(width: 500, height: 200)
        answer("m1", block(#"{"do":"add","kind":"box","id":"c1","x":10,"y":900,"w":100,"h":80}"#, #"{"do":"add","kind":"box","id":"c2","x":10,"y":1200,"w":100,"h":80}"#)); read()
        XCTAssertEqual(drawn, ["c1"])
        XCTAssertEqual(canvas.canvas.taken.values.map { $0 }, [1])
        XCTAssertEqual(canvas.sheet.height, 980 + 2.2 - 1, accuracy: 1, "the paper got narrower, so that one sees it")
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
        XCTAssertEqual(message("user", "u1", text).written, text.trimmingCharacters(in: .whitespacesAndNewlines))
        let plain = "Look:\n```swift\nlet a = 1\n```\nIt is `canvas`."
        XCTAssertEqual(message("assistant", "m2", plain).written, plain)
        XCTAssertEqual(message("assistant", "m2", plain).canvasBlocks, [])
        XCTAssertEqual(message("assistant", "m2", "```\n```canvas\n" + box("c1") + "\n```").canvasBlocks, [], "inside another block")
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

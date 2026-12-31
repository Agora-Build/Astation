import AppKit
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class WhiteboardTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa"), other = EarlierMessages.ChatID(host: "host-b", session: "ses-aaaaaaaaaaaa")
    private var folder: URL!
    private var window: NSWindow!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
    }
    override func tearDown() async throws {
        window.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private func store(_ account: String = "owner") -> EarlierMessages {
        let store = EarlierMessages(folder: folder)
        store.use(account: account)
        return store
    }

    private func line(_ ink: Drawing.Ink = .black, _ points: (Double, Double)...) -> Drawing.Line {
        .init(ink: ink, at: points.map { CGPoint(x: $0.0, y: $0.1) })
    }

    private func open(_ whiteboard: Whiteboard) throws -> PaperView {
        whiteboard.open(id)
        let paper = PaperView(whiteboard)
        window.contentView = paper
        paper.setFrameSize(NSSize(width: 800, height: 500))
        return paper
    }

    /// The left button goes down at the first of these points of the paper, counted from its top, and up at the last.
    private func draw(_ paper: PaperView, _ points: (Double, Double)...) throws {
        for (index, point) in points.enumerated() {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: index == 0 ? .leftMouseDown : .leftMouseDragged, location: paper.convert(NSPoint(x: point.0, y: point.1), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            index == 0 ? paper.mouseDown(with: event) : paper.mouseDragged(with: event)
            if index == points.count - 1 { paper.mouseUp(with: event) }
        }
    }

    /// Its colour, as "c22a20". Read as it is saved: `colorAt` takes it for another colour space's.
    private func ink(_ picture: NSBitmapImageRep, _ x: Int, _ y: Int) -> String {
        var samples = [Int](repeating: 0, count: 4)
        picture.getPixel(&samples, atX: x, y: y)
        return samples.prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether something is painted at each of these points of the paper.
    private func painted(_ paper: PaperView, _ points: (Int, Int)...) throws -> [Bool] {
        let picture = try XCTUnwrap(paper.bitmapImageRepForCachingDisplay(in: paper.bounds)), scale = picture.pixelsWide / Int(paper.bounds.width)
        paper.cacheDisplay(in: paper.bounds, to: picture)
        return points.map { ink(picture, $0.0 * scale, $0.1 * scale) != "ffffff" }
    }

    func testLinesFitEverySize() throws {
        let whiteboard = Whiteboard(store: store()), paper = try open(whiteboard)
        whiteboard.ink = .red
        try draw(paper, (80, 400), (300, 400), (720, 400))
        XCTAssertEqual(whiteboard.drawing.lines, [line(.red, (0.1, 0.5), (0.375, 0.5), (0.9, 0.5))])
        XCTAssertEqual(try painted(paper, (85, 400), (700, 400), (400, 300)), [true, true, false])

        paper.setFrameSize(NSSize(width: 400, height: 500))
        XCTAssertEqual(try painted(paper, (43, 200), (350, 200), (200, 400)), [true, true, false])

        // As wide as before, but the line would lie below its end, so the paper gets narrower.
        paper.setFrameSize(NSSize(width: 800, height: 200))
        let narrow = whiteboard.paper
        XCTAssertEqual(narrow.width, 200 / (0.5 + Drawing.edge), accuracy: 0.001)
        XCTAssertEqual(narrow.midX, 400)
        XCTAssertEqual(try painted(paper, (300, 199), (300, 100), (100, 100)), [true, false, true], "beside the paper it isn't white")

        // No line leaves the paper, and none at its end changes its size.
        try draw(paper, (400, 20), (100, -50), (100, 900), (700, 900))
        let last = try XCTUnwrap(whiteboard.drawing.lines.last?.at), end = narrow.height / narrow.width - Drawing.edge
        XCTAssertEqual(last.dropFirst().map(\.x), [Drawing.edge, Drawing.edge, 1 - Drawing.edge])
        XCTAssertEqual(last.dropFirst().map(\.y), [Drawing.edge, end, end])
        XCTAssertEqual(whiteboard.paper.width, narrow.width, accuracy: 0.001)
        whiteboard.clear()
        XCTAssertEqual(whiteboard.paper, NSRect(x: 0, y: 0, width: 800, height: 200))
    }

    func testATapMakesADotAndTheEraserPaintsWhite() throws {
        let whiteboard = Whiteboard(store: store()), paper = try open(whiteboard)
        try draw(paper, (400, 250))
        XCTAssertEqual(whiteboard.drawing.lines, [line(.black, (0.5, 0.3125))])
        XCTAssertEqual(try painted(paper, (400, 250)), [true])
        whiteboard.ink = .white
        try draw(paper, (380, 240), (420, 240))
        XCTAssertEqual(try painted(paper, (400, 250)), [false])
        whiteboard.stepBack()
        XCTAssertEqual(try painted(paper, (400, 250)), [true])

        // Only white on white is nothing.
        whiteboard.clear()
        try draw(paper, (380, 240), (420, 240))
        XCTAssertTrue(whiteboard.drawing.isEmpty)
        XCTAssertTrue(whiteboard.canStepBack)
    }

    func testStepsBackAndForwardWithClear() {
        let whiteboard = Whiteboard(store: store()), a = line(.black, (0, 0)), b = line(.blue, (0.1, 0.1)), c = line(.green, (0.2, 0.2))
        whiteboard.open(id)
        XCTAssertFalse(whiteboard.canStepBack || whiteboard.canStepForward)
        whiteboard.stepBack(); whiteboard.stepForward()
        whiteboard.add(a); whiteboard.add(b); whiteboard.clear()
        XCTAssertEqual(whiteboard.drawing.lines, [])
        whiteboard.add(c)
        XCTAssertEqual(whiteboard.drawing.lines, [c])
        var seen: [[Drawing.Line]] = []
        while whiteboard.canStepBack { whiteboard.stepBack(); seen.append(whiteboard.drawing.lines) }
        XCTAssertEqual(seen, [[], [a, b], [a], []])
        seen = []
        while whiteboard.canStepForward { whiteboard.stepForward(); seen.append(whiteboard.drawing.lines) }
        XCTAssertEqual(seen, [[a], [a, b], [], [c]])
        whiteboard.stepBack(); whiteboard.stepBack()
        whiteboard.add(c)
        XCTAssertFalse(whiteboard.canStepForward)
        XCTAssertEqual(whiteboard.drawing.lines, [a, b, c])
    }

    func testNothingChangesWhileItsPictureIsMade() throws {
        let whiteboard = Whiteboard(store: store()), paper = try open(whiteboard), a = line(.black, (0.1, 0.1)), b = line(.blue, (0.2, 0.2))
        whiteboard.add(a); whiteboard.add(b); whiteboard.stepBack()
        whiteboard.isSending = true
        XCTAssertFalse(whiteboard.canStepBack || whiteboard.canStepForward)
        try draw(paper, (400, 250), (500, 250))
        whiteboard.add(b); whiteboard.clear(); whiteboard.stepBack(); whiteboard.stepForward()
        XCTAssertEqual(whiteboard.drawing.lines, [a])
        XCTAssertEqual(try painted(paper, (450, 250)), [false])
        whiteboard.isSending = false
        whiteboard.stepForward()
        XCTAssertEqual(whiteboard.drawing.lines, [a, b])
    }

    func testThePictureIsWhitePaperWithEveryLine() throws {
        func picture(_ lines: [Drawing.Line], _ ratio: CGFloat) throws -> NSBitmapImageRep {
            let data = try XCTUnwrap(Drawing(lines: lines).png(ratio: ratio))
            XCTAssertEqual(data.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
            return try XCTUnwrap(NSBitmapImageRep(data: data))
        }
        var made = try picture([line(.blue, (0.1, 0.3), (0.5, 0.3), (0.9, 0.3)), line(.white, (0.7, 0.3))], 0.625)
        XCTAssertEqual([made.pixelsWide, made.pixelsHigh], [1600, 1000])
        XCTAssertFalse(made.hasAlpha)
        XCTAssertEqual([ink(made, 800, 480), ink(made, 1120, 480), ink(made, 0, 0), ink(made, 1599, 999)], ["0a63e0", "ffffff", "ffffff", "ffffff"])

        // Drawn while the window was higher.
        made = try picture([line(.black, (0.5, 0.1), (0.5, 0.9))], 0.5)
        XCTAssertEqual([made.pixelsWide, made.pixelsHigh], [1600, 1444])
        XCTAssertEqual(ink(made, 800, 1440), "1d1d1f")
        XCTAssertEqual(ink(made, 800, 1442), "1d1d1f", "its round end too")

        made = try picture([line(.green, (0.5, 3.5))], 3.6)
        XCTAssertEqual([made.pixelsWide, made.pixelsHigh], [1111, 4000])
        XCTAssertEqual(ink(made, 555, 3888), "249a3f")
    }

    func testItsButtonsHaveNames() throws {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func names(_ object: NSObject) -> [String] {
            [ask(object, "accessibilityLabel") as? String].compactMap { $0 }.filter { !$0.isEmpty }
                + (ask(object, "accessibilityChildren") as? [NSObject] ?? []).flatMap(names)
        }
        func shown(_ view: some View) -> [String] {
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            for _ in 0..<6 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return window.contentView.map(names) ?? []
        }
        let terminal = AgentTerminalController(hubManager: AstationHubManager(skipProjectLoad: true))
        XCTAssertEqual(shown(WhiteboardView(terminal)), ["Drawing", "Black pen", "Red pen", "Blue pen", "Green pen", "Eraser", "Clear",
            "What should the agent do with it?", "Send to the agent"])
        XCTAssertEqual(shown(WhiteboardSteps(whiteboard: terminal.whiteboard)), ["One step back", "One step forward"])
    }

    func testEveryChatKeepsItsDrawing() throws {
        let store = store(), whiteboard = Whiteboard(store: store), a = line(.black, (0.1, 0.1), (0.2, 0.25)), b = line(.red, (0.3, 0.3))
        var shows: [Bool] = []
        whiteboard.show = { shows.append($0) }
        whiteboard.open(id)
        whiteboard.ink = .green
        whiteboard.add(a); whiteboard.add(b)
        whiteboard.open(id)
        XCTAssertEqual(whiteboard.drawing.lines, [a, b])
        XCTAssertEqual(whiteboard.ink, .green, "it was only brought to the front")
        whiteboard.open(other)
        XCTAssertTrue(whiteboard.drawing.isEmpty)
        XCTAssertFalse(whiteboard.canStepBack)
        XCTAssertEqual(whiteboard.ink, .black)
        whiteboard.add(b)
        whiteboard.close(); whiteboard.close()
        XCTAssertTrue(whiteboard.drawing.isEmpty)
        XCTAssertEqual(shows, [true, true, true, false])
        whiteboard.open(id)
        XCTAssertEqual(whiteboard.drawing.lines, [a, b])
        whiteboard.stepBack()

        // Nothing tells the store that the app ends.
        func saved() -> Int { ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).count { $0.hasSuffix(".drawing") } }
        XCTAssertEqual(saved(), 0, "not with every line")
        let end = Date().addingTimeInterval(5)
        while saved() < 2, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let next = self.store(), again = Whiteboard(store: next)
        again.open(id)
        XCTAssertEqual(again.drawing.lines, [a])
        XCTAssertTrue(again.canStepBack)
        XCTAssertEqual(next.drawing(in: other).lines, [b])

        again.clear()
        next.finishWriting()
        XCTAssertEqual(saved(), 1, "a cleared one goes")
        again.stepBack()
        next.finishWriting()
        XCTAssertEqual(self.store().drawing(in: id).lines, [a])
        again.sent()
        next.finishWriting()
        XCTAssertTrue(self.store().drawing(in: id).isEmpty)
        XCTAssertEqual(saved(), 1)

        XCTAssertTrue(self.store("another").drawing(in: other).isEmpty)
        XCTAssertEqual(saved(), 0)
        let last = self.store()
        last.keep(Drawing(lines: [a]), in: id)
        last.finishWriting()
        last.deleteAll()
        last.keep(Drawing(lines: [a]), in: id)
        last.finishWriting()
        XCTAssertTrue(last.drawing(in: id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "signed out")
    }
}

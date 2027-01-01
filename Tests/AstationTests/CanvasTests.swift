import AppKit
import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// The paper is 1000 wide in most of these, so a point is one of its units.
@MainActor
final class CanvasTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa"), other = EarlierMessages.ChatID(host: "host-b", session: "ses-aaaaaaaaaaaa")
    private var folder: URL!
    private var window: NSWindow!
    private var canvas: OpenCanvas!
    private var paper: CanvasPaper!
    /// In milliseconds since 1970.
    private var time = 1_800_000_000_000

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        canvas = made(store())
        canvas.show(id)
        canvas.open()
        paper = CanvasPaper(canvas)
        window.contentView = paper
        paper.setFrameSize(NSSize(width: 1000, height: 650))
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

    private func made(_ store: EarlierMessages) -> OpenCanvas {
        let canvas = OpenCanvas(store: store) { [unowned self] in Date(timeIntervalSince1970: Double(time) / 1000) }
        canvas.isStill = { true }
        return canvas
    }

    private var things: [CanvasThing] { canvas.canvas.things }

    // MARK: - The mouse and the keys

    private func event(_ type: NSEvent.EventType, _ at: NSPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            clickCount: clicks, pressure: 1))
    }

    /// The left button goes down at the first of these points of the paper, counted from its top, and up at the last.
    private func drag(on view: NSView? = nil, _ points: (Double, Double)..., clicks: Int = 1, each: () throws -> Void = {}) throws {
        let view = view ?? paper!
        func at(_ point: (Double, Double)) -> NSPoint { paper.convert(NSPoint(x: point.0, y: point.1), to: nil) }
        view.mouseDown(with: try event(.leftMouseDown, at(points[0]), clicks: clicks))
        for point in points.dropFirst() {
            view.mouseDragged(with: try event(.leftMouseDragged, at(point)))
            time += 10
            try each()
        }
        view.mouseUp(with: try event(.leftMouseUp, at(points[points.count - 1]), clicks: clicks))
    }

    private func doubleClick(_ x: Double, _ y: Double) throws {
        try drag((x, y))
        try drag((x, y), clicks: 2)
    }

    private func key(_ code: UInt16) throws {
        paper.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)))
    }

    private var editor: NSTextView? { paper.subviews.compactMap { $0 as? NSTextView }.first }

    private func type(_ words: String) throws { try XCTUnwrap(editor).insertText(words, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    private func press(_ selector: Selector) throws { try XCTUnwrap(editor).doCommand(by: selector) }

    // MARK: - Pictures

    /// Its colour, as "c22a20". Read as it is saved: `colorAt` takes it for another colour space's.
    private func ink(_ picture: NSBitmapImageRep, _ x: Int, _ y: Int) -> String {
        var samples = [Int](repeating: 0, count: 4)
        picture.getPixel(&samples, atX: x, y: y)
        return samples.prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    private func shown() throws -> NSBitmapImageRep {
        let picture = try XCTUnwrap(paper.bitmapImageRepForCachingDisplay(in: paper.bounds))
        paper.cacheDisplay(in: paper.bounds, to: picture)
        return picture
    }

    /// Whether something is painted at each of these points of the paper.
    private func painted(_ points: (Double, Double)...) throws -> [Bool] {
        let picture = try shown(), scale = Double(picture.pixelsWide) / paper.bounds.width
        return points.map { ink(picture, Int($0.0 * scale), Int($0.1 * scale)) != "ffffff" }
    }

    private func box(_ id: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 180, _ h: CGFloat = 100, by: CanvasThing.Maker = .owner) -> CanvasThing {
        var box = CanvasThing(.box, id: id, by: by)
        (box.x, box.y, box.w, box.h) = (x, y, w, h)
        return box
    }

    private func arrow(_ from: CanvasThing.End, _ to: CanvasThing.End) -> CanvasThing {
        var arrow = CanvasThing(.arrow, id: OpenCanvas.new)
        (arrow.from, arrow.to) = (from, to)
        return arrow
    }

    // MARK: - Drawing

    func testThePenDrawsAndKnowsWhenAndHowLong() throws {
        XCTAssertEqual(canvas.tool, .pen)
        let start = time
        try drag((100, 100), (200, 100.2), (300, 100), (300, 200), (400, 200))
        XCTAssertEqual(things.map(\.id), ["1"])
        XCTAssertEqual(things[0].points, [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 100), CGPoint(x: 300, y: 200), CGPoint(x: 400, y: 200)], "thinned")
        XCTAssertEqual([things[0].at, things[0].took], [start, 40])
        XCTAssertEqual([things[0].ink?.rawValue, things[0].wide?.rawValue, things[0].dash?.rawValue], [nil, nil, nil])
        XCTAssertEqual(try painted((250, 100), (300, 150), (350, 150)), [true, true, false])
        XCTAssertNil(canvas.selected)

        time += 500
        try drag((600, 300))
        XCTAssertEqual(things[1].points, [CGPoint(x: 600, y: 300)])
        XCTAssertEqual([things[1].at, things[1].took], [start + 540, 0])
        XCTAssertEqual(try painted((600, 300), (606, 300)), [true, false], "a dot")

        // No line leaves the paper.
        try drag((500, 20), (-50, -50), (2000, 900))
        XCTAssertEqual(things[2].points, [CGPoint(x: 500, y: 20), CGPoint(x: 2.2, y: 2.2), CGPoint(x: 997.8, y: 647.8)])
    }

    func testAThingKeepsItsTimes() throws {
        let start = time
        try drag((100, 100), (300, 200))
        time += 5000
        canvas.use(.select)
        try drag((200, 150), (300, 250))
        canvas.use(CanvasThing.Ink.red); canvas.use(.thick)
        try drag((405, 305), (500, 400))
        canvas.stepBack(); canvas.stepBack(); canvas.stepForward()
        XCTAssertNotEqual(things[0].points?[0], CGPoint(x: 100, y: 100))
        canvas.stepBack(); canvas.stepBack(); canvas.stepBack(); canvas.stepForward()
        XCTAssertEqual([things[0].at, things[0].took], [start, 10])

        var sheet = canvas.sheet
        XCTAssertNotNil(sheet.take(#"{"do":"add","kind":"words","id":"c1","x":10,"y":10,"words":"a","at":7,"took":8}"#, at: 100))
        XCTAssertNotNil(sheet.take(#"{"do":"change","id":"c1","words":"b","at":9}"#, at: 200))
        XCTAssertEqual([sheet["c1"]?.at, sheet["c1"]?.took], [100, nil])
        XCTAssertEqual(sheet["c1"]?.words, "b")
        XCTAssertFalse(sheet.list.contains("\"at\"") || sheet.list.contains("took"), "the agent needn't know")

        let saved = try JSONDecoder().decode(ChatCanvas.self, from: JSONEncoder().encode(canvas.canvas))
        XCTAssertEqual(saved, canvas.canvas)
        XCTAssertEqual(saved.things[0].at, start)
    }

    func testThePaperFitsEverySize() throws {
        try drag((100, 500), (375, 500), (900, 500))
        paper.setFrameSize(NSSize(width: 500, height: 650))
        XCTAssertEqual(canvas.sheet.height, 1300)
        XCTAssertEqual(try painted((60, 250), (440, 250), (250, 400)), [true, true, false])

        // The line would lie below its end, so the paper gets narrower.
        paper.setFrameSize(NSSize(width: 1000, height: 200))
        let narrow = canvas.paper
        XCTAssertEqual(narrow.width, 200 / 0.5012, accuracy: 0.1)
        XCTAssertEqual(narrow.midX, 500)
        XCTAssertEqual(try painted((500, 199.5), (500, 100), (100, 100)), [true, false, true], "beside the paper it isn't white")
        try drag((500, 20), (500, 2000))
        XCTAssertEqual(canvas.paper.width, narrow.width, accuracy: 1)
        canvas.clear()
        XCTAssertEqual(canvas.paper, NSRect(x: 0, y: 0, width: 1000, height: 200))
    }

    func testTheEraserTakesWholeThingsInOneStep() throws {
        for y in [100.0, 200, 300] { try drag((100, y), (600, y)) }
        canvas.add(box("", 700, 100, by: .agent))
        canvas.add(arrow(.on("4"), .at(CGPoint(x: 200, y: 600))))
        let all = things
        canvas.use(.eraser)
        try drag((50, 50), (90, 50))
        XCTAssertEqual(things, all, "nothing there")
        try drag((300, 60), (300, 240), (690, 170))
        XCTAssertEqual(things.map(\.id), ["3", "5"])
        XCTAssertEqual(things[1].from, .at(CGPoint(x: 790, y: 150)), "it stays where it was")
        XCTAssertEqual(try painted((300, 100), (300, 200), (300, 300)), [false, false, true])
        canvas.stepBack()
        XCTAssertEqual(things, all)
        canvas.stepForward()
        XCTAssertEqual(things.map(\.id), ["3", "5"])
    }

    func testInsideABoxTheEraserTakesOnlyWhatItTouches() throws {
        var circle = CanvasThing(.circle, id: "", by: .agent)
        (circle.x, circle.y, circle.w, circle.h, circle.words) = (500, 100, 300, 300, "Auth")
        canvas.add(box("", 100, 100, 300, 300))
        canvas.add(circle)
        try drag((150, 200), (350, 200))
        canvas.use(.eraser)
        try drag((200, 150), (200, 350))
        XCTAssertEqual(things.map(\.id), ["1", "2"], "only the line in the box")
        try drag((250, 250))
        try drag((560, 250), (580, 180))
        try drag((505, 105))
        XCTAssertEqual(things.map(\.id), ["1", "2"], "beside the words, and at the corner of a circle")
        try drag((630, 250))
        XCTAssertEqual(things.map(\.id), ["1"], "its words")
        try drag((250, 250), (250, 390))
        XCTAssertEqual(things, [], "its edge")
    }

    // MARK: - Selecting

    func testSelectMovesResizesAndRemoves() throws {
        canvas.add(box("", 100, 100))
        canvas.use(.select)
        try drag((190, 150))
        XCTAssertEqual(canvas.selected, "1")
        XCTAssertFalse(canvas.isBusy)
        try drag((190, 150), (192, 150))
        XCTAssertEqual(things[0].x, 100, "the hand shook")
        try drag((190, 150), (240, 180), (290, 200)) { XCTAssertTrue(canvas.isBusy) }
        XCTAssertEqual([things[0].x, things[0].y], [200, 150])
        try drag((290, 200), (2000, -500))
        XCTAssertEqual([things[0].x, things[0].y], [817.8, 2.2], "it doesn't leave the paper")
        canvas.stepBack()
        XCTAssertEqual([things[0].x, things[0].y], [200, 150])

        // Each corner, taken a little beside it.
        try drag((383, 253), (443, 303))
        XCTAssertEqual([things[0].x, things[0].y, things[0].w, things[0].h], [200, 150, 240, 150])
        try drag((200, 150), (140, 100))
        XCTAssertEqual([things[0].x, things[0].y, things[0].w, things[0].h], [140, 100, 300, 200])
        try drag((440, 100), (100, 700))
        XCTAssertEqual([things[0].w, things[0].h], [24, 24], "no smaller")
        canvas.stepBack(); canvas.stepBack(); canvas.stepBack()
        XCTAssertEqual([things[0].x, things[0].y, things[0].w, things[0].h], [200, 150, 180, 100])

        try drag((700, 500))
        XCTAssertNil(canvas.selected)
        try drag((290, 200))
        try key(53)
        XCTAssertNil(canvas.selected)
        try drag((290, 200))
        XCTAssertTrue(window.firstResponder === paper)
        try key(51)
        XCTAssertEqual(things, [])
        canvas.stepBack()
        XCTAssertEqual(things.count, 1)
    }

    func testLinesAndWordsResizeToo() throws {
        try drag((100, 100), (200, 200))
        canvas.use(.select)
        try drag((150, 150))
        try drag((200, 200), (300, 150))
        XCTAssertEqual(things[0].points, [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 150)])
        canvas.press(.emoji("🚀"))
        let rocket = canvas.sheet.rect(try XCTUnwrap(canvas.selection))
        try drag((rocket.maxX, rocket.maxY), (rocket.maxX + rocket.width, rocket.maxY + 5))
        XCTAssertEqual(canvas.selection?.size, 144)
        XCTAssertEqual(try XCTUnwrap(canvas.selection?.x), rocket.minX, accuracy: 0.1)
    }

    func testAnArrowTiesFollowsAndUnties() throws {
        canvas.add(box("", 100, 100)); canvas.add(box("", 600, 100)); canvas.add(arrow(.at(CGPoint(x: 300, y: 400)), .at(CGPoint(x: 500, y: 400))))
        canvas.use(.select)
        try drag((400, 400))
        XCTAssertEqual(canvas.selected, "3")
        try drag((500, 400), (690, 150))
        try drag((300, 400), (690, 180))
        XCTAssertEqual([things[2].from, things[2].to], [.at(CGPoint(x: 690, y: 180)), .on("2")], "not both ends on one thing")
        let end = canvas.sheet.ends(things[2])
        try drag((end.0.x, end.0.y), (190, 150))
        XCTAssertEqual([things[2].from, things[2].to], [.on("1"), .on("2")])
        XCTAssertEqual(try painted((440, 150)), [true])

        try drag((650, 120))
        XCTAssertEqual(canvas.selected, "2")
        try drag((650, 120), (650, 520)) { XCTAssertEqual(try painted((440, 350), (440, 150)), [true, false], "it follows at once") }
        XCTAssertEqual([things[2].from, things[2].to], [.on("1"), .on("2")])

        // Moved itself, it lets go.
        let middle = canvas.sheet.route(things[2]).mid
        try drag((middle.x, middle.y), (middle.x + 50, middle.y))
        guard case .at = things[2].from, case .at = things[2].to else { return XCTFail("still tied") }
        canvas.stepBack()
        XCTAssertEqual([things[2].from, things[2].to], [.on("1"), .on("2")])
    }

    // MARK: - Shapes

    func testEveryShapeGetsTheChosenLook() throws {
        canvas.use(CanvasThing.Ink.red); canvas.use(.thick); canvas.use(.dashed)
        for (index, shape) in [OpenCanvas.Shape.box, .circle, .arrow, .emoji("🚀")].enumerated() {
            canvas.press(shape)
            let thing = try XCTUnwrap(canvas.selection), rect = canvas.sheet.rect(thing)
            XCTAssertEqual(canvas.tool, .select)
            XCTAssertEqual(thing.ink, .red)
            XCTAssertEqual([thing.wide?.rawValue, thing.dash?.rawValue], thing.kind == .words ? [nil, nil] : ["thick", "dashed"])
            XCTAssertEqual(rect.midX, 470 + CGFloat(index) * 22, accuracy: 0.2)
            XCTAssertEqual(rect.midY, 290 + CGFloat(index) * 22, accuracy: 0.2)
            XCTAssertEqual(thing.at, time)
            XCTAssertNil(thing.took)
        }
        XCTAssertEqual(things.map { [$0.w, $0.h, $0.size] }, [[180, 100, nil], [160, 110, nil], [nil, nil, nil], [nil, nil, 72]])
        try drag((900, 600))
        canvas.use(CanvasThing.Ink.red)
        try drag((50, 50), (90, 50))
        XCTAssertEqual([things[4].wide?.rawValue, things[4].dash?.rawValue, things[4].ink?.rawValue], ["thick", "dashed", "red"], "a line too")
    }

    func testTheLookOfASelectedThingChanges() throws {
        try drag((50, 50), (90, 50))
        for shape in [OpenCanvas.Shape.box, .circle, .arrow, .emoji("🚀")] { canvas.press(shape) }
        for id in things.map(\.id) {
            canvas.use(.select); canvas.select(id)
            canvas.use(CanvasThing.Ink.green)
            XCTAssertEqual(canvas.tool, .select, "it doesn't start to draw")
            canvas.use(.thin); canvas.use(.dotted); canvas.use(.elbow)
            let thing = try XCTUnwrap(canvas.selection)
            XCTAssertEqual(thing.ink, .green)
            XCTAssertEqual([thing.wide?.rawValue, thing.dash?.rawValue], thing.kind == .words ? [nil, nil] : ["thin", "dotted"])
            XCTAssertEqual(thing.form, thing.kind == .arrow ? .elbow : nil)
            XCTAssertEqual(canvas.shownInk, .green)
            canvas.use(.medium); canvas.use(.solid); canvas.use(CanvasThing.Form.straight)
            XCTAssertEqual([canvas.selection?.wide?.rawValue, canvas.selection?.dash?.rawValue, canvas.selection?.form?.rawValue], [nil, nil, nil])
            canvas.use(.thick)
        }
        canvas.select(nil)
        XCTAssertNil(canvas.shownInk, "no pen draws now")
        XCTAssertEqual([canvas.shownWide.rawValue, canvas.shownDash.rawValue], ["thick", "solid"], "the next one's")
        canvas.use(.eraser)
        XCTAssertNil(canvas.shownInk)
        canvas.close(); canvas.open()
        XCTAssertEqual([canvas.shownInk?.rawValue, canvas.shownWide.rawValue], ["black", "medium"])
    }

    // MARK: - Typing

    func testWordsAreTypedOnThePaper() throws {
        canvas.use(CanvasThing.Ink.blue); canvas.use(.text)
        let start = time
        try drag((300, 200))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(canvas.isBusy)
        XCTAssertEqual(things, [])
        time += 900
        try type("Two")
        try press(#selector(NSResponder.insertLineBreak(_:)))
        try type("lines")
        try press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertNil(editor)
        XCTAssertFalse(canvas.isBusy)
        let words = try XCTUnwrap(canvas.selection)
        XCTAssertEqual([words.words, words.ink?.rawValue], ["Two\nlines", "blue"])
        XCTAssertEqual([words.x, words.y, words.size], [300, 184, 26])
        XCTAssertEqual(words.at, start, "begun with the press")
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertTrue(window.firstResponder === paper)

        // Nothing typed is nothing, and Escape forgets.
        canvas.use(.text)
        try drag((600, 400))
        try press(#selector(NSResponder.insertNewline(_:)))
        try drag((600, 400))
        try type("No")
        try press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(things.count, 1)

        // A press beside it ends it too, and doesn't start the next one.
        XCTAssertEqual(canvas.tool, .text)
        try drag((600, 400))
        try type(" Yes ")
        try drag((100, 600))
        XCTAssertNil(editor)
        XCTAssertEqual(things.map(\.words), ["Two\nlines", "Yes"])

        try doubleClick(310, 200)
        XCTAssertEqual(editor?.string, "Two\nlines")
        try type("")
        try press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(things.map(\.words), ["Yes"], "emptied words go")
        canvas.stepBack()
        XCTAssertEqual(things.map(\.words), ["Two\nlines", "Yes"])
    }

    func testABoxACircleAndAnArrowHaveWords() throws {
        for shape in [OpenCanvas.Shape.box, .circle, .arrow] {
            canvas.press(shape)
            let middle = canvas.sheet.rect(try XCTUnwrap(canvas.selection))
            try doubleClick(middle.midX, middle.midY)
            try type("Host")
            canvas.finish()
            XCTAssertEqual(canvas.selection?.words, "Host")
            try key(36)
            XCTAssertEqual(editor?.string, "Host")
            XCTAssertFalse(try painted((middle.midX - 3, middle.midY + 60))[0], "nothing hangs out")
            try type("Station")
            try press(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(canvas.selection?.words, "Station")
            try key(76)
            try type("")
            try press(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(canvas.selection?.words, nil)
            XCTAssertNotNil(canvas.selection, "it stays without words")
            canvas.clear()
        }
        try drag((100, 100), (200, 100))
        XCTAssertNil(editor, "a line has none")
        canvas.use(.select)
        try doubleClick(150, 100)
        XCTAssertNil(editor)
    }

    func testUndoTakesBackTypingFirstAndThenSteps() throws {
        let menu = NSMenuItem(title: "Undo", action: #selector(CanvasPaper.undo(_:)), keyEquivalent: "z")
        XCTAssertFalse(paper.validateUserInterfaceItem(menu))
        canvas.press(.box)
        XCTAssertTrue(paper.validateUserInterfaceItem(menu))
        try key(36)
        XCTAssertFalse(paper.validateUserInterfaceItem(menu))
        try type("Host")
        XCTAssertTrue(paper.validateUserInterfaceItem(menu))
        editor?.breakUndoCoalescing()
        paper.undo(nil)
        XCTAssertEqual(editor?.string, "")
        paper.redo(nil)
        XCTAssertEqual(editor?.string, "Host")
        canvas.finish()
        paper.undo(nil)
        XCTAssertEqual(things.map(\.words), [nil])
        paper.undo(nil)
        XCTAssertEqual(things, [])
        paper.redo(nil); paper.redo(nil)
        XCTAssertEqual(things.map(\.words), ["Host"])
        XCTAssertFalse(window.undoManager?.canUndo == true, "nothing of it is left in the window")
    }

    // MARK: - Steps

    func testStepsLeaveWhatTheAgentDraws() throws {
        canvas.add(box("", 100, 100)); canvas.add(box("", 400, 100))
        sendCanvas()
        draw(#"{"do":"add","kind":"arrow","id":"c1","from":"1","to":"2"}"#, #"{"do":"add","kind":"box","id":"c2","x":700,"y":100,"w":100,"h":80}"#)
        XCTAssertEqual(things.map(\.id), ["1", "2", "c1", "c2"])
        let second = CanvasSheet(things: things, height: 600).rect(things[1])
        canvas.stepBack()
        XCTAssertEqual(things.map(\.id), ["1", "c1", "c2"], "only the owner's")
        XCTAssertEqual(things[1].to, .at(CanvasSheet.tenth(CGPoint(x: second.midX, y: second.midY))), "where the thing was")
        canvas.stepForward()
        XCTAssertEqual(things.map(\.id), ["1", "2", "c1", "c2"], "at its old place")

        canvas.use(.select); canvas.select("c2"); canvas.use(CanvasThing.Ink.red)
        draw(#"{"do":"change","id":"c2","words":"Mac"}"#, id: "m2")
        XCTAssertEqual([things[3].ink?.rawValue, things[3].words], ["red", "Mac"])
        canvas.stepBack()
        XCTAssertEqual([things[3].ink?.rawValue, things[3].words], [nil, "Mac"], "only the colour is the owner's")
        canvas.stepForward()
        XCTAssertEqual([things[3].ink?.rawValue, things[3].words], ["red", "Mac"])
        draw(#"{"do":"remove","id":"c2"}"#, id: "m3")
        XCTAssertNil(canvas.selected)
        canvas.stepBack()
        XCTAssertEqual(things.map(\.id), ["1", "2", "c1"], "the agent took it away")
        canvas.takeBack()
        XCTAssertEqual(things.map(\.id), ["1", "2"])
        canvas.stepBack()
        XCTAssertEqual(things.map(\.id), ["1", "2", "c1"])

        draw(#"{"do":"add","kind":"box","id":"c3","x":700,"y":100,"w":100,"h":80}"#, id: "m4")
        canvas.select("c3"); canvas.use(CanvasThing.Ink.red)
        time += 1000
        draw(#"{"do":"remove","id":"c3"}"#, #"{"do":"add","kind":"circle","id":"c3","x":100,"y":400,"w":90,"h":90}"#, id: "m5")
        let anew = things
        canvas.stepBack()
        XCTAssertEqual(things, anew, "the agent made it anew")
    }

    func testAnAIsThingMayHaveAnyID() throws {
        canvas.add(box("", 100, 100))
        sendCanvas()
        draw(#"{"do":"add","kind":"box","id":"new","x":400,"y":100,"w":180,"h":100}"#)
        canvas.use(.select)
        try drag((490, 150), (590, 250))
        XCTAssertEqual(things.map(\.id), ["1", "new"])
        XCTAssertEqual(things[1].x, 500)
    }

    func testClearAndBackAgain() throws {
        canvas.add(box("", 100, 100)); canvas.add(box("", 400, 100))
        sendCanvas()
        draw(#"{"do":"add","kind":"box","id":"c1","x":700,"y":100,"w":100,"h":80}"#)
        let all = things
        canvas.clear()
        XCTAssertEqual(canvas.canvas, ChatCanvas(), "a new canvas")
        canvas.add(box("", 200, 200))
        XCTAssertEqual(things.map(\.id), ["1"], "it counts from the start")
        draw(#"{"do":"add","kind":"box","id":"c2","x":700,"y":300,"w":100,"h":80}"#, id: "m2")
        XCTAssertEqual(things.map(\.id), ["1"], "that was for the old one")
        canvas.stepBack(); canvas.stepBack()
        XCTAssertEqual(things, all)
        XCTAssertNotNil(canvas.canvas.sent)
        canvas.stepForward()
        XCTAssertEqual(things, [])
        XCTAssertNil(canvas.canvas.sent)
        canvas.stepBack()
        XCTAssertEqual(canvas.add(box("", 0, 0)), "3")
        XCTAssertFalse(canvas.canStepForward)
    }

    /// The canvas goes to the agent, and the chat shows the message.
    private func sendCanvas() { canvas.sent("message", as: "r1") }

    private var answers: [AgentChatWire] = []

    /// The agent answers with one block.
    private func draw(_ lines: String..., id: String = "m1") {
        var ask = AgentChatWire(op: "message", conversationId: "c", agentId: "a")
        (ask.role, ask.requestId, ask.messageId, ask.sequence) = ("user", "r1", "u1", 1)
        var answer = AgentChatWire(op: "message", conversationId: "c", agentId: "a")
        (answer.role, answer.messageId, answer.sequence) = ("assistant", id, UInt64(answers.count + 2))
        answer.parts = [AgentChatPart(id: "p", kind: "text", markdown: "Here.\n```canvas\n" + lines.joined(separator: "\n") + "\n```")]
        answers.append(answer)
        canvas.read([ask] + answers, writing: false)
    }

    // MARK: - The window

    /// Every button and text of a view by its name, with the middle of its place in the window.
    private func named() throws -> [(name: String, at: NSPoint, value: String, isOn: Bool)] {
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func all(_ object: NSObject) -> [(String, NSPoint, String, Bool)] {
            var found: [(String, NSPoint, String, Bool)] = []
            if let name = ask(object, "accessibilityLabel") as? String, !name.isEmpty {
                // SwiftUI's elements answer without saying that they are ones.
                let place = NSSelectorFromString("accessibilityFrame"), chosen = NSSelectorFromString("isAccessibilitySelected")
                let frame = window.convertFromScreen(unsafeBitCast(object.method(for: place), to: (@convention(c) (NSObject, Selector) -> NSRect).self)(object, place))
                let isOn = object.responds(to: chosen) && unsafeBitCast(object.method(for: chosen), to: (@convention(c) (NSObject, Selector) -> Bool).self)(object, chosen)
                found.append((name, NSPoint(x: frame.midX, y: frame.midY), ask(object, "accessibilityValue") as? String ?? "", isOn))
            }
            return found + (ask(object, "accessibilityChildren") as? [NSObject] ?? []).flatMap(all)
        }
        settle()
        return try all(XCTUnwrap(window.contentView))
    }

    /// On macOS 15 a new view takes the mouse only after the screen's next frame.
    private func settle() { for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }

    private func show(_ view: some View) {
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        settle()
    }

    /// A press as the mouse does it: the window finds what lies there.
    private func click(_ name: String) throws {
        let at = try XCTUnwrap(named().first { $0.name == name }, name).at
        let up = try event(.leftMouseUp, at)
        // On macOS 15 a button with a border takes the next event itself, and waits for one.
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(try event(.leftMouseDown, at))
        if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil { window.sendEvent(up) }
        settle()
    }

    func testASentCanvasOpensTheChats() throws {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
        let files = ["a.log", ChatCanvas.picture].map {
            ChatFileItem(AgentChatFile(file_id: "file-" + $0, name: $0, size: 2_048, media_type: "image/png"))
        }
        show(ChatFileRow(files: files, host: "Genie").environment(\.chatCanvas, canvas).frame(width: 500, height: 120))
        func buttons() throws -> [String] { try named().map(\.name).filter { !$0.isEmpty } }
        XCTAssertEqual(try buttons(), [], "nothing is on it here")
        canvas.add(box("", 200, 200)); settle()
        XCTAssertEqual(try buttons().count, 1)
        try click(XCTUnwrap(buttons().first { $0.hasPrefix(ChatCanvas.picture) }))
        XCTAssertTrue(canvas.isOpen)
    }

    func testTheRowTheBarAndThePanels() throws {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
        let terminal = AgentTerminalController(hubManager: AstationHubManager(skipProjectLoad: true))
        canvas = terminal.canvas
        canvas.show(id); canvas.open()
        window.setContentSize(NSSize(width: 800, height: 700))
        show(CanvasView(terminal))
        paper = try XCTUnwrap(canvas.paperView)
        let row = ["Select, move and resize", "Black pen", "Red pen", "Blue pen", "Green pen", "Line", "Eraser", "Clear", "Rectangle", "Circle", "Arrow", "Text", "Emoji"]
        let below = ["What should the agent do with it?", "Send to the agent"]
        XCTAssertEqual(try named().map(\.name), ["Drawing"] + row + below)
        XCTAssertEqual(try named().filter(\.isOn).map(\.name), ["Black pen"])

        // Before: a colour, a width and a style for the next one.
        try click("Red pen"); try click("Line")
        let styles = ["Thin", "Medium", "Thick", "Solid Line", "Dashed Line", "Dotted Line"]
        XCTAssertEqual(try named().map(\.name).filter(styles.contains), styles)
        try click("Thick"); try click("Dotted Line")
        XCTAssertEqual(try named().first { $0.name == "Line" }?.value, "thick, dotted")
        try drag((100, 100), (200, 100))
        settle()
        XCTAssertNil(canvas.panel, "the paper closes it")
        XCTAssertEqual([things[0].ink?.rawValue, things[0].wide?.rawValue, things[0].dash?.rawValue], ["red", "thick", "dotted"])

        // A shape is pressed, or dragged onto the paper.
        window.makeFirstResponder(nil)
        try click("Rectangle")
        XCTAssertTrue(window.firstResponder === paper, "Delete and Undo are for it")
        XCTAssertEqual(canvas.selection?.kind, .box)
        XCTAssertEqual(try named().map(\.name).filter { !row.contains($0) }, ["Words"] + styles + ["Delete", "Drawing"] + below)
        XCTAssertEqual(try named().filter(\.isOn).map(\.name), ["Thick", "Dotted Line", "Select, move and resize", "Red pen"].sorted { a, b in
            let order = styles + row
            return order.firstIndex(of: a)! < order.firstIndex(of: b)!
        })
        try click("Blue pen"); try click("Thin"); try click("Solid Line")
        XCTAssertEqual([canvas.selection?.ink?.rawValue, canvas.selection?.wide?.rawValue, canvas.selection?.dash?.rawValue], ["blue", "thin", nil])
        try click("Words")
        try type("Host")
        try click("Arrow")
        XCTAssertEqual(things.map(\.words), [nil, "Host", nil], "typed words are kept")
        let looks = ["Arrow", "Elbow Arrow", "Double-headed Arrow", "Two-way Arrows", "Circular Arrow"]
        for look in looks.dropFirst() {
            try click(look)
            XCTAssertEqual(canvas.selection?.form.map(\.rawValue), ["Elbow Arrow": "elbow", "Double-headed Arrow": "double", "Two-way Arrows": "two-way", "Circular Arrow": "circular"][look])
        }
        try click("Delete")
        XCTAssertEqual(things.count, 2)

        func handle(_ name: String) throws -> NSView {
            let at = try XCTUnwrap(named().first { $0.name == name }).at, content = try XCTUnwrap(window.contentView)
            return try XCTUnwrap(content.hitTest(try XCTUnwrap(content.superview).convert(at, from: nil)))
        }
        func inPaper(_ name: String) throws -> (Double, Double) {
            let at = paper.convert(try XCTUnwrap(named().first { $0.name == name }).at, from: nil)
            return (at.x, at.y)
        }
        let unit = 1000 / canvas.paper.width
        try drag(on: handle("Circle"), inPaper("Circle"), (300, 520), (300, 200)) { XCTAssertTrue(canvas.isBusy || paper.bounds.height < 520) }
        XCTAssertEqual(canvas.sheet.rect(try XCTUnwrap(canvas.selection)).midX, 300 * unit, accuracy: 0.2)
        XCTAssertEqual(canvas.sheet.rect(try XCTUnwrap(canvas.selection)).midY, 200 * unit, accuracy: 0.2)
        try drag(on: handle("Circle"), inPaper("Circle"), (300, 200), (300, 2000))
        XCTAssertEqual(things.count, 3, "let go beside the paper")
        XCTAssertFalse(canvas.isBusy)
        try drag(on: handle("Text"), inPaper("Text"), (400, 300))
        try type("Here"); canvas.finish()
        XCTAssertEqual(canvas.selection?.words, "Here")
        try click("Text")
        XCTAssertEqual(canvas.tool, .text)

        // The emoji.
        try click("Emoji")
        XCTAssertEqual(try named().filter { $0.at.y > 0 && $0.name.unicodeScalars.first!.value > 0x2000 }.count, 48)
        try drag(on: handle("🚀"), inPaper("🚀"), (200, 300), (220, 300))
        XCTAssertEqual(canvas.selection?.words, "🚀")
        XCTAssertNil(canvas.panel)
        try click("Emoji"); try click("❤️")
        XCTAssertEqual([canvas.selection?.words, canvas.panel.map { "\($0)" }], ["❤️", nil])

        try click("Eraser")
        XCTAssertEqual(try named().filter(\.isOn).map(\.name), ["Eraser"])
        try click("Clear")
        XCTAssertEqual(things, [])

        show(CanvasSteps(canvas: canvas))
        XCTAssertEqual(try named().map(\.name), ["One step back", "One step forward"])
        try click("One step back")
        XCTAssertEqual(things.count, 6)
    }

    // MARK: - In a discussion

    private func change(_ json: String) throws -> RemoteTalkJSON { try JSONDecoder().decode(RemoteTalkJSON.self, from: Data(json.utf8)) }

    func testTheDiscussionShowsTheCanvas() async throws {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
        canvas.close()
        let pages = try TalkPages()
        defer { pages.close() }
        try await pages.start()
        let talk = pages.controller.talk, made = pages.made
        canvas = pages.controller.canvas
        window.setContentSize(NSSize(width: 352, height: 900))
        show(TalkPanel(talk: talk, agent: "Claude"))
        XCTAssertEqual(try named().map(\.name).suffix(5), ["Add people", "Share your screen", "Canvas", "Mute", "End"])
        try click("Canvas")
        XCTAssertTrue(canvas.isOpen)
        XCTAssertTrue(talk.isRunning)
        canvas.close()

        let card = { (words: String) in [words, words + ", Open"] }
        func hasCard(_ words: String) throws -> Bool { try named().contains { card(words).contains($0.name) } }
        made.link.heard(.draw(call: "draw-1", changes: [try change(#"{"do":"add","kind":"box","id":"v1","x":100,"y":100,"w":180,"h":100}"#)]))
        XCTAssertTrue(try hasCard("The voice AI is drawing"))
        made.link.heard(.draw(call: "draw-1", changes: [try change(#"{"do":"add","kind":"arrow","id":"v2","from":"v1","to":"v9"}"#)]))
        made.link.heard(.call(id: "draw-1", .draw))
        XCTAssertTrue(try hasCard("The voice AI drew 1 thing. 1 change didn’t fit."))
        let name = try XCTUnwrap(named().first { $0.name.hasPrefix("The voice AI drew") }).name
        try click(name)
        XCTAssertTrue(canvas.isOpen, "the card opens it")
        canvas.close()

        made.link.heard(.draw(call: "draw-2", changes: [try change(#"{"do":"add","kind":"box","id":"v3","x":400,"y":100,"w":180,"h":100}"#)]))
        made.link.heard(.call(id: "draw-2", .draw))
        XCTAssertTrue(try hasCard("The voice AI drew 1 thing"))
        XCTAssertFalse(try hasCard("The voice AI drew 1 thing. 1 change didn’t fit."))
        try click("Drew on the canvas")
        XCTAssertTrue(canvas.isOpen, "and so does an earlier one's line")

        made.link.heard(.call(id: "show", .showMessage("Add this.", canvas: true)))
        try click("Leave It Out")
        XCTAssertFalse(try named().contains { $0.name == "Leave It Out" })
        XCTAssertEqual([pages.talk.openCard?.text, pages.talk.openCard.map { "\($0.hasCanvas)" }], ["Add this.", "false"])
        made.link.heard(.call(id: "show", .showMessage("Add this.", canvas: true)))
        XCTAssertTrue(try named().contains { $0.name == "Leave It Out" })
        try click("Send")
        XCTAssertFalse(try named().contains { $0.name == "Leave It Out" })
    }

    // MARK: - Pictures, saving, speed

    func testThePictureIsWhitePaperWithoutGrips() throws {
        func picture() throws -> NSBitmapImageRep {
            let data = try XCTUnwrap(canvas.sheet.png())
            XCTAssertEqual(data.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
            return try XCTUnwrap(NSBitmapImageRep(data: data))
        }
        canvas.use(CanvasThing.Ink.blue)
        canvas.press(.box)
        XCTAssertEqual(try painted((375, 235)), [true], "a grip")
        var made = try picture()
        XCTAssertEqual([made.pixelsWide, made.pixelsHigh], [1600, 1040])
        XCTAssertFalse(made.hasAlpha)
        XCTAssertEqual([ink(made, 752, 384), ink(made, 600, 376), ink(made, 752, 464), ink(made, 0, 0), ink(made, 1599, 1039)], ["0a63e0", "ffffff", "ffffff", "ffffff", "ffffff"])
        paper.setFrameSize(NSSize(width: 1000, height: 3600))
        made = try picture()
        XCTAssertEqual([made.pixelsWide, made.pixelsHigh], [1111, 4000])
    }

    func testEveryChatKeepsItsCanvas() throws {
        var shows: [Bool] = []
        canvas.close()
        canvas.showWindow = { shows.append($0) }
        canvas.open()
        try drag((100, 100), (300, 200))
        canvas.press(.box)
        try key(36)
        try type("Host")
        let box = try XCTUnwrap(canvas.selected)
        canvas.show(other)
        XCTAssertEqual(things, [])
        XCTAssertFalse(canvas.canStepBack || canvas.isOpen)
        canvas.open()
        canvas.press(.circle)
        canvas.use(.pen)
        paper.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 100, y: 100)))
        canvas.show(id)
        paper.mouseUp(with: try event(.leftMouseUp, NSPoint(x: 300, y: 100)))
        XCTAssertEqual(shows, [true, false, true, false])
        XCTAssertEqual(things.last?.id, box, "a line in the hand belonged to the other chat")
        XCTAssertEqual(things.last?.words, "Host", "what was being typed too")

        // Nothing tells the store that the app ends.
        func saved() -> Int { ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).count { $0.hasSuffix(".canvas") } }
        XCTAssertEqual(saved(), 0, "not with every line")
        let end = Date().addingTimeInterval(5)
        while saved() < 2, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let next = store(), again = made(next)
        again.show(id)
        XCTAssertEqual(again.canvas, canvas.canvas)
        XCTAssertEqual(next.canvas(in: other).things.map(\.kind), [.circle])
        again.clear()
        next.finishWriting()
        XCTAssertEqual(saved(), 1, "a cleared one goes")

        XCTAssertEqual(store("another").canvas(in: other), ChatCanvas())
        XCTAssertEqual(saved(), 0)
        let last = store()
        last.keep(canvas.canvas, in: id)
        last.finishWriting()
        last.deleteAll()
        last.keep(canvas.canvas, in: id)
        last.finishWriting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "signed out")
    }

    func testDrawingStaysSmoothOnAFullCanvas() throws {
        for line in 0..<300 {
            var thing = canvas.new(.line)
            thing.points = (0..<40).map { CGPoint(x: Double($0) * 24 + 10, y: Double(line) * 2 + 20 + 8 * sin(Double($0))) }
            canvas.add(thing)
        }
        _ = try shown()
        // The shortest of some, as other programs run too.
        func time(_ work: () throws -> Void) rethrows -> Double {
            var shortest = Double.infinity
            for _ in 0..<8 { let start = Date(); try work(); shortest = min(shortest, Date().timeIntervalSince(start) * 1000) }
            return shortest
        }
        let picture = try XCTUnwrap(paper.bitmapImageRepForCachingDisplay(in: paper.bounds))
        // A long line, and the last of it.
        paper.mouseDown(with: try event(.leftMouseDown, paper.convert(NSPoint(x: 500, y: 300), to: nil)))
        var step = 0.0
        func move() throws {
            step += 1
            let at = NSPoint(x: 500 + 200 * cos(step / 40) * cos(step / 700), y: 300 + 200 * sin(step / 40))
            paper.mouseDragged(with: try event(.leftMouseDragged, paper.convert(at, to: nil)))
        }
        for _ in 0..<3000 { try move() }
        let pen = try time { try move(); paper.cacheDisplay(in: paper.bounds, to: picture) }
        paper.mouseUp(with: try event(.leftMouseUp, paper.convert(NSPoint(x: 500, y: 300), to: nil)))
        canvas.use(.select); canvas.press(.box)
        paper.mouseDown(with: try event(.leftMouseDown, paper.convert(NSPoint(x: canvas.selection!.x! + 90, y: canvas.selection!.y! + 50), to: nil)))
        for _ in 0..<5 { try move() }
        _ = try shown()
        let hand = try time { try move(); paper.cacheDisplay(in: paper.bounds, to: picture) }
        print("one move on a canvas with 300 lines: pen \(pen) ms, moving \(hand) ms")
        XCTAssertLessThan(pen, 60)
        XCTAssertLessThan(hand, 60)
    }
}

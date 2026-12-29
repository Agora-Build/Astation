import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class MessageBoxTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var text = ""
        @Published var sending = false
        var sent: [String] = []
    }
    private struct Page: View {
        @ObservedObject var model: Model
        var body: some View {
            MessageBox(placeholder: "Message", text: $model.text) { model.sent.append(model.text) }
                .disabled(model.sending).padding()
        }
    }

    /// The box in a window that has the keyboard, and what presses a key in it.
    private func open(_ model: Model) throws -> (editor: NSTextView, press: (String, UInt16, NSEvent.ModifierFlags) throws -> Void) {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: Page(model: model))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting; window.orderBack(nil)
        addTeardownBlock { @MainActor in window.close() }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        settle()
        let box = try XCTUnwrap(views(hosting).first { $0.acceptsFirstResponder && $0 !== hosting })
        window.makeFirstResponder(box); settle()
        return (try XCTUnwrap(window.firstResponder as? NSTextView), { characters, code, flags in
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            // Taken from the queue, so it is the app's current event.
            NSApp.postEvent(event, atStart: true)
            window.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)))
            settle()
        })
    }

    func testShiftReturnStartsANewLineAndReturnSendsThemAll() throws {
        let model = Model(), (editor, press) = try open(model), line = editor.frame.height
        try press("a", 0, []); try press("\r", 36, .shift); try press("b", 11, [])
        XCTAssertEqual(model.text, "a\nb")
        XCTAssertEqual(model.sent, [])
        try press("\r", 36, .option); try press("c", 8, [])
        XCTAssertEqual(editor.frame.height, line * 3, accuracy: 1, "the box shows all three lines")
        try press("\r", 36, [])
        XCTAssertEqual(model.sent, ["a\nb\nc"])
        XCTAssertEqual(model.text, "a\nb\nc", "the box is emptied once the host has the message")
    }

    /// The box is off until the host has the message.
    func testTheCursorIsBackForTheNextMessage() throws {
        let model = Model(), (_, press) = try open(model)
        try press("a", 0, []); try press("\r", 36, [])
        model.sending = true; try press("x", 7, [])
        XCTAssertEqual(model.text, "a")
        model.text = ""; model.sending = false; try press("", 63, [])
        try press("b", 11, [])
        XCTAssertEqual(model.text, "b")
    }

    func testANewLineGoesWhereTheCursorIs() throws {
        let model = Model(), (editor, press) = try open(model)
        for (key, code) in [("a", UInt16(0)), ("b", 11)] { try press(key, code, []) }
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        try press("\r", 36, .shift)
        XCTAssertEqual(model.text, "a\nb")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
    }
}

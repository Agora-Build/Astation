import SwiftUI
import XCTest
@testable import Menubar

/// Test windows never take the real keyboard.
final class KeyWindow: NSWindow {
    var hasKeyboard = true
    override var isKeyWindow: Bool { hasKeyboard }
}

@MainActor
final class DictationTextBoxTests: XCTestCase {
    private func window(_ content: NSView) -> KeyWindow {
        _ = NSApplication.shared
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = content
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    func testWordsGoIntoAstationsOwnBoxAtTheCursor() throws {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100)), window = window(NSView())
        window.contentView?.addSubview(text); window.makeFirstResponder(text)
        text.string = "Please merge today"; text.setSelectedRange(NSRange(location: 13, length: 5))
        try XCTUnwrap(OwnTextBox(window)).insert("it tomorrow")
        XCTAssertEqual(text.string, "Please merge it tomorrow")

        let box = try XCTUnwrap(OwnTextBox(window))
        window.hasKeyboard = false
        XCTAssertThrowsError(try box.insert("late"), "another window or app has the keyboard")
        XCTAssertEqual(text.string, "Please merge it tomorrow")

        text.isEditable = false
        XCTAssertNil(OwnTextBox(window), "text one can only read")
    }

    func testAnotherBoxOrAPasswordGetsNothing() throws {
        let first = NSTextField(string: "one"), second = NSTextField(string: "two"), password = NSSecureTextField(string: "secret")
        let window = window(NSStackView(views: [first, second, password]))
        window.makeFirstResponder(first)
        let box = try XCTUnwrap(OwnTextBox(window))
        window.makeFirstResponder(second)
        XCTAssertThrowsError(try box.insert("late"))
        XCTAssertEqual([first.stringValue, second.stringValue], ["one", "two"])
        try XCTUnwrap(OwnTextBox(window)).insert("three")
        XCTAssertEqual(second.currentEditor()?.string, "three")

        window.makeFirstResponder(password)
        XCTAssertNotNil(password.currentEditor())
        XCTAssertNil(OwnTextBox(window))
    }

    /// The chat's message box is one of these.
    func testASwiftUIBoxKeepsTheWords() throws {
        final class Model: ObservableObject { @Published var text = "" }
        struct Box: View {
            @ObservedObject var model: Model
            var body: some View { MessageBox(placeholder: "Message", text: $model.text) {} }
        }
        let model = Model(), hosting = NSHostingView(rootView: Box(model: model)), window = window(hosting)
        window.orderBack(nil); RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let field = try XCTUnwrap(views(hosting).first { $0.acceptsFirstResponder && $0 !== hosting })
        window.makeFirstResponder(field)
        try XCTUnwrap(OwnTextBox(window)).insert("Is the build done?")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(model.text, "Is the build done?")
    }

    func testOnlyBoxesThatTakeTextAreTypedInto() {
        func takes(_ role: String?, _ subrole: String? = nil, protected: Bool = false, editable: Bool = false) -> Bool {
            OtherAppTextBox.takesText(role: role, subrole: subrole, protected: protected, editable: editable)
        }
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXWindow", nil] { XCTAssertTrue(takes(role), role ?? "none") }
        for role in ["AXButton", "AXList", "AXOutline", "AXWebArea", "AXGroup", "AXMenuItem"] { XCTAssertFalse(takes(role), role) }
        XCTAssertTrue(takes("AXWebArea", editable: true), "a page one can write in")
        XCTAssertFalse(takes("AXTextField", "AXSecureTextField"))
        XCTAssertFalse(takes("AXTextField", protected: true))
    }

    func testKeyPressesCarryTheWordsAndNeverReturn() throws {
        let events = DictationKeys.events("Hi, 你好 👩‍💻\nrun\r\nit\u{1b}\u{3}"), presses = events.filter { $0.type == .keyDown }
        XCTAssertEqual(events.count, presses.count * 2)
        XCTAssertTrue(events.allSatisfy { $0.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift]) })
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100)), window = window(NSView())
        window.contentView?.addSubview(text); window.makeFirstResponder(text)
        for press in presses { text.keyDown(with: try XCTUnwrap(NSEvent(cgEvent: press))) }
        XCTAssertEqual(text.string, "Hi, 你好 👩‍💻 run it")
    }
}

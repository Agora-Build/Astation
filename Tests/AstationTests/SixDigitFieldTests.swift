import AppKit
import XCTest
@testable import Menubar

@MainActor
final class SixDigitFieldTests: XCTestCase {
    func testItTakesTheKeyboardAndKeepsSixDigitsOfWhatIsTypedOrPasted() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = SixDigitField()
        field.frame.size = field.intrinsicContentSize
        window.contentView?.addSubview(field)
        var changes = 0
        field.changed = { changes += 1 }

        field.isEnabled = true
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "turned on, it has the keyboard")
        XCTAssertTrue(editor.delegate is NSSecureTextField, "other apps can't read the keys")
        editor.insertText("4", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(field.code, "4")
        editor.insertText("82 a913٣7", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(field.code, "482913")
        XCTAssertEqual(changes, 2)
        editor.selectAll(nil)
        editor.insertText("1\u{20E3}23", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(field.code, "123", "three digits, whatever marks they carry")
        XCTAssertEqual(field.subviews.first?.accessibilityLabel(), "Six-digit code")

        field.isEnabled = false
        XCTAssertFalse(window.firstResponder is NSTextView)
    }
}

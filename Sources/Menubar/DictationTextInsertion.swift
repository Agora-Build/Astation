import AppKit
import ApplicationServices
import Carbon.HIToolbox

protocol DictationTextTarget: AnyObject {
    func insert(_ text: String) throws
}

/// The text box that has the keyboard, in Astation or any other app. Words go nowhere else, never into a password
/// box, and Return is never pressed.
enum DictationTextBox {
    static let none = DictationError.message("Click in a text box first. Password boxes are left out.")
    static let changed = DictationError.message("Another text box has the keyboard now, so nothing was typed. The words are kept in captions.")

    static func requestPermission() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func focused() throws -> DictationTextTarget {
        if let own = OwnTextBox(NSApp.keyWindow) { return own }
        guard !NSApp.isActive else { throw none }
        return try OtherAppTextBox()
    }
}

/// What takes dictated words in Astation's own windows: text boxes and the agent terminal.
protocol DictationBox: NSView {
    var takesDictation: Bool { get }
    func insertDictation(_ text: String)
}

extension NSTextView: DictationBox {
    var takesDictation: Bool { isEditable && !(delegate is NSSecureTextField) }
    func insertDictation(_ text: String) { insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
}

final class OwnTextBox: DictationTextTarget {
    private weak var box: DictationBox?
    /// Boxes of one window share an editor, so this tells them apart.
    private weak var owner: AnyObject?

    init?(_ window: NSWindow?) {
        guard let box = window?.firstResponder as? DictationBox, box.takesDictation else { return nil }
        self.box = box; owner = Self.owner(box)
    }

    func insert(_ text: String) throws {
        guard let box, box.window?.isKeyWindow == true, box.window?.firstResponder === box, Self.owner(box) === owner, box.takesDictation else { throw DictationTextBox.changed }
        box.insertDictation(text)
    }

    private static func owner(_ box: DictationBox) -> AnyObject? { (box as? NSTextView)?.delegate }
}

/// A box in another app. Its selection is replaced through Accessibility where the app allows that; terminals and
/// some other apps don't, and get the words as key presses.
final class OtherAppTextBox: DictationTextTarget {
    private let pid: pid_t
    private let focus: AXUIElement?

    init() throws {
        guard AXIsProcessTrusted() else {
            throw DictationError.message("Allow Astation in System Settings > Privacy & Security > Accessibility to type dictation.")
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw DictationTextBox.none
        }
        pid = app.processIdentifier; focus = Self.focus(pid)
        guard Self.takesText(focus) else { throw DictationTextBox.none }
    }

    func insert(_ text: String) throws {
        let now = Self.focus(pid)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, Self.same(now, focus) else { throw DictationTextBox.changed }
        guard Self.takesText(now) else { throw DictationTextBox.none }
        if let now, Self.replaceSelection(of: now, with: text) { return }
        DictationKeys.type(text, into: pid)
    }

    /// Some apps say they took the text and didn't, so what the box holds decides.
    private static func replaceSelection(of box: AXUIElement, with text: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(box, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue,
              let before = attribute(box, kAXValueAttribute) as? String, attribute(box, kAXSelectedTextAttribute) as? String != text,
              AXUIElementSetAttributeValue(box, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        for _ in 0..<15 {
            if attribute(box, kAXValueAttribute) as? String != before { return true }
            usleep(20_000)
        }
        return false
    }

    private static func takesText(_ focus: AXUIElement?) -> Bool {
        guard !IsSecureEventInputEnabled() else { return false }
        guard let focus else { return true }
        return takesText(role: attribute(focus, kAXRoleAttribute) as? String, subrole: attribute(focus, kAXSubroleAttribute) as? String,
            protected: attribute(focus, "AXProtectedContent") as? Bool == true,
            editable: attribute(focus, "AXHighestEditableAncestor") != nil || attribute(focus, "AXEditableAncestor") != nil)
    }
    /// Letters typed at a list, a button or a web page can start something there. An app that only names its window
    /// doesn't say what has the keyboard, so it gets the words.
    static func takesText(role: String?, subrole: String?, protected: Bool, editable: Bool) -> Bool {
        guard !protected, subrole != kAXSecureTextFieldSubrole else { return false }
        return editable || role == nil || [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXWindowRole].contains(role)
    }

    private static func focus(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        for name in [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute] {
            if let value = attribute(app, name), CFGetTypeID(value) == AXUIElementGetTypeID() { return (value as! AXUIElement) }
        }
        return nil
    }
    private static func same(_ one: AXUIElement?, _ other: AXUIElement?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return CFEqual(one, other)
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}

/// Text as key presses, sent to one app only: if the reader changes apps meanwhile, the rest doesn't follow.
enum DictationKeys {
    private static let queue = DispatchQueue(label: "build.agora.astation.dictation-keys")
    private static var typing = 0
    /// Pinyin and the like would take the letters as their own, so it steps aside until the last one is typed.
    private static var method: TISInputSource?

    static func type(_ text: String, into pid: pid_t) {
        typing += 1
        if let now = inputMethod() {
            method = now
            TISSelectInputSource(TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue())
        }
        let pause: UInt32 = method == nil ? 0 : 150_000
        queue.async {
            usleep(pause)
            for event in events(text) { event.postToPid(pid); usleep(1_000) }
            usleep(pause)
            DispatchQueue.main.async {
                typing -= 1
                guard typing == 0, let before = method else { return }
                TISSelectInputSource(before); method = nil
            }
        }
    }

    static func whenDone(_ then: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: then) } }

    /// A line break is a space here: Return would send.
    static func line(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
    }

    /// One press and release for each character.
    static func events(_ text: String) -> [CGEvent] {
        let source = CGEventSource(stateID: .privateState)
        return line(text).flatMap { character -> [CGEvent] in
            let units = Array(String(character).utf16)
            return [true, false].compactMap { down in
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                return event
            }
        }
    }

    private static func inputMethod() -> TISInputSource? {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return nil }
        return CFEqual(Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue(), kTISTypeKeyboardLayout) ? nil : source
    }
}

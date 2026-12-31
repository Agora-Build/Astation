import SwiftUI

/// The design's colours for the Settings and Agents windows. Solid: the system's own take on the wallpaper's tint.
enum WindowLook {
    static let title = color(0xECECEF, 0x2A2A2E)
    static let sidebar = color(0xE9E9ED, 0x28282C)
    static let chosenPage = color(0xD3D5DC, 0x3B3C43)
    static let list = color(0xF0F0F3, 0x252529)
    static let chosenItem = color(0x0A63E0, 0x2F6FE0)
    static let page = color(0xF6F6F8, 0x1F1F22)
    static let card = color(0xFFFFFF, 0x2A2A2E)
    static let line = color(0xD9D9DE, 0x3A3A40)
    static let hover = color(0xE4E6EC, 0x313137)
    static let chip = color(0xDCDFE6, 0x3A3A41)
    static let menu = color(0xF4F4F6, 0x2B2B30)
    static let asks = color(0xFDF3E1, 0x39301F)
    /// A terminal is dark in both looks.
    static let terminal = Color(color(0x26282D, 0x141416))
    static let terminalText = Color(rgb(0xF2F3F5)), terminalOutput = Color(rgb(0xB9BDC7))
    static let terminalErrors = Color(rgb(0xF2A79D)), terminalPrompt = Color(rgb(0x86C98F))

    static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static func color(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
    }
}

/// Puts a window on the screen the owner clicked on, sized for it. A size and place the owner chose there stay.
struct ScreenFit {
    static let largest = NSSize(width: 1200, height: 800)
    let smallestWidth: CGFloat
    private var fitted: NSRect?

    init(smallestWidth: CGFloat) { self.smallestWidth = smallestWidth }

    mutating func fit(_ window: NSWindow) {
        // It needn't be the screen with the keyboard's focus.
        let clicked = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        guard let screen = clicked ?? .main,
              screen.frame != fitted || !screen.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)) else { return }
        fitted = screen.frame
        window.setFrame(Self.frame(on: screen.visibleFrame, smallestWidth: smallestWidth), display: false)
    }

    /// Two thirds of the screen's width and three quarters of its height, in the middle. A large external screen gets
    /// no more than `largest`.
    static func frame(on screen: NSRect, smallestWidth: CGFloat) -> NSRect {
        let size = NSSize(width: min(max((screen.width * 2 / 3).rounded(.up), smallestWidth), largest.width),
            height: min((screen.height * 3 / 4).rounded(.up), largest.height))
        return NSRect(x: (screen.midX - size.width / 2).rounded(), y: (screen.midY - size.height / 2).rounded(),
            width: size.width, height: size.height)
    }
}

/// A plain area of one colour.
final class FillView: NSView {
    private let color: NSColor
    init(_ color: NSColor) { self.color = color; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
}

/// The design's card, for the rows of a page.
struct CardGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.content.padding(6).card()
    }
}

extension View {
    func card(radius: CGFloat = 9) -> some View {
        background(Color(WindowLook.card), in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color(WindowLook.line)))
    }
}

import SwiftUI

/// The design's colours for the Settings window. Solid: the system's own take on the wallpaper's tint.
enum SettingsLook {
    static let title = color(0xECECEF, 0x2A2A2E)
    static let sidebar = color(0xE9E9ED, 0x28282C)
    static let chosenPage = color(0xD3D5DC, 0x3B3C43)
    static let list = color(0xF0F0F3, 0x252529)
    static let chosenItem = color(0x0A63E0, 0x2F6FE0)
    static let page = color(0xF6F6F8, 0x1F1F22)
    static let card = color(0xFFFFFF, 0x2A2A2E)
    static let line = color(0xD9D9DE, 0x3A3A40)

    static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static func color(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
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
        configuration.content
            .padding(6)
            .background(Color(SettingsLook.card), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(SettingsLook.line)))
    }
}

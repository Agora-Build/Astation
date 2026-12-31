import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The lines of a drawing, in parts of the paper's width, so they fit every size of the window and the picture.
struct Drawing: Codable, Equatable {
    enum Ink: String, Codable {
        case black, red, blue, green
        /// The eraser paints like the paper.
        case white

        static let pens: [Ink] = [.black, .red, .blue, .green]

        var color: NSColor {
            switch self {
            case .black: WindowLook.rgb(0x1D1D1F)
            case .red: WindowLook.rgb(0xC22A20)
            case .blue: WindowLook.rgb(0x0A63E0)
            case .green: WindowLook.rgb(0x249A3F)
            case .white: .white
            }
        }
        var wide: CGFloat { self == .white ? 0.05 : 0.0044 }
    }

    struct Line: Codable, Equatable {
        let ink: Ink
        var at: [CGPoint]

        /// A curve, as a quick stroke has few points. In pieces, because one long line takes far longer than several short ones.
        func paint(in context: CGContext, width: CGFloat) {
            let at = at.map { CGPoint(x: $0.x * width, y: $0.y * width) }
            guard let first = at.first, let last = at.last else { return }
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(ink.wide * width)
            context.setStrokeColor(ink.color.cgColor)
            context.move(to: first)
            for index in at.indices.dropFirst().dropLast() {
                let middle = CGPoint(x: (at[index].x + at[index + 1].x) / 2, y: (at[index].y + at[index + 1].y) / 2)
                context.addQuadCurve(to: middle, control: at[index])
                guard index % 200 == 0 else { continue }
                context.strokePath()
                context.move(to: middle)
            }
            context.addLine(to: last)
            context.strokePath()
        }
    }

    /// Lines stay so far from the paper's ends that none is cut.
    static let edge = Ink.black.wide / 2

    var lines: [Line] = []

    /// Nothing to see: what only the eraser touched is still white.
    var isEmpty: Bool { lines.allSatisfy { $0.ink == .white } }
    /// The height it needs.
    var height: CGFloat { (lines.lazy.flatMap(\.at).map(\.y).max() ?? 0) + Self.edge }

    /// Its picture, on paper `ratio` times as high as wide, or higher where a line would be cut off.
    func png(ratio: CGFloat) -> Data? {
        let ratio = max(ratio, height), wide = min(1600, (4000 / ratio).rounded(.down))
        guard let paper = Self.paper(NSSize(width: wide, height: max(wide * ratio, 1))) else { return nil }
        lines.forEach { $0.paint(in: paper, width: wide) }
        let data = NSMutableData()
        guard let picture = paper.makeImage(),
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, picture, nil)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    /// White paper of so many pixels, counted from the top left.
    static func paper(_ pixels: NSSize) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let paper = CGContext(data: nil, width: Int(pixels.width.rounded()), height: Int(pixels.height.rounded()), bitsPerComponent: 8,
                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        paper.setFillColor(.white)
        paper.fill(CGRect(x: 0, y: 0, width: paper.width, height: paper.height))
        paper.translateBy(x: 0, y: CGFloat(paper.height))
        paper.scaleBy(x: 1, y: -1)
        return paper
    }
}

/// The open chat's drawing. Its words are those in the chat's message box.
final class Whiteboard: ObservableObject {
    /// The chat it is open for.
    private(set) var chat: EarlierMessages.ChatID?
    @Published private(set) var drawing = Drawing() { didSet { height = drawing.height } }
    private var height = Drawing.edge
    @Published var ink = Drawing.Ink.black
    /// Its picture is being made. Until then nothing changes, as a new line would be lost.
    @Published var isSending = false
    /// The room for the paper in the window.
    var room = NSSize.zero
    /// Opens the window, or closes it.
    var show: (Bool) -> Void = { _ in }

    private let store: EarlierMessages
    /// Nil cleared the paper.
    private var steps: [Drawing.Line?] = [] {
        didSet {
            let cleared = steps.lastIndex { $0 == nil }
            drawing = Drawing(lines: steps[(cleared.map { $0 + 1 } ?? 0)...].compactMap { $0 })
            if let chat { store.keep(drawing, in: chat) }
        }
    }
    private var undone: [Drawing.Line?] = []

    init(store: EarlierMessages) { self.store = store }

    func open(_ chat: EarlierMessages.ChatID) {
        if chat != self.chat {
            (self.chat, ink, undone) = (chat, .black, [])
            steps = store.drawing(in: chat).lines
        }
        show(true)
    }

    /// The drawing stays with its chat.
    func close() {
        guard chat != nil else { return }
        (chat, undone) = (nil, [])
        steps = []
        show(false)
    }

    func add(_ line: Drawing.Line) {
        guard !isSending else { return }
        undone = []
        steps.append(line)
    }

    func clear() {
        guard !isSending else { return }
        undone = []
        steps.append(nil)
    }

    var canStepBack: Bool { !steps.isEmpty && !isSending }
    var canStepForward: Bool { !undone.isEmpty && !isSending }

    func stepBack() {
        guard canStepBack, let step = steps.last else { return }
        undone.append(step)
        steps.removeLast()
    }

    func stepForward() {
        if canStepForward, let step = undone.popLast() { steps.append(step) }
    }

    /// Where the paper lies. It has the room's width, and less only when a line made in another size would be out of sight.
    var paper: NSRect {
        let wide = min(room.width, room.height / height)
        return NSRect(x: (room.width - wide) / 2, y: 0, width: wide, height: room.height)
    }

    /// The drawing as a file.
    var picture: ChatFileSource {
        let drawing = drawing, paper = paper
        return ChatFileSource(name: "Whiteboard.png") { drawing.png(ratio: paper.height / max(paper.width, 1)) }
    }

    /// The host gets it, so it is done.
    func sent() {
        undone = []
        steps = []
        close()
    }
}

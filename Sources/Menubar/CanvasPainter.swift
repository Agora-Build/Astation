import AppKit
import ImageIO
import UniformTypeIdentifiers

extension CanvasThing {
    var shownInk: Ink { ink ?? (by.isAI ? .purple : .black) }
    var color: NSColor { shownInk.color }
}

extension CanvasThing.Ink {
    /// The owner's.
    static let pens: [Self] = [.black, .red, .blue, .green]
    /// The guests' of a session, in the order they came.
    private static let people: [Self] = [.green, .orange, .blue, .pink, .brown, .red, .gray]
    static func own(_ place: Int) -> Self { people[place % people.count] }

    var color: NSColor {
        switch self {
        case .black: WindowLook.rgb(0x1D1D1F)
        case .red: WindowLook.rgb(0xD12A1F)
        case .orange: WindowLook.rgb(0xD9730D)
        case .yellow: WindowLook.rgb(0xDFA700)
        case .green: WindowLook.rgb(0x249A3F)
        case .blue: WindowLook.rgb(0x0A63E0)
        case .purple: WindowLook.rgb(0x7440C0)
        case .pink: WindowLook.rgb(0xD6408F)
        case .brown: WindowLook.rgb(0x8A5A2B)
        case .gray: WindowLook.rgb(0x7A7A82)
        }
    }
}

/// Text on a canvas, line by line: the system's font, and others for the letters it doesn't have.
enum CanvasText {
    static func line(_ text: String, _ size: CGFloat, _ color: NSColor = .black) -> CTLine {
        let look: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .init(kCTForegroundColorAttributeName as String): color.cgColor]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: look))
    }

    static func width(_ text: String, _ size: CGFloat) -> CGFloat { text.isEmpty ? 0 : CTLineGetTypographicBounds(line(text, size), nil, nil, nil) }

    /// Its lines, none wider than `width`.
    static func wrapped(_ text: String, _ size: CGFloat, width: CGFloat) -> [String] {
        text.components(separatedBy: "\n").flatMap { paragraph -> [String] in
            let whole = paragraph as NSString, font = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: size)]
            let setter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: paragraph, attributes: font))
            var lines: [String] = [], start = 0
            while start < whole.length {
                let count = max(CTTypesetterSuggestLineBreak(setter, start, width), 1)
                lines.append(whole.substring(with: NSRange(location: start, length: count)).trimmingCharacters(in: .whitespaces))
                start += count
            }
            return lines.isEmpty ? [""] : lines
        }
    }
}

extension CanvasSheet {
    private var k: CGFloat { text / 22 }
    private var lineHeight: CGFloat { text * 28 / 22 }

    /// Paints the whole canvas `width` wide. The context counts from the top left.
    func paint(in context: CGContext, width: CGFloat) { paint(things, in: context, width: width) }

    /// Paints some of its things.
    func paint(_ things: [CanvasThing], in context: CGContext, width: CGFloat) {
        context.saveGState()
        context.scaleBy(x: width / 1000, y: width / 1000)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for thing in things { paint(thing, in: context) }
        context.restoreGState()
    }

    /// Paints a part of the paper `width` wide.
    func paint(_ things: [CanvasThing], _ part: CGRect, in context: CGContext, width: CGFloat) {
        let scale = width / part.width
        context.saveGState()
        context.translateBy(x: -part.minX * scale, y: -part.minY * scale)
        paint(things, in: context, width: 1000 * scale)
        context.restoreGState()
    }

    /// Its picture on white paper so many pixels wide. A very high one gets narrower.
    func image(wide: CGFloat) -> CGImage? {
        let wide = min(wide, (4000 * 1000 / max(height, 1)).rounded(.down))
        guard let paper = Self.paper(NSSize(width: wide, height: max(wide * height / 1000, 1))) else { return nil }
        paint(in: paper, width: wide)
        return paper.makeImage()
    }

    /// The same as a file.
    func png(wide: CGFloat = 1600) -> Data? {
        let data = NSMutableData()
        guard let image = image(wide: wide),
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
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

    // MARK: - One thing

    private func paint(_ thing: CanvasThing, in context: CGContext) {
        context.setStrokeColor(thing.color.cgColor)
        context.setLineWidth(stroke(thing.wide))
        let dash: [CGFloat] = switch thing.dash {
        case .dashed: thing.wide == .thick ? [18, 17] : [15, 11]
        case .dotted: thing.wide == .thick ? [0.1, 16] : [0.1, 10]
        case .solid, nil: []
        }
        context.setLineDash(phase: 0, lengths: dash.map { $0 * k })
        let rect = rect(thing), middle = CGPoint(x: rect.midX, y: rect.midY)
        switch thing.kind {
        case .line: context.addPath(Self.path(thing.points ?? []))
        case .box:
            // Core Graphics refuses corners that don't fit.
            let corner = min(6 * k, rect.width / 2, rect.height / 2)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
        case .circle: context.addEllipse(in: rect)
        case .arrow: paint(arrow: thing, in: context)
        case .words:
            let size = thing.size ?? text
            for (index, line) in (thing.words ?? "").components(separatedBy: "\n").enumerated() {
                draw(CanvasText.line(line, size, thing.color), at: CGPoint(x: rect.minX, y: rect.minY + size + CGFloat(index) * size * 28 / 22), in: context)
            }
        }
        context.strokePath()
        if thing.kind == .box || thing.kind == .circle { write(lines(in: thing), around: middle, thing.color, in: context) }
    }

    /// The words in a box or a circle, as they are painted.
    private func lines(in thing: CanvasThing) -> [String] {
        guard let words = thing.words else { return [] }
        let width = rect(thing).width, room = thing.kind == .box ? width - 12 * k : width * 0.75
        return CanvasText.wrapped(words, text, width: max(room, 1))
    }

    /// Whether the eraser touches a thing. It can be inside a box or a circle without touching it: only the edge and the words count.
    func touches(_ thing: CanvasThing, _ place: CGPoint, _ far: CGFloat) -> Bool {
        guard thing.kind == .box || thing.kind == .circle else { return isNear(thing, place, far) }
        let rect = rect(thing)
        func isIn(_ rect: CGRect) -> Bool {
            guard thing.kind == .circle, !rect.isEmpty else { return rect.contains(place) }
            return hypot((place.x - rect.midX) / rect.width, (place.y - rect.midY) / rect.height) < 0.5
        }
        if isIn(rect.insetBy(dx: -far, dy: -far)), !isIn(rect.insetBy(dx: far, dy: far)) { return true }
        let lines = lines(in: thing), wide = lines.map { measure($0, text) }.max() ?? 0, high = CGFloat(lines.count) * lineHeight
        return !lines.isEmpty && abs(place.x - rect.midX) < wide / 2 + far && abs(place.y - rect.midY) < high / 2 + far
    }

    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        for part in smooth(points) {
            switch part {
            case .move(let to): path.move(to: to)
            case .line(let to): path.addLine(to: to)
            case .curve(let turn, let to): path.addQuadCurve(to: to, control: turn)
            }
        }
        // A dot has only the round ends of its line.
        if points.count == 1 { path.addLine(to: path.currentPoint) }
        return path
    }

    private func paint(arrow: CanvasThing, in context: CGContext) {
        let route = route(arrow)
        for line in route.lines { context.addLines(between: line) }
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])
        for tip in route.heads { context.addLines(between: head(tip, wide: arrow.wide)) }
        context.strokePath()
        guard let words = arrow.words, let line = route.lines.first, let start = line.first, let end = line.last else { return }

        // The words stand on the line where it is long enough for them, else beside it.
        let lines = words.components(separatedBy: "\n"), wide = lines.map { measure($0, text) }.max() ?? 0, more = CGFloat(lines.count - 1) * lineHeight / 2
        let part = arrow.form == .elbow ? (line[1], line[2]) : (start, end)
        let isFlat = arrow.form == .circular || abs(part.0.x - part.1.x) > abs(part.0.y - part.1.y)
        let fits = arrow.form == .circular || hypot(part.0.x - part.1.x, part.0.y - part.1.y) > (isFlat ? wide + 60 * k : 90 * k + more * 2)
        let isOn = fits && arrow.form != .twoWay, off = (arrow.form == .twoWay ? 30 : 20) * k + more, right = (arrow.form == .twoWay ? 20 : 14) * k
        let place = isOn ? route.mid : isFlat ? CGPoint(x: route.mid.x, y: route.mid.y - off) : CGPoint(x: route.mid.x + right + wide / 2, y: route.mid.y)
        write(lines, around: place, arrow.color, isOnLine: isOn, in: context)
    }

    private func write(_ lines: [String], around middle: CGPoint, _ color: NSColor, isOnLine: Bool = false, in context: CGContext) {
        for (index, text) in lines.enumerated() {
            let line = CanvasText.line(text, self.text, color), width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let base = middle.y + (CGFloat(index) - CGFloat(lines.count - 1) / 2) * lineHeight + 8 * k
            if isOnLine {
                context.setFillColor(.white)
                context.fill(CGRect(x: middle.x - width / 2 - 4 * k, y: base - 20 * k, width: width + 8 * k, height: 27 * k))
            }
            draw(line, at: CGPoint(x: middle.x - width / 2, y: base), in: context)
        }
    }

    private func draw(_ line: CTLine, at place: CGPoint, in context: CGContext) {
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = place
        CTLineDraw(line, context)
    }
}

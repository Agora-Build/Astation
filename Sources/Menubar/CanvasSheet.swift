import Foundation

/// One thing on a canvas. The paper is 1000 wide on every device; x goes right and y goes down.
struct CanvasThing: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case line, box, circle, arrow, words }
    /// The owner, the chat's agent, the voice AI of a discussion, or a guest by the uid.
    struct Maker: RawRepresentable, Codable, Hashable {
        static let owner = Maker(rawValue: "owner"), agent = Maker(rawValue: "agent"), voice = Maker(rawValue: "voice")
        static func guest(_ uid: UInt32) -> Maker { Maker(rawValue: String(uid)) }

        let rawValue: String
        var isGuest: Bool { !rawValue.isEmpty && rawValue.utf8.allSatisfy { (48...57).contains($0) } }
        var isAI: Bool { self == .agent || self == .voice }
    }
    enum Ink: String, Codable {
        case black, red, orange, yellow, green, blue, purple, pink, brown, gray
    }
    enum Wide: String, Codable, CaseIterable { case thin, medium, thick }
    enum Dash: String, Codable, CaseIterable { case solid, dashed, dotted }
    enum Form: String, Codable, CaseIterable { case straight, elbow, double, twoWay = "two-way", circular }
    /// Where an arrow ends: at a place, or on a thing, which it follows.
    enum End: Codable, Equatable {
        case at(CGPoint), on(String)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let id = try? value.decode(String.self) { self = .on(id) } else { self = .at(try value.decode(CGPoint.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .at(let place): try value.encode(place)
            case .on(let id): try value.encode(id)
            }
        }
    }

    var id: String
    var kind: Kind
    var by: Maker
    /// A box, a circle, or the top left of words.
    var x: CGFloat?, y: CGFloat?, w: CGFloat?, h: CGFloat?
    var points: [CGPoint]?
    var from: End?, to: End?
    var words: String?
    var size: CGFloat?
    /// Nil is black for a person's things and purple for an AI's.
    var ink: Ink?
    /// Nil is medium, solid and straight.
    var wide: Wide?, dash: Dash?, form: Form?
    /// When it was begun, in milliseconds since 1970, and how long the owner took for a line. Both stay as they are, so
    /// that a canvas can be drawn again one day.
    var at: Int?, took: Int?

    init(_ kind: Kind, id: String, by: Maker = .owner) { (self.kind, self.id, self.by) = (kind, id, by) }

    /// Takes over only what differs between the two, so what an AI changed meanwhile stays.
    mutating func take(from old: Self, to new: Self) {
        func change<Value: Equatable>(_ part: WritableKeyPath<Self, Value>) {
            if old[keyPath: part] != new[keyPath: part] { self[keyPath: part] = new[keyPath: part] }
        }
        change(\.x); change(\.y); change(\.w); change(\.h); change(\.points); change(\.from); change(\.to)
        change(\.words); change(\.size); change(\.ink); change(\.wide); change(\.dash); change(\.form)
    }
}

/// The things on a canvas, in the order they were made, and the rules for them. The phones have the same ones.
struct CanvasSheet {
    typealias Corner = (right: Bool, low: Bool)
    struct Route {
        var lines: [[CGPoint]]
        /// Each from a point behind it to its tip.
        var heads: [(from: CGPoint, to: CGPoint)]
        var mid: CGPoint
    }
    enum Part: Equatable { case move(CGPoint), line(CGPoint), curve(CGPoint, CGPoint) }

    var things: [CanvasThing]
    var height: CGFloat
    /// The normal size of text. Everything else grows with it.
    var text: CGFloat = 22
    /// How wide a text of some size is.
    var measure: (String, CGFloat) -> CGFloat = CanvasText.width

    private var k: CGFloat { text / 22 }

    subscript(id: String) -> CanvasThing? { things.first { $0.id == id } }

    static func tenth(_ value: CGFloat) -> CGFloat { (value * 10 + 0.5).rounded(.down) / 10 + 0 }
    static func tenth(_ point: CGPoint) -> CGPoint { CGPoint(x: tenth(point.x), y: tenth(point.y)) }

    // MARK: - Where things are

    func rect(_ thing: CanvasThing) -> CGRect {
        switch thing.kind {
        case .box, .circle: return CGRect(x: thing.x ?? 0, y: thing.y ?? 0, width: thing.w ?? 0, height: thing.h ?? 0)
        case .words:
            let lines = (thing.words ?? "").components(separatedBy: "\n"), size = thing.size ?? text
            return CGRect(x: thing.x ?? 0, y: thing.y ?? 0, width: lines.map { measure($0, size) }.max() ?? 0, height: CGFloat(lines.count) * size * 28 / 22)
        case .line: return Self.bounds(thing.points ?? [])
        case .arrow: return Self.bounds(route(thing).lines.flatMap { $0 })
        }
    }

    /// The part of the paper with something on it, 5 wide and 3 high. Few things aren't shown bigger than they need to be.
    var part: CGRect {
        guard !things.isEmpty else { return CGRect(x: 0, y: 0, width: 1000, height: 600) }
        let used = things.map(rect).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -30 * k, dy: -30 * k)
        let width = max(555, used.width, used.height * 5 / 3)
        return CGRect(x: used.midX - width / 2, y: used.midY - width * 0.3, width: width, height: width * 0.6)
    }

    private static func bounds(_ points: [CGPoint]) -> CGRect {
        let x = points.map(\.x), y = points.map(\.y)
        guard let left = x.min(), let right = x.max(), let top = y.min(), let bottom = y.max() else { return .zero }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The thing an arrow's end is on, or a rectangle without a size.
    private func spot(_ end: CanvasThing.End?) -> CGRect {
        switch end {
        case .at(let place): return CGRect(origin: place, size: .zero)
        case .on(let id): return self[id].map(rect) ?? .zero
        case nil: return .zero
        }
    }

    /// Where an arrow starts and ends, a little beside the things it is on.
    func ends(_ arrow: CanvasThing) -> (CGPoint, CGPoint) {
        let a = spot(arrow.from), b = spot(arrow.to), air = 6 * k
        func edge(_ rect: CGRect, toward other: CGRect) -> CGPoint {
            let center = CGPoint(x: rect.midX, y: rect.midY), dx = other.midX - center.x, dy = other.midY - center.y
            guard rect.size != .zero, dx != 0 || dy != 0 else { return center }
            let across = dx == 0 ? .infinity : (rect.width / 2 + air) / abs(dx), down = dy == 0 ? .infinity : (rect.height / 2 + air) / abs(dy)
            let part = min(1, across, down)
            return CGPoint(x: center.x + dx * part, y: center.y + dy * part)
        }
        return (edge(a, toward: b), edge(b, toward: a))
    }

    func route(_ arrow: CanvasThing) -> Route {
        let (a, b) = ends(arrow), dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        switch arrow.form ?? .straight {
        case .straight: return Route(lines: [[a, b]], heads: [(a, b)], mid: mid)
        case .double: return Route(lines: [[a, b]], heads: [(a, b), (b, a)], mid: mid)
        case .twoWay:
            let far = length == 0 ? 1 : length, u = -dy / far * 8 * k, v = dx / far * 8 * k
            let there = [CGPoint(x: a.x - u, y: a.y - v), CGPoint(x: b.x - u, y: b.y - v)]
            let back = [CGPoint(x: b.x + u, y: b.y + v), CGPoint(x: a.x + u, y: a.y + v)]
            return Route(lines: [there, back], heads: [(there[0], there[1]), (back[0], back[1])], mid: mid)
        case .circular:
            let isTied = [arrow.from, arrow.to].contains { if case .on = $0 { true } else { false } }
            let radius: CGFloat = (length == 0 ? 1 : length) / 2, start: CGFloat = atan2(a.y - mid.y, a.x - mid.x)
            let turn: CGFloat = isTied ? .pi : .pi * 5 / 3
            let line = (0...40).map { step -> CGPoint in
                let angle: CGFloat = start + turn * CGFloat(step) / 40
                return CGPoint(x: mid.x + radius * cos(angle), y: mid.y + radius * sin(angle))
            }
            return Route(lines: [line], heads: [(line[39], line[40])], mid: isTied ? line[20] : mid)
        case .elbow:
            let line = elbow(spot(arrow.from), spot(arrow.to))
            return Route(lines: [line], heads: [(line[2], line[3])], mid: CGPoint(x: (line[1].x + line[2].x) / 2, y: (line[1].y + line[2].y) / 2))
        }
    }

    /// Runs along the longer way and crosses in the middle. Between two things side by side it goes around.
    private func elbow(_ a: CGRect, _ b: CGRect) -> [CGPoint] {
        let isDown = abs(b.midX - a.midX) - (a.width + b.width) / 2 < abs(b.midY - a.midY) - (a.height + b.height) / 2
        /// The longer way is `x` in here, and `y` crosses it.
        func turned(_ rect: CGRect) -> CGRect { isDown ? CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width) : rect }
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { isDown ? CGPoint(x: y, y: x) : CGPoint(x: x, y: y) }
        func air(_ rect: CGRect) -> CGFloat { rect.size == .zero ? 0 : 6 * k }
        let a = turned(a), b = turned(b)
        guard abs(b.midY - a.midY) < 10 * k else {
            let way: CGFloat = b.midX < a.midX ? -1 : 1
            let start = a.midX + way * (a.width / 2 + air(a)), end = b.midX - way * (b.width / 2 + air(b)), middle = (start + end) / 2
            return [at(start, a.midY), at(middle, a.midY), at(middle, b.midY), at(end, b.midY)]
        }
        let after = max(a.maxY, b.maxY) + 55 * k, isBefore = after > (isDown ? 1000 : height) - 10 * k
        let side = isBefore ? min(a.minY, b.minY) - 55 * k : after
        func out(_ rect: CGRect) -> CGPoint { at(rect.midX, isBefore ? rect.minY - air(rect) : rect.maxY + air(rect)) }
        return [out(a), at(a.midX, side), at(b.midX, side), out(b)]
    }

    /// An arrow's head: from one side over the tip to the other.
    func head(_ head: (from: CGPoint, to: CGPoint), wide: CanvasThing.Wide?) -> [CGPoint] {
        let angle = atan2(head.to.y - head.from.y, head.to.x - head.from.x), long = 16 * k * (wide == .thin ? 0.8 : wide == .thick ? 1.6 : 1)
        func side(_ turn: CGFloat) -> CGPoint { CGPoint(x: head.to.x - long * cos(angle + turn), y: head.to.y - long * sin(angle + turn)) }
        return [side(-0.5), head.to, side(0.5)]
    }

    func stroke(_ wide: CanvasThing.Wide?) -> CGFloat { text / 5 * (wide == .thin ? 0.5 : wide == .thick ? 2 : 1) }

    // MARK: - What is under the pointer

    func isNear(_ thing: CanvasThing, _ place: CGPoint, _ far: CGFloat) -> Bool {
        func along(_ line: [CGPoint]) -> Bool {
            line.indices.contains { index in
                let p = line[index], q = index + 1 < line.count ? line[index + 1] : p
                let dx = q.x - p.x, dy = q.y - p.y, square = dx * dx + dy * dy
                let part = square == 0 ? 0 : max(0, min(1, ((place.x - p.x) * dx + (place.y - p.y) * dy) / square))
                return hypot(place.x - p.x - part * dx, place.y - p.y - part * dy) < far
            }
        }
        switch thing.kind {
        case .line: return along(thing.points ?? [])
        case .arrow: return route(thing).lines.contains(where: along)
        case .box, .circle, .words:
            let rect = rect(thing).insetBy(dx: -far, dy: -far)
            return place.x > rect.minX && place.y > rect.minY && place.x < rect.maxX && place.y < rect.maxY
        }
    }

    /// The thing at a place: a line or an arrow before a box, a smaller one before a larger, a newer before an older.
    func thing(at place: CGPoint, _ far: CGFloat, where fits: (CanvasThing) -> Bool = { _ in true }) -> CanvasThing? {
        var found: (thing: CanvasThing, area: CGFloat)?
        for thing in things.reversed() where isNear(thing, place, far) && fits(thing) {
            let rect = [.line, .arrow].contains(thing.kind) ? .zero : rect(thing), area = rect.width * rect.height
            if found.map({ area < $0.area }) != false { found = (thing, area) }
        }
        return found?.thing
    }

    // MARK: - Moving and resizing

    /// An arrow that is moved lets go of its things.
    func moved(_ thing: CanvasThing, by dx: CGFloat, _ dy: CGFloat) -> CanvasThing {
        var moved = thing
        func go(_ place: CGPoint) -> CGPoint { Self.tenth(CGPoint(x: place.x + dx, y: place.y + dy)) }
        switch thing.kind {
        case .line: moved.points = thing.points?.map(go)
        case .arrow:
            let (from, to) = ends(thing)
            (moved.from, moved.to) = (.at(go(from)), .at(go(to)))
        case .box, .circle, .words:
            let place = go(rect(thing).origin)
            (moved.x, moved.y) = (place.x, place.y)
        }
        return moved
    }

    /// The thing with this corner pulled to a place. Words keep their shape.
    func sized(_ thing: CanvasThing, _ corner: Corner, to place: CGPoint) -> CanvasThing {
        var sized = thing
        let old = rect(thing), least = 24 * k
        let fixed = CGPoint(x: corner.right ? old.minX : old.maxX, y: corner.low ? old.minY : old.maxY)
        let width = max(least, corner.right ? place.x - fixed.x : fixed.x - place.x), height = max(least, corner.low ? place.y - fixed.y : fixed.y - place.y)
        func origin(_ width: CGFloat, _ height: CGFloat) -> CGPoint {
            CGPoint(x: corner.right ? fixed.x : fixed.x - width, y: corner.low ? fixed.y : fixed.y - height)
        }
        switch thing.kind {
        case .words:
            let size = thing.size ?? text, wish = max(width / max(old.width, 1), height / old.height)
            let times = max(12 * k / size, min(300 * k / size, wish)), place = Self.tenth(origin(old.width * times, old.height * times))
            (sized.size, sized.x, sized.y) = (Self.tenth(size * times), place.x, place.y)
        case .line:
            let start = origin(width, height), across = old.width == 0 ? 1 : width / old.width, down = old.height == 0 ? 1 : height / old.height
            sized.points = thing.points?.map { Self.tenth(CGPoint(x: start.x + ($0.x - old.minX) * across, y: start.y + ($0.y - old.minY) * down)) }
        case .box, .circle, .arrow:
            let start = Self.tenth(origin(width, height))
            (sized.x, sized.y, sized.w, sized.h) = (start.x, start.y, Self.tenth(width), Self.tenth(height))
        }
        return sized
    }

    /// The thing moved so far that all of it is on the paper, if it fits there.
    func onPaper(_ thing: CanvasThing) -> CanvasThing {
        let edge = thing.kind == .words ? 0 : stroke(thing.wide) / 2, rect = rect(thing).insetBy(dx: -edge, dy: -edge)
        func back(_ low: CGFloat, _ high: CGFloat, _ end: CGFloat) -> CGFloat { low < 0 ? -low : min(0, max(end - high, -low)) }
        let dx = back(rect.minX, rect.maxX, 1000), dy = back(rect.minY, rect.maxY, height)
        return dx == 0 && dy == 0 ? thing : moved(thing, by: dx, dy)
    }

    /// An arrow that ended on a thing stays where it was.
    mutating func remove(_ ids: Set<String>) {
        let places = Dictionary(uniqueKeysWithValues: things.filter { ids.contains($0.id) }.map { thing in
            let rect = rect(thing)
            return (thing.id, Self.tenth(CGPoint(x: rect.midX, y: rect.midY)))
        })
        func left(_ end: CanvasThing.End?) -> CanvasThing.End? {
            if case .on(let id) = end, let place = places[id] { return .at(place) }
            return end
        }
        things.removeAll { ids.contains($0.id) }
        for index in things.indices where things[index].kind == .arrow {
            (things[index].from, things[index].to) = (left(things[index].from), left(things[index].to))
        }
    }

    // MARK: - Lines

    /// Fewer points, none of them further than `far` from the line.
    static func thin(_ points: [CGPoint], _ far: CGFloat = 0.5) -> [CGPoint] {
        guard points.count > 2 else { return points.map(tenth) }
        func kept(_ first: Int, _ last: Int) -> [Int] {
            let p = points[first], q = points[last], length = hypot(q.x - p.x, q.y - p.y)
            var most: CGFloat = 0, turn = 0
            for index in first + 1..<max(last, first + 1) {
                let at = points[index], area = (q.y - p.y) * at.x - (q.x - p.x) * at.y + q.x * p.y - q.y * p.x
                let off = length == 0 ? hypot(at.x - p.x, at.y - p.y) : abs(area) / length
                if off > most { (most, turn) = (off, index) }
            }
            return most > far ? kept(first, turn) + kept(turn, last) : [first]
        }
        return (kept(0, points.count - 1) + [points.count - 1]).map { tenth(points[$0]) }
    }

    /// At most ten points, for the agent.
    static func few(_ points: [CGPoint]) -> [CGPoint] {
        var far: CGFloat = 2, line = thin(points, far)
        while line.count > 10 { far *= 1.6; line = thin(points, far) }
        return line
    }

    /// Rounds the turns of a line. Its real corners stay.
    static func smooth(_ line: [CGPoint]) -> [Part] {
        guard let first = line.first, let last = line.last else { return [] }
        var parts = [Part.move(tenth(first))]
        for index in line.indices.dropFirst().dropLast() {
            let turn = line[index]
            func cut(_ other: CGPoint) -> (place: CGPoint, dx: CGFloat, dy: CGFloat) {
                let dx = other.x - turn.x, dy = other.y - turn.y, length = hypot(dx, dy), far = length == 0 ? 1 : length, part = min(0.5, 10 / far)
                return (CGPoint(x: turn.x + dx * part, y: turn.y + dy * part), dx / far, dy / far)
            }
            let before = cut(line[index - 1]), after = cut(line[index + 1])
            if before.dx * after.dx + before.dy * after.dy > -0.6 { parts.append(.line(tenth(turn))) }
            else { parts += [.line(tenth(before.place)), .curve(tenth(turn), tenth(after.place))] }
        }
        if line.count > 1 { parts.append(.line(tenth(last))) }
        return parts
    }
}

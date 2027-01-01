import AstationRemote
import Foundation

/// One message about a session's canvas.
enum CanvasMessage: Equatable {
    /// A canvas, or a part of its things.
    struct Paper: Equatable {
        var height: Double
        var text: Double
        var things: [RemoteTalkJSON]
    }
    /// The keeper shall send all of it.
    case sync
    /// All of it as of change `v`. Nil when the session has none.
    case canvas(v: Int, part: Int, of: Int, Paper?)
    /// What somebody drew.
    case draw(n: Int, [RemoteTalkJSON])
    /// Change `v`, from the keeper: what was taken of the `draw` with this `n`, or what was done on the keeper's device.
    case drawn(v: Int, by: CanvasThing.Maker, n: Int?, [RemoteTalkJSON])

    /// Agora takes 32 KB, encrypted.
    static let most = 20_000

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(json)) ?? Data()
    }

    private var json: RemoteTalkJSON {
        func number(_ value: Int) -> RemoteTalkJSON { .number(Double(value)) }
        switch self {
        case .sync: return .fields(["op": .text("sync")])
        case .canvas(let v, let part, let of, let paper):
            let canvas = paper.map { RemoteTalkJSON.fields(["height": .number($0.height), "text": .number($0.text), "things": .list($0.things)]) }
            return .fields(["op": .text("canvas"), "v": number(v), "part": number(part), "of": number(of), "canvas": canvas ?? .nothing])
        case .draw(let n, let changes): return .fields(["op": .text("draw"), "n": number(n), "changes": .list(changes)])
        case .drawn(let v, let by, let n, let changes):
            var fields: [String: RemoteTalkJSON] = ["op": .text("drawn"), "v": number(v), "changes": .list(changes)]
            fields["by"] = .text(by.rawValue)
            fields["n"] = n.map(number)
            return .fields(fields)
        }
    }

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data), case .fields(let fields) = RemoteTalkJSON(object: object) else { return nil }
        func number(_ name: String) -> Int? { if case .number(let value)? = fields[name] { Int(exactly: value) } else { nil } }
        func list(_ name: String, in fields: [String: RemoteTalkJSON]) -> [RemoteTalkJSON]? { if case .list(let list)? = fields[name] { list } else { nil } }
        switch fields["op"] {
        case .text("sync"): self = .sync
        case .text("canvas"):
            guard let v = number("v"), let part = number("part"), let of = number("of"), part >= 1, part <= of else { return nil }
            guard case .fields(let canvas)? = fields["canvas"] else {
                guard fields["canvas"] == .nothing else { return nil }
                self = .canvas(v: v, part: part, of: of, nil)
                return
            }
            guard case .number(let height)? = canvas["height"], case .number(let text)? = canvas["text"], let things = list("things", in: canvas),
                  (100...20_000).contains(height), (8...100).contains(text) else { return nil }
            self = .canvas(v: v, part: part, of: of, Paper(height: height, text: text, things: things))
        case .text("draw"):
            guard let n = number("n"), let changes = list("changes", in: fields) else { return nil }
            self = .draw(n: n, changes)
        case .text("drawn"):
            guard let v = number("v"), let changes = list("changes", in: fields) else { return nil }
            guard case .text(let by)? = fields["by"] else { return nil }
            self = .drawn(v: v, by: .init(rawValue: by), n: number("n"), changes)
        default: return nil
        }
    }
}

extension RemoteTalkJSON {
    /// What JSONSerialization read, which is much faster than a decoder.
    init(object: Any) {
        switch object {
        case let text as String: self = .text(text)
        case let number as NSNumber: self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .flag(number.boolValue) : .number(number.doubleValue)
        case let list as [Any]: self = .list(list.map(RemoteTalkJSON.init(object:)))
        case let fields as [String: Any]: self = .fields(fields.mapValues(RemoteTalkJSON.init(object:)))
        default: self = .nothing
        }
    }

    /// As the canvas's rules read it.
    var object: Any {
        switch self {
        case .nothing: NSNull()
        case .flag(let flag): flag
        case .number(let number): number
        case .text(let text): text
        case .list(let list): list.map(\.object)
        case .fields(let fields): fields.mapValues(\.object)
        }
    }
}

extension CanvasThing {
    /// As it goes to the others.
    var fields: [String: RemoteTalkJSON] {
        func number(_ value: CGFloat?) -> RemoteTalkJSON? { value.map { .number(Double($0)) } }
        func place(_ point: CGPoint) -> RemoteTalkJSON { .list([.number(Double(point.x)), .number(Double(point.y))]) }
        func end(_ end: End?) -> RemoteTalkJSON? {
            switch end {
            case .at(let point): place(point)
            case .on(let id): .text(id)
            case nil: nil
            }
        }
        var fields: [String: RemoteTalkJSON] = ["id": .text(id), "kind": .text(kind.rawValue), "by": .text(by.rawValue)]
        (fields["x"], fields["y"], fields["w"], fields["h"], fields["size"]) = (number(x), number(y), number(w), number(h), number(size))
        fields["points"] = points.map { .list(fewer($0).map(place)) }
        (fields["from"], fields["to"]) = (end(from), end(to))
        fields["words"] = words.map(RemoteTalkJSON.text)
        fields["ink"] = (ink?.rawValue).map(RemoteTalkJSON.text)
        fields["wide"] = (wide?.rawValue).map(RemoteTalkJSON.text)
        fields["dash"] = (dash?.rawValue).map(RemoteTalkJSON.text)
        fields["form"] = (form?.rawValue).map(RemoteTalkJSON.text)
        return fields
    }

    /// The owner's own lines may have more points than the rules allow.
    private func fewer(_ points: [CGPoint]) -> [CGPoint] {
        var far: CGFloat = 1, points = points
        while points.count > CanvasSheet.mostPoints { (points, far) = (CanvasSheet.thin(points, far), far * 1.6) }
        return points
    }
}

extension CanvasSheet {
    init(_ paper: CanvasMessage.Paper) { self.init(height: paper.height, text: paper.text, reading: paper.things.map(\.object)) }

    /// The same as others have it.
    var given: CanvasSheet { CanvasSheet(.init(height: height, text: text, things: things.map { .fields($0.fields) })) }

    func isSame(as other: CanvasSheet) -> Bool { things == other.things && height == other.height && text == other.text }

    /// What somebody has to do to get from one to the other, and whether that is all.
    static func changes(from old: CanvasSheet, to new: CanvasSheet, by maker: CanvasThing.Maker) -> (changes: [RemoteTalkJSON], isAll: Bool) {
        var sheet = old, changes: [RemoteTalkJSON] = []
        func take(_ fields: [String: RemoteTalkJSON]) {
            let change = RemoteTalkJSON.fields(fields)
            if !sheet.draw([change.object], by: maker, at: nil).isEmpty { changes.append(change) }
        }
        let kept = Set(new.things.map(\.id))
        for thing in old.things where !kept.contains(thing.id) { take(["do": .text("remove"), "id": .text(thing.id)]) }
        let there = Dictionary(sheet.things.map { ($0.id, $0) }) { first, _ in first }
        for thing in new.things where there[thing.id] != thing {
            var fields = thing.fields
            fields["by"] = nil
            if let was = there[thing.id]?.fields {
                fields = fields.filter { was[$0.key] != $0.value }
                for name in was.keys where name != "by" && thing.fields[name] == nil { fields[name] = .nothing }
                (fields["do"], fields["id"]) = (.text("change"), .text(thing.id))
            } else { fields["do"] = .text("add") }
            take(fields)
        }
        return (changes, sheet.isSame(as: new))
    }

    /// Its things in parts that fit in a message. At least one.
    var parts: [CanvasMessage.Paper] {
        let encoder = JSONEncoder()
        var parts = [CanvasMessage.Paper(height: height, text: text, things: [])], size = 0
        for thing in things {
            let json = RemoteTalkJSON.fields(thing.fields), more = ((try? encoder.encode(json).count) ?? 0) + 1
            if size > 0, size + more > CanvasMessage.most - 200 {
                parts.append(.init(height: height, text: text, things: []))
                size = 0
            }
            parts[parts.count - 1].things.append(json)
            size += more
        }
        return parts
    }
}

/// A session's canvas on the device that keeps it. It checks what the others draw, numbers every change and gives it to all.
final class CanvasKeeper {
    /// So long between two answers with all of it.
    static let pause: TimeInterval = 1
    /// So long until it tries again.
    static let again: TimeInterval = 5

    /// Somebody else, or an AI, drew this thing.
    var drew: (CanvasThing.Maker, String) -> Void = { _, _ in }

    private var place: RemoteRoomLive
    private let line: CanvasWire
    private let now: () -> Date
    /// This device's canvas, and what puts somebody's changes on it as far as the rules allow.
    private let sheet: () -> CanvasSheet
    private let draw: ([Any], CanvasThing.Maker) -> [[String: Any]]
    /// What the others have.
    private var given: CanvasSheet
    /// Always higher than one from before a restart.
    private var v: Int
    private var isIn = false
    /// All of it has to go out.
    private var isOwed = false
    private var next = Date.distantPast

    /// `last`: the newest number of the device that kept it before.
    init(_ place: RemoteRoomLive, line: CanvasWire, after last: Int? = nil, sheet: @escaping () -> CanvasSheet,
         draw: @escaping ([Any], CanvasThing.Maker) -> [[String: Any]], now: @escaping () -> Date = Date.init) {
        (self.place, self.line, self.sheet, self.draw, self.now) = (place, line, sheet, draw, now)
        (given, v) = (sheet().given, max(Int(now().timeIntervalSince1970 * 1000), (last ?? 0) + 1))
        line.isIn = { [weak self] in
            self?.isIn = true
            self?.give()
        }
        line.failed = { [weak self] in
            guard let self else { return }
            (isOwed, next) = (true, self.now().addingTimeInterval(Self.again))
        }
        line.heard = { [weak self] uid, data in if uid != place.uid { self?.heard(CanvasMessage(data), from: uid) } }
        line.join(place)
    }

    /// With a new token or another device of the owner's, or in another channel once somebody was taken out.
    func go(to new: RemoteRoomLive) {
        let old = place
        place = new
        if new.channel != old.channel {
            isIn = false
            line.join(new)
        } else if new.token != old.token { line.renew(new.token) }
    }

    /// Nobody else has it any more.
    func end() {
        v += 1
        if isIn { line.send(CanvasMessage.canvas(v: v, part: 1, of: 1, nil).data) }
        line.leave()
    }

    /// Something was done on this device's canvas.
    func changed(by maker: CanvasThing.Maker) {
        let new = sheet().given
        guard !new.isSame(as: given) else { return }
        let (changes, isAll) = CanvasSheet.changes(from: given, to: new, by: maker)
        given = new
        v += 1
        if maker != .owner { tell(maker, changes) }
        guard isIn else { return }
        let message = CanvasMessage.drawn(v: v, by: maker, n: nil, changes).data
        if isAll, changes.count <= CanvasSheet.mostChanges, message.count <= CanvasMessage.most { line.send(message) } else { give() }
    }

    /// Once a second.
    func tick() { if isIn, isOwed, now() >= next { give() } }

    private func heard(_ message: CanvasMessage?, from uid: UInt32) {
        switch message {
        case .sync:
            isOwed = true
            tick()
        case .draw(let n, let changes):
            let by = place.owners.contains(uid) ? CanvasThing.Maker.owner : .guest(uid)
            let taken = draw(changes.map(\.object), by)
            _ = given.draw(taken, by: by, at: nil)
            v += 1
            let all = taken.map(RemoteTalkJSON.init(object:))
            line.send(CanvasMessage.drawn(v: v, by: by, n: n, all).data)
            tell(by, all)
        // Only this device gives these.
        case .canvas, .drawn, nil: break
        }
    }

    private func tell(_ maker: CanvasThing.Maker, _ changes: [RemoteTalkJSON]) { if let id = CanvasMessage.newest(changes) { drew(maker, id) } }

    private func give() {
        (isOwed, next) = (false, now().addingTimeInterval(Self.pause))
        let parts = given.parts
        for (index, part) in parts.enumerated() { line.send(CanvasMessage.canvas(v: v, part: index + 1, of: parts.count, part).data) }
    }
}

/// A session's canvas on any other device: the last one the keeper gave, with this device's open changes on top.
final class CanvasFollower {
    /// So long without what it waits for, and it asks for all of it.
    static let patience: TimeInterval = 5
    static let mostParts = 200

    /// Nil while there is none, or while it isn't here yet.
    private(set) var sheet: CanvasSheet?
    /// `sheet` is another one.
    var changed: () -> Void = {}
    /// Somebody else drew this thing.
    var drew: (CanvasThing.Maker, String) -> Void = { _, _ in }

    private var place: RemoteRoomLive
    private let me: CanvasThing.Maker
    private let line: CanvasWire
    private let now: () -> Date
    /// The keeper's canvas as of change `v`.
    private var base: CanvasSheet?
    private var v: Int? { didSet { last = max(last ?? 0, v ?? 0) } }
    /// The highest number so far, of whatever keeper.
    private(set) var last: Int?
    /// No device of the owner's is in, so nobody takes what is drawn.
    var isAlone: Bool { place.keeper == nil }
    private var parts: (v: Int, of: Int, there: [Int: CanvasMessage.Paper])?
    private struct Drawn { let by: CanvasThing.Maker, n: Int?, changes: [RemoteTalkJSON] }
    /// Changes that came before the one that is next.
    private var later: [Int: Drawn] = [:]
    private struct Open { let n: Int, changes: [RemoteTalkJSON]; var since: Date }
    private var open: [Open] = []
    /// No two devices of the owner's use the same ones.
    private var n = Int.random(in: 1...1_000_000_000)
    private var isIn = false
    private var asked = Date.distantPast

    init(_ place: RemoteRoomLive, line: CanvasWire, now: @escaping () -> Date = Date.init) {
        (self.place, me, self.line, self.now) = (place, place.owners.contains(place.uid) ? .owner : .guest(place.uid), line, now)
        line.isIn = { [weak self] in
            self?.isIn = true
            self?.ask()
        }
        line.heard = { [weak self] uid, data in
            guard let self, uid == self.place.keeper, let message = CanvasMessage(data) else { return }
            heard(message)
        }
        line.join(place)
    }

    /// With a new token, in another channel, or another device keeps it. Its numbers begin anew.
    func go(to new: RemoteRoomLive) {
        let old = place
        place = new
        if new.channel != old.channel || new.keeper != old.keeper { (v, parts, later) = (nil, nil, [:]) }
        if new.channel != old.channel {
            isIn = false
            return line.join(new)
        }
        if new.token != old.token { line.renew(new.token) }
        if new.keeper != old.keeper { ask() }
    }

    func end() { line.leave() }

    /// What was done here. It shows at once, and what breaks a rule doesn't.
    func change(to new: CanvasSheet) {
        guard let sheet else { return }
        var changes = CanvasSheet.changes(from: sheet, to: new, by: me).changes
        while !changes.isEmpty {
            var some = Array(changes.prefix(CanvasSheet.mostChanges))
            while some.count > 1, CanvasMessage.draw(n: n, some).data.count > CanvasMessage.most { some.removeLast(some.count / 2) }
            changes.removeFirst(some.count)
            n += 1
            open.append(Open(n: n, changes: some, since: now()))
            line.send(CanvasMessage.draw(n: n, some).data)
        }
        show()
    }

    /// Once a second.
    func tick() {
        guard now().timeIntervalSince(asked) >= Self.patience || !later.isEmpty && now().timeIntervalSince(asked) >= 1 else { return }
        if v == nil || !later.isEmpty || parts != nil || open.contains(where: { now().timeIntervalSince($0.since) >= Self.patience }) { ask() }
    }

    /// Nobody answers while no device of the owner's is in.
    private func ask() {
        guard isIn, place.keeper != nil else { return }
        asked = now()
        line.send(CanvasMessage.sync.data)
    }

    private func heard(_ message: CanvasMessage) {
        switch message {
        case .canvas(let new, let part, let of, let paper):
            guard new >= v ?? new, new >= parts?.v ?? new, of <= Self.mostParts else { return }
            guard let paper else { return take(nil, as: new) }
            if parts?.v != new || parts?.of != of { parts = (new, of, [:]) }
            parts?.there[part] = paper
            guard let all = parts?.there, all.count == of else { return }
            take(CanvasSheet(.init(height: paper.height, text: paper.text, things: (1...of).flatMap { all[$0]?.things ?? [] })), as: new)
        case .drawn(let new, let by, let number, let changes):
            let drawn = Drawn(by: by, n: number, changes: changes)
            if let v, new <= v { close(drawn) } else {
                later[new] = drawn
                catchUp()
            }
            show()
        // A new keeper without a canvas asks the owner's other device.
        case .sync where me == .owner:
            guard let base, let last else { return }
            for (index, part) in base.parts.enumerated() { line.send(CanvasMessage.canvas(v: last, part: index + 1, of: base.parts.count, part).data) }
        case .sync, .draw: break
        }
    }

    private func take(_ sheet: CanvasSheet?, as new: Int) {
        (base, v, parts, later) = (sheet, new, nil, later.filter { $0.key > new })
        catchUp()
        if base == nil { open = [] }
        open.removeAll { isThere($0.changes) }
        for index in open.indices {
            open[index].since = now()
            line.send(CanvasMessage.draw(n: open[index].n, open[index].changes).data)
        }
        show()
    }

    /// Takes every change whose turn it is.
    private func catchUp() {
        while let v, let drawn = later.removeValue(forKey: v + 1) {
            self.v = v + 1
            close(drawn)
            _ = base?.draw(drawn.changes.map(\.object), by: drawn.by, at: nil)
            if drawn.by != me, let id = CanvasMessage.newest(drawn.changes) { drew(drawn.by, id) }
        }
    }

    /// The keeper has seen this one of this device's.
    private func close(_ drawn: Drawn) { if drawn.by == me, let n = drawn.n { open.removeAll { $0.n == n } } }

    /// The keeper's canvas has them already.
    private func isThere(_ changes: [RemoteTalkJSON]) -> Bool {
        guard let base else { return false }
        return changes.allSatisfy { change in
            guard case .fields(let fields) = change, case .text(let id)? = fields["id"] else { return true }
            let there = base[id]
            switch fields["do"] {
            case .text("add"): return there != nil
            case .text("remove"): return there == nil
            default:
                var sheet = base
                _ = sheet.draw([change.object], by: me, at: nil)
                return there != nil && sheet[id] == there
            }
        }
    }

    private func show() {
        sheet = base
        for one in open { _ = sheet?.draw(one.changes.map(\.object), by: me, at: nil) }
        changed()
    }
}

extension CanvasMessage {
    /// The thing that was added or changed last.
    static func newest(_ changes: [RemoteTalkJSON]) -> String? {
        for case .fields(let fields) in changes.reversed() where fields["do"] != .text("remove") { if case .text(let id)? = fields["id"] { return id } }
        return nil
    }
}

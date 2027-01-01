import AstationRemote
import XCTest
@testable import Menubar

/// Agora's Signaling, made up. It can lose what is sent, bring it late, in another order and twice.
final class MadeUpSignaling {
    final class Wire: CanvasWire {
        var heard: (UInt32, Data) -> Void = { _, _ in }, isIn: () -> Void = {}, failed: () -> Void = {}, refused: (Bool) -> Void = { _ in }
        var isUp = true { didSet { if isUp, place != nil { isIn() } } }
        private(set) var place: RemoteRoomLive?
        private unowned let net: MadeUpSignaling
        init(_ net: MadeUpSignaling) { self.net = net }
        func join(_ place: RemoteRoomLive) {
            self.place = place
            net.later(0.1) { [weak self] in if self?.isUp == true, self?.place == place { self?.isIn() } }
        }
        func renew(_ token: String) { place?.token = token }
        func send(_ message: Data) {
            guard isUp else { return net.later(0.1) { [weak self] in self?.failed() } }
            if let place { net.send(message, from: place) }
        }
        func leave() { place = nil }
    }

    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var sent: [CanvasMessage] = []
    private(set) var largest = 0
    var ticks: [() -> Void] = []
    /// What part is lost, and what part comes twice.
    var lost = 0.0, twice = 0.0, delay = 0.01...0.03
    /// The next messages that nobody hears.
    var drops = 0
    var random = Seeded(seed: 1)
    private(set) var wires: [Wire] = []
    private var queue: [(at: Date, order: Int, run: () -> Void)] = [], order = 0, nextTick = Date(timeIntervalSince1970: 1_800_000_001)

    func wire() -> Wire { wires.append(Wire(self)); return wires.last! }

    func later(_ seconds: Double, _ run: @escaping () -> Void) {
        order += 1
        queue.append((now.addingTimeInterval(seconds), order, run))
    }

    func send(_ message: Data, from place: RemoteRoomLive) {
        sent.append(CanvasMessage(message)!)
        largest = max(largest, message.count)
        if drops > 0 { drops -= 1; return }
        for wire in wires where wire.place?.channel == place.channel && wire.place?.key == place.key && wire.place?.uid != place.uid {
            for _ in 0..<(Double.random(in: 0..<1, using: &random) < twice ? 2 : 1) where Double.random(in: 0..<1, using: &random) >= lost {
                later(Double.random(in: delay, using: &random)) { [weak wire] in if wire?.isUp == true, wire?.place?.channel == place.channel { wire?.heard(place.uid, message) } }
            }
        }
    }

    func run(_ seconds: Double) {
        let end = now.addingTimeInterval(seconds)
        while true {
            let next = queue.indices.min { (queue[$0].at, queue[$0].order) < (queue[$1].at, queue[$1].order) }
            let at = min(next.map { queue[$0].at } ?? nextTick, nextTick)
            guard at <= end else { break }
            now = max(now, at)
            if let next, queue[next].at <= nextTick { queue.remove(at: next).run() } else { nextTick.addTimeInterval(1); ticks.forEach { $0() } }
        }
        now = end
    }

    func forget() { sent = [] }
}

struct Seeded: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The canvas of a session on several devices, without Agora.
final class CanvasSessionTests: XCTestCase {
    private typealias Change = [String: Any]
    /// The keeper's device.
    private final class Owner {
        var sheet = CanvasSheet(things: [], height: 650)
        private(set) var keeper: CanvasKeeper!
        var drew: [String] = []
        init(_ place: RemoteRoomLive, _ net: MadeUpSignaling, _ wire: CanvasWire, _ sheet: CanvasSheet? = nil) {
            if let sheet { self.sheet = sheet }
            keeper = CanvasKeeper(place, line: wire, sheet: { [unowned self] in self.sheet }, draw: { [unowned self] in self.sheet.draw($0, by: $1, at: 5) }, now: { net.now })
            keeper.drew = { [unowned self] in drew.append("\($0.rawValue) \($1)") }
            net.ticks.append { [weak self] in self?.keeper.tick() }
        }
        /// Something is done on this device.
        func does(_ changes: [Change], _ maker: CanvasThing.Maker = .owner) {
            _ = sheet.draw(changes, by: maker, at: 5)
            keeper.changed(by: maker)
        }
    }

    private var net = MadeUpSignaling()
    override func setUp() { net = MadeUpSignaling() }

    private func place(_ uid: UInt32, epoch: Int = 1, keeper: UInt32? = 1201, token: String = "t") -> RemoteRoomLive {
        .init(appID: "app", uid: uid, channel: "c\(epoch)", key: "k\(epoch)", token: token, keeper: keeper, owners: [1201, 1202])
    }
    private func guest(_ uid: UInt32, _ wire: MadeUpSignaling.Wire? = nil) -> CanvasFollower {
        let guest = CanvasFollower(place(uid), line: wire ?? net.wire(), now: { [net] in net.now })
        net.ticks.append { [weak guest] in guest?.tick() }
        return guest
    }
    private func box(_ id: String, _ x: Double = 100) -> Change { ["do": "add", "id": id, "kind": "box", "x": x, "y": 100, "w": 100, "h": 80] }
    /// What a person does on their device.
    private func does(_ guest: CanvasFollower, _ maker: CanvasThing.Maker, _ changes: Change...) {
        var sheet = guest.sheet!
        _ = sheet.draw(changes, by: maker, at: 5)
        guest.change(to: sheet)
    }
    private func ids(_ sheet: CanvasSheet?) -> [String]? { sheet?.things.map(\.id) }

    private func assertSame(_ owner: Owner, _ guests: [CanvasFollower], _ name: String = "", line: UInt = #line) {
        for guest in guests {
            guard let sheet = guest.sheet else { XCTFail("no canvas \(name)", line: line); continue }
            XCTAssertEqual(ids(sheet), ids(owner.sheet), name, line: line)
            XCTAssertTrue(sheet.isSame(as: owner.sheet.given), name, line: line)
        }
    }

    func testMessagesAsTheContractHasThem() throws {
        func object(_ message: CanvasMessage) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: message.data) as? NSDictionary) }
        let box = RemoteTalkJSON.fields(["id": .text("1301-1"), "x": .number(12.3)])
        for (message, json) in [
            (CanvasMessage.sync, #"{"op":"sync"}"#),
            (.canvas(v: 41, part: 1, of: 3, .init(height: 690.5, text: 22, things: [box])),
                #"{"op":"canvas","v":41,"part":1,"of":3,"canvas":{"height":690.5,"text":22,"things":[{"id":"1301-1","x":12.3}]}}"#),
            (.canvas(v: 42, part: 1, of: 1, nil), #"{"op":"canvas","v":42,"part":1,"of":1,"canvas":null}"#),
            (.draw(n: 7, [box]), #"{"op":"draw","n":7,"changes":[{"id":"1301-1","x":12.3}]}"#),
            (.drawn(v: 1_800_000_000_042, by: .guest(1301), n: 7, []), #"{"op":"drawn","v":1800000000042,"by":"1301","n":7,"changes":[]}"#),
            (.drawn(v: 43, by: .voice, n: nil, [box]), #"{"op":"drawn","v":43,"by":"voice","changes":[{"id":"1301-1","x":12.3}]}"#),
        ] {
            XCTAssertEqual(try object(message), try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary, json)
            XCTAssertEqual(CanvasMessage(Data(json.utf8)), message, json)
        }
        let text = String(decoding: CanvasMessage.drawn(v: 1_800_000_000_042, by: .voice, n: nil, [box]).data, as: UTF8.self)
        XCTAssertTrue(text.contains("1800000000042,") || text.contains("1800000000042}"), text)
        XCTAssertTrue(text.contains("12.3}") || text.contains("12.3,"), text)
        for json in ["", "[]", #"{"op":"canvas","v":1,"part":2,"of":1,"canvas":null}"#, #"{"op":"canvas","v":1,"part":1,"of":1}"#, #"{"op":"canvas","v":1,"part":1,"of":0,"canvas":null}"#,
                     #"{"op":"canvas","v":1,"part":1,"of":1,"canvas":{"height":1e9,"text":22,"things":[]}}"#, #"{"op":"drawn","v":1.5,"by":"1301","changes":[]}"#, #"{"op":"drawn","v":1,"by":1301,"changes":[]}"#, #"{"op":"draw","n":1}"#] {
            XCTAssertNil(CanvasMessage(Data(json.utf8)), json)
        }
    }

    func testEverybodyDrawsOnOneCanvas() {
        let owner = Owner(place(1201), net, net.wire())
        owner.does([box("1")])
        let tom = guest(1301), mina = guest(1302)
        XCTAssertNil(tom.sheet, "nothing yet")
        var seen: [String] = []
        mina.drew = { seen.append("\($0.rawValue) \($1)") }
        net.run(3)
        assertSame(owner, [tom, mina], "as it was")
        net.forget()

        does(tom, .guest(1301), box("1301-a", 300), ["do": "add", "id": "1301-b", "kind": "arrow", "from": "1301-a", "to": "1", "words": "Bigger?"])
        XCTAssertEqual(ids(tom.sheet), ["1", "1301-a", "1301-b"], "at once")
        owner.does([box("2", 500)])
        XCTAssertEqual(ids(mina.sheet), ["1"])
        net.run(1)
        XCTAssertEqual(ids(owner.sheet), ["1", "2", "1301-a", "1301-b"], "in the keeper’s order")
        assertSame(owner, [tom, mina])

        owner.does([box("w1", 700)], .voice)
        owner.does([["do": "change", "id": "1301-a", "ink": "red"], ["do": "remove", "id": "1"]])
        does(mina, .guest(1302), ["do": "add", "id": "1302-a", "kind": "line", "points": [[1, 1], [40, 60.04]]])
        net.run(1)
        assertSame(owner, [tom, mina])
        XCTAssertEqual(tom.sheet?["1301-a"]?.ink, .red)
        XCTAssertEqual(tom.sheet?["1301-a"]?.by, .guest(1301), "whoever changed it")
        XCTAssertEqual(tom.sheet?["w1"]?.shownInk, .purple)
        XCTAssertEqual(owner.drew, ["1301 1301-b", "voice w1", "1302 1302-a"])
        XCTAssertEqual(seen, ["owner 2", "1301 1301-b", "voice w1", "owner 1301-a"])
        XCTAssertFalse(net.sent.contains { if case .canvas = $0 { true } else { false } }, "only the changes")

        owner.keeper.end()
        net.run(1)
        XCTAssertNil(tom.sheet, "Draw Alone takes it back")
    }

    func testAChangeAgainstTheRules() {
        let owner = Owner(place(1201), net, net.wire())
        owner.does([box("1")])
        let wire = net.wire(), tom = guest(1301, wire), mina = guest(1302)
        net.run(3)
        // An app without the rules.
        net.forget()
        wire.send(CanvasMessage.draw(n: 7, [.fields(["do": .text("remove"), "id": .text("1")]), .fields(["do": .text("add"), "id": .text("1302-9"), "kind": .text("line")])]).data)
        net.run(1)
        XCTAssertEqual(ids(owner.sheet), ["1"])
        guard case .drawn(_, .guest(1301), 7, []) = net.sent.last else { return XCTFail("each draw gets its answer: \(net.sent)") }
        // Only the keeper says what there is.
        wire.send(CanvasMessage.drawn(v: 9_000_000_000_000, by: .owner, n: nil, [.fields(["do": .text("remove"), "id": .text("1")])]).data)
        wire.send(CanvasMessage.canvas(v: 9_000_000_000_000, part: 1, of: 1, nil).data)
        net.run(1)
        assertSame(owner, [tom, mina])
        // The owner took the thing away before Tom's change arrived.
        does(tom, .guest(1301), box("1301-a"))
        net.run(1)
        owner.does([["do": "remove", "id": "1301-a"]])
        does(tom, .guest(1301), ["do": "change", "id": "1301-a", "x": 200])
        XCTAssertEqual(ids(tom.sheet), ["1", "1301-a"])
        net.run(1)
        XCTAssertEqual(ids(tom.sheet), ["1"])
        assertSame(owner, [tom, mina])
    }

    func testAGapInTheNumbers() {
        let owner = Owner(place(1201), net, net.wire()), tom = guest(1301)
        net.run(1)
        net.drops = 1
        owner.does([box("1")])
        owner.does([box("2", 300)])
        net.forget()
        net.run(0.05)
        XCTAssertEqual(ids(tom.sheet), [], "the second one waits for the first")
        net.run(2)
        assertSame(owner, [tom])
        XCTAssertEqual(net.sent.filter { $0 == .sync }.count, 1)
        // Late, but not lost: nobody asks.
        net.forget()
        net.delay = 0.01...0.3
        for number in 3..<12 { owner.does([box(String(number), 300 + Double(number))]) }
        net.run(3)
        assertSame(owner, [tom])
        XCTAssertLessThanOrEqual(net.sent.filter { $0 == .sync }.count, 1)
        // Its own change is lost on the way, then the answer.
        net.delay = 0.01...0.03
        for drops in 1...2 {
            net.drops = drops == 1 ? 1 : 0
            does(tom, .guest(1301), box("1301-\(drops)"))
            if drops == 2 { net.run(0.005); net.drops = 1 }
            net.run(20)
            assertSame(owner, [tom], "\(drops)")
            XCTAssertNotNil(owner.sheet["1301-\(drops)"])
        }
        net.forget()
        net.run(60)
        XCTAssertEqual(net.sent, [], "quiet when nothing is missing")
    }

    func testTheKeeperIsAway() {
        let wire = net.wire(), owner = Owner(place(1201), net, wire), tom = guest(1301), mina = guest(1302)
        owner.does([box("1")])
        net.run(1)
        wire.isUp = false
        does(tom, .guest(1301), box("1301-a", 300))
        does(tom, .guest(1301), ["do": "change", "id": "1301-a", "ink": "green"])
        owner.does([box("2", 500)])
        net.run(30)
        XCTAssertEqual(tom.sheet?["1301-a"]?.ink, .green, "its own stay in sight")
        XCTAssertEqual(ids(mina.sheet), ["1"])
        XCTAssertLessThan(net.sent.filter { $0 == .sync }.count, 12)
        wire.isUp = true
        net.run(8)
        assertSame(owner, [tom, mina])
        XCTAssertEqual(Set(ids(owner.sheet)!), ["1", "2", "1301-a"])
        XCTAssertEqual(owner.sheet["1301-a"]?.ink, .green)

        // The app starts again: with the canvas it saved, and numbers that go on.
        let saved = owner.sheet
        wire.leave()
        does(mina, .guest(1302), box("1302-a", 700))
        net.run(10)
        let again = Owner(place(1201), net, net.wire(), saved)
        net.run(10)
        assertSame(again, [tom, mina])
        XCTAssertNotNil(again.sheet["1302-a"])
    }

    func testAnEpochLater() {
        let owner = Owner(place(1201), net, net.wire()), tom = guest(1301), minas = net.wire(), mina = guest(1302, minas)
        net.run(1)
        does(tom, .guest(1301), box("1301-a"))
        net.run(1)
        // Tom was taken out. Everybody else goes to another channel, not at the same moment.
        mina.go(to: place(1302, epoch: 2))
        does(mina, .guest(1302), box("1302-a", 300))
        XCTAssertEqual(ids(mina.sheet), ["1301-a", "1302-a"], "nothing goes from her sight")
        net.run(7)
        owner.keeper.go(to: place(1201, epoch: 2))
        owner.does([box("1", 500)])
        net.run(10)
        assertSame(owner, [mina])
        XCTAssertNotNil(owner.sheet["1302-a"])
        XCTAssertNil(tom.sheet?["1302-a"])
        // The owner's other device keeps it from now on, with numbers of its own.
        let other = Owner(place(1202, epoch: 2, keeper: 1202), net, net.wire(), owner.sheet)
        mina.go(to: place(1302, epoch: 2, keeper: 1202))
        other.does([box("9", 700)])
        net.run(2)
        assertSame(other, [mina])
        // No device of the owner's is in. Nobody asks for what nobody can answer.
        net.forget()
        net.drops = 1
        mina.go(to: place(1302, epoch: 2, keeper: nil))
        does(mina, .guest(1302), box("1302-b", 500))
        net.run(30)
        XCTAssertEqual(net.sent.count, 1)
        XCTAssertNotNil(mina.sheet?["1302-b"], "it waits, and stays in sight")
        mina.go(to: place(1302, epoch: 2, keeper: 1202))
        net.run(2)
        assertSame(other, [mina])
        // Only a new token.
        net.forget()
        mina.go(to: place(1302, epoch: 2, keeper: 1202, token: "t2"))
        XCTAssertEqual(minas.place?.token, "t2")
        net.run(10)
        XCTAssertEqual(net.sent, [])
    }

    func testTheOwnersOtherDevice() {
        let owner = Owner(place(1201), net, net.wire())
        owner.does([box("1")])
        let phone = CanvasFollower(place(1202), line: net.wire(), now: { [net] in net.now }), tom = guest(1301)
        net.run(1)
        does(tom, .guest(1301), box("1301-a", 300))
        net.run(1)
        does(phone, .owner, ["do": "remove", "id": "1301-a"], box("o1202-a", 500))
        net.run(1)
        XCTAssertEqual(ids(owner.sheet), ["1", "o1202-a"], "the owner may do everything")
        assertSame(owner, [phone, tom])
        XCTAssertEqual(owner.sheet["o1202-a"]?.by, .owner)
    }

    func testABigCanvasInParts() {
        let owner = Owner(place(1201), net, net.wire())
        let lines = (0..<400).map { index in
            ["do": "add", "id": "l\(index)", "kind": "line", "points": (0..<60).map { [Double(index) + 0.3, Double($0) * 9.7] }] as Change
        }
        // More than 200 of one person's: the limit is for what comes from the others.
        owner.sheet = CanvasSheet(height: 650, text: 22, reading: lines.map { $0.merging(["by": "owner"]) { $1 } })
        XCTAssertEqual(owner.sheet.things.count, 400)
        owner.keeper.changed(by: .owner)
        net.delay = 0.01...0.5
        let tom = guest(1301), mina = guest(1302)
        net.run(3)
        assertSame(owner, [tom, mina])
        let parts = net.sent.compactMap { if case .canvas(_, _, let of, _) = $0 { of } else { nil } }
        XCTAssertGreaterThan(parts.max() ?? 0, 5)
        XCTAssertLessThanOrEqual(net.largest, CanvasMessage.most)
        // One more, which no guest could add.
        owner.sheet.things.append(CanvasThing(.words, id: "x"))
        (owner.sheet.things[400].x, owner.sheet.things[400].y, owner.sheet.things[400].words) = (1, 1, "One more")
        owner.keeper.changed(by: .owner)
        net.run(3)
        assertSame(owner, [tom, mina])
        // A line with more points than others take.
        var pen = CanvasThing(.line, id: "pen")
        pen.points = (0..<1500).map { CGPoint(x: Double($0) / 2, y: 300 + 200 * sin(Double($0) / 9)) }
        owner.sheet.things = [pen]
        owner.keeper.changed(by: .owner)
        net.run(3)
        XCTAssertGreaterThan(tom.sheet?["pen"]?.points?.count ?? 0, 100)
        assertSame(owner, [tom, mina])
    }

    func testStepsBackAndClear() {
        let owner = Owner(place(1201), net, net.wire()), tom = guest(1301)
        owner.does([box("1"), box("2", 300), ["do": "add", "id": "3", "kind": "arrow", "from": "1", "to": "2", "words": "calls", "wide": "thick", "dash": "dotted", "form": "elbow", "ink": "red"]])
        net.run(1)
        let before = owner.sheet
        net.forget()
        // Everything back to what is normal.
        for index in owner.sheet.things.indices { (owner.sheet.things[index].ink, owner.sheet.things[index].wide, owner.sheet.things[index].dash, owner.sheet.things[index].form, owner.sheet.things[index].words) = (nil, nil, nil, nil, nil) }
        owner.keeper.changed(by: .owner)
        net.run(1)
        assertSame(owner, [tom])
        guard case .drawn(_, .owner, nil, let changes)? = net.sent.first, changes.count == 1 else { return XCTFail("\(net.sent)") }
        // The lowest one goes and comes back under the others.
        owner.does([["do": "remove", "id": "1"]])
        net.run(1)
        assertSame(owner, [tom])
        owner.sheet = before
        owner.keeper.changed(by: .owner)
        net.run(1)
        assertSame(owner, [tom])
        // An arrow that lies under the thing it points to.
        owner.sheet.things.swapAt(1, 2)
        owner.keeper.changed(by: .owner)
        net.run(1)
        assertSame(owner, [tom])
        XCTAssertEqual(ids(tom.sheet), ["1", "3", "2"])
        owner.sheet.things = []
        owner.keeper.changed(by: .owner)
        net.run(1)
        assertSame(owner, [tom])
        // The paper gets higher.
        owner.sheet.height = 900
        owner.keeper.changed(by: .owner)
        net.run(1)
        XCTAssertEqual(tom.sheet?.height, 900)
    }

    func testMoreThanFiftyChangesAtOnce() {
        let owner = Owner(place(1201), net, net.wire()), tom = guest(1301)
        net.run(1)
        var sheet = tom.sheet!
        for number in 0..<3 { _ = sheet.draw((0..<40).map { box("1301-\(number * 40 + $0)", Double($0)) }, by: .guest(1301), at: 5) }
        net.forget()
        tom.change(to: sheet)
        XCTAssertEqual(net.sent.map { if case .draw(_, let changes) = $0 { changes.count } else { 0 } }, [50, 50, 20])
        net.run(1)
        assertSame(owner, [tom])
        XCTAssertEqual(owner.sheet.things.count, 120)
    }

    /// Everybody draws at once on a bad line. Once it is good again, all have the same.
    func testEverythingGoesWrong() {
        for seed in 1...40 {
            net = MadeUpSignaling()
            net.random = Seeded(seed: UInt64(seed))
            (net.lost, net.twice, net.delay) = (0.15, 0.1, 0.01...1.5)
            let wires = (0..<4).map { _ in net.wire() }, owner = Owner(place(1201), net, wires[0])
            let guests = (1...3).map { guest(1300 + UInt32($0), wires[$0]) }
            var random = Seeded(seed: UInt64(seed) + 1000), number = 0
            func change(_ sheet: CanvasSheet, _ me: CanvasThing.Maker, _ name: String) -> Change {
                number += 1
                let ids = sheet.things.map(\.id), mine = sheet.things.filter { $0.by == me || me == .owner }.map(\.id)
                switch (Int.random(in: 0..<9, using: &random), ids.randomElement(using: &random), mine.randomElement(using: &random)) {
                case (0...1, let end?, _): return ["do": "add", "id": name + String(number), "kind": "arrow", "from": end, "to": [500, 300], "words": "a\(number)"]
                case (2...4, _, let id?): return ["do": "change", "id": id, "x": Double(number % 800), "ink": ["red", "blue", "green"].randomElement(using: &random)!]
                case (5, _, let id?): return ["do": "remove", "id": id]
                default: return box(name + String(number), Double(number % 800))
                }
            }
            for _ in 0..<60 {
                net.run(Double.random(in: 0..<0.6, using: &random))
                if Int.random(in: 0..<25, using: &random) == 0 { let wire = wires.randomElement(using: &random)!; wire.isUp.toggle() }
                switch Int.random(in: 0..<6, using: &random) {
                case 0: owner.does([change(owner.sheet, .owner, "n")])
                case 1: owner.does([change(owner.sheet, .voice, "w")], .voice)
                default:
                    let index = Int.random(in: 0..<3, using: &random), me = CanvasThing.Maker.guest(1301 + UInt32(index))
                    if let sheet = guests[index].sheet { does(guests[index], me, change(sheet, me, me.rawValue + "-")) }
                }
            }
            for wire in wires where !wire.isUp { wire.isUp = true }
            (net.lost, net.twice, net.delay) = (0, 0, 0.01...0.05)
            // A change that everybody hears shows who has missed something.
            owner.does([box("last")])
            net.run(30)
            assertSame(owner, guests, "seed \(seed)")
            net.forget()
            net.run(30)
            XCTAssertEqual(net.sent, [], "seed \(seed): quiet")
        }
    }
}

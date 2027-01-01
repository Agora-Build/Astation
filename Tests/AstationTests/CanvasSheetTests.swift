import XCTest
@testable import Menubar

/// The cases that the phones have too. Text is half its size wide for each character in them.
final class CanvasSheetTests: XCTestCase {
    private typealias Fields = [String: Any]
    private static let cases: Fields = {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../mobile/test/canvas_cases.json")
        return (try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Fields) ?? [:]
    }()

    private func list(_ name: String) throws -> [Fields] { try XCTUnwrap(Self.cases[name] as? [Fields]) }

    private func thing(_ value: Any?) throws -> CanvasThing {
        try JSONDecoder().decode(CanvasThing.self, from: JSONSerialization.data(withJSONObject: XCTUnwrap(value)))
    }

    private func things(_ value: Any?) throws -> [CanvasThing] { try XCTUnwrap(value as? [Any]).map(thing) }

    private func sheet(_ things: Any?, text: CGFloat = 22, height: CGFloat = 650) throws -> CanvasSheet {
        CanvasSheet(things: try self.things(things), height: height, text: text) { CGFloat($0.utf16.count) * $1 / 2 }
    }

    private func number(_ value: Any?) throws -> CGFloat { CGFloat(try XCTUnwrap(value as? NSNumber).doubleValue) }

    private func json(_ thing: CanvasThing) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(thing)) }
    private func json(_ points: [CGPoint]) -> [[CGFloat]] { points.map { [$0.x, $0.y] } }

    /// Whether two pieces of JSON say the same. Numbers may differ a little.
    private func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil), (is NSNull, nil), (nil, is NSNull): return true
        case (let a as Fields, let b as Fields): return a.keys.sorted() == b.keys.sorted() && a.allSatisfy { same($0.value, b[$0.key]) }
        case (let a as [Any], let b as [Any]): return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
        case (let a as String, let b as String): return a == b
        case (let a as NSNumber, let b as NSNumber): return abs(a.doubleValue - b.doubleValue) <= 0.15
        default: return false
        }
    }

    private func check(_ made: Any?, _ expected: Any?, _ name: String, line: UInt = #line) {
        XCTAssertTrue(same(made, expected), "\(name)\nmade     \(made ?? "nothing")\nexpected \(expected ?? "nothing")", line: line)
    }

    func testRoutes() throws {
        let routes = try list("routes")
        XCTAssertEqual(routes.count, 94)
        for route in routes {
            let sheet = try sheet(route["things"], text: number(route["text"]), height: number(route["height"]))
            let arrow = try XCTUnwrap(sheet["3"]), made = sheet.route(arrow), rect = sheet.rect(arrow), name = try XCTUnwrap(route["name"] as? String)
            check(made.lines.map(json), route["lines"], name)
            check(made.heads.map { json(sheet.head($0, wide: arrow.wide)) }, route["heads"], name)
            check([made.mid.x, made.mid.y], route["mid"], name)
            check([rect.minX, rect.minY, rect.width, rect.height], route["rect"], name)
        }
    }

    func testBlocks() throws {
        let blocks = try list("blocks")
        XCTAssertEqual(blocks.count, 11)
        for block in blocks {
            var sheet = try sheet(Self.cases["things"])
            let made = sheet.take(try XCTUnwrap(block["block"] as? String), at: 5), name = try XCTUnwrap(block["name"] as? String)
            check(made.map { ["drawn": $0.drawn, "out": $0.out] }, block["result"], name)
            for index in sheet.things.indices { sheet.things[index].at = nil }
            check(try sheet.things.map(json), block["things"], name)
        }
    }

    func testTheVoiceDrawsBesideTheAgent() throws {
        let voice = try XCTUnwrap(Self.cases["voice"] as? Fields)
        var sheet = try sheet(voice["before"]), waiting: [Any] = [], made: [String] = []
        for change in try XCTUnwrap(voice["changes"] as? [Any]) {
            switch sheet.take(change, by: .voice, at: 5) {
            case .drawn: made.append("drawn")
            case .out: made.append("out")
            case .waits: made.append("wait"); waiting.append(change)
            }
        }
        XCTAssertEqual(made, voice["live"] as? [String])
        XCTAssertEqual(waiting.map { sheet.take($0, by: .voice, at: 5) == .drawn ? "drawn" : "out" }, voice["end"] as? [String])
        let takes = try XCTUnwrap(voice["agentTakes"] as? Fields), result = sheet.take(try XCTUnwrap(takes["block"] as? String), at: 5)
        check(result.map { ["drawn": $0.drawn, "out": $0.out] }, takes["result"], "what the agent may change")
        for index in sheet.things.indices { sheet.things[index].at = nil }
        check(try sheet.things.map(json), voice["things"], "things")
        check(try JSONSerialization.jsonObject(with: Data(sheet.list.utf8)), voice["list"], "list")
        check(try JSONSerialization.jsonObject(with: Data(sheet.list(for: .voice).utf8)), voice["listForTheVoice"], "the voice's list")
    }

    func testEverybodyInASession() throws {
        let people = try list("people")
        XCTAssertEqual(people.count, 8)
        for one in people {
            var sheet = try sheet(one["start"])
            let by = CanvasThing.Maker(rawValue: try XCTUnwrap(one["by"] as? String)), name = try XCTUnwrap(one["about"] as? String)
            let taken = sheet.draw(try XCTUnwrap(one["changes"] as? [Any]), by: by, at: 5)
            XCTAssertEqual(taken.compactMap { $0["id"] as? String }, one["taken"] as? [String], name)
            for index in sheet.things.indices { sheet.things[index].at = nil }
            check(try sheet.things.map(json), one["after"], name)
        }
    }

    func testAGuestsThings() throws {
        var sheet = try sheet([])
        XCTAssertEqual(sheet.draw([["do": "add", "id": "1301-a", "kind": "words", "x": 1, "y": 1, "words": "Hi"], "no change"], by: .guest(1301), at: 5).count, 1)
        XCTAssertEqual(sheet["1301-a"]?.shownInk, .black)
        XCTAssertTrue(sheet.list.contains(#""by":"a guest"}"#), sheet.list)
        XCTAssertTrue(sheet.draw([["do": "add", "id": "1301-b", "kind": "words", "x": 1, "y": 1, "words": "Hi"]], by: .voice, at: 5).isEmpty)
    }

    func testMovingResizingFindingAndRemoving() throws {
        let sheet = try sheet(Self.cases["things"])
        for move in try list("moves") {
            let by = try XCTUnwrap(move["by"] as? [NSNumber]), old = try XCTUnwrap(sheet[XCTUnwrap(move["id"] as? String)])
            check(try json(sheet.moved(old, by: by[0].doubleValue, by[1].doubleValue)), move["thing"], "\(move)")
        }
        for size in try list("sizes") {
            let corner = try XCTUnwrap(size["corner"] as? [Int]), to = try XCTUnwrap(size["to"] as? [NSNumber]), old = try XCTUnwrap(sheet[XCTUnwrap(size["id"] as? String)])
            let made = sheet.sized(old, (corner[0] == 1, corner[1] == 1), to: CGPoint(x: to[0].doubleValue, y: to[1].doubleValue))
            check(try json(made), size["thing"], "\(size)")
        }
        for place in try list("places") {
            let at = try XCTUnwrap(place["at"] as? [NSNumber])
            check(sheet.thing(at: CGPoint(x: at[0].doubleValue, y: at[1].doubleValue), try number(place["far"]))?.id, place["thing"], "\(place)")
        }
        let removed = try XCTUnwrap(Self.cases["removed"] as? Fields)
        var rest = sheet
        rest.remove(Set(try XCTUnwrap(removed["ids"] as? [String])))
        check(try rest.things.map(json), removed["things"], "removed")
    }

    func testLines() throws {
        let lines = try XCTUnwrap(Self.cases["lines"] as? Fields)
        func points(_ name: String) throws -> [CGPoint] {
            try XCTUnwrap(lines[name] as? [[NSNumber]]).map { CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) }
        }
        func parts(_ line: [CGPoint]) -> [[Any]] {
            CanvasSheet.smooth(line).map { part in
                switch part {
                case .move(let to): ["M", to.x, to.y]
                case .line(let to): ["L", to.x, to.y]
                case .curve(let turn, let to): ["Q", turn.x, turn.y, to.x, to.y]
                }
            }
        }
        check(json(CanvasSheet.thin(try points("pen"))), lines["thin"], "thin")
        check(json(CanvasSheet.few(try points("pen"))), lines["few"], "few")
        check(parts(try points("zig")), lines["smooth"], "smooth")
        check(parts([CGPoint(x: 5, y: 5)]), lines["dot"], "dot")
        for stroke in try list("strokes") {
            let sheet = try sheet([], text: number(stroke["text"]))
            check(sheet.stroke(.init(rawValue: try XCTUnwrap(stroke["wide"] as? String))), stroke["stroke"], "\(stroke)")
        }
    }

    func testTheListForTheAgent() throws {
        func read(_ list: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(list.utf8)) }
        let list = try sheet(Self.cases["things"]).list
        check(try read(list), Self.cases["list"], "list")
        XCTAssertTrue(list.hasPrefix(#"{"how to draw on this":"This is a canvas the owner drew on."#))
        XCTAssertTrue(list.contains(#"{"id":"2","kind":"box","x":500,"y":100,"w":180,"h":100,"words":"Host","by":"the owner"}"#), list)
        XCTAssertTrue(list.contains(#"{"id":"3","kind":"arrow","from":"1","to":"2","by":"the owner"}"#))

        let phone: Fields = ["id": "1", "kind": "box", "by": "owner", "x": 100.4, "y": 100.6, "w": 180, "h": 100, "ink": "red", "wide": "thin", "dash": "dashed"]
        check(try read(sheet([phone], text: 40, height: 1712.4).list), Self.cases["listOnAPhone"], "a phone's")

        let many = try XCTUnwrap(Self.cases["manyLines"] as? Fields), pen = try XCTUnwrap((Self.cases["lines"] as? Fields)?["pen"] as? [[NSNumber]])
        let lines = try (0..<(XCTUnwrap(many["count"] as? Int))).map { index -> Fields in
            ["id": String(index + 1), "kind": "line", "by": "owner", "points": pen.map { [$0[0].doubleValue + Double(index), $0[1].doubleValue + Double(index)] }]
        }
        let long = try sheet(lines, text: 40, height: 1700).list
        check((try read(long) as? Fields)?["things"].flatMap { ($0 as? [Any])?.first }, many["first"], "many lines")
        XCTAssertLessThan(long.utf8.count, try XCTUnwrap(many["bytesUnder"] as? Int))
    }
}

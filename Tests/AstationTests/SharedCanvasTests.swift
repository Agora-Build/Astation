import AgoraRtmKit
import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// The canvas of the discussion's chat, while guests draw on it, with everything but the Portal and Agora.
@MainActor
final class SharedCanvasTests: XCTestCase {
    private var pages: TalkPages!
    private var canvas: OpenCanvas { pages.controller.canvas }
    private var shared: SharedCanvas { pages.controller.sharedCanvas }
    private var net: MadeUpSignaling { pages.made.signaling }

    override func setUp() async throws { pages = try TalkPages() }
    override func tearDown() async throws { pages.close() }

    /// Lee and Tom are in the discussion about Portal, and its canvas is open.
    private func start() async throws {
        try await pages.start()
        canvas.room = NSSize(width: 760, height: 520)
        canvas.press(.box)
        pages.controller.openCanvas()
        pages.made.portal.join(1301, "Tom")
        pages.talk.addPeople()
        try await pages.until("the room") { self.pages.talk.guests.count == 1 }
    }

    private func drawTogether() async throws -> CanvasFollower {
        pages.talk.drawTogether()
        XCTAssertEqual(pages.talk.sharing, .starting)
        try await pages.until("the login") { self.shared.chat != nil }
        guard case .together(let live) = pages.talk.sharing else { throw AgentTalkChat.Refused() }
        let tom = CanvasFollower(.init(appID: live.appID, uid: 1301, channel: live.channel, key: live.key, token: "t", keeper: live.keeper, owners: live.owners),
            line: net.wire(), now: { [net] in net.now })
        net.run(1)
        return tom
    }

    private func draw(_ tom: CanvasFollower, _ id: String, _ x: Double) {
        var sheet = tom.sheet!
        _ = sheet.draw([["do": "add", "id": id, "kind": "circle", "x": x, "y": 40, "w": 80, "h": 60]], by: .guest(1301), at: 5)
        tom.change(to: sheet)
        net.run(1)
    }

    private func ids(_ tom: CanvasFollower) -> [String]? { tom.sheet?.things.map(\.id) }

    func testEverybodyDrawsUntilTheOwnerDrawsAlone() async throws {
        try await start()
        let height = canvas.sheet.height
        XCTAssertTrue(net.sent.isEmpty)
        let tom = try await drawTogether()
        XCTAssertEqual(ids(tom), ["1"])
        XCTAssertEqual(tom.sheet?.height, height)

        draw(tom, "1301-a", 300)
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "1301-a"])
        XCTAssertEqual(shared.newest, [.guest(1301): "1301-a"])
        XCTAssertEqual(pages.hub.earlierMessages.canvas(in: .init(pages.target(pages.agents[0]))).things.count, 2, "it is saved with the owner's")
        // A step back is about the owner's own steps.
        canvas.stepBack()
        net.run(1)
        XCTAssertEqual(ids(tom), ["1301-a"])
        canvas.stepForward()
        net.run(1)
        XCTAssertEqual(ids(tom), ["1", "1301-a"])
        pages.made.link.heard(.draw(call: "draw", changes: [.fields(["do": .text("add"), "kind": .text("words"), "id": .text("w1"), "x": .number(500), "y": .number(20), "words": .text("1. Lower")])]))
        net.run(1)
        XCTAssertEqual(ids(tom), ["1", "1301-a", "w1"])
        XCTAssertEqual(tom.sheet?["w1"]?.by, .voice)
        XCTAssertEqual(shared.newest[.voice], "w1")
        canvas.takeBack()
        net.run(1)
        XCTAssertEqual(ids(tom), ["1", "1301-a"])

        // The window's size is the owner's own matter.
        canvas.room = NSSize(width: 1200, height: 520)
        XCTAssertEqual(canvas.sheet.height, height)
        XCTAssertEqual(canvas.paper.height, 520)
        XCTAssertEqual(canvas.paper.width, 520 * 1000 / height, accuracy: 0.01)
        XCTAssertGreaterThan(canvas.paper.minX, 0)

        // On with it behind another page.
        try pages.click(pages.agents[1])
        XCTAssertNotEqual(canvas.chat, shared.chat)
        draw(tom, "1301-b", 500)
        canvas.press(.box)
        net.run(1)
        XCTAssertEqual(ids(tom), ["1", "1301-a", "1301-b"], "nothing of another chat's canvas")
        try pages.click(pages.agents[0])
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "1301-a", "1301-b"])
        canvas.clear()
        net.run(1)
        XCTAssertEqual(ids(tom), [])

        draw(tom, "1301-c", 100)
        pages.talk.drawAlone()
        net.run(1)
        XCTAssertNil(tom.sheet)
        XCTAssertNil(canvas.sharedHeight)
        XCTAssertEqual(shared.newest, [:])
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1301-c"], "it stays with everything on it")
        canvas.press(.box)
        net.forget()
        net.run(5)
        XCTAssertTrue(net.sent.allSatisfy { $0 == .sync })
    }

    func testAnotherChatAndTheEnd() async throws {
        try await start()
        let tom = try await drawTogether()
        pages.repos.add(pages.agents[1].session)
        try pages.load(pages.agents[1], "Atem is ready.")
        pages.talk.go(to: pages.talk.others[0])
        try await pages.until("it switched") { self.pages.talk.chatName == "Atem" }
        net.run(1)
        XCTAssertNil(tom.sheet, "the other chat’s canvas is the owner’s alone")
        XCTAssertNil(shared.chat)
        canvas.press(.circle)

        try await pages.until("the Portal") { self.pages.made.portal.asked.filter { $0 == "canvas" }.count == 2 }
        let again = try await drawTogether()
        XCTAssertEqual(again.sheet?.things.map(\.kind), [.circle])
        pages.controller.closeTalk()
        net.run(1)
        XCTAssertNil(again.sheet)
        XCTAssertNil(canvas.sharedHeight)
    }

    func testAPaperThatEveryoneFitsOn() {
        let canvas = OpenCanvas(store: pages.hub.earlierMessages)
        canvas.show(.init(host: "genie", session: "ses-x"))
        canvas.room = NSSize(width: 500, height: 500)
        canvas.sent("m", as: "r")
        canvas.room = NSSize(width: 1000, height: 400)
        XCTAssertEqual(canvas.sheet.height, 400)
        canvas.drawTogether()
        XCTAssertEqual(canvas.sheet.height, 1000, "what the agent was told")
        XCTAssertEqual(canvas.paper, NSRect(x: 300, y: 0, width: 400, height: 400))
        XCTAssertEqual(canvas.draw([["do": "add", "id": "1301-1", "kind": "box", "x": 10, "y": 900, "w": 50, "h": 50], ["do": "remove", "id": "9"]], by: .guest(1301)).count, 1)
        XCTAssertEqual(canvas.canvas.sent?.isChanged, true)
        XCTAssertFalse(canvas.canStepBack)
        canvas.drawAlone()
        XCTAssertGreaterThan(canvas.sheet.height, 900)
    }

    func testAgoraDoesntLetItIn() async throws {
        try await start()
        _ = try await drawTogether()
        XCTAssertFalse(shared.isRefused)
        net.wires[0].refused(true)
        XCTAssertTrue(shared.isRefused)
        XCTAssertNotNil(shared.chat, "it goes on trying")
        net.wires[0].refused(false)
        XCTAssertFalse(shared.isRefused)
        net.wires[0].refused(true)
        pages.talk.drawAlone()
        XCTAssertFalse(shared.isRefused)
        // Not for a lost network, or a token that has ended.
        XCTAssertEqual([-10012, -10015, -10009, -10011, -10025].map { AgoraRtmErrorCode(rawValue: $0).map(SignalingWire.isRefusal) }, [true, true, false, false, false])
    }

    func testTheContractsEncryption() throws {
        let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=", sealed = "e1.AQIDBAUGBwgJCgsMfsg1pc6u0vU1zABlbWrpXtLhWs6Gi9/nvI0exbE=", sync = CanvasMessage.sync.data
        XCTAssertEqual(String(decoding: sync, as: UTF8.self), #"{"op":"sync"}"#)
        XCTAssertEqual(SignalingWire.seal(sync, with: key, nonce: try .init(data: Data(1...12))), sealed)
        XCTAssertEqual(SignalingWire.open(sealed, with: key), sync)
        let one = try XCTUnwrap(SignalingWire.seal(sync, with: key)), other = try XCTUnwrap(SignalingWire.seal(sync, with: key))
        XCTAssertNotEqual(one, other, "each has an iv of its own")
        XCTAssertEqual(SignalingWire.open(one, with: key), sync)
        for text in [#"{"op":"sync"}"#, "", "e1.", "e1.AQID", "e2." + sealed.dropFirst(3), sealed.replacingOccurrences(of: "fsg1", with: "fsg2"), String(sealed.dropFirst(3))] {
            XCTAssertNil(SignalingWire.open(text, with: key), text)
        }
        XCTAssertNil(SignalingWire.open(sealed, with: Data(repeating: 7, count: 32).base64EncodedString()))
        XCTAssertNil(SignalingWire.seal(sync, with: "not a key"))
        XCTAssertLessThan(try XCTUnwrap(SignalingWire.seal(Data(repeating: 65, count: CanvasMessage.most), with: key)).utf8.count, 32 * 1024)
    }
}

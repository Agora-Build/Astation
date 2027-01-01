import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// Nothing here asks macOS for the screen.
@MainActor
final class TalkScreenTests: XCTestCase {
    private final class Chat: RemoteTalkChat {
        var context = RemoteTalkContext(agent: "Claude", chat: "Portal", group: nil, repo: nil, host: "Genie", status: "Ready", messages: [])
        let hasNews = false, approvals: Set<String> = []
        func send(_ text: String) throws -> String { "message" }
        func delivery(of message: String) -> RemoteTalkDelivery { .sending }
    }

    private var made = MadeUpTalk(), talk: ChatTalk!, live: RemoteTalk!, screen: TalkScreen!
    private let canvas = TalkScreenTests.window(7, "Canvas", "Astation", isOwn: true), page = TalkScreenTests.window(9, "Sign-in page", "Safari")

    private static func window(_ id: CGWindowID, _ title: String?, _ app: String?, isOwn: Bool = false, layer: Int = 0, height: CGFloat = 600) -> TalkScreen.Window {
        .init(id: id, title: title, app: app, isOwn: isOwn, layer: layer, size: CGSize(width: 800, height: height))
    }

    /// A discussion in a room.
    override func setUp() async throws {
        made.windows = [page, canvas]
        talk = ChatTalk(.init(refusal: { nil }, isAllowed: { true }, allow: {}, isSetUp: { true }, make: { [made] in
            (RemoteTalk(chat: Chat(), voice: made.voice, link: made.link, rooms: .init(voice: made.voice, portal: made.rooms)), made.voice)
        }, mac: made.mac, earlier: { ("", EarlierRounds([])) }))
        talk.wholeScreen = { .display(1, bar: 44) }
        talk.open()
        made.start()
        guard case .talk(let live) = talk.page else { return XCTFail("a discussion") }
        (self.live, screen) = (live, talk.screen)
        live.addPeople()
        await until { live.isInRoom }
    }

    private func until(_ done: @MainActor () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done())
    }

    private func share(_ title: String) async throws {
        await screen.choose()
        screen.share(try XCTUnwrap(screen.list?.first { $0.title == title }))
        await until { (made.voice.pictures.last ?? nil) != nil }
    }

    func testTheListHasRealWindowsAndTheWholeScreen() {
        let list = TalkScreen.sources([page, Self.window(1, "Menu", "Finder", layer: 25), Self.window(2, "", "Safari"), Self.window(3, nil, "Safari"), Self.window(4, "Focus", "Chrome", height: 1),
            Self.window(5, "Nobody’s", nil), canvas, Self.window(8, "Agents", "Astation", isOwn: true), Self.window(44, "Real-time discussion", "Astation", isOwn: true, layer: 3)],
            wholeScreen: .display(1, bar: 44))
        XCTAssertEqual(list, [.init(id: .window(7), title: "Canvas", detail: "A window of Astation"), .init(id: .window(8), title: "Agents", detail: "A window of Astation"),
            .init(id: .window(9), title: "Sign-in page", detail: "A window of Safari"), .init(id: .display(1, bar: 44), title: "Whole screen", detail: "Also shows notifications")])
        XCTAssertEqual(list.map(\.seen), ["“Canvas”", "“Agents”", "“Sign-in page”", "your screen"])
    }

    func testOneIsSharedAtATimeUntilStop() async throws {
        await screen.choose()
        XCTAssertEqual(screen.list?.map(\.title), ["Canvas", "Sign-in page", "Whole screen"])
        XCTAssertEqual(made.voice.pictures, [], "nothing yet")
        await screen.choose()
        XCTAssertNil(screen.list, "a second click closes it")
        try await share("Canvas")
        XCTAssertEqual(screen.shared?.seen, "“Canvas”")
        XCTAssertNil(screen.list)
        await screen.choose()
        XCTAssertNil(screen.list)
        screen.share(.init(id: .window(9), title: "Sign-in page", detail: ""))
        XCTAssertEqual(made.voice.pictures, [.window(7)])
        screen.stop()
        XCTAssertNil(screen.shared)
        XCTAssertNil(screen.trouble)
        try await share("Whole screen")
        XCTAssertEqual(made.voice.pictures, [.window(7), nil, .display(1, bar: 44)])
        XCTAssertEqual(screen.shared?.seen, "your screen")
    }

    func testAClosedWindowStopsIt() async throws {
        try await share("Canvas")
        screen.look(for: 7)
        XCTAssertNotNil(screen.shared, "still open")
        made.windows = [page]
        screen.look(for: 9)
        XCTAssertNotNil(screen.shared, "another window’s clock")
        await until { screen.shared == nil }
        XCTAssertEqual(made.voice.pictures, [.window(7), nil])
        XCTAssertEqual(screen.trouble, "“Canvas” was closed. The others don’t see it any more.")
        await screen.choose()
        XCTAssertNil(screen.trouble)
    }

    func testItCanStopByItself() async throws {
        try await share("Whole screen")
        made.voice.stopped()
        XCTAssertNil(screen.shared)
        XCTAssertEqual(screen.trouble, "The others don’t see your screen any more.")
        let old = made.voice.stopped
        try await share("Sign-in page")
        old()
        XCTAssertNotNil(screen.shared, "not the one that is shared now")
    }

    func testWhyNothingIsShared() async throws {
        made.voice.refusal = ScreenShareCaptureError.windowUnavailable
        await screen.choose()
        screen.share(screen.list![0])
        await until { screen.trouble != nil }
        XCTAssertNil(screen.shared)
        XCTAssertEqual(screen.trouble, "Astation couldn’t share “Canvas”. Try again.")
        made.mayCapture = false
        await screen.choose()
        XCTAssertNil(screen.list, "macOS says no, and told the owner itself")

        let broken = TalkScreen(talk: live, pictures: made.voice, mac: .init(isAllowed: { true }, windows: { throw ScreenShareCaptureError.displayUnavailable }, isOpen: { _ in true }),
            wholeScreen: { .display(1, bar: nil) })
        await broken.choose()
        XCTAssertEqual(broken.trouble, "Astation couldn’t list your windows. Try again.")
    }

    func testItGoesOnInTheRoomsNextChannel() async throws {
        made.voice.joined()
        try await share("Canvas")
        made.voice.joined()
        await until { made.voice.pictures.count == 2 }
        XCTAssertEqual(made.voice.pictures, [.window(7), .window(7)])
        screen.stop()
        made.voice.joined()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(made.voice.pictures.count, 3, "stopped is stopped")
    }

    func testStopAtOnceSharesNothing() async throws {
        await screen.choose()
        screen.share(screen.list![0])
        screen.stop()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(made.voice.pictures, [nil])
    }

    func testItEndsWithTheDiscussionAndNotWhenItIsSmall() async throws {
        try await share("Canvas")
        talk.shrink()
        XCTAssertNotNil(screen.shared)
        XCTAssertIdentical(talk.screen, screen)
        talk.close()
        XCTAssertNil(screen.shared)
        XCTAssertNil(talk.screen)
        XCTAssertEqual(made.voice.pictures, [.window(7), nil])
    }

    func testAShareCantBeHidden() async throws {
        try await share("Canvas")
        talk.shrink()
        talk.hide()
        XCTAssertTrue(talk.isSmall, "the bar says so, until Stop")
        screen.stop()
        talk.hide()
        XCTAssertFalse(talk.isSmall)
        XCTAssertTrue(talk.isRunning)
    }

    func testBeforeAnybodyIsThereItSaysSo() async throws {
        let pages = try TalkPages()
        defer { pages.close() }
        try await pages.start()
        pages.made.windows = [page]
        let screen = try XCTUnwrap(pages.controller.talk.screen)
        let panel = HostedPage(TalkPanel(talk: pages.controller.talk, agent: "Claude"), width: 352, height: 700)
        defer { panel.close() }
        let says = { panel.texts.contains("Nobody else is here yet. Add people first, then they can see your screen.") }
        XCTAssertFalse(says())
        try panel.press("Share your screen")
        await panel.wait(says)
        XCTAssertTrue(says())
        XCTAssertNil(screen.list)
        XCTAssertFalse(pages.talk.isInRoom)

        try panel.press("Add people")
        await panel.wait { pages.talk.isInRoom && !says() }
        XCTAssertTrue(pages.talk.isInRoom)
        XCTAssertFalse(says())
        try panel.press("Share your screen")
        await panel.wait { screen.list != nil }
        XCTAssertEqual(screen.list?.map(\.title), ["Sign-in page", "Whole screen"])
        XCTAssertFalse(says())
    }

    func testWhatItSaysAboutTheOthersGoesWithTheDiscussion() async throws {
        let pages = try TalkPages()
        defer { pages.close() }
        try await pages.start()
        let panel = HostedPage(TalkPanel(talk: pages.controller.talk, agent: "Claude"), width: 352, height: 700)
        defer { panel.close() }
        let says = { panel.texts.contains { $0.hasPrefix("Nobody else is here yet.") } }
        try panel.press("Share your screen")
        await panel.wait(says)
        XCTAssertTrue(says())
        pages.talk.end("The discussion ended.")
        await panel.wait { panel.texts.contains("The discussion ended.") && !says() }
        XCTAssertTrue(panel.texts.contains("The discussion ended."))
        XCTAssertFalse(says())
    }

    /// macOS answers this one without a permission.
    func testWhichWindowsAreOpen() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        XCTAssertFalse(TalkScreen.Mac.real.isOpen(CGWindowID(window.windowNumber)), "Astation’s own, and closed")
        XCTAssertFalse(TalkScreen.Mac.real.isOpen(4_000_000_000), "gone")
        let others = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]])?.first { $0[kCGWindowOwnerPID as String] as? pid_t != getpid() }
        if let id = others?[kCGWindowNumber as String] as? CGWindowID { XCTAssertTrue(TalkScreen.Mac.real.isOpen(id)) }
    }

    func testAWholeScreenLeavesOutTheBarFromItsStart() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let bar = TalkBarController(talk: talk, over: window, large: {})
        guard case .display(_, let number?) = talk.wholeScreen() else { return XCTFail("the bar has no window number") }
        XCTAssertGreaterThan(number, 0)
        XCTAssertEqual(talk.wholeScreen(), talk.wholeScreen(), "one bar")
        withExtendedLifetime(bar) {}
    }
}

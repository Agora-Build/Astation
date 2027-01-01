import AppKit
@testable import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class EarlierTalksTests: XCTestCase {
    private let id = EarlierMessages.ChatID(host: "genie", session: "ses-aaaaaaaaaaaa"), other = EarlierMessages.ChatID(host: "genie", session: "ses-bbbbbbbbbbbb")

    private func talk(_ n: Int, rounds: Int = 1) -> EarlierTalk {
        EarlierTalk(at: Date(timeIntervalSince1970: 1_790_000_000 + Double(n) * 86_400), length: 240,
            lines: (0..<rounds).flatMap { [.user("Question \(n).\($0)"), .voice("Answer \(n).\($0)")] as [EarlierTalk.Line] })
    }

    // MARK: - Rounds

    func testTheRoundsOfADiscussion() {
        let lines: [EarlierTalk.Line] = [.voice("What do you want to talk about?"), .user("How far is it?"), .user("The CI run, I mean."), .voice("Two checks are left."),
            .asked("Asked Claude: “Which?”"), .voice("The Mac and the phones."), .user("Good."), .sent("Merge it.", to: "Claude", canvas: false), .user("And tell me."),
            .voice("I will."), .news("Claude finished"), .switched("Atem")]
        let rounds = EarlierTalk(at: Date(), length: 1, lines: lines).rounds
        XCTAssertEqual(rounds.map(\.said), [RemoteTalkRound(user: "How far is it? The CI run, I mean.", voice: "Two checks are left. The Mac and the phones."),
            RemoteTalkRound(user: "Good. And tell me.", voice: "I will.")])
        XCTAssertEqual(rounds.map(\.lines), [Array(lines[..<6]), Array(lines[6...])])
        XCTAssertEqual(Set(rounds.map(\.id)).count, 2)
    }

    func testGuestsAreInItWithTheirNames() {
        let lines: [EarlierTalk.Line] = [.guest("Mina", "Why is it red?"), .voice("It asks for a permission."), .guest("Tom", "Can Claude move it?"), .user("Do it."), .voice("I wrote it down.")]
        XCTAssertEqual(EarlierTalk(at: Date(), length: 1, lines: lines).rounds.map(\.said), [RemoteTalkRound(user: "Mina: Why is it red?", voice: "It asks for a permission."),
            RemoteTalkRound(user: "Tom: Can Claude move it? Do it.", voice: "I wrote it down.")])
    }

    func testWhenItWasAndHowLong() {
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(60)
        for (length, words) in [(5.0, "1 min"), (240, "4 min"), (281, "5 min")] {
            let title = EarlierTalk(at: start, length: length, lines: []).title
            XCTAssertTrue(title.hasPrefix("Today, ") && title.hasSuffix(" · " + words), title)
        }
        XCTAssertTrue(EarlierTalk(at: start.addingTimeInterval(-3600), length: 1, lines: []).title.hasPrefix("Yesterday, "))
    }

    func testLoadingTenRoundsAtATime() {
        var loaded: [[String]] = []
        let rounds = EarlierRounds([talk(1, rounds: 4), talk(2, rounds: 14), talk(3, rounds: 7)]) { loaded.append($0.map(\.user)) }
        XCTAssertTrue(rounds.hasMore && rounds.shown.isEmpty)
        for _ in 0..<4 { rounds.more() }
        let all = [(1, 4), (2, 14), (3, 7)].flatMap { talk, count in (0..<count).map { "Question \(talk).\($0)" } }
        XCTAssertEqual(loaded, [Array(all.suffix(10)), Array(all.suffix(20)), all])
        XCTAssertEqual(rounds.shown.map(\.said.user), all)
        XCTAssertFalse(rounds.hasMore)
    }

    // MARK: - On the disk

    func testTheyAreKeptInAFileOfTheirOwn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func store(_ account: String = "owner") -> EarlierMessages {
            let store = EarlierMessages(folder: folder)
            store.use(account: account)
            return store
        }
        func files() throws -> [URL] {
            let account = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
            return try FileManager.default.contentsOfDirectory(at: account, includingPropertiesForKeys: nil).filter { $0.pathExtension == "talks" }
        }
        let first = store()
        for n in 1...51 { first.keep(talk(n), in: id) }
        var last = talk(51)
        (last.length, last.lines) = (300, last.lines + [.sent("Merge it.", to: "Claude", canvas: true), .drew, .switched("Atem")])
        first.keep(last, in: id)
        first.keep(talk(7), in: other)
        first.finishWriting()
        XCTAssertEqual(try files().count, 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: XCTUnwrap(files().first).path)[.posixPermissions] as? Int, 0o600)

        let again = store()
        XCTAssertEqual(again.talks(in: id), (2...50).map { talk($0) } + [last], "the latest 50, and each once")
        XCTAssertEqual(again.talks(in: other), [talk(7)])
        XCTAssertEqual(again.sentMessages(), [], "they are no messages")

        // A broken file is as good as none.
        for file in try files() { try Data("{".utf8).write(to: file) }
        let broken = store()
        XCTAssertEqual(broken.talks(in: id), [])
        broken.keep(talk(60), in: id)
        broken.finishWriting()
        XCTAssertEqual(store().talks(in: id), [talk(60)])

        XCTAssertEqual(store("somebody else").talks(in: id), [])
        let out = store()
        out.keep(talk(61), in: id)
        out.deleteAll()
        out.keep(talk(62), in: id)
        out.finishWriting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "signed out")
    }

    // MARK: - What a discussion leaves

    func testADiscussionIsKeptWithEachChatItWentTo() async throws {
        let pages = try TalkPages()
        defer { pages.close() }
        let store = pages.hub.earlierMessages, atem = pages.agents[1]
        try await pages.start()
        XCTAssertNil(EarlierTalk(pages.talk, [.init(id: 0, item: .voice("Hello."))]))
        XCTAssertEqual(EarlierTalk(pages.talk, [.init(id: 0, item: .guest("Mina", "Is it red?"))])?.lines, [.guest("Mina", "Is it red?")],
                       "only a guest spoke")
        pages.made.say("user", 1, "Is it done?")
        try await pages.settle()
        XCTAssertEqual(store.talks(in: id).map(\.lines), [[.user("Is it done?")]], "at once")
        pages.made.say("assistant", 2, "Claude knows.")
        try await pages.settle()
        XCTAssertEqual(store.talks(in: id).first?.lines.count, 1, "and then every ten seconds")

        pages.call(.askAgent("Is a restore tested?"), id: "ask")
        pages.made.link.heard(.error("ai_unavailable"))
        pages.call(.showMessage("Not this."))
        pages.talk.dropCard()
        pages.call(.showMessage("Test it."))
        pages.talk.sendCard()
        for message in pages.hub.chatFiles.messages { pages.take(message) }
        try await pages.until("it is sent") { pages.items.contains { if case .card(let card) = $0 { card.state == .sent } else { false } } }
        pages.made.link.heard(.draw(call: "draw", changes: [.fields(["do": .text("add"), "kind": .text("box"), "id": .text("v1"), "x": .number(1), "y": .number(1), "w": .number(90), "h": .number(90)])]))
        pages.call(.draw, id: "draw")
        pages.repos.add(atem.session)
        try pages.load(atem, "Atem is ready.")
        try pages.click(atem)
        try await pages.until("it switched") { pages.talk.chatName == "Atem" }
        pages.call(.showMessage("Never sent."))
        pages.made.say("user", 3, "Good.")
        XCTAssertEqual(store.talks(in: other), [])
        pages.controller.closeTalk()

        let kept = try XCTUnwrap(store.talks(in: id).first)
        XCTAssertEqual(kept.lines, [.user("Is it done?"), .voice("Claude knows."), .asked("Asked Claude: “Is a restore tested?”"),
            .sent("Test it.", to: "Claude", canvas: false), .drew, .switched("Atem"), .user("Good.")])
        XCTAssertEqual(store.talks(in: id), [kept], "once")
        XCTAssertEqual(store.talks(in: other), [kept])
        XCTAssertGreaterThan(kept.length, 0.4)
        XCTAssertLessThan(kept.length, 30)

        // One in which the user says nothing.
        pages.controller.openTalk()
        try await pages.until("it is asked") { if case .ask? = pages.controller.talk.page { true } else { false } }
        pages.controller.talk.allow()
        pages.made.start()
        pages.made.say("assistant", 1, "Are you there?")
        try await pages.settle()
        pages.controller.closeTalk()
        XCTAssertEqual(store.talks(in: other), [kept])
    }

    // MARK: - In a discussion

    func testLoadingThemIntoADiscussion() async throws {
        let pages = try TalkPages()
        defer { pages.close() }
        let store = pages.hub.earlierMessages, atem = pages.agents[1], vox = pages.agents[2]
        store.keep(talk(1, rounds: 12), in: id)
        store.keep(talk(2, rounds: 13), in: id)
        try await pages.start()
        pages.made.say("user", 1, "Is it done?")
        try await pages.settle()
        var earlier: EarlierRounds { pages.chats.earlier }
        XCTAssertTrue(earlier.hasMore && earlier.shown.isEmpty)
        XCTAssertFalse("\(pages.made.link.sent)".contains("Question"), "not before the owner loads them")
        for count in [10, 20, 25] {
            earlier.more()
            XCTAssertEqual(pages.talk.remembered.count, count)
            XCTAssertEqual(pages.talk.remembered.last?.user, "Question 2.12")
        }
        XCTAssertFalse(earlier.hasMore, "the running one isn't among them")
        XCTAssertTrue(try XCTUnwrap(pages.made.link.contexts.last).contains("Question 1.0"))

        // They stay after a switch.
        store.keep(talk(3), in: other)
        pages.repos.add(atem.session)
        try pages.load(atem, "Atem is ready.")
        try pages.click(atem)
        try await pages.until("it switched") { pages.talk.chatName == "Atem" }
        XCTAssertEqual(earlier.shown.count, 25)
        XCTAssertTrue(try XCTUnwrap(pages.made.link.contexts.last).contains("Question 1.0"))
        pages.controller.closeTalk()

        // Not loaded before a switch: those of the new chat, and in Portal again without the running one.
        try pages.click(pages.agents[0])
        pages.controller.openTalk()
        try await pages.until("it is asked") { if case .ask? = pages.controller.talk.page { true } else { false } }
        pages.controller.talk.allow()
        pages.connect()
        pages.made.start()
        pages.made.say("user", 1, "And now?")
        pages.repos.add(vox.session)
        try pages.load(vox, "Vox is ready.")
        try pages.click(vox)
        try await pages.until("it switched") { pages.talk.chatName == "Vox" }
        XCTAssertFalse(earlier.hasMore)
        try pages.click(atem)
        try await pages.until("it switched") { pages.talk.chatName == "Atem" }
        earlier.more()
        XCTAssertEqual(earlier.shown.map(\.said.user), ["Question 3.0", "Is it done?"])
    }

    // MARK: - On the screen

    private func window(_ view: some View, height: CGFloat = 500) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: ExplainPanel.width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        return window
    }

    private func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func scroll(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        return view as? NSScrollView ?? view.subviews.lazy.compactMap { self.scroll(in: $0) }.first
    }

    func testMoreComesAboveWhatOneReads() throws {
        let rounds = EarlierRounds([talk(1, rounds: 12), talk(2, rounds: 13)])
        rounds.more()
        let talk = ChatTalk(.init(refusal: { nil }, isAllowed: { true }, allow: {}, isSetUp: { true }, make: { throw AgentTalkChat.Refused() }, mac: MadeUpTalk().mac, earlier: { ("Portal", rounds) }))
        talk.openEarlier()
        let window = window(TalkPanel(talk: talk, agent: "Claude"))
        defer { window.close() }
        wait(0.5)
        let scroll = try XCTUnwrap(scroll(in: window.contentView)), clip = scroll.contentView
        var fromEnd: CGFloat { scroll.documentView!.frame.height - clip.bounds.maxY }
        XCTAssertEqual(rounds.shown.count, 20, "nothing comes while one is at the newest")
        XCTAssertEqual(fromEnd, 0, accuracy: 1, "it opens at the newest")

        clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
        let place = fromEnd
        XCTAssertGreaterThan(place, 300)
        wait(0.6)
        XCTAssertEqual(rounds.shown.count, 25)
        XCTAssertEqual(fromEnd, place, accuracy: 30, "what one reads stays")
        XCTAssertGreaterThan(clip.bounds.minY, 100)
    }

    func testNewWordsDoNotPullOneAwayFromEarlierOnes() async throws {
        let pages = try TalkPages()
        defer { pages.close() }
        pages.hub.earlierMessages.keep(talk(1, rounds: 10), in: id)
        try await pages.start()
        let window = window(TalkPanel(talk: pages.controller.talk, agent: "Claude"))
        defer { window.close() }
        wait(0.2)
        let scroll = try XCTUnwrap(scroll(in: window.contentView)), clip = scroll.contentView
        var fromEnd: CGFloat { scroll.documentView!.frame.height - clip.bounds.maxY }
        XCTAssertEqual(scroll.documentView!.frame.height, clip.bounds.height, accuracy: 1, "nothing to scroll yet")
        pages.chats.earlier.more()
        wait(0.3)
        XCTAssertEqual(fromEnd, 0, accuracy: 1)
        for turn in 1...5 { pages.made.say("assistant", turn, "Two checks are left, and then it is done.") }
        wait(0.3)
        XCTAssertEqual(fromEnd, 0, accuracy: 1, "it follows new words")
        try XCTSkipIf(CGDisplayIsAsleep(CGMainDisplayID()) != 0, "The wheel moves nothing while the screen sleeps")
        for _ in 0..<100 where fromEnd < 150 {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            wait(0.01)
        }
        wait(0.3)
        let place = clip.bounds.minY
        XCTAssertGreaterThan(fromEnd, 100)
        for turn in 6...10 { pages.made.say("assistant", turn, "One check is left, and then it is done.") }
        wait(0.3)
        XCTAssertEqual(clip.bounds.minY, place, accuracy: 1)
        pages.talk.addPeople()
        wait(0.3)
        XCTAssertEqual(fromEnd, 0, accuracy: 1, "but what the owner’s hand opens comes into sight")
    }

    func testHoldingTheWave() throws {
        var did: [String] = []
        let window = window(TalkButton(isRunning: false, talk: { did.append("talk") }, earlier: { did.append("earlier") }).frame(maxWidth: .infinity, maxHeight: .infinity), height: 60)
        defer { window.close() }
        wait(0.05)
        func mouse(_ type: NSEvent.EventType, x: CGFloat = ExplainPanel.width / 2) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: window.contentLayoutRect.midY), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            wait(0.05)
        }
        func press(_ seconds: Double) throws { try mouse(.leftMouseDown); wait(seconds); try mouse(.leftMouseUp) }
        try press(0.05)
        XCTAssertEqual(did, ["talk"])
        try press(0.6)
        XCTAssertEqual(did, ["talk", "earlier"], "letting go is no click")
        try press(0.05)
        XCTAssertEqual(did, ["talk", "earlier", "talk"])
        // It moves away under the mouse when the panel opens.
        try mouse(.leftMouseDown); wait(0.5)
        try mouse(.leftMouseDragged, x: 5); try mouse(.leftMouseUp, x: 5)
        wait(0.5)
        try press(0.05)
        XCTAssertEqual(did, ["talk", "earlier", "talk", "earlier", "talk"])
    }
}

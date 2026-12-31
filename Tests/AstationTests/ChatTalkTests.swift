import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// A discussion with no Station, no microphone and no engine.
@MainActor
final class MadeUpTalk {
    final class Link: RemoteTalkLink {
        var heard: (RemoteTalkReply) -> Void = { _ in }
        var sent: [RemoteTalkRequest] = []
        func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool) {
            sent.append(.start(about: about, agent: agent, chat: chat, language: language, names: names, canvas: canvas))
        }
        func send(_ request: RemoteTalkRequest) { sent.append(request) }
        func stop() { sent.append(.stop) }
        var told: [String] { sent.compactMap { if case .tell(let text) = $0 { text } else { nil } } }
        var results: [RemoteTalkRequest.Result] { sent.compactMap { if case .result(_, let result) = $0 { result } else { nil } } }
        var contexts: [String] { sent.compactMap { if case .context(let about, _) = $0 { about } else { nil } } }
    }

    final class Voice: RemoteTalkVoice {
        var received: (Data) -> Void = { _ in }
        var failed: (String) -> Void = { _ in }
        var isOn = false
        func join(_ started: RemoteTalkReply.Started) { isOn = true }
        func setMuted(_ muted: Bool) {}
        func leave() { isOn = false }
    }

    let link = Link(), voice = Voice()
    private var send = 0

    func start() { link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x"))) }

    func say(_ who: String, _ turn: Int, _ text: String) {
        send += 1
        hear(["object": "\(who).transcription", "turn_id": turn, "text": text, "send_ts": send])
    }

    func hear(_ message: [String: Any]) {
        voice.received(Data("m\(send)|1|1|\(try! JSONSerialization.data(withJSONObject: message).base64EncodedString())".utf8))
    }

    func put(in controller: AgentTerminalController) {
        controller.talkLink = { [link] in link }
        controller.talkVoice = { [voice] in voice }
        controller.offersTalk = { true }
    }
}

@MainActor
final class ChatTalkTests: XCTestCase {
    private final class Chat: RemoteTalkChat {
        var context = RemoteTalkContext(agent: "Claude", chat: "Portal", group: nil, repo: nil, host: "Genie", status: "Ready", messages: [])
        let hasNews = false, approvals: Set<String> = []
        func send(_ text: String) throws -> String { "message" }
        func delivery(of message: String) -> RemoteTalkDelivery { .sending }
    }

    private var made = MadeUpTalk(), refusal: String?, allowed = false, setUp: Result<Bool, Error> = .success(true), opened = 0

    private func talk() -> ChatTalk {
        let talk = ChatTalk(.init(refusal: { self.refusal }, isAllowed: { self.allowed }, allow: { self.allowed = true },
            isSetUp: { try self.setUp.get() }, make: { [made] in RemoteTalk(chat: Chat(), voice: made.voice, link: made.link) },
            earlier: { ("Portal", EarlierRounds([EarlierTalk(at: Date(), length: 60, lines: [.user("Is it done?"), .voice("Yes.")])])) }))
        talk.willOpen = { self.opened += 1 }
        return talk
    }

    private func page(_ talk: ChatTalk) -> String {
        switch talk.page {
        case nil: "none"
        case .checking: "checking"
        case .ask: "ask"
        case .refused(let why): why
        case .earlier(let chat, let rounds): "earlier of \(chat): \(rounds.shown.count)"
        case .talk(let live): "\(live.state)"
        }
    }

    private func settled(_ talk: ChatTalk) async throws {
        for _ in 0..<200 { if page(talk) != "checking" { return }; try await Task.sleep(for: .milliseconds(5)) }
    }

    func testTheOwnerIsAskedOncePerRepo() async throws {
        let talk = talk()
        talk.open()
        XCTAssertTrue(talk.isShown)
        XCTAssertEqual(page(talk), "checking")
        try await settled(talk)
        XCTAssertEqual(page(talk), "ask")
        XCTAssertEqual(made.link.sent, [], "nothing is shared before the owner's yes")
        talk.allow()
        XCTAssertTrue(talk.isRunning)
        made.start()
        XCTAssertTrue(made.voice.isOn)
        talk.close()
        XCTAssertEqual(page(talk), "none")
        XCTAssertFalse(made.voice.isOn)
        XCTAssertEqual(made.link.sent.last, .stop)

        talk.open()
        XCTAssertEqual(page(talk), "starting", "not asked again")
        XCTAssertEqual(opened, 2)
    }

    func testHoldingTheWaveStartsNothing() async throws {
        let talk = talk()
        for allowed in [false, true] {
            self.allowed = allowed
            talk.openEarlier()
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(page(talk), "earlier of Portal: 1")
            XCTAssertTrue(talk.isShown && !talk.isRunning)
            XCTAssertEqual(made.link.sent, [])
        }
        talk.pageChanged()
        XCTAssertEqual(page(talk), "none", "it belongs to its page")

        // While it is checked whether one can start, and from the earlier ones to a new one.
        allowed = false
        talk.open()
        talk.openEarlier()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(page(talk), "earlier of Portal: 1")
        talk.open()
        try await settled(talk)
        XCTAssertEqual(page(talk), "ask")

        // While one runs it is a click.
        talk.allow()
        talk.giveWay()
        talk.openEarlier()
        XCTAssertEqual(page(talk), "starting")
        XCTAssertTrue(talk.isShown)
        talk.close()
    }

    func testThePermissionIsKeptPerAccountAndRepo() throws {
        let suite = "talk-repos-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TalkRepos(defaults: defaults, account: "a").add("Agora-Build/Portal")
        TalkRepos(defaults: defaults, account: "a").add("Agora-Build/Atem")
        XCTAssertTrue(TalkRepos(defaults: defaults, account: "a").contains("Agora-Build/Portal"))
        XCTAssertTrue(TalkRepos(defaults: defaults, account: "a").contains("Agora-Build/Atem"))
        XCTAssertFalse(TalkRepos(defaults: defaults, account: "a").contains("Agora-Build/Vox"))
        XCTAssertFalse(TalkRepos(defaults: defaults, account: "b").contains("Agora-Build/Portal"))
    }

    func testAnAgentsRepoIsKnownWhenExactlyOneHasItsFoldersName() {
        func listing(_ repos: String...) -> [String: Any] { ["workspaces": repos.map { ["repo": $0] }] }
        var repos = RemoteSeenRepos()
        repos.read(listing("github.com/Agora-Build/Atem", "github.com/Agora-Build/Vox"), from: "truck")
        XCTAssertEqual(repos.repo(of: "atem", on: "truck"), "github.com/Agora-Build/Atem")
        XCTAssertNil(repos.repo(of: "atem", on: "genie"))
        repos.read(listing("github.com/Agora-Build/Atem", "gitlab.com/somebody/atem"), from: "truck")
        XCTAssertNil(repos.repo(of: "atem", on: "truck"), "either of two")
    }

    func testWhyItCantStart() async throws {
        let talk = talk()
        for (result, why) in [(.success(false), "Voice isn’t set up on your Station yet."), (.failure(AccountLoginError.signInRequired), "Sign in to Agora.Build again."),
                              (.failure(URLError(.notConnectedToInternet)), "Your Station can’t be reached. Try again.")] as [(Result<Bool, Error>, String)] {
            setUp = result
            talk.open()
            try await settled(talk)
            XCTAssertEqual(page(talk), why)
            XCTAssertFalse(talk.isRunning)
        }
        refusal = "Leave the voice channel first."
        talk.open()
        XCTAssertEqual(page(talk), "Leave the voice channel first.")
        // Joined while the page asked.
        (refusal, setUp) = (nil, .success(true))
        talk.open()
        try await settled(talk)
        refusal = "Leave the voice channel first."
        talk.allow()
        XCTAssertEqual(page(talk), "Leave the voice channel first.")
        XCTAssertEqual(made.link.sent, [])
    }

    func testAnEndItDidntAskForStaysWithItsReason() {
        allowed = true
        let talk = talk()
        talk.open()
        made.start()
        made.link.heard(.ended("time_limit"))
        XCTAssertFalse(talk.isRunning)
        XCTAssertTrue(talk.isShown)
        XCTAssertFalse(talk.isSmall)
        XCTAssertEqual(page(talk), "over(\"A discussion ends after 30 minutes. Start another one to go on.\")")
        talk.giveWay()
        XCTAssertEqual(page(talk), "none")

        // The small bar waits with it, whatever the owner opens.
        talk.open()
        made.start()
        talk.shrink()
        made.link.heard(.ended("time_limit"))
        talk.giveWay()
        talk.pageChanged()
        XCTAssertTrue(talk.isSmall)
        talk.show()
        XCTAssertTrue(talk.isShown)
        XCTAssertEqual(page(talk), "over(\"A discussion ends after 30 minutes. Start another one to go on.\")")
        talk.close()
        XCTAssertEqual(page(talk), "none")
        XCTAssertFalse(talk.isSmall)
        talk.show()
        XCTAssertFalse(talk.isShown, "nothing is left to show")

        talk.open()
        made.start()
        made.link.heard(.ended("time_limit"))
        talk.pageChanged()
        XCTAssertEqual(page(talk), "none", "it stood beside the page before")
    }

    func testItGoesOnWhileItIsSmall() throws {
        allowed = true
        let talk = talk()
        talk.open()
        made.start()
        made.say("user", 1, "Is the backup done?")
        made.link.heard(.call(id: "a", .showMessage("Test the backup.")))
        guard case .talk(let live) = talk.page else { return XCTFail("a discussion") }
        let entries = live.entries, startedAt = live.startedAt
        XCTAssertEqual(entries.count, 2)
        XCTAssertFalse(talk.isSmall)
        talk.shrink()
        talk.pageChanged()
        XCTAssertTrue(talk.isSmall)
        XCTAssertTrue(talk.isRunning)
        XCTAssertFalse(talk.isShown)
        XCTAssertTrue(made.voice.isOn)
        made.say("assistant", 2, "Say send it.")
        talk.open()
        XCTAssertTrue(talk.isShown)
        XCTAssertFalse(talk.isSmall)
        guard case .talk(let same) = talk.page else { return XCTFail("a discussion") }
        XCTAssertIdentical(same, live)
        XCTAssertEqual(Array(same.entries.prefix(2)), entries)
        XCTAssertEqual(same.entries.last?.item, .voice("Say send it."), "what was said meanwhile")
        XCTAssertEqual(same.startedAt, startedAt)
        XCTAssertEqual(made.link.sent.filter { if case .start = $0 { true } else { false } }.count, 1, "the same one")
        talk.shrink()
        talk.close()
        XCTAssertFalse(talk.isSmall)
        XCTAssertFalse(made.voice.isOn, "End is on the small bar too")
    }

    func testBeforeItRunsThereIsNothingToMakeSmall() async throws {
        let talk = talk()
        talk.open()
        try await settled(talk)
        talk.shrink()
        XCTAssertEqual(page(talk), "none")
        XCTAssertFalse(talk.isSmall)
    }

    func testTheDashHidesTheBarUntilItNeedsTheOwner() throws {
        allowed = true
        let talk = talk()
        talk.open()
        talk.hide()
        XCTAssertFalse(talk.isSmall)
        XCTAssertTrue(talk.isRunning, "also while it starts")
        made.start()
        guard case .talk(let live) = talk.page else { return XCTFail("a discussion") }
        func away() -> Bool { talk.isRunning && made.voice.isOn && !talk.isShown && !talk.isSmall }
        // Another panel, another page, and its window goes.
        for step in [talk.giveWay, talk.pageChanged, talk.shrink] {
            step()
            XCTAssertTrue(away())
        }
        talk.open()
        XCTAssertTrue(talk.isShown)
        talk.shrink()
        XCTAssertTrue(talk.isSmall)

        // Covered by another panel it is a bar too.
        talk.show()
        talk.giveWay()
        talk.hide()
        talk.pageChanged()
        XCTAssertTrue(away())

        made.say("user", 1, "Test the backup.")
        XCTAssertTrue(away())
        made.link.heard(.call(id: "a", .showMessage("Test the backup.")))
        XCTAssertTrue(talk.isSmall && !talk.isShown)
        XCTAssertTrue(live.entries.contains(where: \.waits))
        talk.hide()
        live.edit("Test the backup tonight.")
        XCTAssertTrue(away(), "the same card")
        live.dropCard()
        made.link.heard(.call(id: "b", .showMessage("Test it now.")))
        XCTAssertTrue(talk.isSmall)
        live.dropCard()
        XCTAssertFalse(live.entries.contains(where: \.waits))
        XCTAssertTrue(talk.isSmall, "until the owner hides it again")

        talk.hide()
        made.link.heard(.ended("time_limit"))
        XCTAssertTrue(talk.isSmall, "its reason waits")
        talk.hide()
        XCTAssertTrue(talk.isSmall, "there is only Close")
        talk.close()

        // The owner's own end.
        talk.open()
        made.start()
        talk.hide()
        guard case .talk(let last) = talk.page else { return XCTFail("a discussion") }
        last.end()
        XCTAssertEqual(page(talk), "none")
        XCTAssertFalse(talk.isSmall)
        XCTAssertFalse(made.voice.isOn)
    }

    func testTheBarsWindowGoesAndComesBack() {
        allowed = true
        // Off every screen, and the bar with it.
        let talk = talk(), window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let controller = TalkBarController(talk: talk, over: window, large: {})
        defer { talk.close(); withExtendedLifetime(controller) {} }
        func isThere() -> Bool {
            let bars = NSApp.windows.filter { $0 is NSPanel && $0.isVisible && !before.contains(ObjectIdentifier($0)) }
            XCTAssertTrue(bars.allSatisfy { $0.screen == nil })
            return !bars.isEmpty
        }
        talk.open()
        made.start()
        XCTAssertFalse(isThere())
        talk.shrink()
        XCTAssertTrue(isThere())
        talk.hide()
        XCTAssertFalse(isThere())
        made.link.heard(.call(id: "a", .showMessage("Test the backup.")))
        XCTAssertTrue(isThere())
    }

    func testTheSmallBarStandsTopRightInTheAgentsWindow() {
        XCTAssertEqual(TalkBarController.origin(of: NSSize(width: 330, height: 43), over: NSRect(x: 100, y: 50, width: 1000, height: 700)), NSPoint(x: 756, y: 671))
        allowed = true
        let talk = talk()
        talk.open()
        made.start()
        let bar = NSHostingView(rootView: TalkBar(talk: talk, large: {}))
        XCTAssertGreaterThan(bar.fittingSize.width, 200)
        XCTAssertEqual(bar.fittingSize.height, 43, accuracy: 6)
    }
}

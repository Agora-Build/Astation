import AppKit
import AstationRemote
import AtemClient
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class CommandsPageTests: XCTestCase {
    private let session = "ses-aaaaaaaaaaaa"
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func settle(_ seconds: TimeInterval = 0.15) async throws { try await Task.sleep(for: .seconds(seconds)) }

    private func show(_ view: some View, width: CGFloat = 700, height: CGFloat = 400) async throws -> NSView {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = hosting
        window.orderBack(nil)
        windows.append(window)
        try await settle()
        return hosting
    }

    private func run(_ id: String, _ text: String = "ls", _ state: CommandRunState = .exited, size: Int = 0) -> CommandRun {
        CommandRun(runId: id, deviceId: "mac", text: text, startedAt: 1, endedAt: state == .running ? nil : 2, elapsedMs: 1000, state: state,
                   exitCode: state == .exited ? 0 : nil, size: UInt64(size))
    }

    private func agent() throws -> AtemAgentInfo {
        AtemAgentInfo(session: try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: [
            "session_id": session, "process_gen": "22222222-2222-4222-8222-222222222222", "provider": "claude", "cwd_label": "Portal",
            "state": "running", "activity": "ready", "activity_since": 1, "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"],
            "created_at": 1] as [String: Any])))
    }

    // MARK: The tab

    func testTheTabIsThereOnlyWhileCommandsAreOn() async throws {
        let fixture = try TerminalHubFixture(verified: false), hub = fixture.hub, link = FakeCommandLink()
        let controller = AgentTerminalController(hubManager: hub)
        controller.open(clientId: fixture.clientId, agent: try agent())
        defer { controller.close() }
        let commands = hub.commands(clientID: fixture.clientId)
        XCTAssertTrue(commands === hub.commands(clientID: fixture.clientId))
        let page = try await show(AgentPageView(hub: hub, terminal: controller, inbox: hub.approvalInbox, activity: hub.activity, groups: hub.accountGroups,
            help: controller.help, recall: controller.recall, talk: controller.talk, commands: commands, schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)))
        func check(_ tabs: [String], _ why: String = "", line: UInt = #line) async throws {
            try await settle()
            let picker = try XCTUnwrap(descendants(page).compactMap { $0 as? NSSegmentedControl }.first)
            XCTAssertEqual((0..<picker.segmentCount).map { picker.label(forSegment: $0) }, tabs, why, line: line)
        }
        try await check(["Chat", "Tasks", "Screen"])
        commands.connected(link, runtime: "r", offered: true, manages: false)
        try await check(["Chat", "Tasks", "Screen"], "not before the host says so")
        commands.receive(.commands(re: nil, on: false))
        try await check(["Chat", "Tasks", "Screen"])
        commands.receive(.commands(re: nil, on: true))
        try await check(["Chat", "Tasks", "CMD", "Screen"])
        XCTAssertTrue(link.sent.isEmpty, "the runs are asked for with the tab")
        controller.tab = .cmd
        try await settle()
        XCTAssertEqual(link.opens, [session])
        commands.disconnected()
        try await check(["Chat", "Tasks", "CMD", "Screen"], "it connects again")
        XCTAssertEqual(controller.tab, .cmd)
        commands.connected(link, runtime: "r", offered: true, manages: false)
        commands.receive(.commands(re: nil, on: false))
        try await check(["Chat", "Tasks", "Screen"])
        XCTAssertEqual(controller.tab, .chat)
    }

    func testWhatIsTypedStaysBetweenTabsAndGoesWithTheAccount() async throws {
        let fixture = try TerminalHubFixture(verified: false), commands = fixture.hub.commands(clientID: "client"), link = FakeCommandLink()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        func box() async throws -> NSTextView {
            let page = try await show(CommandsView(commands: commands, session: session, host: "Genie", device: { _ in nil }, sendToAgent: { _ in }))
            return try XCTUnwrap(descendants(page).compactMap { $0 as? MessageTextView }.first)
        }
        let first = try await box()
        XCTAssertEqual(first.font?.isFixedPitch, true)
        XCTAssertFalse(first.isContinuousSpellCheckingEnabled || first.isGrammarCheckingEnabled || first.isAutomaticSpellingCorrectionEnabled
            || first.isAutomaticQuoteSubstitutionEnabled || first.isAutomaticDashSubstitutionEnabled || first.isAutomaticTextReplacementEnabled)
        first.insertText("git \"log\" --oneline", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(commands.page(session).draft, "git \"log\" --oneline")
        windows.removeFirst().close()
        let second = try await box()
        XCTAssertEqual(second.string, "git \"log\" --oneline")
        commands.forget()
        try await settle()
        XCTAssertEqual(second.string, "")
    }

    // MARK: The switch

    func testTheSwitchIsForAManagerOnceTheHostSpoke() async throws {
        let commands = AtemSessionCommands { _, _ in Data() }
        func check(_ state: NSControl.StateValue?, line: UInt = #line) async throws {
            let row = try await show(RunCommandsRow(commands: commands, host: "Genie"))
            XCTAssertEqual(descendants(row).compactMap { $0 as? NSSwitch }.first?.state, state, line: line)
        }
        try await check(nil)
        let link = FakeCommandLink()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        try await check(nil)
        commands.receive(.commands(re: nil, on: false))
        try await check(.off)
        commands.receive(.commands(re: nil, on: true))
        try await check(.on)
        commands.connected(link, runtime: "r", offered: true, manages: false)
        commands.receive(.commands(re: nil, on: true))
        try await check(nil)
    }

    func testTouchIDNamesTheHostAndTheSessionEachTime() async throws {
        let fixture = try TerminalHubFixture(verified: false), hub = fixture.hub, id = "client", link = FakeCommandLink()
        _ = try fixture.identity.remotePublicKeys()
        hub.connectedClients = [ConnectedClient(id: id, clientType: "Atem", connectedAt: Date(), hostname: "genie", displayName: "Genie", atemId: "genie")]
        hub.agentsByClientId[id] = [try agent()]
        var reasons: [String] = [], yes = true
        hub.confirmCommand = { reasons.append($0); return yes }
        link.keyID = AstationIdentity.shared.id
        let commands = hub.commands(clientID: id)
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: false))
        commands.askToTurnOn()
        await commands.confirm(try XCTUnwrap(commands.question))
        commands.receive(.commands(re: link.last, on: true))
        commands.show(session)
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: []))
        for (text, answer) in [("npm run build", true), (String(repeating: "a", count: 61), false)] {
            yes = answer
            commands.type(text, session)
            commands.askToRun(session)
            await commands.confirm(try XCTUnwrap(commands.question))
            if answer { commands.receive(.command(re: link.last, sessionId: session, run: run(link.id, text))) }
        }
        XCTAssertEqual(reasons, ["let you run commands on Genie", "run “npm run build” on Genie in Portal",
                                 "run “\(String(repeating: "a", count: 60))…” on Genie in Portal"])
        XCTAssertEqual(link.signed, ["statement:npm run build"], "a no sends nothing")
        XCTAssertNil(commands.hint(session, host: "Genie"))
        XCTAssertEqual(commands.page(session).draft.count, 61)
    }

    func testTheWholeCommandIsShownAndItsLengthWhenItDoesntFit() async throws {
        let commands = AtemSessionCommands { _, _ in Data() }, link = FakeCommandLink()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        commands.show(session)
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: []))
        func sheet(_ text: String) async throws -> (height: CGFloat, text: NSTextView) {
            commands.type(text, session)
            commands.askToRun(session)
            let question = try XCTUnwrap(commands.question)
            commands.cancelQuestion()
            let sheet = try await show(CommandSheet(commands: commands, question: question, host: "Genie"), width: 480, height: 200)
            return (sheet.fittingSize.height, try XCTUnwrap(descendants(sheet).compactMap { $0 as? NSTextView }.first))
        }
        let line = NSLayoutManager().defaultLineHeight(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let short = try await sheet("ls\n-l"), base = short.height - short.text.frame.height
        let fits = try await sheet((1...20).map { "echo \($0)" }.joined(separator: "\n"))
        XCTAssertEqual(fits.height, base + fits.text.frame.height, accuracy: 1, "no line under it")
        let long = try await sheet((1...40).map { "echo \($0)" }.joined(separator: "\n"))
        XCTAssertEqual(long.text.string.split(separator: "\n").count, 40)
        XCTAssertGreaterThan(long.text.frame.height, 40 * line - 1)
        XCTAssertGreaterThan(long.height, base + 320 + 10, "the number of lines")
        XCTAssertLessThan(long.height, base + 320 + 30)

        // A wrapped line has no number and stands under the command, not under the numbers.
        let comment = "# " + String(repeating: "only a note ", count: 12)
        let wrapped = try await sheet(comment + "\nrm x").text, manager = try XCTUnwrap(wrapped.layoutManager)
        XCTAssertEqual(wrapped.string, "1\t\(comment)\n2\trm x")
        XCTAssertFalse(wrapped.isSelectable, "nobody copies the numbers")
        var starts: [CGFloat] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: wrapped.textContainer!)) { _, used, _, _, _ in starts.append(used.minX) }
        XCTAssertGreaterThan(starts.count, 2, "it wraps")
        XCTAssertEqual([starts.first, starts.last], [0, 0])
        XCTAssertTrue(starts.dropFirst().dropLast().allSatisfy { $0 > 15 })
        let tabs = try await sheet("a\tb\n\tc")
        XCTAssertEqual(tabs.text.frame.height, short.text.frame.height, accuracy: 1, "a tab breaks no line")

        // The first letter would turn the line around, and its end would come first.
        let turned = try await sheet("\u{5D0}\u{5D1} ; rm x").text, layout = try XCTUnwrap(turned.layoutManager)
        func x(_ index: Int) -> CGFloat { layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil), in: turned.textContainer!).minX }
        XCTAssertLessThan(x(0), x(5))
    }

    // MARK: The connection

    func testAConnectionOffersCommandsToADeviceThatControls() async throws {
        let f = try NativeChannelFixture(), commands = AtemSessionCommands { _, _ in Data() }
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: "local-host", connectionId: "connection-a"),
            account: "account-a", device: "host-a", pairingSession: "pairing-a")
        for (features, permissions, offered) in [(["host.commands"], ["view", "control"], true), ([], ["view", "control"], false), (["host.commands"], ["view"], false)] {
            let before = FakeCommandLink()
            commands.connected(before, runtime: "r", offered: true, manages: false)
            commands.receive(.commands(re: nil, on: true))
            let channel = AstationR9Connection(context: context, current: { true }, write: { _, completion in completion(nil) },
                welcomed: { _ in }, receive: { _ in }, failed: { message, _ in XCTFail(message) }, refreshMembership: { _ in },
                commands: { commands }, generation: f.generation)
            try channel.start(identity: ClientIdentity(kind: .native, deviceId: "manager-a", keyId: "manager-a", grantJson: nil),
                log: f.log, signer: AstationChannelSigner(identity: f.identity, keyID: "manager-a", active: { true }, confirm: { true }))
            channel.observe(.ready(WelcomeInfo(principal: "member:manager-a", clientKind: "native", permissions: permissions,
                revision: 9, features: features, accountId: "account-a", atemDeviceId: "host-a", hostTrustGen: 3,
                attachmentGen: "attachment", controllerSession: "controller", runtimeGen: "runtime",
                authorizationMsLeft: 1_000, serverTime: 1_792_400_000_000, head: f.log.head(),
                pendingRecovery: [], channelId: "channel", scopeJson: nil, verifier: verifierInventory(), displayName: nil, cred: nil, json: "{}")))
            XCTAssertEqual(commands.on, offered ? true : nil)
            XCTAssertTrue(commands.manages, "the device list says so")
            XCTAssertFalse(commands.isReady, "the host speaks first")
            if offered { commands.receive(.commands(re: nil, on: true)) }
            XCTAssertEqual(commands.isReady, offered)
            channel.disconnect()
            XCTAssertFalse(commands.isReady)
        }
    }

    // MARK: In a chat

    func testTheChatsBoxSaysWhereAShellCommandRuns() async throws {
        let fixture = try TerminalHubFixture(verified: false), hub = fixture.hub, link = FakeCommandLink()
        let controller = AgentTerminalController(hubManager: hub), commands = hub.commands(clientID: fixture.clientId)
        controller.open(clientId: fixture.clientId, agent: try agent())
        defer { controller.close() }
        let page = HostedPage(AgentPageView(hub: hub, terminal: controller, inbox: hub.approvalInbox, activity: hub.activity, groups: hub.accountGroups,
            help: controller.help, recall: controller.recall, talk: controller.talk, commands: commands, schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)), height: 600)
        defer { page.close() }
        let host = hub.hostName(clientID: fixture.clientId, device: nil), line = "Shell command on \(host), run by Claude"
        func check(_ typed: String, says: Bool, isFixedWidth: Bool, file: StaticString = #filePath, at place: UInt = #line) async throws {
            controller.prompt = typed
            try await settle()
            XCTAssertEqual(page.texts.contains(line), says, typed, file: file, line: place)
            let editor = try XCTUnwrap(page.window.contentView.map(descendants)?.compactMap { $0 as? MessageTextView }.first)
            XCTAssertEqual(editor.string, typed, file: file, line: place)
            XCTAssertEqual(editor.font?.isFixedPitch, isFixedWidth, typed, file: file, line: place)
        }
        try await check("!ls", says: false, isFixedWidth: true)
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: false))
        try await check("!ls", says: false, isFixedWidth: true)
        commands.receive(.commands(re: nil, on: true))
        try await check("!ls", says: true, isFixedWidth: true)
        try await check("ls", says: false, isFixedWidth: false)
        try await check(" !", says: true, isFixedWidth: true)
        try await check("//ls", says: false, isFixedWidth: false)
        try await check("Look at !ls", says: false, isFixedWidth: false)
        try await check("!ls", says: true, isFixedWidth: true)
        controller.files.run("!ls", commands, in: .init(target: SessionFixture().target, client: nil, sender: hub.chatFiles, host: host))
        try await settle()
        XCTAssertTrue(page.texts.contains("Not connected to \(host)."))
        XCTAssertFalse(page.texts.contains(line), "the reason stands there now")
        try await check("!l", says: true, isFixedWidth: true)
        commands.disconnected()
        try await check("!ls", says: false, isFixedWidth: true)
        try await check("", says: false, isFixedWidth: false)
    }

    func testTheSheetSaysWhatTheAgentDoesWithIt() async throws {
        let f = SessionFixture(), sender = ChatFileSender(), commands = AtemSessionCommands { _, _ in Data() }, link = FakeCommandLink()
        try f.handshake()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        func texts() throws -> [String] {
            let sheet = HostedPage(CommandSheet(commands: commands, question: try XCTUnwrap(commands.question), host: "Genie"), height: 400)
            defer { sheet.close(); commands.cancelQuestion() }
            return sheet.texts
        }
        commands.receive(.commands(re: nil, on: false))
        commands.askToTurnOn()
        XCTAssertTrue(try texts().contains(RunCommandsRow.integrations))
        commands.receive(.commands(re: nil, on: true))
        for (sequence, provider, line) in [(1, "claude", "Claude runs it and reads the output."),
                                           (2, "codex", "Codex runs it. It keeps the output for your next message.")] as [(UInt64, String, String)] {
            try f.snapshot(sequence: sequence, descriptors: [SessionFixture.descriptor(provider: provider)])
            commands.askInChat("!npm test", in: .init(target: f.target, client: f.client, sender: sender, host: "Genie"))
            let shown = try texts()
            for text in ["Run this on Genie?", "!npm test", line, "Touch ID", "Cancel"] { XCTAssertTrue(shown.contains(text), "\(text) in \(shown)") }
        }
        commands.show(session)
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: []))
        commands.type("npm test", session)
        commands.askToRun(session)
        XCTAssertFalse(try texts().contains { $0.contains("runs it") }, "the host runs it, not an agent")
    }

    // MARK: Send to Agent

    func testSendToAgentPutsItInFrontOfTheMessage() async throws {
        let fixture = try TerminalHubFixture(verified: false), hub = fixture.hub
        let controller = AgentTerminalController(hubManager: hub), link = FakeCommandLink(), commands = hub.commands(clientID: fixture.clientId)
        controller.open(clientId: fixture.clientId, agent: try agent())
        defer { controller.close() }
        let page = try await show(AgentPageView(hub: hub, terminal: controller, inbox: hub.approvalInbox, activity: hub.activity, groups: hub.accountGroups,
            help: controller.help, recall: controller.recall, talk: controller.talk, commands: commands, schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)))
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        controller.prompt = "Why?"
        controller.tab = .cmd
        try await settle()
        let long = String(repeating: "a line\n", count: 5000)
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: [run("short", "git status", size: 5), run("long", "make", size: long.utf8.count)]))
        try await settle()
        XCTAssertEqual(link.reads, [0, 0])
        commands.receive(.commandText(re: "a-\(link.sent.count - 1)", runId: "long", from: 0, text: long, next: UInt64(long.utf8.count)))
        commands.receive(.commandText(re: link.last, runId: "short", from: 0, text: " M a\n", next: 5))
        let runs = commands.page(session).runs
        controller.sendToAgent(runs[0])
        try await settle()
        XCTAssertEqual(controller.tab, .chat)
        XCTAssertEqual(controller.prompt, "$ git status\n M a\n\nWhy?")
        let editor = try XCTUnwrap(descendants(page).compactMap { $0 as? MessageTextView }.first)
        XCTAssertEqual(editor.string, controller.prompt)
        XCTAssertTrue(page.window?.firstResponder === editor)
        XCTAssertTrue(controller.files.drafts.isEmpty)

        controller.prompt = "Why?"
        controller.tab = .cmd
        controller.sendToAgent(runs[1])
        XCTAssertEqual(controller.prompt, "$ make\n\nWhy?")
        for _ in 0..<100 where controller.files.drafts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let file = try XCTUnwrap(controller.files.drafts.first)
        XCTAssertEqual(file.name, "Command output.txt")
        XCTAssertEqual(try String(contentsOf: file.url, encoding: .utf8), long)
        XCTAssertTrue(file.isCopy, "removed once the host has the message")
    }

    // MARK: Output

    private func scroll(_ page: NSView) throws -> NSScrollView {
        try XCTUnwrap(descendants(page).compactMap { $0 as? NSScrollView }.first { !($0.documentView is NSTextView) })
    }
    private func scrollTo(_ y: CGFloat, _ scroll: NSScrollView) async throws {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
    }

    func testThePageFollowsAtItsEndAndStaysWhereOneScrolled() async throws {
        let commands = AtemSessionCommands { _, _ in Data() }, link = FakeCommandLink()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        let page = try await show(CommandsView(commands: commands, session: session, host: "Genie", device: { _ in nil }, sendToAgent: { _ in }))
        let lines = (1...100).map { "line \($0)\n" }.joined(), size = lines.utf8.count
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: (1...8).map { run("\($0)", "make \($0)", size: size) } + [run("now", "make", .running, size: size)]))
        try await settle()
        let scroll = try scroll(page), clip = scroll.contentView
        func end() -> CGFloat { (scroll.documentView?.frame.height ?? 0) - clip.bounds.height }
        XCTAssertGreaterThan(end(), 100)
        XCTAssertEqual(clip.bounds.minY, end(), accuracy: 1)
        let first = link.reads.count
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, 9, "only the cards on the screen")
        func answer(_ index: Int) {
            guard case .commandRead(_, let id, let from)? = link.sent.indices.contains(index) ? link.sent[index] : nil else { return }
            commands.receive(.commandText(re: "a-\(index + 1)", runId: id, from: from, text: lines, next: from + UInt64(size)))
        }
        let opened = link.sent.firstIndex { if case .commandRead = $0 { return true } else { return false } } ?? 0
        for index in opened..<link.sent.count { answer(index) }
        try await settle()
        XCTAssertGreaterThan(end(), 1800)
        XCTAssertEqual(clip.bounds.minY, end(), accuracy: 1, "it follows")
        commands.receive(.command(re: nil, sessionId: session, run: run("now", "make", .running, size: size * 2)))
        answer(link.sent.count - 1)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, end(), accuracy: 1)

        try await scrollTo(end() - 1500, scroll)
        let place = clip.bounds.minY
        commands.receive(.command(re: nil, sessionId: session, run: run("now", "make", .running, size: size * 3)))
        answer(link.sent.count - 1)
        try await settle()
        XCTAssertGreaterThan(end(), place + 3000, "the output came")
        XCTAssertEqual(clip.bounds.minY, place, accuracy: 1, "but what one reads stays")

        // Up to a card whose output isn't here yet: it opens above what is on the screen.
        let texts = { self.descendants(page).compactMap { $0 as? NSTextView }.filter { !($0 is MessageTextView) }.sorted { $0.convert(NSPoint.zero, to: scroll.documentView).y < $1.convert(NSPoint.zero, to: scroll.documentView).y } }
        let known = try XCTUnwrap(texts().first)
        func onScreen() -> CGFloat { known.convert(NSPoint.zero, to: scroll.documentView).y - clip.bounds.minY }
        let asked = link.sent.count
        try await scrollTo(clip.bounds.minY + onScreen() - 200, scroll)
        let before = onScreen(), height = end()
        XCTAssertGreaterThan(link.sent.count, asked)
        for index in asked..<link.sent.count { answer(index) }
        try await settle()
        XCTAssertGreaterThan(end(), height + 1500)
        XCTAssertEqual(onScreen(), before, accuracy: 1)
        try await scrollTo(end(), scroll)
        commands.receive(.command(re: nil, sessionId: session, run: run("now", "make", .running, size: size * 4)))
        answer(link.sent.count - 1)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, end(), accuracy: 1, "at the end it follows again")
    }

    func testOutputWrapsAtTheWidthItHas() async throws {
        let commands = AtemSessionCommands { _, _ in Data() }, link = FakeCommandLink()
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        // The Agents window's page has a smallest width too, and the window asks for its size at that one.
        let page = try await show(CommandsView(commands: commands, session: session, host: "Genie", device: { _ in nil }, sendToAgent: { _ in })
            .frame(minWidth: 520), width: 900)
        let line = String(repeating: "0123456789", count: 9) + "\n"
        commands.receive(.commandRuns(re: link.last, sessionId: session, runs: [run("now", "make", .running, size: line.utf8.count)]))
        try await settle()
        commands.receive(.commandText(re: link.last, runId: "now", from: 0, text: line, next: UInt64(line.utf8.count)))
        for (lines, width) in [(1, 900), (2, 900), (2, 800)] {
            page.window?.setContentSize(NSSize(width: width, height: 400))
            if lines == 2, width == 900 {
                commands.receive(.command(re: nil, sessionId: session, run: run("now", "make", .running, size: line.utf8.count * 2)))
                commands.receive(.commandText(re: link.last, runId: "now", from: UInt64(line.utf8.count), text: line, next: UInt64(line.utf8.count * 2)))
            }
            try await settle()
            let text = try XCTUnwrap(descendants(page).compactMap { $0 as? NSTextView }.first { !($0 is MessageTextView) })
            XCTAssertEqual(text.frame.width, CGFloat(width - 46), accuracy: 2)
            XCTAssertEqual(text.textContainer?.size.width ?? 0, text.frame.width - CommandOutputText.inset.width * 2, accuracy: 1)
            XCTAssertEqual(text.frame.height, CGFloat(lines) * 18 + CommandOutputText.inset.height * 2, accuracy: 1)
        }
    }

    func testATabFarToTheRightBreaksNoLine() async throws {
        var output = AtemCommandOutput()
        let line = String(repeating: "x", count: 70) + "\tend\n"
        output.add(line, from: 0, next: UInt64(line.utf8.count))
        let view = try await show(CommandOutputText(output: output), width: 800, height: 200)
        let text = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextView }.first), layout = try XCTUnwrap(text.layoutManager)
        XCTAssertEqual(layout.usedRect(for: text.textContainer!).height - layout.extraLineFragmentRect.height, 18, accuracy: 1)
    }

    func testAsMuchOutputAsTheHostKeepsAddsOnlyWhatIsNew() async throws {
        final class Shown: ObservableObject { @Published var output = AtemCommandOutput() }
        struct Page: View {
            @ObservedObject var shown: Shown
            var body: some View { ScrollView { CommandOutputText(output: shown.output) } }
        }
        final class Edits: NSObject, NSTextStorageDelegate {
            var ranges: [NSRange] = []
            func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
                if mask.contains(.editedCharacters) { ranges.append(range) }
            }
        }
        let shown = Shown(), edits = Edits(), page = try await show(Page(shown: shown))
        let line = "   Compiling atem-core v0.20.0 漢字 🦀\n", part = String(repeating: line, count: 65_536 / line.utf8.count), size = UInt64(part.utf8.count)
        let view = try XCTUnwrap(descendants(page).compactMap { $0 as? NSTextView }.first)
        view.textStorage?.delegate = edits
        for index in 0..<4 {
            shown.output.add(part, from: UInt64(index) * size, next: UInt64(index + 1) * size)
            try await settle(0.05)
        }
        XCTAssertEqual(view.string, shown.output.text)
        XCTAssertGreaterThan(view.string.utf8.count, 260_000)
        shown.output.add("done\n", from: size * 4, next: size * 4 + 5)
        try await settle(0.05)
        XCTAssertEqual(edits.ranges.map(\.length), Array(repeating: part.utf16.count, count: 4) + [5])
        XCTAssertEqual(view.frame.height, CGFloat(part.split(separator: "\n").count * 4 + 1) * 18 + CommandOutputText.inset.height * 2, accuracy: 1)

        shown.output.add("the end\n", from: size * 4 + 5 + 12_288, next: size * 4 + 13 + 12_288)
        try await settle(0.05)
        XCTAssertEqual(view.string, shown.output.text)
        let gap = (view.string as NSString).range(of: "… 12 KB left out …")
        XCTAssertNotEqual(gap.location, NSNotFound)
        XCTAssertEqual(view.textStorage?.attribute(.foregroundColor, at: gap.location, effectiveRange: nil) as? NSColor, .secondaryLabelColor)
        XCTAssertEqual(view.textStorage?.attribute(.foregroundColor, at: NSMaxRange(gap) + 1, effectiveRange: nil) as? NSColor, .labelColor)
    }
}

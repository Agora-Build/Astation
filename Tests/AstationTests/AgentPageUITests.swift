import AppKit
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class AgentPageUITests: XCTestCase {
    private func agent(_ session: String = "ses-aaaaaaaaaaaa") throws -> AtemAgentInfo {
        let descriptor: [String: Any] = [
            "session_id": session, "process_gen": "22222222-2222-4222-8222-222222222222", "provider": "codex",
            "cwd_label": "Astation", "state": "running", "activity": "ready", "activity_since": 1,
            "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1,
        ]
        return AtemAgentInfo(session: try JSONDecoder().decode(AtemSessionDescriptor.self,
            from: JSONSerialization.data(withJSONObject: descriptor)))
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testOpeningAnAgentBuildsItsTerminalAndGoingBackLetsGo() throws {
        _ = NSApplication.shared
        let fixture = try TerminalHubFixture(verified: false)
        let controller = AgentTerminalController(hubManager: fixture.hub)
        XCTAssertNil(controller.opened)
        XCTAssertNil(controller.terminalView)

        controller.open(clientId: fixture.clientId, agent: try agent())
        XCTAssertEqual(controller.opened, .init(clientID: fixture.clientId, agentID: "ses-aaaaaaaaaaaa", kind: "Codex", name: "Astation"))
        let terminal = try XCTUnwrap(controller.terminalView)
        XCTAssertNil(controller.session, "An unauthenticated host lists no session to chat with")
        XCTAssertFalse(controller.composer.canSend)
        XCTAssertFalse(controller.canStop)

        let controls = try XCTUnwrap(terminal.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual(controls.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }.filter { !$0.isEmpty },
            ["View", "Take Control", "Release", "Paste & Go"], "prompts, activity and Stop Agent live on the page, not in the terminal")
        let picker = try XCTUnwrap(controls.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.last)
        XCTAssertTrue(picker.isHidden, "one agent has one process to show")
        XCTAssertLessThanOrEqual(controls.fittingSize.width, 520 - 44, "the controls fit the page at its narrowest")

        controller.open(clientId: fixture.clientId, agent: try agent("ses-bbbbbbbbbbbb"), tab: .tasks)
        XCTAssertEqual(controller.tab, .tasks, "a paused task's Review opens the agent at its tasks")
        XCTAssertEqual(controller.opened?.agentID, "ses-bbbbbbbbbbbb")
        XCTAssertTrue(controller.terminalView === terminal, "another agent reuses the terminal view")

        (controller.prompt, controller.tasks.text) = ("unsent", "unsent")
        controller.close()
        XCTAssertNil(controller.opened)
        XCTAssertNil(controller.terminalView)
        XCTAssertEqual(controller.composer, .init())
        controller.close()
        controller.open(clientId: fixture.clientId, agent: try agent())
        XCTAssertEqual([controller.prompt, controller.tasks.text], ["", ""], "a draft doesn't follow to another agent")
        XCTAssertEqual(controller.tab, .chat)
        XCTAssertEqual(controller.composer.placeholder, "Message Codex")
        XCTAssertFalse(controller.terminalView === terminal)
        controller.close()
    }

    func testThePageKeepsTheTerminalMountedBehindChatAndTasks() throws {
        _ = NSApplication.shared
        let fixture = try TerminalHubFixture(verified: false)
        let controller = AgentTerminalController(hubManager: fixture.hub)
        controller.open(clientId: fixture.clientId, agent: try agent())
        defer { controller.close() }
        let opened = try XCTUnwrap(controller.opened)
        let host = fixture.deviceId
        fixture.hub.connectedClients = [ConnectedClient(id: fixture.clientId, clientType: "Atem", connectedAt: Date(), atemId: host)]
        fixture.hub.activity.hosts = [host]
        for (id, status) in [("t1", MessageStatus.working), ("t2", .completed)] {
            fixture.hub.activity.take(ActivityEntry(seq: 1, id: id, kind: .task, from: "host:truck", host: host, status: status, n: 3,
                createdAt: Date(), sessions: [opened.agentID]), from: host)
        }
        let hosting = NSHostingView(rootView: AgentPageView(hub: fixture.hub, terminal: controller, inbox: fixture.hub.approvalInbox,
            activity: fixture.hub.activity, groups: fixture.hub.accountGroups, help: controller.help, recall: controller.recall, talk: controller.talk,
            commands: fixture.hub.commands(clientID: fixture.clientId), schedules: controller.schedules, opened: opened))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()

        let tabs = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual((0..<tabs.segmentCount).map { tabs.label(forSegment: $0) }, ["Chat", "Tasks (1)", "Screen"], "the tab counts the tasks still open")
        XCTAssertEqual(tabs.selectedSegment, 0, "the page opens on Chat")
        let terminal = try XCTUnwrap(controller.terminalView)
        XCTAssertTrue(terminal.window === window, "the terminal keeps its place and size while Chat shows")
        XCTAssertGreaterThan(terminal.frame.width, 400)
        XCTAssertGreaterThan(terminal.frame.height, 150)
    }

    func testStoppingAnAgentSaysWhatEnds() {
        XCTAssertEqual(AgentTerminalController.stopText(kind: "Claude Code", workspace: "Astation", host: "Truck"),
            "Claude Code in Astation on Truck will end. Its files stay as they are, and a running task becomes Paused.")
    }
}

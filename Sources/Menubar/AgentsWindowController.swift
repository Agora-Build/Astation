import Cocoa
import SwiftUI

/// A window that shows groups, Atem hosts and their registered agents, opened from the menubar.
class AgentsWindowController: NSWindowController {
    private var terminal: AgentTerminalController?
    private var canvas: CanvasWindowController?
    private var talkBar: TalkBarController?
    private weak var hubManager: AstationHubManager?
    private var screenFit = ScreenFit(smallestWidth: ConnectionsView.smallestWidth)

    @MainActor convenience init(hubManager: AstationHubManager, pages: CredentialPages, signIn: @escaping @MainActor () -> Void = {},
        pairHost: @escaping @MainActor () -> Void = {}, showConnections: @escaping @MainActor () -> Void = {}) {
        let terminal = AgentTerminalController(hubManager: hubManager)
        let host = NSHostingController(rootView: ConnectionsView(hubManager: hubManager, terminal: terminal,
            pages: pages, groups: hubManager.accountGroups,
            onSignIn: { MainActor.assumeIsolated(signIn) }, onPairHost: { MainActor.assumeIsolated(pairHost) },
            showConnections: { MainActor.assumeIsolated(showConnections) }))

        let window = NSWindow(contentViewController: host)
        window.title = "Agents"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = WindowLook.title
        window.contentMinSize = NSSize(width: ConnectionsView.smallestWidth, height: 420)

        self.init(window: window)
        self.terminal = terminal
        self.hubManager = hubManager
        canvas = CanvasWindowController(terminal: terminal, over: window)
        talkBar = TalkBarController(talk: terminal.talk, over: window) { [weak self] in
            self?.showAndFocus()
            self?.terminal?.showTalk()
        }
        // A closed window holds no agent open, and one in the Dock holds no control.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak hubManager, weak terminal] _ in
            MainActor.assumeIsolated { hubManager?.hostListVisible(false); terminal?.talk.shrink(); terminal?.close() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) {
            [weak hubManager, weak terminal] _ in
            terminal?.closeTalk()
            hubManager?.earlierMessages.finishWriting()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) {
            [weak terminal] _ in
            MainActor.assumeIsolated {
                terminal?.releaseForegroundControl()
                terminal?.talk.shrink()
            }
        }
    }

    /// A paused task, on its agent's page. On the host's, where it can be decided too, when the host no longer
    /// lists the agent.
    @MainActor func show(_ task: ActivityEntry) {
        showAndFocus()
        guard let hubManager, let host = task.host else { return }
        let client = hubManager.clientID(host: host)
        terminal?.select(client: client)
        if let agent = hubManager.agent(of: task, clientID: client) { terminal?.open(clientId: client, agent: agent, tab: .tasks) }
        else { terminal?.close() }
    }

    @MainActor func show(_ notice: ScheduleNotice) {
        showAndFocus()
        terminal?.show(schedule: notice.schedule, host: notice.host)
    }

    /// A question or a plan, at its card in the agent's chat.
    @MainActor func show(_ entry: ApprovalInboxEntry) {
        showAndFocus()
        terminal?.show(entry)
    }

    func showAndFocus() {
        MainActor.assumeIsolated { hubManager?.hostListVisible(true) }
        if let window, !window.isVisible, !window.isMiniaturized { screenFit.fit(window) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

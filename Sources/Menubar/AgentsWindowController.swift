import Cocoa
import SwiftUI

/// A window that shows Atem hosts and their registered agents.
/// Opens as a separate panel from the menubar, stays on screen until closed.
class AgentsWindowController: NSWindowController {
    private var terminal: AgentTerminalController?
    private weak var hubManager: AstationHubManager?

    convenience init(hubManager: AstationHubManager, pairHost: @escaping @MainActor () -> Void = {},
        showProjects: @escaping @MainActor () -> Void = {}) {
        let terminal = AgentTerminalController(hubManager: hubManager)
        let host = NSHostingController(rootView: ConnectionsView(hubManager: hubManager, terminal: terminal,
            onPairHost: { MainActor.assumeIsolated(pairHost) }, onShowProjects: { MainActor.assumeIsolated(showProjects) }))

        let window = NSWindow(contentViewController: host)
        window.title = "Agents"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 980, height: 640))
        window.minSize = NSSize(width: 780, height: 420)
        window.center()
        // Keep window above other app windows but don't steal focus from IDE
        window.level = .floating

        self.init(window: window)
        self.terminal = terminal
        self.hubManager = hubManager
        // A closed window holds no agent open, and one in the Dock holds no control.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak hubManager, weak terminal] _ in
            MainActor.assumeIsolated { hubManager?.hostListVisible(false); terminal?.close() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) {
            [weak terminal] _ in MainActor.assumeIsolated { terminal?.releaseForegroundControl() }
        }
    }

    /// A paused task, on its agent's page. On the host's, where it can be decided too, when the host no longer
    /// lists the agent.
    @MainActor func show(_ task: ActivityEntry) {
        showAndFocus()
        guard let hubManager, let host = task.host else { return }
        let client = hubManager.clientID(host: host)
        terminal?.selectedClientId = client
        if let agent = hubManager.agent(of: task, clientID: client) { terminal?.open(clientId: client, agent: agent, tab: .tasks) }
        else { terminal?.close() }
    }

    /// On `host`'s page, when one is named.
    @MainActor func show(host: String?) {
        showAndFocus()
        if let hubManager, let host { terminal?.selectedClientId = hubManager.clientID(host: host) }
    }

    func showAndFocus() {
        MainActor.assumeIsolated { hubManager?.hostListVisible(true) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

import Cocoa
import SwiftUI

/// A window that shows connected Atem clients and their registered agents.
/// Opens as a separate panel from the menubar, stays on screen until closed.
class ConnectionsWindowController: NSWindowController {
    private var remoteControlWindowController: RemoteControlWindowController?
    private weak var hubManager: AstationHubManager?

    convenience init(hubManager: AstationHubManager, androidDeviceManager: AndroidDeviceManager) {
        let remoteControl = RemoteControlWindowController(hubManager: hubManager)
        let clients = ConnectionsView(
            hubManager: hubManager,
            onRemoteControl: { clientId, agent in
                remoteControl.showWindow(clientId: clientId, agent: agent)
            }
        )
        let content = TabView {
            clients.tabItem { Text("Clients & Agents") }
            AndroidDevicesView(manager: androidDeviceManager).tabItem { Text("Android Devices") }
        }
        let host = NSHostingController(rootView: content)

        let window = NSWindow(contentViewController: host)
        window.title = "Connections"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 720, height: 480))
        window.minSize = NSSize(width: 620, height: 360)
        window.center()
        // Keep window above other app windows but don't steal focus from IDE
        window.level = .floating

        self.init(window: window)
        remoteControlWindowController = remoteControl
        self.hubManager = hubManager
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak hubManager] _ in MainActor.assumeIsolated { hubManager?.hostListVisible(false) }
        }
    }

    func showAndFocus() {
        MainActor.assumeIsolated { hubManager?.hostListVisible(true) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

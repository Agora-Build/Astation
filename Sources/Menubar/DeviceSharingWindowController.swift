import Cocoa
import SwiftUI

/// Android phones on this Mac, shared with a development machine. Opens from the menu's Tools section.
class DeviceSharingWindowController: NSWindowController {
    convenience init(androidDeviceManager: AndroidDeviceManager) {
        let host = NSHostingController(rootView: AndroidDevicesView(manager: androidDeviceManager))
        let window = NSWindow(contentViewController: host)
        window.title = "Device Sharing"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 720, height: 480))
        window.minSize = NSSize(width: 620, height: 360)
        window.center()
        // Stays above a terminal while you paste the commands it copies.
        window.level = .floating
        self.init(window: window)
    }

    func showAndFocus() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

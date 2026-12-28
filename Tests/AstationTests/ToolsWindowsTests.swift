import Cocoa
import XCTest
@testable import Menubar

@MainActor
final class ToolsWindowsTests: XCTestCase {
    private func tabViews(in view: NSView?) -> [NSTabView] {
        guard let view else { return [] }
        return (view as? NSTabView).map { [$0] } ?? view.subviews.flatMap { tabViews(in: $0) }
    }

    func testAgentsAndDeviceSharingAreSeparateWindowsWithoutTabs() throws {
        let suite = "ToolsWindowsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = AstationHubManager(skipProjectLoad: true)
        let agents = AgentsWindowController(hubManager: hub, pages: CredentialPages(hub: hub))
        let sharing = DeviceSharingWindowController(androidDeviceManager: AndroidDeviceManager(defaults: defaults))
        XCTAssertEqual([agents, sharing].map { $0.window?.title }, ["Agents", "Device Sharing"])
        for window in [agents, sharing].map(\.window) {
            window?.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(tabViews(in: window?.contentView).isEmpty)
        }
    }
}

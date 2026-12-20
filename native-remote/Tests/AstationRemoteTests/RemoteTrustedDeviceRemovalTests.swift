import AtemClient
import XCTest
@testable import AstationRemote

/// A phone never lists or drafts its own removal, and a removed device can't draft one at all.
@MainActor
final class RemoteTrustedDeviceRemovalTests: XCTestCase {
    func testRemovalExcludesTheSignerAndStopsOnceTheSignerIsRemoved() throws {
        let f = try HandoffFixture()
        func listed(by manager: String) -> [String] {
            RemotePhoneTrustedDevice.active(in: f.log, excluding: manager).map(\.device)
        }
        func draft(removing device: String, as manager: String) throws -> String {
            try RemotePhoneMemberDecision.removeDevice(device).body(in: f.log, manager: manager, signedAt: f.now.wallMs, now: f.now)
        }
        XCTAssertEqual(listed(by: "manager-a"), ["phone-ios"])
        XCTAssertEqual(listed(by: "phone-ios"), ["manager-a"])
        func refusal(_ draft: () throws -> String) -> RemoteTrustedDeviceRemoval.Refusal? {
            do { _ = try draft(); return nil } catch { return error as? RemoteTrustedDeviceRemoval.Refusal }
        }
        XCTAssertEqual(refusal { try draft(removing: "manager-a", as: "manager-a") }, .thisDevice, "phone-ios manages too")
        XCTAssertTrue(try draft(removing: "phone-ios", as: "manager-a").contains("\"device_id\":\"phone-ios\""))

        try f.append(["action": "remove", "device_id": "phone-ios"])
        XCTAssertEqual(listed(by: "manager-a"), [])
        XCTAssertEqual(f.log.member(deviceId: "phone-ios")?.status, .removed)
        // The removed phone keeps its key, but it is no longer a signer, nor a target.
        XCTAssertEqual(refusal { try draft(removing: "manager-a", as: "phone-ios") }, .notManager)
        XCTAssertEqual(refusal { try draft(removing: "phone-ios", as: "manager-a") }, .notListed)
        XCTAssertEqual(refusal { try draft(removing: "manager-a", as: "manager-a") }, .lastManager)
        XCTAssertTrue(RemoteTrustedDeviceRemoval.Refusal.lastManager.localizedDescription.contains("Recovery Kit"))
    }
}

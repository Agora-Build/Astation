import XCTest
@testable import AstationRemote

@MainActor
final class RemoteStationDevicesTests: XCTestCase {
    func testStationsWordIsKeptByDeviceID() {
        let devices = RemoteManagerRegistration.accountDevices([
            ["astation_id": "astation-a", "label": "  Truck ", "data_account": "account-a", "online": true,
             "last_seen_at": 1_800_000_000],
            ["astation_id": "astation-b", "label": "私のパソコン", "online": false, "last_seen_at": 1_790_000_000],
        ])
        XCTAssertEqual(devices, [
            "astation-a": RemoteStationDevice(name: "Truck", online: true, lastSeen: 1_800_000_000),
            "astation-b": RemoteStationDevice(name: "私のパソコン", online: false, lastSeen: 1_790_000_000),
        ])
    }

    func testALabelThatIsNotADisplayNameIsLeftOut() {
        let devices = RemoteManagerRegistration.accountDevices([
            ["astation_id": "astation-a", "label": "a\u{202E}b", "online": true],
            ["astation_id": "astation-b", "label": "line\nbreak"],
            ["astation_id": "astation-c", "label": "   "],
            ["astation_id": "astation-d", "label": 7, "online": "yes", "last_seen_at": "today"],
            ["astation_id": "astation-e"],
            ["label": "Truck"],
            ["astation_id": "astation-f", "label": "Genie"],
        ])
        XCTAssertEqual(devices.compactMapValues(\.name), ["astation-f": "Genie"])
        XCTAssertEqual(devices["astation-a"], RemoteStationDevice(name: nil, online: true, lastSeen: nil))
        XCTAssertEqual(devices["astation-d"], RemoteStationDevice(name: nil, online: false, lastSeen: nil))
        XCTAssertEqual(devices.count, 6)
    }
}

import XCTest
@testable import AstationRemote

@MainActor
final class RemoteDeviceNamesTests: XCTestCase {
    func testStationsLabelsBecomeNamesByDeviceID() {
        let names = RemoteManagerRegistration.deviceNames([
            ["astation_id": "astation-a", "label": "  Truck ", "data_account": "account-a"],
            ["astation_id": "astation-b", "label": "私のパソコン"],
        ])
        XCTAssertEqual(names, ["astation-a": "Truck", "astation-b": "私のパソコン"])
    }

    func testALabelThatIsNotADisplayNameIsLeftOut() {
        let names = RemoteManagerRegistration.deviceNames([
            ["astation_id": "astation-a", "label": "a\u{202E}b"],
            ["astation_id": "astation-b", "label": "line\nbreak"],
            ["astation_id": "astation-c", "label": "   "],
            ["astation_id": "astation-d", "label": 7],
            ["astation_id": "astation-e"],
            ["label": "Truck"],
            ["astation_id": "astation-f", "label": "Genie"],
        ])
        XCTAssertEqual(names, ["astation-f": "Genie"])
    }
}
